# Changelog

All notable changes to MeshVPN are recorded here. The project is pre-alpha: wire formats are
`v0-draft` and may still change.

## Unreleased

### Client (`meshvpn`)

- **Windows package and installer.** The Windows zip now includes `install.ps1`, `uninstall.ps1`,
  `fetch-wintun.ps1` and a README. The installer copies the program to `Program Files`, protects
  the state directory, and registers the `MeshVPN` service. The uninstaller removes the service,
  routes, DNS cache and firewall filters. `uninstall.ps1 -Purge` also deletes the state directory.
- **Linux package and installer.** The Linux archive now includes a hardened systemd unit and an
  `install.sh` / `uninstall.sh` pair. The installer supports `--dry-run` and `DESTDIR` for staging.
  The uninstaller removes routes, DNS settings and the nftables kill switch.
- **Kill switch and recovery.** Routes and DNS settings are restored after a default-gateway
  change or a sleep/resume. Partial setup is rolled back. Windows firewall filters are cleaned up
  after a crash.
- **Status and diagnostics.** `meshvpn status --json` reports state without secrets. The bundle
  warns when it is past its soft expiry. `meshvpn explain` supports `--json`. A read-only
  diagnostics screen is available in the desktop status app.
- **Geo-split reload.** `systemctl reload meshvpn` reloads the geo lists without dropping the tunnel.
  An invalid list is reported in `status` and the previous lists stay active.
- **Enrollment hardening.** Enrollment rejects bundle rollbacks and malformed metadata, and it
  proves possession of the device key when it fetches a bundle.
- **Android groundwork.** A VpnService runner can be bound from Go for Android. It is not yet a
  full app.
- **Engine fixes.** Live route and outbound updates apply without dropping other sessions. Several
  start, stop and reload races are fixed.

### Server (`meshd`)

- **Installer.** `server/deploy/install.sh` installs `meshd`, writes its configuration, creates a
  system user and service, and configures the firewall. It supports `--dry-run`, and `uninstall`
  removes the installation.
- **Storage.** Authority state is kept in SQLite with write-ahead logging. The integrity of the
  database is checked on start.
- **Reloads.** TLS certificates reload without a restart. `SIGHUP` no longer terminates the
  daemon.
- **Subscriptions.** Authorities serve Xray and Clash subscriptions and support ETag caching and
  profile-update intervals.
- **Device bundles.** Device bundles require proof of possession of the device key. Device data
  is sealed for the device.
- **Windows.** The server builds on Windows, and its tests run in CI there.

### Owner CLI (`meshctl`)

- `--no-passphrase` works consistently across commands. Commands print clear hints for missing
  flags.
- Subscriptions can be rendered in Xray and Clash formats.
- Secret files are written more safely, and invalid input is rejected with clearer messages.
- The CLI builds for Windows, and its tests run there.

### Control-plane API

- OpenAPI description updated to match the routes.
- Delegated signers and seat leases for resources are available, with new database migrations.
- Stricter limits on authentication, signers and seat revocation.

### Packaging and distribution

- `make dist` builds a reproducible Linux archive (`meshctl`, `meshd`, `meshvpn`) and a Windows
  archive (`meshctl.exe`, `meshvpn.exe`), with a `SHA256SUMS` file.
- The Linux archive includes the systemd unit and installer. The Windows archive includes the
  PowerShell scripts and README.

### Known limits

- Windows end-to-end tunnel tests are still in progress. Geo-split and IPv6 endpoints are not
  supported on Windows.
- The desktop status app is read-only and cannot connect or disconnect.
- Archives are not signed, and there are no MSI, deb or rpm packages.
