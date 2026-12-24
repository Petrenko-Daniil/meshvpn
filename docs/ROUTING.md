# MeshVPN Measurement and Routing Plane Specification (v0.1)

> Authoritative decisions: [ADR-0009](adr/0009-routing-staging.md) (progressive activation), [ADR-0028](adr/0028-r0-client.md) (client-side path selection). Native client path selection, readiness, and failover are specified in [CLIENT.md](CLIENT.md); this document defines shared metrics, classes, tactics, cohorts, global authority planning, route labels, and node failover.

The routing plane selects working `(entry → [transit] → exit)` paths and per-hop transports per client cohort and traffic class. Nodes and clients collect passive live-traffic telemetry supplemented by budgeted active probes, classify failure modes (`ip_block`, `sni_block`, `volume_freeze`, `udp_blackhole`, `throttle`), compute global plans on authorities (hinting native clients and driving third-party client routing), and execute fast local failover.

---

## 1. Terminology

| Term | Meaning |
|---|---|
| **Vantage cohort** | Clients sharing `(country, ASN, network_type)` — censorship behavior correlates with cohort, not user |
| **Traffic class** | Category with match rules, optimization objective, and policy (`generic`, `gaming`, `banking`, …) |
| **Transport profile** | Protocol + parameters (`vless-xhttp-reality`, `vless-vision-reality`, `hy2`, `awg2`, `naive`, `wg`) |
| **Edge** | Directed segment `src → dst` with a transport profile |
| **Exit capability** | Per-`(exit, destination_class)` reachability status (`OK` / `DEGRADED` / `BLOCKED`) |
| **Path** | Sequence of edges from cohort to exit for a destination class |
| **Plan** | Authority-signed set of primary and backup paths with weights for a scope |
| **Route label** | Per-path identifier carried across inter-node links (segment routing) |

---

## 2. Traffic Classes

`TrafficClass` records live in the Config Log:

```go
type TrafficClass struct {
    ID      string
    Match   []MatchRule  // domains (geosite), CIDRs (geoip), ports, L4 proto, client app/process
    Profile Requirements
    Policy  ClassPolicy
    Default Action       // tunnel | direct | block
}

type Requirements struct {
    Objective  Objective  // latency | throughput | reachability | balanced
    NeedsUDP   bool
    MaxRTT     *Duration
    MinGoodput *Mbps
    Stickiness Duration   // exit-pin duration (e.g. banking)
}

type ClassPolicy struct {
    AllowedTrust      []TrustLevel // e.g. torrent: [owned, trusted, untrusted]; generic: [owned, trusted]
    RequiredExitTags  []string     // e.g. geo-local -> exit tagged geo:<region>
    ForbiddenExitTags []string
}
```

| Class | Objective | Notes |
|---|---|---|
| `generic` | `balanced` | Default bulk web traffic |
| `messaging` | `reachability` | Connectivity prioritized over throughput; dedicated exit checks |
| `streaming` | `throughput` | High-bandwidth paths |
| `gaming` | `latency`, `NeedsUDP` | Strict `MaxRTT`, jitter-sensitive |
| `torrent` | `throughput` | May use `untrusted` exits per policy |
| `geo-local` | `reachability` | Exit matching required `geo:*` tag |
| `banking` | `reachability` + `Stickiness` | Minimizes exit IP changes unless failing |
| `lan-home` | `latency` | Home LAN access via user `home` node |
| `direct` | — | Bypass tunnel (split-tunneling) |

Classification runs on native clients (full domain/IP/app rules) and on `entry` nodes for third-party clients (SNI/domain sniff + destination IP).

---

## 3. Transport Profiles and Tactics

```go
type TransportProfile struct {
    ID     string
    Kind   string         // vless-xhttp-reality | vless-vision-reality | hy2 | awg2 | naive | wg
    Params map[string]any // generated per network/rotation, no static defaults
    Served NodeSelector   // tags/roles serving this profile
    Layer  string         // client-edge | inter-node | both
}

type Tactic struct {
    Selector  CohortSelector // country / ASN / network_type / "*"
    Profiles  []ProfileRef   // ordered candidate list
    Overrides map[string]any // fingerprint, mux settings, connection pool size
    Source    string         // manual | learned
    Expires   *Time
}
```

Manual tactics override learned tactics (`Source: learned`) derived by the planner from cohort success rates. Inter-node links select profiles using the same per-edge measurements (§6).

---

## 4. Graph

- **Vertices:** nodes `N`, vantage cohorts `C`, destination classes `D`.
- **Directed edges:** `C → N` (client entry + transport profile), `N → N` (directional inter-node link + profile; `A → B` and `B → A` are independent), and `N ⇒ D` (exit capability).

---

## 5. Metrics and Failure Classification

### 5.1. Edge Metrics

| Metric | Definition | Detects |
|---|---|---|
| `connect_success` | Transport handshake success rate | IP / port / SNI blocks |
| `connect_time` | `p50` / `p95` handshake duration | Congestion, distance |
| `rtt`, `jitter` | `p50` / `p95` in-tunnel RTT and variance | Interactive/gaming suitability |
| `loss` | Packet loss (UDP / WG / AWG) | UDP degradation |
| `goodput` | Effective throughput on transfers > 1 MB | Throttling |
| `freeze_rate` | Fraction of stalled connections without RST (§5.2) | Stateful DPI volume/packet freezes |
| `freeze_bytes` | Byte/packet distribution at stall | Fixed thresholds (e.g. ~16 KB) |
| `ttf` | Time-to-failure before connection drop/stall | Timed connection kills |
| `flaps_24h`, `samples` | Daily UP↔DOWN transitions and window sample count | Instability and confidence |

### 5.2. Freeze Detector

A connection is flagged **frozen** when the sender has unacknowledged data or an unanswered request, zero bytes arrive from the peer for `T_freeze` (default 6s; 3s for interactive classes), and no `FIN`/`RST` is received. Outer socket `TCP_INFO` provides byte/packet counts (`freeze_bytes`) to identify narrow volume-freeze signatures; detectors account for normal multi-second pauses in XHTTP `packet-up` and long-polling.

### 5.3. Failure Classification

| Diagnosis | Symptoms | Remediation |
|---|---|---|
| `ip_block` | TCP SYN timeouts across all ports; UDP silent | Switch entry/transit; flag node IP replacement |
| `port_block` | Single port silent while others respond | Switch port/profile on same node |
| `sni_block` | TCP succeeds; ClientHello stalls/RSTs; alternate SNI works | Rotate SNI from pool |
| `fp_block` | Alternate TLS fingerprint succeeds with same SNI | Rotate fingerprint only after backoff (avoids prolonging active penalties) |
| `volume_freeze` | Flows stall at consistent byte/packet count | Use mux + short-lived pool rotation below threshold, XHTTP `packet-up`, or clean transit |
| `udp_blackhole` | UDP handshakes fail while TCP succeeds | Restrict cohort to TCP profiles |
| `throttle` | Flow stays alive with order-of-magnitude goodput drop | Re-route throughput classes; keep for reachability if needed |
| `intermittent` | High `flaps_24h`, low `ttf` | Demote to backup |
| `remote_down` | Unreachable from all neighbors and cohorts | Exclude node globally; alert admin |

### 5.4. Aggregation and Edge State Machine

Windows: `5m`, `1h`, `24h` (EWMA for fast signals; percentiles per window). Success rates use the **Wilson lower confidence bound** so `3/3` never outranks `980/1000`.

```
         >= N_up consecutive ok         fail / freeze_rate > threshold
UNKNOWN ────────────────────────► UP ◄──────────────────────────────────┐
   │                              │  metric degradation                 │
   │                              ▼                                     │
   │                           DEGRADED ── N_down consecutive fails ──► DOWN
   │                                                                    │
   └─────────── failures ───────────────────────────────────────────────┘
   DOWN -> UP requires N_up consecutive successes and elapsed hold_down (exponential backoff)
```

---

## 6. Data Sources and Probe Hygiene

### 6.1. Passive Telemetry

- **Native client:** per-connection profile, node, class, outcome/diagnosis, setup latency, freezes, `goodput`, `ttf`.
- **Nodes:** inbound handshake outcomes, inter-node freezes, per-label speeds; third-party client aggregates bucketed by cohort (client IPs are mapped to ASN locally and never stored).
- **Trust rule:** metrics for edges touching `untrusted` nodes are accepted only from the trusted peer.

### 6.2. Active Probes

| Type | Behavior | Default Cadence |
|---|---|---|
| `light` | Transport connect + 1 in-tunnel ping | Active edges: 1/1–2m; backup: 1/5m; unknown: 1/30m |
| `deep` | ≥ 64 KB transfer + 3–5m keepalive | Active edges: 1/30m; immediate on profile/node change |
| `throughput` | 5–20 MB transfer | 1/6h on idle inter-node links only |
| `service` | Exit → class targets (§6.3) | 1/5m per class |

**Probe hygiene:** ±30% jitter on all intervals; identical SNI/fingerprint/profile as user traffic; exponential backoff on `DOWN` edges; strict per-node rate and byte budgets; clients probe only endpoints within their assigned plan/view (never scan).

### 6.3. Service Probes (Exit Capability)

Each `TrafficClass` defines probe targets (e.g. messaging DCs, video CDNs, geo-sensitive services, popular TLS sites). Exits publish `capability/<class>` (`OK` / `DEGRADED` / `BLOCKED`) to State Gossip.

### 6.4. Scoped Measurement

Clients measure only `Tactics`-permitted profiles to assigned entries; inter-node probing covers active/backup links plus a rotating exploratory sample, with canary rollout for newly joined nodes.

---

## 7. Vantage Cohorts

Entry nodes map client source IPs to `cohort_id` (`(country, ASN, network_type)`) via an offline IP→ASN database distributed by the control plane, without retaining client IPs. Small cohorts (`< k` clients) are aggregated upward (`ASN → country+network_type → country → global`) for k-anonymity in dashboards and data fallback.

---

## 8. Global Planner

### 8.1. Authority Election

The live authority with the lowest `node_id` computes plans; peers compute only if no fresh plan arrives within `T_planner` (e.g. 3m). Nodes resolve any transient overlap by highest HLC version.

### 8.2. Cost Function and Hard Constraints

```
cost(e, class) = w_rtt*rtt_p95 + w_jit*jitter + w_loss*loss
               + w_fail*(1 - success_lcb) + w_freeze*freeze_rate
               + w_bw*(1/goodput) + w_load*utilization(node)
               + hop_penalty + trust_penalty(node, class)
```

Objective weights match `TrafficClass.Profile.Objective` (`latency`, `throughput`, `reachability`, `balanced`). Paths violating class trust policy, exit tags, `NeedsUDP`, `MaxRTT`, `DOWN` edges, or exit capability are discarded before ranking.

### 8.3. Algorithm

Per `(cohort, class)`: enumerate `k`-shortest paths (Yen's algorithm) up to `max_hops` (default 3; 4 by policy), filter hard constraints, pick 1 primary + 2–3 node-disjoint backups (accounting for bottleneck `goodput` on throughput classes), and hash `device_id` across weights when multiple paths are within 10% cost.

### 8.4. Anti-Flap Hysteresis

Switch primary path only on ≥ 15% improvement sustained for ≥ 5m, with 10m minimum dwell time (unless failed). `Stickiness` classes keep their exit until failure.

### 8.5. Plan Wire Format

```go
type Plan struct {
    Network  NetworkID
    Scope    PlanScope   // cohort:<id> | node:<id> | global
    Version  HLC
    Issuer   NodeID
    Entries  []PlanEntry
    NotAfter Time        // expiry falls back to cached tactics
    Sig      Signature
}

type PlanEntry struct {
    Class   string
    Paths   []PlannedPath // [0] primary, rest backups
    Weights []uint16
}

type PlannedPath struct {
    Hops              []Hop  // [{node, profile, label}]
    ExitClassFallback *Label // fallback if exit loses class capability (§9.3)
    ExpectedCost      float32
}
```

Recipients verify `Plan` signatures and validate paths against local Config Log policy before applying (ADR-0009). Distributed via State Gossip (`plan/<scope>`); clients receive only nodes in their plan (§11).

---

## 9. Forwarding and Route Labels

- **Loop-free segment routing:** the entry fixes the entire path and stamps a per-hop route label; intermediate nodes forward `(in_label → next_node, out_label)` without independent per-hop routing tables, eliminating split-horizon loops.
- **Engine realization:** proxy links encode labels via per-label overlay credentials/tags; WG/AWG links map labels to distinct overlay addresses/ports.
- **Exit class fallback:** if an exit's `capability/<class>` becomes `BLOCKED` (e.g. exit `X1` loses `messaging`), it redirects matching flows along `ExitClassFallback` over an inter-node link (`X1 → X2`) to a capable exit (`X2`).
- **Third-party clients:** `entry` classifies incoming traffic, selects `(cohort, class)` from the plan, and attaches the route label transparently.

---

## 10. Local Failover

### 10.1. Node Failover

Nodes maintain primary and backup next-hops per label using health/freeze detectors (§5.2), switching failed links within ≤ 5s without restarting active sessions on healthy paths.

### 10.2. Native Client Failover

Native client per-connection routing, readiness states, warm standby, and freeze detection are specified in [CLIENT.md](CLIENT.md) §3–§5 (superseding legacy `selector`/Clash API approaches, ADR-0023, ADR-0028). If a plan expires (`NotAfter`), clients continue on cached tactics until updated.

### 10.3. Feedback

Every local failover emits `failover{from, to, reason, diagnosis}` telemetry so the planner updates immediately without waiting for the next aggregation window.

### 10.4. Config-Driven Removal vs. Health-Driven Failover

A node taken out of service with `Revoke(node)` (CONTROL_PLANE.md §7) is never offered to a client as a candidate path in the first place: the client's path kernel (`core/path`, contract C10) sees it drop out of the candidate set handed to it at the next bundle update, not fail live. This is distinct from §10.1's health-driven failover (RTT/loss/freeze detectors demoting a still-offered path): a config-driven removal takes effect on the next candidate set (`reason: paths-changed`) with no detection delay and no probe needed, because the node was never a candidate to begin with.

---

## 11. Entry Buckets and Leak Attribution

Clients receive only their assigned bucket's entries (2–4 points) and required paths/nodes—never public IPs or transports of non-entry nodes (CLIENT.md §7). Entry assignment hashes `(user_id, epoch_bucket)`; new nodes roll out to a single bucket first, raising suspicion scores if blocked rapidly to localize credential/IP leaks.

---

## 12. Home Nodes and NAT Traversal

`home` nodes behind NAT maintain reverse tunnels to 1–2 anchor nodes (modeled as `anchor → home` edges for `lan-home` paths). Nodes act as STUN responders for NAT-type discovery; when both endpoints have traversable NATs, coordinated UDP hole punching establishes direct `device ↔ home` WG/AWG edges with anchor relay as backup.

---

## 13. Example Scenario

For cohort `region-A / ASN-A / wired` where direct `region-A → X1` (`vless-xhttp-reality`) hits `volume_freeze`, while `region-A → T1` (`naive`, 8 ms) and `T1 → X1` (`vless-vision-reality`) / `T1 → X2` (`awg2`) are `UP`:
- `generic` primary uses `region-A ─naive→ T1 ─vless-vision→ X1`, with node-disjoint backup via `X2` and direct fallback via short-lived `xhttp` pool.
- `messaging` prefers `X1` (where `capability/messaging = OK`) and pairs `X2` with `ExitClassFallback` toward a capable exit.
If `T1` loses power, clients switch to the direct backup within ≤ 5s, neighbors mark `T1` as `remote_down`, and the planner recomputes affected cohort plans.

---

## 14. Scale and Resource Budgets

| Item | Budget |
|---|---|
| Node probes | ~1–3 KB/s average; deep/throughput budgeted |
| Client telemetry | ~1–5 KB batch every 5m |
| Cohort plan | Few KB |
| Authority graph & recompute | Hundreds KB–few MB RAM; milliseconds–hundreds ms recompute |
