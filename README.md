# Keybox Scavenger

![Keybox Scavenger](https://repository-images.githubusercontent.com/1213838454/00fef3de-b7a0-4777-910a-2eb06326c3ab)

> Another unnecessary modulr - @bad_rulez

Systemless Magisk/KernelSU/APatch module that does two things:
1. Keeps your keybox up to date, downloading it automatically from my server
   and deploying it to the active attestation provider (OhMyKeymint,
   TrickyStore, TEESimulator / TEESimulator-RS).
2. Auto-runs the Play Integrity module's `action.sh` when the fingerprint is
   stale or close to its estimated expiry, and keeps attestation patch levels
   synchronized with the PIF `SECURITY_PATCH`.

In this way, your root setup becomes close to "set and forget".


## Keybox Service (`kbsd`)
- Every 3 hours (with an immediate run at start), performs a HEAD request to:
  - `https://www.davidepalma.it/pib/keybox.xml`
- Downloads only when modified (or when a target is missing).
- Validates the downloaded XML before deploying:
  - private key is present,
  - at least 3 certificates are present (leaf + intermediate(s) + root),
  - the leaf certificate is valid and not expired
    (`KEYBOX_MIN_TTL_SECONDS` can require extra remaining validity).
- Does not downgrade a target to a keybox that expires earlier than the
  existing one (`KEYBOX_FORCE_REPLACE=1` disables this protection).
- Writes to the active provider(s):
  - **OhMyKeymint**: `/data/misc/keystore/omk/keybox.xml`
    (owner `keystore:keystore`, mode `0600`, SELinux
    `u:object_r:keystore_data_file:s0`) and
    `/data/adb/modules/oh_my_keymint/keybox.xml`; touches
    `/data/adb/omk/restart.keymint` to reload the keymint daemon.
  - **TrickyStore / TEESimulator / TEESimulator-RS**:
    `/data/adb/tricky_store/keybox.xml`, preserving existing owner, mode and
    SELinux label.
- Falls back to `/data/adb/tricky_store/keybox.xml` if present.
- `KEYBOX_TARGET` still forces a single target path.
- Logs expiry and remaining TTL, and warns when the downloaded keybox expires
  in less than 24 hours (RKP keyboxes are short-lived).

## PlayIntegrityFix Patch Watcher (`pifd`)
- Reads the first existing PIF prop from:
  - `/data/adb/modules/playintegrityfix/custom.pif.prop`
  - `/data/adb/modules/playintegrityfix/pif.prop`
  - `/data/adb/pif.prop`
- Parses `SECURITY_PATCH=YYYY-MM-DD` and
  `# Estimated Expiry: YYYY-MM-DD`.
- Runs `/data/adb/modules/playintegrityfix/action.sh` (with busybox `ash`)
  once per day when either:
  - `SECURITY_PATCH` is at least 30 days old (`PIF_MIN_AGE_DAYS`), or
  - the estimated expiry is within 7 days (`PIF_EXPIRY_LEAD_DAYS`).
- Runs until the PIF prop changes.
- On every check (and after a refresh), synchronizes attestation patch levels
  to the current `SECURITY_PATCH`:
  - OhMyKeymint `/data/misc/keystore/omk/config.toml` `[trust]`:
    `security_patch`, `os_patchlevel`, `boot_patchlevel`,
    `vendor_patchlevel`; touches `/data/adb/omk/restart.keymint` when changed.
  - `/data/adb/tricky_store/security_patch.txt`: `boot`, `vendor` (and
    `device` if present) lines; `system=prop` is preserved.

## Crash Isolation

The services are independent:
- Separate process
- Separate lock file
- Separate state and log paths
- Separate exit traps

A crash in one service does not stop the other.

## Paths

- Keybox service lock: `/data/adb/modules/kbs/run/keybox/kbs.lock`
- PIF service lock: `/data/adb/modules/kbs/run/pif/pif.lock`
- Keybox logs/state: `/data/adb/modules/kbs/data/keybox/`
- PIF logs/state: `/data/adb/modules/kbs/data/pif/`

## Log Rotation

Daemon logs are rotated daily (plain text archives).
Rotated files are kept per daemon log and pruned to the newest 5 files.
Current default logs are:
- `/data/adb/modules/kbs/data/keybox/logs/keyboxd.log`
- `/data/adb/modules/kbs/data/pif/logs/pifd.log`
You can override retention count with `KBS_LOG_KEEP_COUNT`.

## CLI

- `kbs --daemon status`
- `kbs --daemon start`
- `kbs --daemon stop`
- `kbs --daemon restart`
- `kbs --log keybox`
- `kbs --log pif`
- `kbs --log all`
- `kbsd.sh --once` / `pifd.sh --once` run one check and exit (useful for testing).

## Boottime Sleep Helper

KBS now supports an optional native helper (`kbs-sleep`) that sleeps using
`CLOCK_BOOTTIME`, so suspend/resume does not stall daemon wait intervals.

Prebuilt artifacts are expected in `bin/` as:
- `kbs-sleep.arm64-v8a`
- `kbs-sleep.armeabi-v7a`
- `kbs-sleep.x86_64`

The installer picks the matching ABI and installs it as:
- `/data/adb/modules/kbs/bin/kbs-sleep`

To rebuild helpers (API 26+) with Android NDK:

```sh
export ANDROID_NDK_HOME=/path/to/android-ndk
sh ./build-kbs-sleep.sh
```
