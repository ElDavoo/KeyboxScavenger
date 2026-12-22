#!/system/bin/sh
# playintegrityfix SECURITY_PATCH / fingerprint expiry monitor daemon
# Runs action.sh once per day when the fingerprint is stale (patch age) or when
# the PIF prop's Estimated Expiry is within the configured lead time, until
# the PIF prop is refreshed. Also keeps OMK / TEESimulator patch levels in sync.

set -eu

daemon_id=pif
domain=eldavoo
execDir=${KBS_EXEC_DIR:-/data/adb/modules/kbs}
dataDir=${PIF_DATA_DIR:-$execDir/data/pif}
TMPDIR=${PIF_RUN_DIR:-$execDir/run/pif}

# First existing prop from this list is used (custom.pif.prop is written by
# Play Integrity Fork and PIF inject; /data/adb/pif.prop is legacy PIF inject).
propFiles=${PIF_PROP_FILES:-}
if [ -z "$propFiles" ]; then
  if [ -n "${PIF_PROP_FILE:-}" ]; then
    propFiles=$PIF_PROP_FILE
  else
    propFiles=/data/adb/modules/playintegrityfix/custom.pif.prop:/data/adb/modules/playintegrityfix/pif.prop:/data/adb/pif.prop
  fi
fi
actionFile=${PIF_ACTION_FILE:-/data/adb/modules/playintegrityfix/action.sh}
minAgeDays=${PIF_MIN_AGE_DAYS:-30}
expiryLeadDays=${PIF_EXPIRY_LEAD_DAYS:-7}
syncPatchLevels=${PIF_SYNC_PATCH_LEVELS:-1}
checkIntervalSeconds=${PIF_INTERVAL_SECONDS:-86400}
once=0
case "${PIF_ONCE:-0}" in 1|true|yes) once=1 ;; esac

case "$minAgeDays" in ''|*[!0-9]*) minAgeDays=30 ;; esac
case "$expiryLeadDays" in ''|*[!0-9]*) expiryLeadDays=7 ;; esac
minAgeSeconds=$((minAgeDays * 86400))
expiryLeadSeconds=$((expiryLeadDays * 86400))

for arg in "$@"; do
  [ "$arg" = "--once" ] && once=1
done

stateDir=$dataDir/state
stateFile=$stateDir/pif.state
logFile=$dataDir/logs/pifd.log
logRotateStateFile=$stateDir/pifd.log.rotate_date
logKeepCount=${KBS_LOG_KEEP_COUNT:-5}
logRotateScript=$execDir/rotate-log.sh

mkdir -p "$TMPDIR" "$stateDir" "$dataDir/logs"
export domain execDir dataDir TMPDIR

. "$execDir/setup-busybox.sh"
. "$execDir/boottime-sleep.sh" 2>/dev/null || :
. "$execDir/common.sh"
. "$execDir/pif-acquire-lock.sh"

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

lastPatch=
lastRunDate=

load_state() {
  [ -f "$stateFile" ] || return 0
  # shellcheck disable=SC1090
  . "$stateFile" 2>/dev/null || :
}

save_state() {
  cat > "$stateFile" <<EOF
lastPatch='${lastPatch}'
lastRunDate='${lastRunDate}'
EOF
}

cleanup_tmp() {
  rm -f "$TMPDIR/.pifd.tmp" "$TMPDIR/.keybox-leaf.pem."* "$TMPDIR/.keybox-leaf.der."* 2>/dev/null || :
}

exxit() {
  exitCode=$?
  set +eu
  trap - EXIT
  save_state
  cleanup_tmp
  cd /
  exit "$exitCode"
}

trap exxit EXIT

select_pif_prop() {
  local oldIFS f best= bestTime=-1 fileTime

  # Pick the most recently modified PIF prop: PIF Fork and PIF inject use
  # different files and leftover files from a previous module can exist.
  oldIFS=$IFS
  IFS=:
  for f in $propFiles; do
    IFS=$oldIFS
    if [ -f "$f" ]; then
      fileTime=$(stat -c '%Y' "$f" 2>/dev/null || echo 0)
      case "$fileTime" in ''|*[!0-9]*) fileTime=0 ;; esac
      if [ -z "$best" ] || [ "$fileTime" -gt "$bestTime" ]; then
        best=$f
        bestTime=$fileTime
      fi
    fi
    IFS=:
  done
  IFS=$oldIFS
  if [ -n "$best" ]; then
    printf '%s\n' "$best"
    return 0
  fi
  return 1
}

read_security_patch() {
  local file=$1
  [ -f "$file" ] || return 0
  sed -n 's/\r$//; s/^SECURITY_PATCH=\([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\)$/\1/p' "$file" | head -n 1
}

read_estimated_expiry() {
  local file=$1
  [ -f "$file" ] || return 0
  sed -n 's/\r$//; s/^#[[:space:]]*Estimated Expiry:[[:space:]]*\([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\).*/\1/p' "$file" | head -n 1
}

is_patch_stale() {
  local patchEpoch= nowEpoch=

  patchEpoch=$(date_to_epoch "$1" 2>/dev/null || :)
  [ -n "$patchEpoch" ] || return 1

  nowEpoch=$(date +%s)
  [ $((nowEpoch - patchEpoch)) -ge "$minAgeSeconds" ]
}

is_expiry_near() {
  local expiry=$1 expiryEpoch= nowEpoch=

  [ -n "$expiry" ] || return 1
  expiryEpoch=$(date_to_epoch "$expiry" 2>/dev/null || :)
  [ -n "$expiryEpoch" ] || return 1

  nowEpoch=$(date +%s)
  [ $((expiryEpoch - nowEpoch)) -le "$expiryLeadSeconds" ]
}

sync_patches_for() {
  local patch=$1

  [ "$syncPatchLevels" = 1 ] || return 0
  [ -n "$patch" ] || return 0
  if sync_patch_levels "$patch"; then
    if [ "${PATCH_SYNC_CHANGED:-0}" = 1 ]; then
      log "synced patch levels to SECURITY_PATCH=$patch"
    fi
  else
    log "failed to sync patch levels to SECURITY_PATCH=$patch"
    return 1
  fi
  return 0
}

run_action_if_needed() {
  local prop= patch= expiry= today= actionShell=$execDir/busybox/ash actionRc= stale=0 reason= newPatch= newExpiry=

  if ! prop=$(select_pif_prop); then
    if [ -n "$lastPatch" ]; then
      lastPatch=
      lastRunDate=
      save_state
    fi
    return 0
  fi

  patch=$(read_security_patch "$prop")
  expiry=$(read_estimated_expiry "$prop")
  today=$(date +%F)

  if [ -z "$patch" ]; then
    if [ -n "$lastPatch" ]; then
      lastPatch=
      lastRunDate=
      save_state
    fi
    return 0
  fi

  if [ "$patch" != "$lastPatch" ]; then
    log "SECURITY_PATCH changed to $patch (expiry ${expiry:-unknown})"
    lastPatch=$patch
    lastRunDate=
    save_state
  fi

  # Keep attestation-provider patch levels aligned even when no refresh is due.
  sync_patches_for "$patch" || :

  if is_patch_stale "$patch"; then
    stale=1
    reason="SECURITY_PATCH is ${minAgeDays}+ days old"
  elif is_expiry_near "$expiry"; then
    stale=1
    reason="Estimated Expiry $expiry is within ${expiryLeadDays} days"
  fi

  [ "$stale" = 1 ] || return 0
  [ "$lastRunDate" = "$today" ] && return 0

  if [ ! -f "$actionFile" ]; then
    log "action script missing: $actionFile"
    lastRunDate=$today
    save_state
    return 0
  fi

  if [ ! -x "$actionShell" ]; then
    log "missing compatible shell: $actionShell"
    lastRunDate=$today
    save_state
    return 0
  fi

  log "running $actionFile with $actionShell ($reason, prop=$prop)"
  if "$actionShell" "$actionFile" >> "$logFile" 2>&1; then
    log "action.sh completed"
    # Read back the refreshed prop and align attestation patch levels with it.
    newPatch=$(read_security_patch "$prop")
    newExpiry=$(read_estimated_expiry "$prop")
    if [ -n "$newPatch" ]; then
      log "fingerprint now SECURITY_PATCH=$newPatch (estimated expiry ${newExpiry:-unknown})"
      sync_patches_for "$newPatch" || :
    fi
  else
    actionRc=$?
    log "action.sh failed (exit $actionRc)"
  fi

  lastRunDate=$today
  save_state
}

load_state
rotate_log_if_needed
run_action_if_needed
if [ "$once" = 1 ]; then
  exit 0
fi
while :; do
  boottime_sleep_interval "$checkIntervalSeconds"
  rotate_log_if_needed
  run_action_if_needed
done
