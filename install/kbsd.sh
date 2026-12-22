#!/system/bin/sh
# keybox updater daemon (kbsd)
# Reuses KBS crash-safety skeleton (lock + trap cleanup),
# with legacy controller logic removed.

set -eu

id=kbs
domain=eldavoo
execDir=${KBS_EXEC_DIR:-/data/adb/modules/$id}
dataDir=${KEYBOX_DATA_DIR:-$execDir/data/keybox}
TMPDIR=${KEYBOX_RUN_DIR:-$execDir/run/keybox}

url=${KEYBOX_URL:-https://www.davidepalma.it/pib/keybox.xml}
intervalSeconds=${KEYBOX_INTERVAL_SECONDS:-10800}
forceReplace=${KEYBOX_FORCE_REPLACE:-0}
once=0
case "${KEYBOX_ONCE:-0}" in 1|true|yes) once=1 ;; esac

stateDir=$dataDir/state
stateFile=$stateDir/keybox.last_modified
logFile=$dataDir/logs/keyboxd.log
logRotateStateFile=$stateDir/keyboxd.log.rotate_date
logKeepCount=${KBS_LOG_KEEP_COUNT:-5}
logRotateScript=$execDir/rotate-log.sh
headFile=$TMPDIR/keybox.head

for arg in "$@"; do
  [ "$arg" = "--once" ] && once=1
done

mkdir -p "$TMPDIR" "$dataDir/logs" "$stateDir"
export id domain execDir dataDir TMPDIR

. "$execDir/setup-busybox.sh"
. "$execDir/boottime-sleep.sh" 2>/dev/null || :
. "$execDir/common.sh"
. "$execDir/acquire-lock.sh"

command -v boottime_sleep_interval >/dev/null 2>&1 || boottime_sleep_interval() {
  sleep "$1"
}

log() {
  printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$logFile"
}

rotate_log_if_needed() {
  [ -f "$logRotateScript" ] || return 0
  sh "$logRotateScript" "$logFile" "$logRotateStateFile" "$logKeepCount" >/dev/null 2>&1 || :
}

cleanup_tmp() {
  rm -f "$headFile" "$TMPDIR/keybox.body.tmp."* "$TMPDIR/.keybox-leaf.pem."* "$TMPDIR/.keybox-leaf.der."* 2>/dev/null || :
}

exxit() {
  exitCode=$?
  set +eu
  trap - EXIT
  cleanup_tmp
  cd /
  exit "$exitCode"
}

trap exxit EXIT

download_file() {
  # $1: destination file
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --connect-timeout 30 --max-time 120 -o "$1" "$url" >/dev/null 2>&1 && return 0
  fi
  if command -v wget >/dev/null 2>&1; then
    wget -q --no-check-certificate -O "$1" "$url" >/dev/null 2>&1 && return 0
  fi
  return 1
}

head_request() {
  HEAD_ERROR=
  HEAD_TOOL=
  HEAD_MISSING=

  if ! command -v curl >/dev/null 2>&1; then
    HEAD_MISSING="curl"
  fi
  if ! command -v wget >/dev/null 2>&1; then
    HEAD_MISSING="${HEAD_MISSING:+$HEAD_MISSING, }wget"
  fi

  : > "$headFile"
  if command -v curl >/dev/null 2>&1; then
    HEAD_TOOL=curl
    if curl -fsSIL --connect-timeout 20 --max-time 60 "$url" > "$headFile" 2>/dev/null; then
      return 0
    fi
    HEAD_ERROR=$(curl -v -I --connect-timeout 20 --max-time 60 -o /dev/null "$url" 2>&1 || :)
    [ -n "$HEAD_ERROR" ] || HEAD_ERROR="curl failed without output"
    return 1
  fi
  if command -v wget >/dev/null 2>&1; then
    HEAD_TOOL=wget
    if wget --server-response --spider --no-check-certificate "$url" > /dev/null 2> "$headFile"; then
      return 0
    fi
    HEAD_ERROR=$(wget --server-response --spider --no-check-certificate "$url" 2>&1 >/dev/null || :)
    [ -n "$HEAD_ERROR" ] || HEAD_ERROR="wget failed without output"
    return 1
  fi
  return 1
}

http_status() {
  awk 'toupper($1) ~ /^HTTP\// {code=$2} END {print code+0}' "$headFile"
}

last_modified() {
  awk 'tolower($0) ~ /^last-modified:/ {line=$0} END {sub(/\r$/, "", line); sub(/^[^:]*:[[:space:]]*/, "", line); print line}' "$headFile"
}

file_hash() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
    return 0
  fi
  if command -v md5sum >/dev/null 2>&1; then
    md5sum "$1" | awk '{print $1}'
    return 0
  fi
  cksum "$1" | awk '{print $1":"$2}'
}

# Apply a validated downloaded keybox to every active target (unless the
# existing target has a later expiry, to avoid downgrading RKP keyboxes).
apply_downloaded_keybox() {
  local src=$1 lm=$2
  local targets target kind now existing_expiry new_expiry new_expiry_text
  local updated=0 kept=0 any=0

  targets=$(resolve_keybox_targets)
  if [ -z "$targets" ]; then
    log "no active keybox target"
    return 0
  fi

  new_expiry=$KEYBOX_LEAF_EXPIRY
  new_expiry_text=$KEYBOX_LEAF_NOT_AFTER
  while IFS= read -r target; do
    [ -n "$target" ] || continue
    any=1
    kind=$(classify_keybox_target "$target")

    if [ -f "$target" ] && [ "$forceReplace" != 1 ]; then
      if validate_keybox_file "$target" "$TMPDIR"; then
        existing_expiry=$KEYBOX_LEAF_EXPIRY
        if [ "$existing_expiry" -gt "$new_expiry" ]; then
          log "kept $target (existing expires $KEYBOX_LEAF_NOT_AFTER, new expires $new_expiry_text)"
          kept=1
          continue
        fi
      fi
    fi

    if apply_keybox_target "$src" "$target" "$kind"; then
      log "updated $target (kind=$kind, expires=$new_expiry_text)"
      updated=1
      if [ "$kind" = omk-data ] || [ "$kind" = omk-module ]; then
        restart_omk_keymint
      fi
    else
      log "failed replacing $target"
    fi
  done <<EOF
$targets
EOF

  if [ "$updated" = 0 ] && [ "$kept" = 0 ] && [ "$any" = 1 ]; then
    # Target resolution produced paths but none existed and none updated;
    # leave the state untouched so the next cycle retries.
    return 1
  fi

  if [ -n "$lm" ]; then
    printf '%s\n' "$lm" > "$stateFile"
  else
    : > "$stateFile"
  fi
  return 0
}

sync_keybox() {
  local lm= oldLm= status= tmpBody=
  local targets target missing=0

  targets=$(resolve_keybox_targets)
  [ -n "$targets" ] || {
    log "no active keybox target"
    return 0
  }

  if ! head_request; then
    if [ -n "$HEAD_TOOL" ]; then
      if [ -n "$HEAD_MISSING" ]; then
        log "HEAD request failed using $HEAD_TOOL (missing: $HEAD_MISSING)"
      else
        log "HEAD request failed using $HEAD_TOOL"
      fi
    elif [ -n "$HEAD_MISSING" ]; then
      log "HEAD request failed (missing: $HEAD_MISSING)"
    else
      log "HEAD request failed"
    fi
    if [ -n "$HEAD_ERROR" ]; then
      printf '%s\n' "$HEAD_ERROR" | while IFS= read -r line; do
        [ -n "$line" ] || continue
        if [ -n "$HEAD_TOOL" ]; then
          log "HEAD $HEAD_TOOL: $line"
        else
          log "HEAD: $line"
        fi
      done
    fi
    return 0
  fi

  status=$(http_status)
  case "$status" in
    200|301|302|303|307|308|304) ;;
    *)
      log "HEAD returned status $status"
      return 0
      ;;
  esac

  lm=$(last_modified)
  oldLm=$(cat "$stateFile" 2>/dev/null || :)

  # If one of the targets disappeared, download again even if Last-Modified
  # has not changed.
  while IFS= read -r target; do
    [ -n "$target" ] || continue
    [ -f "$target" ] || missing=1
  done <<EOF
$targets
EOF

  if [ "$missing" = 0 ] && [ "${KEYBOX_FORCE_REPLACE:-0}" != 1 ] && [ -n "$lm" ] && [ -n "$oldLm" ] && [ "$lm" = "$oldLm" ]; then
    return 0
  fi

  tmpBody="$TMPDIR/keybox.body.tmp.$$"
  if ! download_file "$tmpBody" || [ ! -s "$tmpBody" ]; then
    rm -f "$tmpBody" 2>/dev/null || :
    log "download failed"
    return 0
  fi

  # Validate the downloaded keybox before touching any target.
  if ! validate_keybox_file "$tmpBody" "$TMPDIR"; then
    log "downloaded keybox rejected: $KEYBOX_VALID_REASON"
    rm -f "$tmpBody" 2>/dev/null || :
    return 0
  fi
  log "downloaded keybox OK (expires $KEYBOX_LEAF_NOT_AFTER, ttl $(format_ttl "$KEYBOX_LEAF_EXPIRY"), certs=$KEYBOX_CERT_COUNT)"
  if [ "$KEYBOX_LEAF_EXPIRY" -le $(( $(date +%s) + 86400 )) ]; then
    log "warning: downloaded keybox expires in less than 24h ($KEYBOX_LEAF_NOT_AFTER)"
  fi

  if apply_downloaded_keybox "$tmpBody" "$lm"; then
    rm -f "$tmpBody" 2>/dev/null || :
    log "keybox sync complete"
  else
    rm -f "$tmpBody" 2>/dev/null || :
    log "keybox sync failed"
  fi
}

# one immediate check, then periodic checks every 3 hours (default)
rotate_log_if_needed
sync_keybox
if [ "$once" = 1 ]; then
  exit 0
fi
while :; do
  boottime_sleep_interval "$intervalSeconds"
  rotate_log_if_needed
  sync_keybox
done
