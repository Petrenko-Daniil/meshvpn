# Passive Connection Monitor for Testers (`meshmon`)

> Status: design note (draft) · Refs: #9 · Related: [ARCHITECTURE.md](../ARCHITECTURE.md), [CLIENT.md](../CLIENT.md), [ROUTING.md](../ROUTING.md), [CONTROL_PLANE.md](../CONTROL_PLANE.md), [ENGINE.md](../ENGINE.md), [ADR-0002](../adr/0002-verification-first.md), [ADR-0022](../adr/0022-path-engine.md), [ADR-0024](../adr/0024-readiness-model.md), [ADR-0030](../adr/0030-device-slots.md), [ADR-0031](../adr/0031-authority-sync-v1.md).

This note designs a standalone background measurement service (`meshmon`) for opted-in volunteer testers on Linux and Windows. It measures reachability and quality of MeshVPN paths directly from a tester's physical access network—outside any active VPN—and reports privacy-minimized observations to an operator-run collector (`meshcol`).

---

## 1. Goals and Non-Goals

**Goals:**
- Run unattended on Linux and Windows outside the user's VPN (`meshvpn` or third-party) with **zero effect on user traffic**.
- Measure path reachability, handshake health, latency, freeze behavior, and (optionally) throttling and censorship signals from real tester ISPs/ASNs.
- Reuse `core/path` probe definitions (`ProbeLight`, `ProbeDeep`, `PathSpec.Domain`) and node `probe-sink` endpoints ([ADR-0030](../adr/0030-device-slots.md)).
- Report versioned canonical CBOR batches to an authenticated collector and auto-update binaries/manifests safely without user intervention.
- Feed cohort-level routing priors ([ROUTING.md](../ROUTING.md) §7–§8) and calibrate `lab/censor` ([ADR-0002](../adr/0002-verification-first.md)).

**Non-Goals:**
- Carrying user traffic, creating a TUN device, modifying host DNS, or acting as a relay/exit for other users.
- Inspecting user packets, browser/app sockets, DNS caches, or `meshvpn`'s device-local `eTLD+1` baselines ([CLIENT.md](../CLIENT.md) §5.7).
- Silent or bundled telemetry inside `meshvpn`: `meshmon` is a separate opt-in install for testers.
- Scanning arbitrary third-party hosts we do not own or operate (`AGENTS.md` §5).

---

## 2. Threat Model and Privacy

### 2.1. Threats and Mitigations

| Threat | Impact | Mitigation |
|---|---|---|
| On-path censor / ISP | Fingerprints probe cadence or enumerates entries | Identical SNI/uTLS/transport profiles as users; ±30% jitter; strict rate/byte caps; bucket-scoped targets only ([ROUTING.md](../ROUTING.md) §6.2, §11). |
| Compromised collector / DB leak | Deanonymizes testers or exposes activity | No browsing data; source IPs never written to disk/logs; coarse `(country, ASN, network_type)` cohorts only; collector holds no `master_secret` or VPN `user_id`. |
| Compromised tester host | Poisons routing metrics or leaks topology | Per-tester revocable token; tester sees only one assigned probe bucket (no non-entry IPs); collector bounds per-tester weight and requires `≥ k` testers per cohort. |
| Compromised update CDN / mirror | Malicious binary execution on tester hosts | Offline Ed25519 release signing; pinned public keys; monotonic version anti-rollback; Authenticode on Windows. |
| Local process abusing VPN bypass | User app leaks traffic outside kill switch | Bypass restricted to `meshmon` UID/cgroup (Linux) or ACL-protected signed binary AppID (Windows) and target IP:port allowlist. |

### 2.2. Privacy Controls

- **No browsing data:** `meshmon` never reads TUN interfaces, system DNS resolvers' logs, socket tables, or `meshvpn` local state.
- **No persistent IPs:** Tester source IPs are mapped in memory (at the collector via an offline IP→ASN database, or locally on the tester—see §9) to a vantage cohort `(country, ASN, network_type)` per [ROUTING.md](../ROUTING.md) §7, then immediately discarded. Reverse proxies/CDNs in front of `meshcol` must disable access-log IP retention.
- **K-anonymity & coarsening:** Cohorts with fewer than `k` distinct active testers (default `k = 5`) roll up (`ASN → country+network_type → country → global`) before export to dashboards or routing priors. Timestamps are coarsened to 60 s buckets; Wi-Fi SSIDs, BSSIDs, hostnames, and MACs are never collected.
- **Consent, opt-out, and retention:** Installation requires explicit consent (`meshmon enroll --accept-telemetry`); testers can pause or remove monitoring at any time (`meshmon pause`, `meshmon uninstall`, or stopping the OS service), which revokes local tokens and removes bypass rules. Raw probe observations expire after **14 days**; anonymized cohort aggregates are retained up to **180 days** for longitudinal censorship analysis and then purged.

---

## 3. Staying Outside the VPN (Non-Interference)

### 3.1. Process and Data-Plane Isolation

`meshmon` is a separate OS service binary (composing `core/path` types and `meshbox` `client` build profile; no `engine/` import in `core/` per [ADR-0029](../adr/0029-meshbox-engine.md)). It opens **no TUN interface**, installs **no default routes**, and touches **no host DNS configuration**. Process priority is lowered (`Nice=15` / `IOSchedulingClass=idle` on Linux; `BELOW_NORMAL_PRIORITY_CLASS` on Windows) and memory is bounded (`GOMEMLIMIT=48MiB`). If `meshmon` crashes, stalls, or is killed, user traffic and any active VPN are unaffected.

Before emitting measurements, `meshmon` verifies that its probe socket exits via a non-VPN physical interface (`bypass_verified`); if a third-party VPN firewall blocks direct egress, `meshmon` skips the cycle rather than running probes through the user's VPN (which would distort ISP data and consume user VPN quota).

### 3.2. Linux

`meshvpn` enforces a fail-closed `nftables` kill switch (`inet meshvpn_client`), marks entry sockets with `fwmark 0x4d56` (policy rule `not fwmark 0x4d56 → table 0x4d56 → mvtun0`), and marks geo-split direct sockets with `fwmark 0x4d57` (`lookup main`, priority `0x4d56 - 2`, [CLIENT.md](../CLIENT.md) §11.1, §11.6). Three isolation options exist:

| Option | Mechanism | Coexistence with `meshvpn` & 3rd-party VPNs | Assessment |
|---|---|---|---|
| **A. Dedicated `fwmark` + uplink table** | `meshmon` sets `SO_MARK 0x4d58` (requires `CAP_NET_ADMIN`); `ip rule fwmark 0x4d58 lookup 0x4d58` (prio `0x4d56 - 3`) routes to physical gateway + `SO_BINDTODEVICE`. | Bypasses both `meshvpn` (`0x4d56`) and third-party `/1` routes in `main`. `inet meshvpn_client` adds an opt-in allow rule for `meta mark 0x4d58` scoped to `meshmon` target IPs/ports. | **Strong fallback** when `meshvpn` is absent; requires `CAP_NET_ADMIN` on `meshmon`. |
| **B. Unprivileged UID / cgroup v2 + kernel mark** | `meshmon.service` runs as dedicated unprivileged user/cgroup; a small `nftables` `route output` hook stamps `meta mark set 0x4d58` for `meta skuid meshmon` / `socket cgroupv2`, routing via `table 0x4d58`. | Same routing bypass as A; `meshmon` holds **zero capabilities**. `inet meshvpn_client` matches `meta skuid meshmon` (or cgroup) + allowlisted target set when opted in. | **Recommended** least-privilege design on systemd/nftables hosts. |
| **C. Network namespace (`netns`)** | Dedicated `netns` with `veth` or `ipvlan`/`macvlan`. | `veth`+NAT still traverses host routing unless policy-routed (collapsing to A); `macvlan` breaks on Wi-Fi APs; `ipvlan` L3 has roaming/DHCP quirks. | **Not recommended** for desktop/laptop testers (keep for `lab/censor`). |

**Interaction with `meshvpn` kill switch:** `meshmon` never modifies `inet meshvpn_client`. Instead, `meshvpn` supports an explicit opt-in flag/config (`--allow-meshmon`) that permits marked/UID-matched packets from `meshmon` **only** to IP:port literals in a read-only allowlist file (`/run/meshmon/targets.nft` or equivalent, validated by `meshvpn`) plus `meshcol`, preserving fail-closed protection for all user processes and blocking DNS/IPv6 leaks. Because `0x4d58` is distinct from `0x4d56` (entry) and `0x4d57` (geo-split), policy rules and counters never collide.

### 3.3. Windows

`meshvpn` uses `wintun` (`0.0.0.0/1` + `128.0.0.0/1`), persistent WFP filters at max weight permitting `meshvpn.exe` by ALE App ID + entry `IP:port/proto`, and `/32` physical-gateway bypass routes tracked in `routes.json` ([CLIENT.md](../CLIENT.md) §11.5).

- **Routing without global route mutation:** `meshmon` must **not** add `/32` host routes (which could conflict with `meshvpn`'s `routes.json` or leak user traffic to those IPs outside the tunnel). Instead, `meshmon` identifies the active physical adapter via `GetAdaptersAddresses` / `GetBestRoute2` (excluding TUN/TAP/WireGuard virtual interfaces) and binds every probe socket with **`IP_UNICAST_IF` / `IPV6_UNICAST_IF`** plus `bind()` to the physical interface's source IP.
- **WFP exemption:** `meshmon.exe` runs as an isolated service (`NT SERVICE\meshmon`) from an Administrator-ACL-locked path (`%ProgramFiles%\MeshVPN\meshmon.exe`). When the user opts in (`--allow-meshmon`), `meshvpn`'s atomic WFP transaction adds a permit filter scoped strictly to `meshmon.exe`'s **ALE App ID** (verified Authenticode signature at load) and the target `IP:port/proto` set. If a third-party VPN's WFP provider blocks `meshmon`, it records `bypass_blocked` and backs off.

---

## 4. Probe Types, Schedule, and Traffic Budget

### 4.1. Reusing `core/path` and `probe-sink`

`meshmon` reuses `core/path`'s `ProbeSpec`, `ProbeResult`, `PathSpec.Domain{Endpoint, L4, Family, SNI}` (`core/path/contract.go`, [ADR-0022](../adr/0022-path-engine.md)), and the node `probe-sink` endpoints (`/generate_204`, `/ping`, `/bytes/<n>`, `/hold?seconds=S&rate=B`, [ADR-0030](../adr/0030-device-slots.md)):

| Probe | `core/path` / Sink | Purpose | Failure Signals ([ROUTING.md](../ROUTING.md) §5.3) |
|---|---|---|---|
| `light` | `ProbeLight` (`NewHandshake=true` & `false`) → `/generate_204` | Cold handshake reachability + warm in-tunnel RTT | `ip_block`, `port_block`, `sni_block`, `fp_block`, `udp_blackhole`, `timeout`, `rst` |
| `deep` | `ProbeDeep` (`DeepBytes ≥ 128 KiB`) → `/bytes/131072` + short `/hold` | Post-handshake DPI volume/time freeze detection (`TCP_INFO` on Linux) | `volume_freeze` (`freeze_bytes`), `ttf`, silent stall |
| `throttle` *(opt-in)* | `/bytes/<1-4 MiB>` | Sustained goodput vs burst comparison | `throttle` (order-of-magnitude drop) |
| `dns_tamper` *(Phase 2, opt-in)* | Direct physical-NIC UDP/53 vs in-tunnel DoH for operator canary domains | Detects ISP DNS poisoning, NXDOMAIN injection, or hijacked IPs | `dns_tamper` |
| `tls_sni` *(Phase 2, opt-in)* | Controlled TCP + uTLS ClientHello matrix to **operator-owned canary endpoints** | Isolates SNI vs IP vs TLS-fingerprint blocks | `sni_block`, `fp_block`, `ip_block` |

Censorship-signal probes (`dns_tamper`, `tls_sni`) target only operator-owned canary domains/endpoints by default to respect `AGENTS.md` §5 and avoid probing unowned infrastructure.

### 4.2. Schedule and Budget

All timers follow [ROUTING.md](../ROUTING.md) §6.2 and [CLIENT.md](../CLIENT.md) §5.5 hygiene: `±30%` jitter, `250–500 ms` stagger, `≤ 2` concurrent TLS handshakes per SNI, and exponential backoff (`2×` up to `6 h`) on persistent `DOWN` targets.

| Mode / Probe | Default Cadence (per assigned path) | Approx. Transfer | Metered / Cellular Policy |
|---|---|---|---|
| `light` | Every 5–10 min (staggered round-robin) | ~4–8 KiB | Reduced to 20–30 min |
| `deep` | Every 30–60 min (+1 confirming run on `light` degradation) | ~130–200 KiB | Reduced to 2–4 h |
| `throttle` *(opt-in)* | Every 6–12 h (1 path/cycle) | 1–4 MiB | **Disabled** |
| `dns_tamper` / `tls_sni` *(opt-in)* | Every 30–60 min | ~5–15 KiB | Disabled |

**Hard local budget:** MVP default cap is **15 MiB/day** (50 MiB/day with opt-in `throttle`), averaging **< 2 KiB/s** with a sliding hourly cap (e.g. 2 MiB/h) so burst retries can never saturate a tester's uplink.

---

## 5. Report Schema (CBOR) and Collector API

### 5.1. Versioned Canonical CBOR Schema (`spec/` v0-draft)

Reports use **canonical CBOR** ([ADR-0016](../adr/0016-canonical-cbor-rules.md)): unsigned integer keys, `version = 1` in field 1, unknown fields preserved/ignored, and **no floating-point values** (all durations in milliseconds, rates in `kbps`, ratios in basis points `0..10000`). Schema and vectors live in `spec/` before implementation ([ADR-0002](../adr/0002-verification-first.md)).

```text
MonitorReport (v1):
  1 version        uint8             // req: 1
  2 network_id     bstr (32)         // req: BLAKE2b-256(Genesis)
  3 monitor_id     bstr (16)         // req: pseudonymous tester ID
  4 agent_version  tstr              // req: semver + build
  5 seq            uint64            // req: monotonic per monitor_id
  6 sent_at        uint64            // req: Unix seconds rounded to 60 s
  7 net_context    NetContext        // req: {1 net_type, 2 bypass_verified, 3 ipv6, 4 metered}
  8 observations   []ProbeObs        // req: 1..128 items

ProbeObs:
  1 probe_kind     uint8             // 1 light | 2 deep | 3 throttle | 4 dns_tamper | 5 tls_sni
  2 target_id      bstr (16)         // opaque manifest target/path digest (never raw IP)
  3 profile_id     tstr              // TransportProfile.ID (ROUTING.md §3)
  4 offset_ms      uint32            // ms before sent_at
  5 ok             bool
  6 diagnosis      uint8             // 0 ok, 1 ip_block, 2 port_block, 3 sni_block, 4 fp_block,
                                     // 5 volume_freeze, 6 udp_blackhole, 7 throttle, 8 timeout,
                                     // 9 rst, 10 dns_tamper, 11 bypass_blocked
  7 dial_ms        uint32            // opt
  8 ttfb_ms        uint32            // opt
  9 total_ms       uint32            // opt
 10 bytes_rx       uint32            // opt
 11 freeze_bytes   uint32            // opt: bytes received before stall
 12 goodput_kbps   uint32            // opt
 13 new_handshake  bool              // opt
```

### 5.2. Collector API (`meshcol`)

`meshcol` is a dedicated, minimal HTTPS (TLS 1.3) + CBOR service ([ADR-0031](../adr/0031-authority-sync-v1.md) conventions, `Content-Type: application/cbor`, CBOR `ErrorResponse`). It is **isolated from authorities** (holds no `master_secret`, `cred_secret`, or `pseudo_secret`), can sit behind CDN/WebPKI mirrors, and accepts submissions either directly or over a working probe tunnel if the collector host is blocked.

- **`POST /v1/monitor/report`:** submits one `MonitorReport` (body ≤ 64 KiB). Requires `Authorization: Bearer <tester_token>` (or Ed25519 request signature from enrolled tester key). Enforces monotonic `seq`, clock-skew bounds (`±10 min`), and per-token rate limits (e.g. 12 reports/h, burst 3; per-IP DDoS cap in memory without logging IPs).
- **`GET /v1/monitor/config`:** conditional fetch (`If-None-Match` / `known_seq`) returning a signed `MonitorManifest` (canonical CBOR signed by a Trust Chain `monitor:write` key): assigned probe bucket targets (opaque target IDs + bucket entry endpoints), `probe-sink` config, probe schedule, byte caps, and optional canary list. Clients verify the signature against pinned `network_id` and reject rollback (`manifest_seq ≤ local_seq`).
- **Anti-poisoning:** Collector deduplicates per `(monitor_id, target_id, window)`, caps each tester to one cohort vote per window, and discards `bypass_verified == false` samples from ISP aggregates.

---

## 6. Signed Auto-Update

Tester deployments run unattended and must patch probe logic or transports without manual steps, without turning the update channel into a remote-code-execution vector:

1. **Key handling:** Releases are signed with a dedicated **offline Ed25519 release key** (never stored on `meshcol`, CDN, or runtime authorities). Public key(s) are embedded in `meshmon` and rotated only via signed key-transition manifests or the Trust Chain.
2. **Release manifest (`ReleaseManifest`, canonical CBOR):** carries `1 version` (monotonic `uint64` + semver), `2 channel` (`stable` | `canary`), `3 not_after` (short TTL, e.g. 14 days, defeating freeze attacks), `4 artifacts` (`{os, arch, url, size, sha256}`), and `23 signatures` over `L("monitor-release") ‖ hash`.
3. **Verification & anti-rollback:** `meshmon` checks `GET /v1/monitor/release` every 6–12 h (±30% jitter), verifies signature(s), `not_after > now`, and strict monotonicity (`version > current_version`), downloads to a staging directory (bounded size), verifies SHA-256 (plus Authenticode on Windows), and rejects downgrades.
4. **Atomic swap and automatic rollback:** Uses an A/B binary layout managed by a tiny immutable launcher/watchdog (or systemd `ExecStart` symlink + `OnFailure` / Windows SCM recovery). After swapping and restarting, the new binary must complete a **60 s health window** (load config, verify crypto/manifest, signal `READY=1` / `SERVICE_RUNNING`). If it exits abnormally or fails health checks twice, the watchdog atomically reverts to slot A, marks the bad version skipped, and reports `update_rolled_back` on the next batch. Testers can opt out (`--no-auto-update`).

---

## 7. Routing Priors and Censorship Lab Integration

- **Measurement-driven routing ([ROUTING.md](../ROUTING.md) §7–§8, [ADR-0009](../adr/0009-routing-staging.md)):** `meshcol` aggregates verified observations into `(cohort, entry/profile)` windows (`1h`, `24h`) using Wilson LCB (`success_lcb`), `freeze_rate`, `rtt_p95`, and dominant failure diagnoses. Once a cohort reaches `≥ k` independent testers, `meshcol` exports signed cohort priors (or operator-reviewed `Tactics` drafts in MVP) to authorities for R1/R2 planning. Consistent with [ADR-0028](../adr/0028-r0-client.md) and [CLIENT.md](../CLIENT.md) §4.2, native `meshvpn` clients treat these strictly as **priors for unprobed paths**—local live observations and probes always take precedence.
- **Censorship lab calibration ([ADR-0002](../adr/0002-verification-first.md)):** Anonymized field distributions (`freeze_bytes`, `ttf`, `sni_block`/`udp_blackhole` patterns, `throttle` ratios) calibrate `lab/censor` nftables/netns profiles so CI scenarios reflect current real-world ISP DPI behavior rather than stale assumptions.

---

## 8. Phased Plan

- **Phase 1 (MVP):**
  - `spec/` schemas and test vectors for `MonitorReport` v1, `MonitorManifest`, and `ReleaseManifest`.
  - `meshmon` daemon for Linux (unprivileged UID/cgroup + `0x4d58` mark/table, optional `--allow-meshmon` hook in `meshvpn`) and Windows (`IP_UNICAST_IF` + opt-in WFP AppID exemption).
  - `ProbeLight` and `ProbeDeep` against assigned bucket `probe-sink` endpoints only; strict 15 MiB/day budget; explicit consent and uninstall.
  - Minimal `meshcol` receiver with per-tester tokens, in-memory IP→ASN mapping (zero IP storage), k-anonymous cohort rollups, and manual export to `Tactics` / `lab/censor`.
- **Phase 2:**
  - Full signed A/B auto-updater with canary rings and automatic rollback watchdog.
  - Opt-in `throttle`, `dns_tamper`, and `tls_sni` canary probes (metered-network aware).
  - Automated cohort-prior pipeline from `meshcol` into R1/R2 authority planner (`ROUTING.md` §8) and in-tunnel collector fallback when direct submission is blocked.
- **Phase 3 (Later):**
  - Automated `lab/censor` scenario generation from field regression clusters; optional OpenWrt/Android tester builds if coverage gaps warrant it.

---

## 9. Open Questions for the Project Lead

1. **Module & licensing placement:** Should `meshmon` live under `client/cmd/meshmon` (sharing `client/engine` + `meshbox`, `GPL-3.0-or-later` per [ADR-0012](../adr/0012-license.md)/[ADR-0029](../adr/0029-meshbox-engine.md)) and `meshcol` under `core/cmd/meshcol`, or in a separate repository?
2. **Linux bypass privilege model:** Confirm preference between Option B (unprivileged `meshmon` with `nftables` UID/cgroup marking—cleanest with `meshvpn`, requires an installer-managed `nft` rule when `meshvpn` is absent) vs Option A (`CAP_NET_ADMIN` on `meshmon` for self-contained `SO_MARK 0x4d58` + uplink table).
3. **Censorship-signal targets (`AGENTS.md` §5):** Confirm that Phase 2 `dns_tamper` / `tls_sni` probes must target **only operator-owned canary domains/endpoints**, or specify the approval policy if any third-party reference domains are ever permitted.
4. **Tester auth & release keys:** Should tester enrollment use collector-local revocable tokens or Trust Chain–anchored Ed25519 keys (`monitor:write` scope)? Should `ReleaseManifest` use a 1-of-1 offline Ed25519 key (MVP) or 2-of-N threshold from day one?
5. **Privacy thresholds & ASN lookup location:** Confirm k-anonymity floor (`k = 5` vs `10`), raw retention (`14 d`), and whether IP→ASN lookup should run strictly in collector RAM (simpler client, zero IP logging) or locally on `meshmon` via a distributed offline ASN DB (avoids sending tester IP to collector at all if submitted via tunnel).
6. **Auto-update default:** Should auto-update be on by default for enrolled testers (with `--no-auto-update` opt-out) once Phase 2 ships, or opt-in per tester?
