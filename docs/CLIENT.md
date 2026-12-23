# MeshVPN Client Architecture (v0-draft)

> Status: v0-draft. Authoritative decisions: [ADR-0023](adr/0023-client-engine-embedded.md) (embedded `meshbox`), [ADR-0027](adr/0027-control-plane-order-and-bundle.md) (bundle delivery), [ADR-0028](adr/0028-r0-client.md) (client-side path selection). Related specs: [ROUTING.md](ROUTING.md), [ENGINE.md](ENGINE.md), [CONTROL_PLANE.md](CONTROL_PLANE.md), [ARCHITECTURE.md](ARCHITECTURE.md).

---

## 1. Terminology

| Term | Meaning |
|---|---|
| **Agent** | `meshvpn` Go control/orchestration logic: bundle verification, path engine, probes, kill switch, CLI |
| **Engine (`meshbox`)** | Embedded `sing-box-lx` fork providing TUN, DNS, and transport protocols (ADR-0023) |
| **`mesh` outbound** | Custom engine outbound calling `core/path` per connection and managing child hops |
| **Path engine** | `core/path`: deterministic, I/O-free path selection kernel `(state, event, Clock) → (state, actions)` |
| **`Dataplane`** | Contract C10 between `core/path` and `client/engine` (§3.4) |
| **Entry / Exit** | First hop reached over the censored access network / final hop reaching the destination |
| **Link** | Inter-node channel (`node → node`); nodes select inter-node transport independently (§6.3) |
| **Client graph edge** | `(from, to, transport)` for `me → entry`; logical edge (`node ⇒ node`) for inter-node hops |
| **Path** | `me —transport→ entry → [transit] → exit` for a traffic class |
| **Interruption** | Gap between consecutive successes in `lab/meter` probe streams |
| **`NetworkBundle` / `ClientView`** | Signed network bundle (ADR-0027) and verified per-device routing view |

---

## 2. Goals and Boundaries

- **Continuous path quality:** select full multi-hop chains rather than fastest first hop (§4), monitor live traffic + end-to-end probes (§5), and upgrade with hysteresis and soft exit pinning (§4.7–4.8).
- **Interruption metric (`lab/meter`):** measured across short HTTP requests (every 200 ms to exit overlay), long downloads, and UDP echo; reported as failure counts and `p50/p95/max` gap durations.
- **Stack limits:** already-established TCP connections cannot move across paths without a resumable client↔exit session (`Dataplane.Migrate`, §13). On path failure, active connections on that path are closed explicitly (`RST`/`FIN`) so applications reconnect immediately over a standby path.

---

## 3. Process Structure

### 3.1. Single Process

```
┌─────────────────────── meshvpn (single process, root/CAP_NET_ADMIN) ───────────────────────┐
│  client/agent                         core/path (deterministic)                            │
│  ├─ bundle → verify → ClientView      ├─ graph, cost, k-paths (Yen)                        │
│  ├─ local baseline cache              ├─ readiness: healthy/suspect/failed/recovering      │
│  ├─ probe scheduler & budget          ├─ assign: per-connection decision, exit pinning     │
│  └─ platform/{linux,windows}          └─ explain: decision log                             │
│                                              ▲ observations + Clock   │ decisions          │
│                                              ── Contract C10 Dataplane ──                  │
│  client/engine (meshbox)                                                                   │
│  ├─ sing-box-lx library: TUN, DNS (fakeip), protocols                                      │
│  ├─ `mesh` outbound + ConnectionTracker (bytes, timing, close)                             │
│  └─ Dataplane adapter: EnsurePaths, Probe, Close, Migrate, Events                          │
└────────────────────────────────────────────────────────────────────────────────────────────┘
```

A single process is required because per-connection routing and per-connection termination sit directly on the connection path (external Clash APIs only switch selectors globally; ADR-0023). Kernel-resident kill switches (`nftables` on Linux, persistent WFP on Windows) prevent leaks even if the process crashes (§11).

### 3.2. Package Dependencies

| Package | Responsibility | Dependencies | Deterministic |
|---|---|---|---|
| `core/path` | Graph, cost, k-paths, readiness, assignment, exit pin, explain | `Clock`, C10 types | Yes |
| `core/sim` | Censorship/flap/freeze simulation scenarios | `core/path` | Yes |
| `client/agent` | Bundle/view handling, storage, prober, event loop, CLI | `core/*`, `spec` | No (I/O) |
| `client/engine` | `meshbox` embedding, `mesh` outbound, tracker, C10 adapter | `engine`, `core/path` types | No |
| `client/platform/{linux,windows}` | TUN routes, kill switch, DNS, OS service | OS APIs | No |
| `client/ui` | Flutter desktop app (read-only; polls `meshvpn status --json` and runs `meshvpn explain --json`; no connect/disconnect yet) | Flutter SDK only (no extra pub dependencies) | No (I/O) |

`core/path` never imports `engine` and performs no I/O, enabling deterministic simulation.

### 3.3. `mesh` Outbound

- Registered externally via `outbound.Register[Options](include.OutboundRegistry(), "mesh", ctor)` as the default tunneled outbound.
- Calls `Decider.Route(ConnMeta)` synchronously in memory per new connection to obtain `PathID`, then dials child hops instantiated via `registry.CreateOutbound`.
- Uses a custom dialer to access outer-socket `fd` (`TCP_INFO` unacknowledged bytes, ACK progress, retransmits, `srtt`) for freeze detection (§5.3).
- Uses `Router.AppendTracker(ConnectionTracker)` for byte/duration/close telemetry and wraps accepted connections so `Close(ConnID, reason)` terminates both sides (`RST`/`FIN` toward TUN).
- Depends only on standard upstream extension points so the engine base remains swappable (ADR-0023).

### 3.4. Contract C10: `Dataplane`

```go
// Package path (core/path) owns these types; client/engine implements Dataplane.

type PathID string // stable id: hop sequence + client->entry transport
type ConnID uint64

// Decider is implemented by core/path and called by `mesh` per new connection.
// Must not block or perform I/O.
type Decider interface {
    Route(m ConnMeta) Decision // Decision{Path PathID, Reason ReasonCode} or Reject
}

// Dataplane is implemented by client/engine (C10).
type Dataplane interface {
    // EnsurePaths materializes hop instances for paths and releases unlisted ones.
    // Idempotent; must not break active connections on retained paths.
    EnsurePaths(ctx context.Context, paths []PathSpec) error

    // Probe runs an active probe over a path (light | deep | e2e), honoring spec budget.
    Probe(ctx context.Context, path PathID, spec ProbeSpec) (ProbeID, error)

    // Close terminates one connection on both sides (TUN receives RST/FIN).
    Close(conn ConnID, reason ReasonCode) error

    // Migrate moves a live connection to another path seamlessly (ErrUnsupported until resumable sessions).
    Migrate(conn ConnID, to PathID) error

    // Events emits ConnOpened, ConnProgress (bytes, outer TCP_INFO), ConnClosed, DialFailed, ProbeResult, LinkHealth.
    Events() <-chan Event
}
```

Engine events enter `core/path` through the agent event loop stamped with the injected `Clock`. Conformance tests verify: new connections follow updated decisions, `Close` closes the TUN side, `EnsurePaths` preserves live connections on kept paths, and `Migrate` returns `ErrUnsupported` before resumable-session support.

### 3.5. Determinism and Simulation

`core/sim` models candidate graphs and adversarial edge functions `(edge, time) → fail | latency | freeze`. Property tests over thousands of seeds verify:
- **Bounded churn:** ≤ `N` path switches/hour under 10s–10m edge flapping.
- **No deadlocks:** if any healthy path satisfies hard constraints, new connections never route to `failed`.
- **Reaction time:** failover completes within §5.2 targets in simulated time.
- **Exit stability:** healthy exits obey §4.7 pinning rules.

---

## 4. Path Engine (ADR-0022)

### 4.1. Graph

- **Vertices:** client (`me`), bucket entries, and non-entry nodes as logical identities without public IPs (or opaque prebuilt paths under §7).
- **Edges:** `me → entry` (one edge per entry transport allowed by `Tactics`); `node ⇒ node` (logical inter-node edge whose underlying link transport is chosen by nodes, §6.3); `exit ⇒ destination_class` (exit capability per ROUTING §6.3).

### 4.2. Measurement Sources

| Source | Signal | Role |
|---|---|---|
| Live `mesh` traffic | Dial/handshake outcome, setup time, bytes, outer `TCP_INFO`, freezes | Primary user-facing signal |
| End-to-end path probes | Light HTTP (`/generate_204`) to exit overlay address inside tunnel | Primary signal for idle paths (isolates path from target site noise) |
| Active-path keepalives | Latency and liveness during idle periods | Detects silent path drops |
| Node edge snapshots (§9) | Filtered prior quality for `node ⇒ node` edges | Prior only until client measures end-to-end |
| Authority planner hints (ROUTING §8) | Candidate ordering per cohort | Hint only (ADR-0028) |

### 4.3. Path Cost

Per-class cost follows ROUTING §8.2 applied end-to-end: `rtt` (`p50`/`p95`), `jitter`, `loss`, `1 − success_lcb`, `freeze_rate`, `1/goodput`, `hop_penalty`, and `trust_penalty`.
- **Windows and uncertainty:** EWMA for fast metrics, sliding quantiles (`1m`, `15m`, `24h`), Wilson lower bound (`success_lcb`, ROUTING §5.4). Untested paths carry an uncertainty penalty and cannot become primary until verified by an end-to-end probe.
- **Per-network baselines:** `me → entry` baselines are keyed by a local network key (default gateway, SSID, entry-observed ASN); switching networks loads saved baselines or falls back to bundle/tactics priors.

### 4.4. Hard Constraints

Paths violating any constraint are excluded: class trust policy, required/forbidden exit tags, exit class capability (ROUTING §2, §8.2), `NeedsUDP`, class `MaxRTT`, `max_hops` (default 3; 4 only if permitted by policy), any `failed` segment, and nested protocol compatibility:

| Outer (`me → entry`) \ Inner (`me → exit`) | TCP hop (VLESS, Trojan) | UDP hop (WG/AWG, Hysteria2) | App UDP (`NeedsUDP`) |
|---|---|---|---|
| VLESS + Reality (Vision) | yes | via XUDP (slow) | via XUDP |
| VLESS + XHTTP | yes | via XUDP (slow) | via XUDP |
| Hysteria2 | yes | yes | yes |
| WG / AWG | yes | yes (watch MTU) | yes |
| `naive` | yes | **no** | **no** |

This matrix is data-driven (`Tactics`), not hardcoded.

**AWG exit nodes require overlay membership.** A node configured only as an AWG
exit, with no entry in the network's overlay section (`core/compile.Overlay.Nodes`),
has no live overlay network interface even if it has an assigned overlay address —
so the in-tunnel probe sink has nothing to bind to and AWG-path probes fail
(`probe connect: dial: context deadline exceeded`), the path is marked `suspect`.
Required setup: add the node to the overlay section as a single-node overlay (no
chain peers needed) so it gets a real overlay interface bound to its address; this
is the supported configuration for an AWG exit to be probe-reachable, not a
workaround (meshvpn#22).

### 4.5. k-Path Selection

Per class, compute k-shortest valid paths (Yen's algorithm), selecting 1 primary + 2–3 backups maximizing node-disjointness and first-edge transport diversity. Backups comprise a warm standby (§5.4) and cold candidates; recomputed on events (edge state change, new measurement, bundle update).

### 4.6. Per-Connection Assignment

`Decider.Route` routes each new connection in microseconds (no I/O) to the best healthy path for `(class, destination)`, where destination is `eTLD+1` (from sniff/`fakeip`) or IP prefix. Existing connections remain on their path until completion or `failed` transition (§5.1).

### 4.7. Soft Exit Pinning

Reachability takes priority over IP constancy:
1. Each `eTLD+1` pins its exit for `T_pin` (default 30m, per-class parameter) while path quality stays above the class threshold.
2. Speed upgrades may swap entry and transit freely, changing exit only for new destinations.
3. **If the pinned exit becomes unreachable or drops below threshold, it is replaced immediately** (`explain` records `exit_unreachable`, `exit_below_threshold`, or `pin_expired`).
4. Classes like `banking` may extend `T_pin`, still subject to rule 3.

### 4.8. Upgrades and Flap Damping

Upgrades require a ≥ 15% improvement sustained for ≥ 5m (`Tactics`), with a 10m minimum primary dwell time unless `suspect`/`failed`. Upgrades affect only new connections. Repeatedly failing paths incur exponential `hold_down` damping (ROUTING §5.4).

### 4.9. `meshvpn explain`

`meshvpn explain [--json] FILE` reads an `--explain-log` snapshot file and prints path states, `ReasonCode`, switch history, state transitions, and probe counters. Live daemon queries, per-destination/`class` filtering, and ranked alternative cost breakdowns are planned (not yet implemented).

### 4.10. Authority Planner

Authority plans (ROUTING §8) guide third-party subscriptions and serve as candidate hints for `meshvpn`; the native client validates them against `ClientView` policy (ADR-0009, ADR-0028).

---

## 5. Continuous Readiness Model (ADR-0024)

### 5.1. Path States

```
            suspicion (§5.2)                        confirmed / hard failure
 healthy ───────────────────────► suspect ──────────────────────────────────► failed
    ▲                                │ probe ok, signal cleared                  │ probe ok
    │                                ▼                                           │
    └────── stability window ◄── recovering ◄────────────────────────────────────┘
```

- **`suspect`:** new connections route immediately to standby; a confirming probe runs in parallel while live connections stay open.
- **`failed`:** live connections on the path are closed via `Dataplane.Close` (sticky classes like `gaming` apply class-specific close policy); excluded from routing; probed with exponential backoff.
- **`recovering`:** returns to `healthy` only after a stability window (lengthened on repeated flaps).
- State is tracked per **path** and per **edge**: failing `me → entry` marks all paths sharing that first edge as `suspect`.

### 5.2. Signals and Targets

| Signal | Source | Target |
|---|---|---|
| Hard failure (RST, handshake error, ICMP unreachable, connect timeout) | Dial in `mesh` | New connections on standby: **p95 ≤ 1s** |
| Outer TCP freeze during active send | Outer socket `TCP_INFO`: unacked bytes & zero ACK progress > `max(3·srtt, 500ms)` with growing retransmits | Diagnosis: **p95 ≤ 2s**, then close path connections |
| Idle freeze | No active payload | Jittered keepalive on active path |
| Inner stream freeze (no `TCP_INFO`) | No peer bytes for `T_freeze` (3–6s, ROUTING §5.2) | Trigger confirming probe |
| Latency spike / better path | Probes, keepalives, sliding windows | Upgrade at ≥ 15% gain over ≥ 5m |

End-to-end interruption acceptance on `sni-block`, `ip-block`, and `freeze-tcp` in `lab/meter`: short requests **p95 ≤ 3s, max ≤ 5s**; zero deadlocks in simulation.

### 5.3. Freeze Detection and Failure Classification

Uses ROUTING §5.2–5.3 (`ip_block`, `sni_block`, `volume_freeze`, `udp_blackhole`, `throttle`): `sni_block` triggers a different transport on the same entry; `ip_block` switches entries; `volume_freeze` shifts to short-lived connection pools (XHTTP packet-up) or another entry. Unanswered application destinations (e.g. dead peers) alone do not mark a path `suspect`—deep confirming probes resolve ambiguity.

### 5.4. Warm Standby

Maintains one pre-warmed connection per standby **entry** (live H2/H3 for XHTTP, mux session for Reality, recent UDP handshake) with jittered keepalives and periodic deep probes (≥ 64 KB) to detect post-handshake volume freezes. Configurable via `Tactics`.

### 5.5. Probe Budget

To evade DPI rate/enumeration detectors (ROUTING §10.2):
- Probe idle paths inside already-open entry mux sessions rather than fresh TLS handshakes whenever possible.
- Limit new non-active/non-warm TLS handshakes per entry (`≤ 1` per N minutes), max 2 concurrent TLS handshakes per SNI, staggered 250–500 ms on startup/failover, with ±30% jitter and exponential backoff on `failed`.
- Probe only entries listed in `ClientView` (never scan/enumerate).

### 5.6. Startup and Network Change

1. Enable OS kill switch (§11) before any network I/O.
2. Load `ClientView` and network-keyed baselines (§4.3).
3. Stagger first-edge candidates (prior network success → `Tactics` → plan hints); promote first working path and probe backups within budget.
4. On OS network-change events, reload baselines and close live connections whose first edge is unreachable.

### 5.7. Measurement Privacy

Destination baselines (`eTLD+1`, never URL paths) remain **device-local**, expire automatically (default 7 days for destinations, 30 days for edges/paths), and are never transmitted externally. Network telemetry (if enabled later) requires cohort aggregation and k-anonymity (ROUTING §7).

---

## 6. Multi-Hop Paths

### 6.1. Path Composition

A client path combines `(me → entry transport)` chosen by the client with a `(node sequence)` whose inter-node link transports are chosen autonomously by the nodes (§6.3).

### 6.2. Logical Overlay Addressing for Next Hop

To ensure client chains traverse measured inter-node links rather than bypassing them over the public internet:
- Non-entry nodes expose a separate **overlay inbound** bound only to their overlay IP, with distinct TLS/Reality keys accepting non-entry credentials only on that inbound (§7.2).
- The client's inner hop targets `exit_overlay:port`.
- The entry/transit node routes `exit_overlay` over its active measured `node ⇒ node` link outbound.
- **Open-proxy guard:** node config compilation restricts overlay routing strictly to node overlay IPs and client ports, sending all other private ranges to `blackhole` (ADR-0015).

### 6.3. Node-Managed Links

Nodes continuously measure `node ⇒ node` links across eligible transports and maintain primary/backup link outbounds locally using §5 readiness rules, publishing only aggregate edge quality in snapshots (§9).

### 6.4. Per-Hop Credentials

`cred_N` is node-scoped (CONTROL_PLANE §5.1); clients receive credentials for their authorized hops sealed to their device key (`purpose = "device-creds"`, ADR-0020). Each node observes only its own `uid_N`.

### 6.5. Device Revocation

Revocations propagate to all nodes holding the user/device slots (`entry` and `exit`/`transit`). `entry` enforcement blocks access immediately because internal overlay inbounds are unreachable without an entry hop; ADR-0015 session-kill limits on shared/UDP transports apply per hop.

---

## 7. Node Roles and Topology Visibility

Network topology uses **need-to-know isolation**:
- **Non-entry isolation:** clients never receive public IPs or transports for non-entry nodes; inner hops address logical overlay IDs (§6.2).
- **Bucketed entries:** entry public IPs and credentials are partitioned into client buckets (ROUTING §11), never exposed network-wide.
- **Address role separation:** IPs are strictly typed as `ingress` (bucket clients), `link` (overlay neighbors), `egress` (destination traffic), or `overlay` (internal). Addresses only move toward greater exposure; former `egress` IPs never become `ingress`.
- **Inbound-scoped credentials:** `installed_set` is bound per inbound so internal credentials are rejected on public ports.
- **Filtered snapshots:** clients receive filtered edge estimates (or opaque prebuilt path tokens with costs), never raw node-signed edge snapshots (§9).
- **Authenticated enrollment:** open self-registration is disabled; Sybil cost equals authorized user provisioning.

`ClientView` and `core/path` support both logical subgraph routing (client builds paths from filtered logical nodes/edges) and opaque precomputed path tokens.

---

## 8. Multi-Hop Visibility Boundaries

On `client → entry S5 → exit S2 → site` (with inner TLS/VLESS to `S2_overlay:port`):
- **On-path censor:** sees only `client ↔ S5` (SNI/timing/volume), never `S2` or destination.
- **Entry `S5`:** sees client IP, `uid_S5`, and inner target `S2_overlay:port`, never destination site or inner TLS payload.
- **Exit `S2`:** sees `S5` overlay source, `uid_S2`, and destination site, never client IP.
- **Network owner/authorities:** can correlate `uid_N` to `user_id` via `pseudo_secret`.

MeshVPN guarantees censorship resistance and inter-node separation of knowledge, not Tor-grade anonymity against a global passive adversary or the network operator.

---

## 9. Edge Snapshots

Nodes measure overlay neighbor edges and emit signed soft-state snapshots `{edge, rtt, loss, goodput, freeze, window}` with TTL (expired snapshots are ignored). Raw snapshots stay on nodes/authorities; devices receive filtered views in `ClientView` (§10) as priors for unprobed paths (§4.2). Metrics for edges touching untrusted nodes are taken solely from the trusted peer (ROUTING §6, ADR-0009).

---

## 10. Network Bundle and Bootstrap (ADR-0027)

`NetworkBundle` delivers signed state (`Trust Chain` AUMs + `Config Log` ops + edge snapshots + sealed `device-creds`) over **any untrusted channel**: inside an active tunnel, node caches, CDN mirrors, local files, or offline QR codes.
- **Verification and rollback protection:** clients verify the chain from their pinned `network_id`, check `bundle:issue` authorization on the pre-computed `ClientView` (because device slices omit other buckets' nodes), discard expired soft state (`spec/bundle/README.md`), and reject bundles older than local chain head / op vector.
- **Soft-expiry warning:** `meshvpn up`/`run` logs a warning and `meshvpn status` (including `--json` and stopped state) sets `bundle_soft_expired`, `bundle_soft_expiry_at`, and `warning` once past the earlier of `NotAfter` and `Created + Tactics.SoftExpiryMs` (stopped state falls back to stored `NotAfter`), distinct from third-party subscription `soft_expiry` (CONTROL_PLANE §5.2). Applying a fresh bundle clears the warning.
- **Enroll:** `meshvpn enroll <invite>` accepts an invite file path or `meshvpn-invite:...` URI (device generates keypair locally via `meshvpn keygen` or on enroll; private key never leaves device; QR code input is planned, not yet implemented). In MVP, `meshctl device add` produces the bundle + sealed credentials directly; `Invite`/`DeviceEnroll` + `UserToken` integrate post-MVP without wire-format changes.

---

### 10.1. Bundle updates while running (issue #19)

An enrolled `meshvpn up` / `meshvpn run` (configuration from the active bundle, not `--paths`)
polls `GetBundle` every 5 min ±30 s (authority spec §4.4); a failed round is retried after 15 s,
doubling up to the interval. Channels, in order: (1) every authority directly; (2) if none
yields a usable bundle, every authority again through the running engine's control proxy
(a loopback CONNECT proxy with credentials, always routed to the mesh outbound). Under `up`
the kill switch sends the "direct" attempt into the TUN too; the authority then sees the
entry's address (accepted, no kill-switch exception). Channels change only the connection:
TLS pinning and bundle verification are identical. First enrollment never uses the tunnel.
`AuthorityClient` disables HTTP compression, blocks redirects (`http.ErrUseLastResponse`),
requires `application/cbor` `Content-Type` on `200` responses, pre-checks `Content-Length` and
caps `Health` and non-`200` error bodies at 64 KiB (sanitizing error text of control characters
and bearer tokens, truncating to 256 bytes, and stripping URL userinfo/query/fragment from
errors and logs), and defaults to per-endpoint ADR-0031 timeouts (15 s for `Health` and
`GetBundleChallenge`, 30 s for `GetBundle`, with `TLSHandshakeTimeout` ≤ 10 s and
`ResponseHeaderTimeout` ≤ 15 s). HTTP `CONNECT` tunnel responses cap header reads at 64 KiB
and redact proxy credentials from error status text.

A new bundle is applied in place: kept paths keep their state and connections, changed paths
are rebuilt, removed ones closed. On Linux the kill switch first allows old ∪ new entries and
narrows to the new set afterwards; on Windows the same widen-then-narrow update is applied to the WFP filters.
A signed bundle without the device's credentials closes every path (kill switch stays);
401/403 from authorities is logged and does not stop the client.
`meshvpn bundle update` still works: it uses the tunnel advertised in `tunnel.json`, all
installs serialize on `state.lock`, and the running client applies the result next round.

## 11. Kill Switch, DNS, IPv6, and Platform Behavior

### 11.1. Linux Kill Switch

- Owned by the agent via a dedicated **`nftables` table** (`inet meshvpn_client`), installed **before** any network I/O, surviving process crash (`SIGKILL`), and removed only by explicit `meshvpn down` or a clean user stop (not system shutdown/reboot).
- **Early boot and shutdown:** `meshvpn up` atomically writes a fail-closed boot ruleset (`killswitch.nft`, mode `0600`, no entry endpoints or LAN allow-list — loopback, DHCP/ND only) inside the state directory (`/var/lib/meshvpn/killswitch.nft`). A separate early systemd unit (`meshvpn-boot.service`, `DefaultDependencies=no`, `After=local-fs.target nftables.service firewalld.service iptables.service ip6tables.service`, `Before=network-pre.target`, `WantedBy=sysinit.target`, no `ExecStop`) loads it after boot-time firewall units (so a boot-time `flush ruleset` cannot silently remove `inet meshvpn_client`) and before NetworkManager or systemd-networkd bring interfaces up when a prior session was active across reboot or crash. To avoid leaving a machine permanently offline when nothing will start the client, the boot unit only arms while `killswitch.nft` exists, `/usr/bin/meshvpn` exists and is executable, `/etc/meshvpn/no-boot-lock` does not exist, and `meshvpn.service` is enabled (`ConditionPathExists=|` on `multi-user.target.wants/meshvpn.service`); `meshvpn.service` declares `Also=meshvpn-boot.service` so `systemctl disable meshvpn` disables both, and `uninstall.sh` removes both units, symlinks, and `killswitch.nft`. Note that a later manual `systemctl restart nftables` whose config contains `flush ruleset` still deletes the table. On system shutdown/reboot (`systemctl is-system-running` returning `stopping`), both `meshvpn up` and `ExecStopPost` keep the table and `killswitch.nft` armed until power-off. Recovery if stuck offline: `sudo meshvpn down`; if the binary is unavailable, `sudo nft delete table inet meshvpn_client && sudo rm -f /var/lib/meshvpn/killswitch.nft`; from a recovery/live boot, create `/etc/meshvpn/no-boot-lock` (remove it afterwards to re-enable the early-boot lock).
- **Permitted:** TUN interface (`mvtun0`), loopback, `fwmark`-tagged engine sockets to `ClientView` entry `IP:port/proto` literals, DHCP/ND, configurable LAN/inbound-replies policy. All other IPv4/IPv6 traffic is `drop`ped.
- Entry updates apply via atomic `nft` transactions before dialing; `fwmark` policy routing prevents routing loops.

### 11.2. DNS

- Tunnel-only: engine `fakeip` handles domain rules; real resolution uses upstream DNS (`--dns`, default `1.1.1.1` TCP over `mesh`).
- Linux `nat output` DNATs host port-53 queries (except loopback/marked sockets) to `198.18.0.3` inside TUN; `postrouting` drops any redirected packet not exiting via TUN (fail-closed on crash). Port 853 (DoT) outside TUN is dropped; `systemd-resolved` receives `~.` on `mvtun0` without modifying `/etc/resolv.conf`.
- Entry endpoints use IP literals so connecting never requires DNS.

### 11.3. IPv6

Tunneled only when the selected exit supports IPv6 in `ClientView`; otherwise blocked at the kill switch (dropping all IPv6 except ND/DHCPv6 and returning empty AAAA responses when `ipv4_only` is active) to prevent leaks.

### 11.4. Bootstrap Under Kill Switch

If all entries fail, the client enters `no_path` with the kill switch locked and waits for a bundle update via `meshvpn bundle update` or an out-of-band import via `meshvpn up --bundle <file>` (`meshvpn enroll --update <file>` and single-host mirror fetch are planned, not yet implemented).

### 11.5. Windows Platform (`client/platform/windows`)

Implements the same `platform.Session` lifecycle (`Lock → Attach → Detach → Unlock`, `Down` cleanup):
- **TUN:** `wintun` managed via `sing-tun`.
- **Kill switch and WFP persistence (`wfp/`):** opens WFP with a non-dynamic session (`flags == 0`) and installs a persistent provider (`ProviderKey`), persistent sublayer (`SublayerKey`, weight `0xffff`), and persistent filters (`fwpmFilterFlagPersistent`) across ALE connect/recv-accept v4/v6 layers: loopback → TUN LUID → `meshvpn.exe` ALE app ID + entry `IP:port/proto` → block DNS (`53`/`853`) off-TUN (suppressing Smart Multi-Homed Name Resolution) → DHCP/ND → LAN → block all other outbound (and inbound unless `--inbound-replies`). Provider and sublayer creation run outside the transaction (tolerating `already exists`); `Apply` deletes all filters belonging to `ProviderKey` and adds the new set inside a single WFP transaction (aborting on error), so no process sees a half-applied state. Persistent objects survive crashes and reboots until atomic takeover by a restarted `Apply` or idempotent removal by `Remove` (clean stop `Unlock` or `meshvpn down`).
- **Routing (`session/`, `netcfg/`):** without `fwmark`, entry sockets bypass TUN via `/32` routes on the physical gateway (persisted in `%ProgramData%\MeshVPN\routes.json` before applying WFP and adding routes; retries merge prior tracked routes into `routes.json` without clearing `s.routes`, appending each route uniquely as soon as `AddRoute` succeeds), while `0.0.0.0/1` and `128.0.0.0/1` route into TUN. On Windows with `sysexec.Exec`, `DeleteRoute` uses the locale-independent IP Helper API (`GetIpForwardEntry2` + `DeleteIpForwardEntry2`, treating `ERROR_NOT_FOUND`/`ERROR_FILE_NOT_FOUND` as absent) instead of parsing localized `netsh` output; for injected runners, `notFound` also matches English, Russian, and Ukrainian messages and falls back to `checkRouteAbsent`. `Detach` clears DNS and removes routes while keeping WFP armed, retaining `routes.json` and any routes whose deletion failed. On an explicit user stop, `meshvpn up` still calls `Unlock` even if `Detach` or engine shutdown reports an error (logging a warning with the recovery command `meshvpn down` and returning `nil` when `Unlock` succeeds so SCM/systemd does not auto-restart the stopped VPN). `Down` best-effort deletes routes listed in `routes.json`, flushes DNS, removes `routes.json` (only when loaded cleanly), and always removes the WFP kill switch—preserving a corrupt `routes.json` for inspection. Recovery if stuck offline: run `meshvpn down` as Administrator.
- **DNS:** TUN sets static DNS `198.18.0.3` (`netsh`, metric 1, `register=none`).
- **Service and recovery (`service/`, `cmd/meshvpn/service_windows.go`):** `meshvpn service install [up flags...] | uninstall | start | stop` registers the `MeshVPN` service (`SERVICE_WIN32_OWN_PROCESS`, automatic start, `Dependencies: ["BFE"]`, `ErrorNormal`), logging to `%ProgramData%\MeshVPN\meshvpn.log`. For already-installed services upgraded from an older build without `BFE`, `service.Start` and `service.Install` check `Dependencies` and append `BFE` via `ChangeServiceConfig` (`SERVICE_NO_CHANGE` for all other fields). `EnsureDir` creates or tightens `%ProgramData%\MeshVPN` (and any distinct `--state-dir`) with protected DACL `D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)` (SYSTEM and Administrators only, inheritance blocked); existing paths that are symlinks/reparse points or non-directories are rejected, and a non-elevated CLI cannot share that directory once tightened. For `enroll` and `platform/windows/session`, `EnsurePrivateDir` applies a protected restrictive DACL (SYSTEM, Administrators, plus the current user when non-elevated/non-SYSTEM) only to newly created directories without modifying pre-existing directories, while `CreatePrivateFile`/`OpenPrivateFile` apply it directly to each created secret or lock file. Recovery policy configures 3 `ServiceRestart` actions with a `5s` delay (SCM repeats the last action for subsequent failures), a `24h` (`86400s`) reset period, and `OnNonCrashFailures = true`; if setting recovery actions fails during `install`, the newly created service is deleted immediately. `RunWithReason` distinguishes SCM `Stop` (`StopUser`, delivered as `SIGTERM` for a clean stop that unlocks WFP) from `Shutdown` (`StopShutdown`, delivered as `SHUTDOWN` so `meshvpn up` detaches routes and shuts down the engine while leaving persistent WFP filters armed across the reboot until the service starts again or `meshvpn down` runs); 30s wait hint, 60s CLI timeout. A non-nil runner error reports service-specific exit code `1` so SCM applies recovery while persistent WFP keeps the host closed until restart takeover. `uninstall` stops and deletes the service, then runs `Down` to clean up any leftover state from a crashed run.
- **Network-change recovery (`cmd/meshvpn/recover.go`):** while `meshvpn up` is running, a background `netRecoverer` polls the active physical IPv4 default gateway every 2 s and checks `SleepDetector` for suspend/resume, calling `Session.Recover` on Linux and Windows to re-install bypass routes and DNS while keeping the kill switch armed (on Windows, adding new bypass routes before deleting stale ones and persisting the union first; on Linux, retaining routes across transient DNS failures).
- **Current limitations:** geo-split (`--geo-split`) is not yet supported on Windows (returns error); IPv6 entries are unsupported; pre-BFE `FWPM_FILTER_FLAG_BOOTTIME` filters are not yet enabled pending live Windows verification. Unit tests verify the recovery policy, service `BFE` dependency, SCM `Stop`/`Shutdown` distinction, recovery conversion, route row encoding, localized `notFound` matching, and persistent WFP object specs without installing or running a live service.

### 11.6. Geo-Split Routing (Linux)

Routes domestic traffic directly over the physical interface to prevent VPN exit IP bans on domestic services (enabled by default; disable with `--geo-split=false`):
- **Engine (`TUNConfig.GeoSplit`):** `sniff` → `hijack-dns` (53) → port 853 forced to `mesh` → `rule_set [geo-ip, geo-domain]` → `geo-direct` (`direct` outbound with `routing_mark 0x4d57`); `final` → `mesh`.
- **Routing & kill switch:** `fwmark 0x4d57 lookup main` (priority `0x4d56 - 2`, configurable via `--geo-mark`) bypasses TUN; only `CAP_NET_ADMIN` processes can set `SO_MARK`. `nftables` allows `0x4d57` IPv4 outbound and port-53 UDP to `--geo-dns` (default `77.88.8.8`), dropping 853/other resolvers and preserving IPv6 block.
- **Lists & reload (`client/engine/geosplit`):** embedded `ru-cidr.txt` (RIPE NCC `RU` delegations) and `ru-domains.txt` (punycode-normalized suffixes), overridable via `--geo-dir` (`/etc/meshvpn/geo`). `SIGHUP` (`systemctl reload meshvpn`) validates and atomically updates `/run/meshvpn/geo` without dropping the tunnel (invalid lists keep prior rules active and set `last_error`; a subsequent valid reload clears `geo-split reload: `).
- **Local override rules (`--rules FILE`, `client/rules`):** optional JSON override file (ADR-0040 stage 1: `version: 1`, `direct`/`tunnel` actions, `domain_suffix` and `ip_cidr` matchers, first match wins, `domain_suffix` checked before `ip_cidr` within a rule). Omitting `--rules` leaves default routing unchanged. To prevent a misconfigured `direct` rule from sending most or all traffic outside the tunnel, `direct` rules reject IPv4 prefixes broader than `/8`, IPv6 prefixes broader than `/16`, single-label domain suffixes, and combined direct IPv4 sets covering more than half of IPv4 space (`tunnel` rules remain unrestricted). When present, rules are translated into the engine routing config **ahead of** the built-in geo-split rules and **after** the `control` proxy rule, `sniff`, `hijack-dns` (port 53), and port-853-to-`mesh` rules; with geo-split active, matching `domain_suffix` entries also prepend `dns.rules` ahead of `geo-domain` (`tunnel` → `tunnel`, `direct` → `domestic`). Direct domain names (from both `geo-domain` and `direct` `--rules` entries) are resolved by the domestic resolver (`--geo-dns`, UDP port 53) in clear text outside the tunnel, exposing those queried names to the local network path and resolver. Kill switch semantics are never weakened: under `meshvpn up`, any `direct` rule is rejected before installing the kill switch if geo-split direct marking is unavailable (Linux `--geo-split=false`, Windows) or if it contains an IPv6 CIDR while IPv6 is blocked by the kill switch (`IPv4Only`). `meshvpn run --rules FILE` has no TUN or kill switch and routes `direct` rules to the unmarked `direct` outbound. Use `meshvpn rules check FILE [--domain X | --ip Y] [--json]` to validate a rules file and inspect which rule matches without starting the client, or `meshvpn doctor --rules FILE` to include read-only local rules validation in diagnostics.

### 11.7. Android (`client/androidvpn` and Compile-Only Preparation)

The client Go code (`agent`, `androidvpn`, `enroll`, `engine`, `pathconf`, `platform`, `telemetry`, and `cmd/meshvpn`) compiles and vets for `GOOS=android GOARCH=arm64 CGO_ENABLED=0` with `CLIENT_TAGS` (`make check-android`). Because Go's `linux` build tag also matches `android`, `client/platform/linux/{dns,killswitch,routes,session}` and `/proc/net/route` polling use `linux && !android`, and `cmd/meshvpn/sys_android.go` stubs `up`/`down` so `ip`, `nft`, and `resolvectl` are never invoked on Android.

Engine and Go runner support:
- **`engine/meshbox`:** `meshbox.Options.PlatformInterface` (`adapter.PlatformInterface`) registers a platform adapter on the box context before `box.New` so `sing-box-lx` can use an external TUN file descriptor and socket-protect callback without patching `third_party/sing-box-lx`.
- **`client/engine`:** `Config.Protect` (`func(fd int) error`), `TUNConfig.FD` (`int`), and `TUNConfig.Stack` (`""` defaults to `"system"`; Android uses `"gvisor"`) are wired through `adapter.PlatformInterface` with `route.auto_detect_interface: true` and a no-op interface monitor (no netlink or `fwmark`). External TUN file descriptors are duplicated with `F_DUPFD_CLOEXEC` (the caller retains ownership of its fd). When `Protect` is set, first hops that override `bind_interface`, `inet4_bind_address`, `inet6_bind_address`, `routing_mark`, or `netns` are rejected so no outbound socket can bypass protection.
- **`client/androidvpn`:** gomobile-bindable Go API (no NDK, cgo, or `gomobile` dependency; signed ints, strings, bools, interfaces, and structs only) exposing:
  - `Protector` interface (`Protect(fd int32) error`) wrapping `VpnService.protect(fd)` (required; nil fails closed).
  - `Config` struct (`TunFD`, `TunName`, `TunAddress` defaulting to `198.18.0.1/29`, `MTU`, `DNSServer` defaulting to `1.1.1.1`, `IPv4Only`, required `StateDir`, optional `CacheDir` defaulting to `<StateDir>/cache`, optional legacy `PathsFile`, `LogLevel`).
  - `Runner` (`NewRunner()`, `Start(*Config, Protector) error`, `Stop() error`, `Status() *Status`) returning a secret-free `Status` snapshot (`State`, `Running`, `PathID`, `Server`, `Exit`, `Transport`, `PathState`, `LastError`, `BundleSeq`, `UptimeSeconds`, `DroppedEvents`).

Still missing for a working Android client:
- Android `VpnService` implementation calling `androidvpn.Runner` (establishing the TUN fd and implementing `Protector.Protect`).
- Android DNS configuration on `VpnService.Builder` and `ConnectivityManager` network-change callbacks.
- Native packaging (`gomobile bind` AAR + APK/AAB wrapper) and an Android UI runner.
- Background bundle updates and telemetry integration inside `androidvpn`.

---

## 12. CLI and Packaging

| Command | Action |
|---|---|
| `meshvpn keygen [--state-dir DIR] [--force] [--json]` | Generate the local device keypair and print only the public key |
| `meshvpn enroll <invite> [--state-dir DIR] [--force] [--timeout 30s] [--json]` | Enroll from an invite file or `meshvpn-invite:...` URI and store sealed credentials (`QR` input and `--update` are planned) |
| `meshvpn bundle update [--state-dir DIR] [--timeout 30s] [--json]` | Fetch and install a newer verified bundle (direct first, then `tunnel.json` fallback) |
| `meshvpn up [--bundle FILE \| --paths FILE] [--state-dir DIR] [--lan auto\|off\|CIDR,...] [--dns HOST[:PORT]] [--rules FILE] [--explain-log FILE]` | Enable kill switch → TUN → engine → path selection (defaults to the active enrolled bundle; `--paths` for legacy/debug configs; optional `--rules` overrides ahead of geo-split) |
| `meshvpn down [--state-dir DIR] [--force]` | Idempotent teardown of kill switch, routes, DNS rules, and stale TUN; refuses while a live `up` holds the instance lock; `--force` stops that process first on Linux |
| `meshvpn status [--state-dir DIR] [--json]` | Secret-free runtime status and bundle soft-expiry warning from `status.json` (§12.2); per-class paths and probe budget are planned |
| `meshvpn doctor [--state-dir DIR] [--rules FILE] [--timeout 5s] [--json]` | Read-only pilot diagnostics with fix hints and redacted output (§12.4) |
| `meshvpn service install [up flags...] \| uninstall \| start \| stop` | Manage the Windows `MeshVPN` service and failure recovery (§11.5) |
| `meshvpn run [--bundle FILE \| --paths FILE] [--state-dir DIR] [--listen HOST:PORT] [--rules FILE] [--explain-log FILE] [--log-level LEVEL]` | Local mixed SOCKS5/HTTP proxy mode without TUN or kill switch (optional `--rules` overrides) |
| `meshvpn rules check FILE [--domain X \| --ip Y] [--json]` | Validate a local override rules file and optionally show which rule matches a domain and/or IP without starting the client |
| `meshvpn paths dump [--bundle FILE \| --paths FILE] [--state-dir DIR] [--transport LIST]` | Dump effective candidate paths as v0 `paths.json` (output contains credentials) |
| `meshvpn timeline [--since 1h] [--session ID] [--json] [--dir DIR]` | Inspect the local flight-recorder telemetry ring |
| `meshvpn fixture-config CLIENT_JSON [--sni NAME]... [--server ADDR]... [--transports LIST]` | Convert a fixture `client.json` to v0 `paths.json` |
| `meshvpn explain [--json] FILE` | Print path states, `ReasonCode`, switch history, transitions, and probe stats from an `--explain-log` snapshot (§4.9); live `[dest \| class]` query is planned |
| `meshvpn help` / `-h` / `--help` | Print CLI usage |

Distributed as a single signed binary (`meshvpn`) + `systemd` units (`client/packaging/systemd/meshvpn.service`, `Type=notify`, `Restart=on-failure`, `Also=meshvpn-boot.service`, invoking `meshvpn down` on `ExecStopPost` only on clean non-shutdown exit, and `client/packaging/systemd/meshvpn-boot.service`, `After=local-fs.target nftables.service firewalld.service iptables.service ip6tables.service`, `Before=network-pre.target`, guarded on `killswitch.nft`, executable binary, absence of `no-boot-lock`, and enabled `meshvpn.service`).

### 12.1. Linux `up` / `down` Sequence (`client/platform/linux/session`)

1. **Lock:** install `inet meshvpn_client` (`0x4d56` entry mark, optional `0x4d57` geo-direct, LAN/DHCP/ND, `--inbound-replies`) and save the endpoint-free early-boot ruleset (`killswitch.nft`, mode `0600`) in the state directory.
2. **Engine:** bring up `mvtun0` (`198.18.0.1/29`, system stack, `auto_route=false`) with `routing_mark` on first hops; `mesh` rejects traffic (`no-path`) until paths load.
3. **Paths:** push initial `PathSpec` list into `Dataplane`.
4. **Attach:** install `not fwmark 0x4d56 → table 0x4d56 → default dev mvtun0` and DNS (`nat` DNAT to `198.18.0.3` + optional `systemd-resolved`).
5. **Notify:** register `SIGINT`/`SIGTERM`/`SIGHUP` handlers (so an immediate reload or stop cannot terminate `meshvpn` while the kill switch is armed), then signal `READY=1` to systemd.

**Disconnect and connect (local API, §12.5).** The process outlives its sessions. `disconnect` runs the shutdown below (routes/DNS → engine → kill switch and `killswitch.nft`) but keeps the process, its host and state locks and the local API: `state: "stopped"`, `running: false`, network open. `connect` re-reads the configuration (a `--bundle` file is used only by the first session; later ones use the installed bundle) and runs steps 1–4 again; `READY=1` is not repeated. A failure before the kill switch is installed leaves the client disconnected with `state: "error"`; a failure after it ends the process with the kill switch in place, as a failed start does (the service manager restarts it). A disconnect whose cleanup fails also exits that way. The disconnected state is held in memory only: every start of `up` (reboot, `systemctl restart`, restart after a crash) connects. If the system shuts down while disconnected, `up` writes `killswitch.nft` again without loading it, so the next boot is closed until `up` connects (Linux only; on Windows, and after a power loss, the host is open until the service has started). `service stop --keep-kill-switch` of a disconnected Windows service arms nothing: the network stays open until the new service starts.

Shutdown (`SIGTERM`/`SIGINT`) reverses steps 4 → 2 → 1 (removing routes/DNS while kill switch remains active, stopping engine, then removing kill switch and `killswitch.nft`). On explicit user stop, `Unlock` still runs even if `Detach` or engine shutdown returned an error so the host is not left permanently offline (logging a warning with `meshvpn down`); if the system is shutting down or rebooting (`systemctl is-system-running` returning `stopping`, or SCM `Shutdown` on Windows), the kill switch and `killswitch.nft` stay armed. Partial setup failures roll back immediately using a detached 5 s context (`context.WithoutCancel`): `routes.Apply` removes partial IPv4/IPv6 rules, `dns.Configure` reverts `systemd-resolved` settings if a later step fails, and `session.Attach` removes routes if DNS setup fails. `meshvpn down` (`session.Down`) forces `LC_ALL=C` for subprocess stderr matching, ignores absent objects, removes `killswitch.nft`, and surfaces non-absent `ip`/`nft`/`resolvectl` errors while still running every remaining cleanup step. Any error or `SIGKILL` leaves the kill switch armed (fail-closed) until restart or `meshvpn down`.

### 12.2. `status --json` Schema (`client/cmd/meshvpn/status.go`)

`meshvpn status [--state-dir DIR] [--json]` reads `status.json` from the client state directory (returning `state: "stopped"` when the file does not exist or has an empty `state`). When `running` is `true`, it verifies the PID is alive (`kill(pid, 0)` on Unix; `OpenProcess` + `GetExitCodeProcess` checking `STILL_ACTIVE` on Windows); a stale PID is reported as `running: false`, `state: "stopped"`, `uptime_seconds: 0`. For a live process with `started_at`, `uptime_seconds` is recomputed as whole seconds elapsed (clamped to `>= 0`).

Only non-secret runtime fields are written (no addresses, credentials, keys, SNIs, or raw dial errors; `last_error` collapses whitespace and truncates to 512 bytes, and path failures record only path ID and reason code):

| Field | Type | Omitted when | Notes |
|---|---|---|---|
| `state` | `string` | never | `starting`, `connecting`, `connected`, `degraded`, `no_path`, `stopping`, `stopped`, or `error` |
| `mode` | `string` | empty | `tun` (`meshvpn up`) or `proxy` (`meshvpn run`) |
| `pid` | `int` | zero/unset | Client process ID |
| `running` | `bool` | never | Whether a session is active in a live process (`false` while disconnected) |
| `started_at` | `string` | zero/unset | RFC 3339 UTC session start timestamp |
| `updated_at` | `string` | zero/unset | RFC 3339 UTC last status write timestamp |
| `uptime_seconds` | `int64` | never | Whole seconds elapsed while running (`0` when stopped) |
| `path_id` | `string` | empty | Selected logical path identifier |
| `server` | `string` | never | Selected entry node logical ID (`""` when none) |
| `exit` | `string` | empty | Selected exit node logical ID (omitted when empty or equal to entry) |
| `transport` | `string` | never | Transport profile identifier (`""` when none) |
| `path_state` | `string` | empty | Selected path kernel readiness state |
| `last_error` | `string` | never | Sanitized last error message (`""` when none) |
| `bundle_seq` | `uint64` | zero/unset | Applied bundle sequence number |
| `bundle_soft_expired` | `bool` | false | Whether the active bundle is past soft expiry (§10) |
| `bundle_soft_expiry_at` | `string` | zero/unset | RFC 3339 UTC soft-expiry timestamp (earlier of `NotAfter` and `Created + Tactics.SoftExpiryMs`, or `NotAfter` when stopped) |
| `warning` | `string` | empty | Non-secret warning message (e.g., active bundle past soft expiry) |

### 12.3. Desktop UI (`client/ui`)

`client/ui/` is a pre-alpha Flutter desktop status client (`meshvpn_ui`, Dart SDK `^3.14.4`) with Linux (`client/ui/linux/`) and Windows (`client/ui/windows/`) runner scaffolds and zero extra pub dependencies (uses only `package:flutter/widgets.dart`, `uses-material-design: false`).

- **Current scope (read-only):** uses a tabbed shell (`lib/app_shell.dart`) with Status (`lib/status_screen.dart`), Diagnostics (`lib/diagnostics_screen.dart`), Import bundle (`lib/import_bundle_screen.dart`), and Settings (`lib/settings_screen.dart`), localized in EN/RU. Status shows lifecycle state, current path (`server -> exit`, `server`, or `path_id`), optional `transport`/`path_state`/`path_id`/`mode`/`bundle_seq` rows, uptime, and last error. Diagnostics runs `meshvpn explain --json FILE` (`lib/explain_client.dart`, `lib/explain_snapshot.dart`), displaying allow-listed snapshot fields alongside entry/exit and bundle soft-expiry fields from `meshvpn status --json`, dropping `Detail` and unknown JSON fields, redacting secret-like tokens in error/warning text, and omitting clipboard export.
- **No connect/disconnect yet:** the default `CliVpnClient` (`lib/cli_vpn_client.dart`) polls `meshvpn status --json` every 2 seconds (reusing any in-flight poll) without privilege elevation and never runs mutating commands. The Connect/Disconnect button is disabled with an explanation (`canControl == false`), and `connect()`/`disconnect()` throw `UnsupportedError`.
- **Flags / defines:** select the CLI binary with `--meshvpn-bin <path>` or `--dart-define=MESHVPN_BIN=<path>` (defaults to `meshvpn` on `PATH`), and an explain snapshot file with `--explain-log <path>` or `--dart-define=MESHVPN_EXPLAIN_LOG=<path>`. An in-memory `FakeVpnClient` (`lib/fake_vpn_client.dart`) is used in widget tests and selectable for demos via `--fake` or `--dart-define=MESHVPN_USE_FAKE=true`.

Build and verify from `client/ui/`:

```sh
cd client/ui
flutter pub get
flutter analyze
flutter test
flutter build linux    # on Linux
flutter build windows  # on Windows
```

CI (`.github/workflows/client-ui.yml`) runs `flutter pub get`, `flutter analyze`, and `flutter test` on `ubuntu-latest` with Flutter `3.50.4`.

### 12.4. `meshvpn doctor`

`meshvpn doctor [--state-dir DIR] [--rules FILE] [--timeout 5s] [--json]` runs read-only diagnostics for pilot testers without modifying files, locking the state directory, or changing OS state:

- **`enrollment`:** checks `state.json` and `device.key` existence/validity and configured authority count.
- **`bundle`:** verifies the installed `bundle.cbor` (read-only), reports sequence, age, and soft-expiry status (warning if soft-expired or created in the future).
- **`clock_skew`:** compares local clock against the first reachable authority's `TimeHLC` (`ok` ≤ 2 m, `warn` ≤ 5 m, `fail` > 5 m, `skip` if unavailable).
- **`state_dir_perms`:** rejects symlinks/reparse points and overly permissive modes/ACLs on the state directory and sensitive state files (`0700`/`0600` on Unix; protected DACL without broad ACEs on Windows).
- **`tun_privileges`:** checks root or `CAP_NET_ADMIN` + `/dev/net/tun` on Linux, or elevation + `wintun.dll` on Windows (`skip` on Android and other OSes).
- **`system_tools` / `windows_service`:** checks `nft` and `ip` on Linux, or queries the `MeshVPN` service state via read-only SCM access on Windows.
- **`authority_reachability`:** probes `GET /v1/health` (TLS-pinned, bounded by `--timeout`) across configured authorities.
- **`entries_reachable`:** TCP-dials unique entry endpoints from the active bundle (`skip` for UDP-only entries because UDP is connectionless).
- **`local_rules`:** included only when `--rules FILE` is given; validates the local override rules file read-only, reports counts only (omitting rule IDs, domains, CIDRs, and file paths), and warns if `direct` rules require geo-split direct marking (Windows `up`) or include IPv6 CIDRs while IPv6 is blocked (`up`).

Every failed or warned check includes a short `hint` describing how to fix it. If `status.json` indicates a running TUN session, unreachable direct probes note that the kill switch may be active. The command exits non-zero when any check reports `fail` (after still printing the full text or JSON report to stdout).

**Redaction:** output never prints keys, tokens, `network_id`/`device_id`, invite URIs, authority URLs, server IPs, ports, hostnames, or SNIs. Known literals from local state/bundle and secret-like patterns (URLs, auth headers, key/value pairs, IPv4/IPv6 addresses, long hex strings) are replaced with `[REDACTED]` / `[REDACTED_IP]` / `[REDACTED_URL]`, control characters are stripped, and text is truncated so a tester can safely paste the output.

With `--json`, stdout receives `{ok, os, arch, checked_at, summary: {ok, warn, fail, skip}, checks: [{name, status, detail, hint?}]}`.

### 12.5. Local Agent API (`client/localapi`, `ADR-0039`)

While `meshvpn up` runs (including as the Windows service), it serves the v1 local IPC API (`spec/localapi`, 4-byte big-endian length-prefixed UTF-8 JSON) with no TCP or loopback listener. On OSes other than Linux and Windows, `startLocalAPI` is a no-op.

- **Non-fatal startup:** `startLocalAPI` runs only after the kill switch of the first session is installed (`up.go`), so it cannot delay locking the host. Any failure to open the socket/pipe, read the Windows operator record, or initialize the server logs a warning and continues running the VPN without the API. Handler panics are recovered and transient `Accept` errors back off instead of stopping the server.
- **Endpoints:**
  - **Linux (`client/platform/linux/localapi`):** Unix stream socket at `/run/meshvpn/agent.sock`; parent directory mode `0750` (`root:meshvpn`), socket mode `0660` (bound `0600` before `fchown`/`chmod`, leaving process `umask` untouched). Refuses symlinks, non-socket files, group/world-writable directory modes, and world-accessible socket modes; unlinks on close only if the socket's device and inode still match.
  - **Windows (`client/platform/windows/localapi`):** named pipe `\\.\pipe\meshvpn-agent` with `FILE_FLAG_FIRST_PIPE_INSTANCE` (initial instance), `PIPE_REJECT_REMOTE_CLIENTS`, `FILE_FLAG_OVERLAPPED`, owner `Administrators`, and protected DACL `O:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)`. An optional operator ACE grants `0x12018b` (read/write without `FILE_CREATE_PIPE_INSTANCE`/`GENERIC_WRITE`, `WRITE_DAC`, `WRITE_OWNER`, or `DELETE`); clients must therefore request at most `FILE_GENERIC_READ|FILE_WRITE_DATA`. A successor instance is created before handing a connected instance off so the pipe name never becomes free.
- **Who may connect:**
  - **Linux:** `uid == 0` or members of group `meshvpn` (primary GID or supplementary groups via `LookupUserGroups`), checked via `SO_PEERCRED` before any request frame is read or allocated (PID is audit-only). `client/packaging/systemd/install.sh` creates the system group (`groupadd --system meshvpn`, also declared in `/etc/sysusers.d/meshvpn.conf`) and adds `SupplementaryGroups=meshvpn` to the unit when the group exists, but never adds users. Grant a user access explicitly with `sudo usermod -aG meshvpn <user>` (takes effect at the next login).
  - **Windows:** `SYSTEM` (`S-1-5-18`), elevated members of `Administrators` (`S-1-5-32-544`, enabled and not deny-only), or the single user SID recorded by `meshvpn service install` in `%ProgramData%\MeshVPN\ipc-operator-sid` (protected DACL `SYSTEM`/`Administrators` only; on read, must be a regular file ≤ 256 bytes owned by `SYSTEM` or `Administrators`). Only individual user SIDs (`S-1-5-21-…` excluding Domain Users/Guests/Computers `513`/`514`/`515`, or Entra ID `S-1-12-1-…`) are accepted; installs run as a service account such as `SYSTEM` keep any earlier record, and a write failure only warns (the desktop app will need administrator rights). Peer tokens are read via `ImpersonateNamedPipeClient` + `OpenThreadToken` (on a locked OS thread) + `RevertToSelf` after reading only the 4-byte frame header; `Anonymous` (`S-1-5-7`), `Network` (`S-1-5-2`), and integrity below `Medium` (`0x2000`) are rejected. Console `meshvpn up` uses the same pipe and operator record.
  - Both authorized tiers currently receive the same command policy (`RestrictControlToElevated` is not enabled by `cmd/meshvpn`).
- **Commands:**
  - `status` (supported): returns the secret-free `StatusReport` (§12.2 plus `api_min`/`api_max` = `1`), sanitized by `SanitizeStatusReport`; `last_error` is reduced by `localAPIError` to safe logical patterns or generic messages (`geo-split reload failed`, `network recovery failed`, `bundle update failed`, or `agent error; see the agent log`).
  - `events` (supported): subscribes the connection (owning it until close, client data, or write timeout) with an optional `types` filter. Replies `{subscribed: true, status}` and streams `status_changed`, `path_changed` (`path_selected`/`path_cleared`/`path_state`), `bundle_updated`, `warning` (`bundle_soft_expired`), `error` (`agent_error`), and `heartbeat` frames.
  - `connect` (supported via `localapi.Controller`): after a `disconnect` it starts a new session (§12.1) from the source `up` was started with — the enrolled bundle, or the same `--paths` file — and replies `{accepted: true, status}` with `state: "starting"`; repeating it while connecting is idempotent, and it returns `not_enrolled` if a bundle session has no bundle. While a session is up it changes nothing; it returns `busy` while stopping or during an import, `not_enrolled` if no active bundle is installed, or `unsupported` when the running session is from `--paths`.
  - `disconnect` (supported via `localapi.Controller`): refused with `busy` while a session is coming up (so that always finishes with the kill switch armed); otherwise replies `{accepted: true, status}` with `state: "stopping"` and starts a clean user stop of the session (`sigDisconnect`) only after sending the acceptance; the process stays (§12.1). Repeated calls while stopping or disconnected are idempotent, a concurrent OS stop signal takes precedence, and unlike `SIGTERM` a detach or engine-shutdown error keeps the kill switch armed (ADR-0039 §7.4).
  - `import` (supported via `localapi.Importer`, implemented in `client/cmd/meshvpn/import.go` and `client/localapi`): accepts `kind: "invite"` (using `enroll.ParseInviteArg`, never reading a file path, and calling `EnrollNew`) and `kind: "bundle"` (calling `ImportBytes` with the same verification and anti-rollback checks as CLI import). It runs one import at a time (returning `busy` while a session is coming up or going down, or during another import; it works while disconnected), never generates device keys (returns `unsupported` if no key exists), never replaces an existing enrollment (`replace: true` returns `unauthorized`, and an invite sent to an already-enrolled directory returns `already_enrolled` without modifying state; replacement is CLI-only via `meshvpn enroll --force`), and reduces errors to wire codes without echoing invite/bundle contents or authority details.
  - Unknown commands return `unknown_command`.
- **Threat notes:**
  - An authorized local user can enroll an unenrolled agent into a network of their choice and thereby make the root agent connect to that invite's authority URLs.
- **Instance locks (`down`):** besides `up.lock` in the state directory, `up` and `down` take a host-wide lock recording the holder, so `down` sees an `up` started with any `--state-dir`. `down` refuses without changing anything while a live `up` holds a lock, connected or disconnected. On Linux `down --force` sends SIGTERM to the holder (only when that PID has the lock file open), waits for it to exit and then tears down. When the holder cannot be stopped (Windows, a hung process, an older `up` without the host lock, an unusable lock) nothing is changed and the command says what to do.
- **Limits and hygiene:**
  - Protocol version `v: 1` (`api_min = 1`, `api_max = 1`); outgoing frames pass `spec.AuditAgentMessage` (failing status identifiers are blanked, offending `last_error`/`warning` text is replaced with a redacted placeholder, and other rejected responses fall back to `internal_error`).
  - Request frame cap: `128 KiB` default (callers authorized for `import` may send frames up to `12 MiB` / `spec.MaxBundleRequestBytes`, serialized one large frame at a time; `Server` clamps configured overrides at `12 MiB`); response/event frame cap: `64 KiB`; sanitized free-text fields: `512` UTF-8 bytes.
  - Timeouts: `10 s` per frame read/write (read deadline cleared after subscribing to `events`), `1 m` overall `import` timeout (`20 s` per authority request in `client/cmd/meshvpn/import.go`), `10 s` Windows pipe handshake timeout (`8` concurrent handshakes), and `2 s` handler drain grace on `Server.Close`.
  - Concurrency: `16` total connections, `4` per non-root UID (`max(1, maxConns/4)`; Windows maps `TierAdmin` to UID `0` and `TierOperator` to UID `1`), `4` concurrent `events` streams (`busy` when full), `64` queued events per subscriber (oldest dropped and counted in `dropped`), and `15 s` heartbeat interval.

---

## 13. Design Hook: Resumable Sessions (`Migrate`)

Long-lived TCP/WebSocket/UDP flows survive path switches (provided the exit survives) via a resumable client↔exit session layer (`session_id`, `seq`, `ack`, bidirectional unacked buffers) integrated with `Dataplane.Migrate(conn, to)` and soft exit pinning (§4.7). Until implemented, `Migrate` returns `ErrUnsupported` and `core/path` falls back to `Dataplane.Close`.
