v2026.12.25 202612250

- Set file permissions in batches instead of one file at a time, which took about 40 seconds on slow devices.
- Leave Magisk's own busybox alone: it was temporarily made non-executable during every install.
- Fix `kbsd` exiting right after start with Magisk's busybox, so keyboxes were never updated.
- Strip debug data from the bundled `kbs-sleep` binaries (6-8 MB each before), making the module much smaller and quicker to install.

v2026.12.24 202612240

- Speed up upgrades and daemon restarts: stopping `kbsd` and `pifd` no longer waits out a 10-second timeout for each daemon, and no longer leaves orphaned `kbs-sleep` processes behind.

v2026.12.22 202612220

- Add OhMyKeymint/RKP support: automatically deploy downloaded keyboxes to `/data/misc/keystore/omk/keybox.xml` (and the OhMyKeymint module copy) with correct `keystore:keystore` ownership, `0600` mode and SELinux context, then trigger `/data/adb/omk/restart.keymint`.
- Keep TrickyStore / TEESimulator support: `/data/adb/tricky_store/keybox.xml` is still updated with existing owner/mode/SELinux metadata preserved.
- Validate downloaded keyboxes before deployment: require private key, at least 3 certificates, and a non-expired leaf certificate; log expiry/remaining TTL and warn below 24h. Avoid replacing a longer-lived existing keybox with one expiring sooner.
- PIF watcher now supports both Play Integrity Fork and PIF inject prop paths (`custom.pif.prop`, module `pif.prop`, `/data/adb/pif.prop`).
- Change PIF refresh trigger to 30-day `SECURITY_PATCH` age (configurable) and refresh 7 days before the prop's `# Estimated Expiry` (configurable).
- Synchronize attestation patch levels when PIF refreshes: OhMyKeymint `config.toml` `[trust]` patch fields and `/data/adb/tricky_store/security_patch.txt`, restarting keymint when changed.
- Add `--once` / env overrides for testing; update README.
