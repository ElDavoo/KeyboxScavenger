# Shared helpers for Keybox Scavenger daemons.
# Sourced by kbsd.sh and pifd.sh; assumes $execDir, $TMPDIR and $id are set.

# Magisk's busybox printf (1.36.1.1) exits 1 even on success, which silently
# kills the daemons under "set -e". Prefer the system one.
if [ -x /system/bin/printf ]; then
  printf() { /system/bin/printf "$@"; }
fi

# Convert a UTC timestamp understood by date -d (e.g. "2026-12-05" or
# "2026-12-22 19:45:47") to Unix epoch seconds. Prints the epoch on success.
date_to_epoch() {
  local value=$1 epoch=

  [ -n "$value" ] || return 1
  epoch=$(TZ=UTC date -u -d "$value" +%s 2>/dev/null || :)
  if [ -n "$epoch" ]; then
    printf '%s\n' "$epoch"
    return 0
  fi
  if [ -x "$execDir/busybox/date" ]; then
    epoch=$(TZ=UTC "$execDir/busybox/date" -u -D "%Y-%m-%d" -d "$value" +%s 2>/dev/null || :)
    [ -n "$epoch" ] || epoch=$(TZ=UTC "$execDir/busybox/date" -u -D "%Y-%m-%d %H:%M:%S" -d "$value" +%s 2>/dev/null || :)
    if [ -n "$epoch" ]; then
      printf '%s\n' "$epoch"
      return 0
    fi
  fi
  return 1
}

# Format a compact ASN.1 time token (YYMMDDHHMMSSZ or YYYYMMDDHHMMSSZ)
# as "YYYY-MM-DD HH:MM:SS".
compact_utc_to_iso() {
  local token=$1 digits rest year

  token=${token%Z}
  case ${#token} in
    12)
      year=20$(printf '%s' "$token" | cut -c1-2)
      rest=$(printf '%s' "$token" | cut -c3-12)
      ;;
    14)
      year=$(printf '%s' "$token" | cut -c1-4)
      rest=$(printf '%s' "$token" | cut -c5-14)
      ;;
    *) return 1 ;;
  esac
  printf '%s-%s-%s %s:%s:%s\n' "$year" \
    "$(printf '%s' "$rest" | cut -c1-2)" \
    "$(printf '%s' "$rest" | cut -c3-4)" \
    "$(printf '%s' "$rest" | cut -c5-6)" \
    "$(printf '%s' "$rest" | cut -c7-8)" \
    "$(printf '%s' "$rest" | cut -c9-10)"
}

# Read the leaf certificate validity from an XML keybox and store:
#   KEYBOX_LEAF_NOT_BEFORE  "YYYY-MM-DD HH:MM:SS"
#   KEYBOX_LEAF_NOT_AFTER   "YYYY-MM-DD HH:MM:SS"
#   KEYBOX_LEAF_EXPIRY      epoch seconds of notAfter
# Returns non-zero if no certificate / validity could be parsed.
keybox_read_leaf_validity() {
  local file=$1 tmpDir=$2 pem der times before after

  KEYBOX_LEAF_NOT_BEFORE=
  KEYBOX_LEAF_NOT_AFTER=
  KEYBOX_LEAF_EXPIRY=

  pem="$tmpDir/.keybox-leaf.pem.$$"
  der="$tmpDir/.keybox-leaf.der.$$"
  mkdir -p "$tmpDir" 2>/dev/null || :

  awk '
    /-----BEGIN CERTIFICATE-----/ { inpem=1 }
    inpem { print }
    /-----END CERTIFICATE-----/ { if (inpem) exit }
  ' "$file" > "$pem" 2>/dev/null || :

  if ! grep -q -- '-----BEGIN CERTIFICATE-----' "$pem" 2>/dev/null \
    || ! grep -q -- '-----END CERTIFICATE-----' "$pem" 2>/dev/null; then
    rm -f "$pem" "$der" 2>/dev/null || :
    return 1
  fi

  sed '1d;$d' "$pem" 2>/dev/null | tr -d ' \t\r\n' | base64 -d > "$der" 2>/dev/null || {
    rm -f "$pem" "$der" 2>/dev/null || :
    return 1
  }

  times=$(tr -cd '\11\12\15\40-\176' < "$der" 2>/dev/null \
    | grep -oE '([0-9]{14}Z|[0-9]{12}Z)' 2>/dev/null | head -n 2 || :)
  rm -f "$pem" "$der" 2>/dev/null || :

  before=$(printf '%s\n' "$times" | sed -n '1p')
  after=$(printf '%s\n' "$times" | sed -n '2p')
  [ -n "$before" ] && [ -n "$after" ] || return 1

  KEYBOX_LEAF_NOT_BEFORE=$(compact_utc_to_iso "$before") || return 1
  KEYBOX_LEAF_NOT_AFTER=$(compact_utc_to_iso "$after") || return 1
  KEYBOX_LEAF_EXPIRY=$(date_to_epoch "$KEYBOX_LEAF_NOT_AFTER") || return 1
  return 0
}

# Validate a keybox XML file. On return, KEYBOX_VALID is 0 or 1 and:
#   KEYBOX_VALID_REASON    human readable rejection reason (empty when valid)
#   KEYBOX_CERT_COUNT      number of -----BEGIN CERTIFICATE----- blocks
#   KEYBOX_LEAF_NOT_AFTER  expiry as "YYYY-MM-DD HH:MM:SS"
#   KEYBOX_LEAF_EXPIRY     expiry as epoch seconds
# KEYBOX_MIN_TTL_SECONDS (default 0) requires at least that much remaining TTL.
validate_keybox_file() {
  local file=$1 tmpDir=$2 now minTtl

  KEYBOX_VALID=0
  KEYBOX_VALID_REASON=
  KEYBOX_CERT_COUNT=0
  KEYBOX_LEAF_NOT_BEFORE=
  KEYBOX_LEAF_NOT_AFTER=
  KEYBOX_LEAF_EXPIRY=

  [ -f "$file" ] && [ -s "$file" ] || {
    KEYBOX_VALID_REASON="missing_or_empty"
    return 1
  }

  KEYBOX_CERT_COUNT=$(grep -c -- '-----BEGIN CERTIFICATE-----' "$file" 2>/dev/null) || KEYBOX_CERT_COUNT=0
  case "$KEYBOX_CERT_COUNT" in
    ''|*[!0-9]*) KEYBOX_CERT_COUNT=0 ;;
  esac

  if ! grep -q 'BEGIN .*PRIVATE KEY-----' "$file" 2>/dev/null; then
    KEYBOX_VALID_REASON="missing_private_key"
    return 1
  fi

  # A usable keybox needs a leaf + intermediate(s) + Google root.
  if [ "$KEYBOX_CERT_COUNT" -lt 3 ]; then
    KEYBOX_VALID_REASON="too_few_certificates($KEYBOX_CERT_COUNT)"
    return 1
  fi

  if ! keybox_read_leaf_validity "$file" "$tmpDir"; then
    KEYBOX_VALID_REASON="invalid_leaf_certificate"
    return 1
  fi

  now=$(date +%s)
  minTtl=${KEYBOX_MIN_TTL_SECONDS:-0}
  case "$minTtl" in
    ''|*[!0-9]*) minTtl=0 ;;
  esac

  if [ "$KEYBOX_LEAF_EXPIRY" -le $((now + minTtl)) ]; then
    KEYBOX_VALID_REASON="expired_or_too_close(expires=$KEYBOX_LEAF_NOT_AFTER)"
    return 1
  fi

  KEYBOX_VALID=1
  return 0
}

# Return the keybox target paths for currently active providers.
# Set KEYBOX_TARGET to force a single target (legacy override).
# Returned lines are later classified by apply_keybox_target().
resolve_keybox_targets() {
  local omkMod omkData trickyMod teesimMod trickyDir

  omkMod=${KBS_OMK_MODULE_DIR:-/data/adb/modules/oh_my_keymint}
  omkData=${KBS_OMK_DATA_DIR:-/data/misc/keystore/omk}
  trickyMod=${KBS_TRICKY_MODULE_DIR:-/data/adb/modules/tricky_store}
  teesimMod=${KBS_TEESIM_MODULE_DIR:-/data/adb/modules/teesim}
  trickyDir=${KBS_TRICKY_STORE_DIR:-/data/adb/tricky_store}

  if [ -n "${KEYBOX_TARGET:-}" ]; then
    printf '%s\n' "$KEYBOX_TARGET"
    return 0
  fi

  if [ -d "$omkMod" ] && [ ! -f "$omkMod/disable" ]; then
    [ -d "$omkData" ] && printf '%s\n' "$omkData/keybox.xml"
    printf '%s\n' "$omkMod/keybox.xml"
  fi

  if { [ -d "$trickyMod" ] && [ ! -f "$trickyMod/disable" ]; } \
    || { [ -d "$teesimMod" ] && [ ! -f "$teesimMod/disable" ]; } \
    || [ -d "$trickyDir" ]; then
    [ -d "$trickyDir" ] && printf '%s\n' "$trickyDir/keybox.xml"
  fi
}

# Replace $dst with $src while preserving (or applying) ownership, mode and
# SELinux label. Extra arguments: [owner group mode default contexts...]
apply_keybox_target() {
  local src=$1 dst=$2 kind=$3
  local owner=0 group=0 mode=600 context= restore=0 tmp=

  case "$kind" in
    omk-data)
      owner=1017
      group=1017
      mode=600
      context=u:object_r:keystore_data_file:s0
      ;;
    omk-module)
      owner=0
      group=0
      mode=600
      context=u:object_r:system_file:s0
      ;;
    tricky-store)
      owner=0
      group=0
      mode=600
      context=
      restore=1
      ;;
    *)
      owner=0
      group=0
      mode=600
      context=
      restore=1
      ;;
  esac

  if [ -f "$dst" ]; then
    # Preserve existing metadata unless the provider needs fixed values.
    if [ "$kind" = tricky-store ] || [ "$kind" = generic ]; then
      owner=$(stat -c '%u' "$dst" 2>/dev/null || printf '%s' "$owner")
      group=$(stat -c '%g' "$dst" 2>/dev/null || printf '%s' "$group")
      mode=$(stat -c '%a' "$dst" 2>/dev/null || printf '%s' "$mode")
    fi
    context=$(ls -Zd "$dst" 2>/dev/null | awk '{print $1}')
    [ -n "$context" ] || context=
  fi

  # OMK's module keybox and data keybox intentionally use fixed metadata.
  if [ "$kind" = omk-data ]; then
    owner=1017
    group=1017
    mode=600
    context=${context:-u:object_r:keystore_data_file:s0}
  elif [ "$kind" = omk-module ]; then
    owner=0
    group=0
    mode=600
    context=${context:-u:object_r:system_file:s0}
  fi

  tmp="${dst%/*}/.keybox.xml.kbs.$$"
  cp -f "$src" "$tmp" 2>/dev/null || {
    rm -f "$tmp" 2>/dev/null || :
    return 1
  }
  chown "$owner:$group" "$tmp" 2>/dev/null || :
  chmod "$mode" "$tmp" 2>/dev/null || :
  if [ -n "$context" ]; then
    chcon "$context" "$tmp" 2>/dev/null || :
  elif [ "$restore" = 1 ]; then
    /system/bin/restorecon "$tmp" 2>/dev/null || restorecon "$tmp" 2>/dev/null || :
  fi

  mv -f "$tmp" "$dst" 2>/dev/null || {
    rm -f "$tmp" 2>/dev/null || :
    return 1
  }

  if [ -n "$context" ]; then
    chcon "$context" "$dst" 2>/dev/null || :
  elif [ "$restore" = 1 ]; then
    /system/bin/restorecon "$dst" 2>/dev/null || restorecon "$dst" 2>/dev/null || :
  fi
  return 0
}

classify_keybox_target() {
  local dst=$1
  local omkMod omkData trickyDir

  omkMod=${KBS_OMK_MODULE_DIR:-/data/adb/modules/oh_my_keymint}
  omkData=${KBS_OMK_DATA_DIR:-/data/misc/keystore/omk}
  trickyDir=${KBS_TRICKY_STORE_DIR:-/data/adb/tricky_store}

  if [ "$dst" = "$omkData/keybox.xml" ]; then
    printf '%s\n' omk-data
  elif [ "$dst" = "$omkMod/keybox.xml" ]; then
    printf '%s\n' omk-module
  elif [ "$dst" = "$trickyDir/keybox.xml" ]; then
    printf '%s\n' tricky-store
  else
    printf '%s\n' generic
  fi
}

# Ask OhMyKeymint's daemon to restart its keymint process so a new keybox or
# updated trust patch level is reloaded. No-op if OMK is not running.
restart_omk_keymint() {
  local omkState

  omkState=${OMK_STATE_DIR:-/data/adb/omk}
  [ -d "$omkState" ] || return 0
  touch "$omkState/restart.keymint" 2>/dev/null || return 0
  return 0
}

# Synchronize OhMyKeymint config.toml [trust] patch levels and/or
# TEESimulator/TrickyStore security_patch.txt to the PIF SECURITY_PATCH.
# Returns 0 when synchronized, 2 for an invalid patch, and sets
# PATCH_SYNC_CHANGED=1 if at least one file was modified.
sync_patch_levels() {
  local patch=$1 omkConfig trickyPatchFile trickyDir omkState changed=0
  local tmp

  PATCH_SYNC_CHANGED=0

  case "$patch" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
    *) return 2 ;;
  esac

  omkConfig=${OMK_CONFIG_TOML:-/data/misc/keystore/omk/config.toml}
  if [ -f "$omkConfig" ]; then
    tmp="${omkConfig}.kbs.$$"
    awk -v patch="$patch" '
      BEGIN { in_trust=0; saw_sec=0; saw_os=0; saw_boot=0; saw_vendor=0 }
      /^[[:space:]]*\[/ {
        if (in_trust) {
          if (!saw_sec)   { print "security_patch = \"" patch "\""; saw_sec=1 }
          if (!saw_os)    { print "os_patchlevel = \"" patch "\""; saw_os=1 }
          if (!saw_boot)  { print "boot_patchlevel = \"" patch "\""; saw_boot=1 }
          if (!saw_vendor){ print "vendor_patchlevel = \"" patch "\""; saw_vendor=1 }
        }
        line=$0
        sub(/^[[:space:]]*\[/, "", line)
        sub(/\].*$/, "", line)
        gsub(/[[:space:]]/, "", line)
        in_trust = (line == "trust")
        print
        next
      }
      in_trust && /^[[:space:]]*(boot_patchlevel|os_patchlevel|security_patch|vendor_patchlevel)[[:space:]]*=/ {
        key=$0
        sub(/^[[:space:]]*/, "", key)
        sub(/[[:space:]]*=.*$/, "", key)
        if (key == "security_patch") saw_sec=1
        else if (key == "os_patchlevel") saw_os=1
        else if (key == "boot_patchlevel") saw_boot=1
        else if (key == "vendor_patchlevel") saw_vendor=1
        printf "%s = \"%s\"\n", key, patch
        next
      }
      { print }
      END {
        if (in_trust) {
          if (!saw_sec)   print "security_patch = \"" patch "\""
          if (!saw_os)    print "os_patchlevel = \"" patch "\""
          if (!saw_boot)  print "boot_patchlevel = \"" patch "\""
          if (!saw_vendor) print "vendor_patchlevel = \"" patch "\""
        }
      }
    ' "$omkConfig" > "$tmp" 2>/dev/null || {
      rm -f "$tmp" 2>/dev/null || :
      return 1
    }
    if ! cmp -s "$omkConfig" "$tmp" 2>/dev/null; then
      # Rewrite in place so keystore ownership, mode and SELinux label stay.
      cat "$tmp" > "$omkConfig" 2>/dev/null || {
        rm -f "$tmp" 2>/dev/null || :
        return 1
      }
      changed=1
    fi
    rm -f "$tmp" 2>/dev/null || :
  fi

  trickyDir=${KBS_TRICKY_STORE_DIR:-/data/adb/tricky_store}
  trickyPatchFile=${TRICKY_SECURITY_PATCH_FILE:-$trickyDir/security_patch.txt}
  if [ -d "$(dirname "$trickyPatchFile")" ] && { [ -f "$trickyPatchFile" ] || [ -d "$trickyDir" ]; }; then
    tmp="${trickyPatchFile}.kbs.$$"
    if [ -f "$trickyPatchFile" ]; then
      awk -v patch="$patch" '
        /^[[:space:]]*(boot|vendor|device)=/ {
          key=$0
          sub(/^[[:space:]]*/, "", key)
          sub(/[[:space:]]*=.*$/, "", key)
          printf "%s=%s\n", key, patch
          next
        }
        { print }
      ' "$trickyPatchFile" > "$tmp" 2>/dev/null || {
        rm -f "$tmp" 2>/dev/null || :
        return 1
      }
      if ! cmp -s "$trickyPatchFile" "$tmp" 2>/dev/null; then
        cat "$tmp" > "$trickyPatchFile" 2>/dev/null || {
          rm -f "$tmp" 2>/dev/null || :
          return 1
        }
        changed=1
      fi
    else
      printf 'system=prop\nboot=%s\nvendor=%s\n' "$patch" "$patch" > "$tmp" 2>/dev/null || :
      if [ -s "$tmp" ]; then
        cat "$tmp" > "$trickyPatchFile" 2>/dev/null || :
        chmod 644 "$trickyPatchFile" 2>/dev/null || :
        changed=1
      fi
    fi
    rm -f "$tmp" 2>/dev/null || :
  fi

  PATCH_SYNC_CHANGED=$changed
  [ "$changed" = 1 ] && restart_omk_keymint
  return 0
}

# Return human-readable remaining time until a Unix timestamp (for logs).
format_ttl() {
  local target=$1 now left d h m
  now=$(date +%s 2>/dev/null || echo 0)
  left=$((target - now))
  if [ "$left" -le 0 ]; then
    printf '%s\n' "expired"
    return 0
  fi
  d=$((left / 86400))
  h=$(((left % 86400) / 3600))
  m=$(((left % 3600) / 60))
  printf '%dd %dh %dm\n' "$d" "$h" "$m"
}
