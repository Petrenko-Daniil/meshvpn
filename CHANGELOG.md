# Changelog

All notable changes to MeshVPN are recorded here. The project is pre-alpha: wire formats are
`v0-draft` and may still change.

## Unreleased

### Client (`meshvpn`)

- **Windows package and installer.** The Windows zip now includes `install.ps1`, `uninstall.ps1`,
  `fetch-wintun.ps1` and a README. The installer copies the program to `Program Files`, validates
  and secures the state directory by handle (refusing root, system, user, and reparse-point paths;
  requiring leaf `MeshVPN`; setting owner to `SYSTEM`/`Administrators` with a protected DACL), and
  registers the `MeshVPN` service. The uninstaller validates purge paths and aborts before deleting
  files if service or firewall cleanup fails. `uninstall.ps1 -Purge` also deletes the state
  directory. `service_windows.go` applies the same state-directory handle and ACL checks.
- **Linux package and installer.** The Linux archive now includes a hardened systemd unit and an
  `install.sh` / `uninstall.sh` pair supporting `--dry-run` and `DESTDIR`. The unit keeps
  `CAP_NET_RAW` (with `CAP_NET_BIND_SERVICE` dropped) for default geo-split ICMP probes and uses
  `ProtectSystem=strict`; `install.sh` emits `ReadWritePaths=` for custom `--state-dir` and
  `--explain-log` directories. On active upgrades with unchanged `--tun`/`--mark`, `install.sh`
  sends `SIGKILL` to the main process so the nftables kill switch stays armed during restart.
  `uninstall.sh` validates purge paths (basename `meshvpn`, no symlinks or `.`/`..`) and aborts
  before removing binaries, units, or state if service or kill-switch cleanup fails.
- **Diagnostics (`meshvpn doctor`).** Added read-only `meshvpn doctor` (`--state-dir`,
  `--rules`, `--timeout`, `--json`) checking enrollment, bundle age and soft expiry, clock skew
  against the authority, state-directory permissions, TUN/privileges, `nft`/`ip` or Windows service
  presence, authority reachability, and TCP entry reachability. With `--rules FILE`, runs a
  read-only `local_rules` check delegated to `engine.ValidateLocalRules` using the default `up`
  TUN configuration, reporting counts and kill-switch compatibility warnings without printing rule
  IDs, domains, CIDRs, or file paths. Prints fix hints and redacts secrets, keys, tokens, URLs,
  and server addresses.
- **Kill switch and recovery.** Routes and DNS settings are restored after a default-gateway
  change or a sleep/resume. Partial setup is rolled back. Windows firewall filters are cleaned up
  after a crash, and `FWP_UINT8` filter weights stay within `0..15`.
- **Status and explain.** `meshvpn status --json` reports state without secrets and warns when a
  bundle is past its soft expiry. `meshvpn explain` supports `--json`.
- **Desktop status app (`client/ui`).** Added a read-only Flutter desktop status app with EN/RU
  localization, a diagnostics screen for `explain` snapshots, error guidance with next steps on
  the status and settings screens, and an import screen wired to `meshvpn keygen --json` and
  `meshvpn enroll --json` (inline invites are piped over stdin via `--stdin`, obscured by default,
  cleared on success, and redacted from errors). Connect and disconnect remain disabled pending
  local IPC.
- **Geo-split reload.** `systemctl reload meshvpn` reloads the geo lists without dropping the
  tunnel. An invalid list is reported in `status` and the previous lists stay active.
- **Enrollment hardening.** Enrollment rejects bundle rollbacks and malformed metadata, proves
  possession of the device key when fetching a bundle, and now has fuzz tests for untrusted-input
  parsers and bounded state file reads.
- **Local override rules (`client/rules`, `--rules`).** Added `client/rules`, a pure parser,
  validator, and deterministic ordered first-match-wins matcher for local `direct` and `tunnel`
  overrides (strict JSON checks, IDNA/punycode domain normalization, CIDR normalization, and
  `rules.NormalizeQueryDomain` so CLI queries match `RuleSet.Match`), and wired it into the engine
  and CLI via optional `--rules FILE` on `meshvpn up` and `meshvpn run`. Rules are inserted in
  document order (`domain_suffix` before `ip_cidr`, OR semantics) after control, `sniff`,
  `hijack-dns`, and port-853 rules and ahead of the explicitly located built-in geo-split rule;
  matching `domain_suffix` entries also prepend DNS rules when geo-split is active. Direct-rule
  safety bounds reject `/0`, IPv4 prefixes broader than `/8`, IPv6 prefixes broader than `/16`,
  single-label domain suffixes, and combined direct IPv4 sets (after merging overlaps) covering
  more than half of IPv4 space (`tunnel` rules remain unrestricted). Under `meshvpn up`, `direct`
  rules are rejected before installing the kill switch when geo-split direct marking is unavailable
  or when an IPv6 CIDR is present while `IPv4Only` is set. Direct domain names are resolved by
  the domestic UDP/53 resolver outside the tunnel in clear text. On Windows service install,
  `--rules` is resolved to an absolute path because services run from `System32`. Added offline
  `meshvpn rules check FILE [--domain X | --ip Y] [--json]` to validate files and inspect rule
  matches without starting the client or touching OS networking. No `spec/` wire format yet.
- **Android groundwork.** Added `client/androidvpn`, a `gomobile`-bindable `VpnService` runner,
  plus external TUN fd and socket protect callback support in the engine wrapper. It is not yet a
  full Android app.
- **Engine integration fixes.** Live route and outbound updates apply without dropping other
  sessions, Xray REALITY dials wait for all ALPN probes, and several start, stop, and reload races
  are fixed.

### Server (`meshd`)

- **Installer.** `server/deploy/install.sh` installs `meshd`, writes its configuration, creates a
  system user and service, and configures the firewall. It supports `--dry-run`, and `uninstall`
  removes the installation.
- **Storage and migration.** Authority state is kept in SQLite with write-ahead logging and
  startup integrity checks. Non-`ErrNoRows` SQLite read errors are now sticky (reported by `Err`
  and `Sync`, blocking subsequent `Apply` calls) and checked by `meshd` on startup. A durable
  `.legacy-dir-imported` marker is written atomically only after a successful non-empty legacy
  `dirStorage` import so removing `state.db` does not re-import stale files. Legacy shapes and
  restartability are covered by unit tests.
- **Reloads and failover.** TLS certificates reload without a restart (detected by content
  digest). `SIGHUP` no longer terminates the daemon, and its handler race/lifecycle is fixed.
  Multi-authority failover is covered by tests.
- **Subscriptions.** Authorities serve Xray and Clash subscriptions, support ETag caching and
  profile-update intervals, and return `404` when a user subscription has no active devices.
- **Rate-limit backoff.** Nodes honor HTTP `Retry-After` and apply capped exponential backoff on
  `429 rate_limited` responses, ignoring stale past `compilerNext` timestamps.
- **Device bundles.** Device bundles require proof of possession of the device key. Device data
  is sealed for the device.
- **Windows and edge tests.** Fixed invalid SDDL strings and null/missing DACL test coverage in
  `privfile`, fixed Windows file/SQLite/permission test assumptions, and added edge-path tests in
  `keys`, `internal/privfile`, and `cmd/meshd`.

### Engine (`meshbox`)

- **Live routing and close races.** Serialized `ApplyRouting` and `Close` with a dedicated
  `routingMu` instead of holding `s.mu` across network calls, failed closed in outbound removal
  checks when the router does not expose `Rules()`, and reference-counted `ruleTable` in patch
  `0200` so retired route rules close only after in-flight matches release them.
- **Platform and conformance.** Added `PlatformInterface` support in `Box` options, JSON config
  contract tests, and loopback Xray conformance tests.

### Owner CLI (`meshctl`) and `core`

- `--no-passphrase` works consistently across commands. Commands print clear hints for missing
  flags. `authority remove` now fails when the URL is not configured, and `authority add`/`remove`
  reject misplaced trailing flags after the positional URL.
- Subscriptions can be rendered in Xray and Clash formats.
- Secret files are written more safely, and invalid input is rejected with clearer messages.
- Added negative/boundary spec vector tests, decoder fuzz tests, 10k-device compile scaling
  fixes, edge/error-path tests for `internal/meshctl`, `crypto`, `env/rpc`, and `env`, and Windows
  permission/assertion fixes. Reduced slow `path/pathsim` seed counts by 5× under `-race`.

### Control-plane API (`api`)

- OpenAPI description updated to match registered routes, error codes (`400 bad_request` for
  malformed JSON), and hardened limits, with reverse OpenAPI coverage checks.
- Delegated signers and seat leases for resources are available, with new database migrations and
  stricter limits on authentication, signers, and seat revocation.
- Added operator session management endpoints: `GET /api/v1/auth/sessions` (lists active sessions
  without tokens or hashes, `session:read` / `session:revoke-any`, `limit` 1..100, 60/min limit)
  and `DELETE /api/v1/auth/sessions/{sessionId}` (`session:revoke` / `session:revoke-any`, 30/min
  limit, `auth.session.revoked` audit row).
- Added negative end-to-end route tests across all registered routes and fixed seat issue/revoke
  lookup order so unknown IDs return `404` instead of `503` when no signer is available.

### Packaging, lab, and CI

- `make dist` builds a reproducible Linux archive (`meshctl`, `meshd`, `meshvpn`, systemd unit,
  `install.sh`, `uninstall.sh`) and a Windows archive (`meshctl.exe`, `meshvpn.exe`, PowerShell
  scripts, README), with a `SHA256SUMS` file.
- Added loopback test suites in `lab/`: `e2e` install-doc, restart/revocation, TCP/UDP chaos
  failover, and third-party subscription tests; `compat` mihomo (clash), userspace AWG, and
  xray/sing-box lifecycle checks; opt-in `load` (10k-device loopback) and `loss` (real client
  engine behind an in-process lossy relay at 0/1/5/15% with Hysteria2 per-datagram UDP drops and
  VLESS-REALITY new-connection TCP resets separated into distinct, non-comparable tables); and
  `relay` (loopback-only transparent SNI relay prototype for ADR-0040 §3.3 with strict non-empty
  loopback client IP and domain allowlists, an injected resolver restricted to loopback, verbatim
  TLS ClientHello replay without TLS termination, bidirectional TCP splice, and an opt-in
  direct-vs-relay loopback benchmark).
- Added/updated CI workflows: `linux-smoke.yml` (netns tunnel, `SIGKILL` recovery, `down`, and
  cleanup, with authority bound to overlay address), `windows-smoke.yml` (server/enroll/service/
  TUN/uninstall with `meshd` kept in the service step and `3s` poll interval), `windows.yml`
  (Go tests, `core`/`server` tests, package install/uninstall, Flutter build/test), `android.yml`
  (`android/arm64` AAR build with `GOWORK=off`), and `client-ui.yml`.
- Added proposed design records `ADR-0039` (local agent IPC API over Unix socket / named pipe) and
  `ADR-0040` (central routing rules with ordered action chains and fallback). Neither is
  implemented as a wire/IPC contract yet.

### Known limits and verification status

- **Loopback and CI only — not yet tested on real hardware or WAN networks:**
  - `linux-smoke.yml`, `lab/e2e`, `lab/compat`, `lab/load`, and `lab/loss` run on loopback or
    single-host network namespaces, not across physical machines, real ISPs, or routers.
  - Windows Go tests, `meshctl`/`meshd` tests, package install/uninstall, and `windows-smoke.yml`
    run on CI `windows-latest` runners, not on physical Windows hardware or real sleep/resume and
    network-change cycles.
  - `meshvpn up --rules` has never been tried with a real TUN; it is covered only by unit/config
    tests, `meshvpn rules check`, and `meshvpn doctor --rules`.
  - `lab/loss` runs at ~0.1 ms loopback RTT (which masks real packet-loss throughput penalties),
    separates Hysteria2 per-datagram UDP drops from VLESS-REALITY new-connection TCP resets into
    non-comparable tables (a userspace loopback relay cannot model TCP segment loss honestly
    without kernel-level impairment such as `tc netem`), omits XHTTP, and observed unexplained
    9/10 direct-control connect failures plus occasional VLESS-REALITY bulk SOCKS failures (1 of
    3 runs at 1% and 5%).
  - `lab/relay` is a loopback-only prototype (TCP TLS only, no DNS steering, firewall, TUN, or
    tunnel-path comparison; ECH exposes only the outer SNI). It is not an anti-DPI mechanism and
    does not predict WAN or censorship behavior.
  - `client/androidvpn` is only compiled and bound for `android/arm64` in CI; it is not yet a full
    Android app and has not been tested on a physical Android device.
  - The desktop status app (`client/ui`) is tested with a fake CLI runner and CI builds, not
    against an installed daemon/service on real hardware. It remains read-only (connect/disconnect
    disabled pending proposed `ADR-0039`).
- `client/rules` is wired into the client engine via `--rules`, but has no `spec/` wire format or
  central rule distribution (ADR-0040 remains proposed).
- Explicit `systemctl restart meshvpn` sends `SIGTERM` and briefly removes the nftables kill
  switch; `install.sh` avoids that gap during active upgrades by sending `SIGKILL` when `--tun`
  and `--mark` are unchanged.
- Geo-split and IPv6 endpoints are not supported on Windows.
- Archives are not signed, and there are no MSI, deb, or rpm packages.
