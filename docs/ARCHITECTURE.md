# MeshVPN System Architecture (v0.1)

> System overview: components, process boundaries, contracts, repository layout, and verification strategy. Detailed specifications live in [CONTROL_PLANE.md](CONTROL_PLANE.md), [CLIENT.md](CLIENT.md), [ROUTING.md](ROUTING.md), [ENGINE.md](ENGINE.md), and [adr/](adr/README.md).

## 1. Principles

1. **Owner key as root of trust:** servers store and forward signed state without authority to forge or alter it (ADR-0003).
2. **Leaderless, quorum-free state:** the network operates while at least one authority is alive; state is a pure function of signed data (CONTROL_PLANE §4.7).
3. **Orchestrate, do not reimplement the data plane:** `meshbox` (`engine/`, based on `sing-box-lx`) handles protocols, TUN, and DNS (ADR-0023, ADR-0029); deterministic code (`core/path`) makes per-connection path decisions (ADR-0028).
4. **Transport parameters as data:** per-ASN tactics are distributed dynamically (ROUTING §3).
5. **Desired → observed:** every runtime component executes a reconcile loop; drift is observable and explainable.
6. **Contract before code:** schemas and vectors precede implementation; correctness is enforced via vectors, property invariants, simulation, and labs (ADR-0002).
7. **Unified formats from day one:** wire formats support federation from single-author bootstrap onward without migration breaks (`spec/` is v0-draft until volunteer rollout, ADR-0027).
8. **Transport-agnostic signed state:** network state is a signed bundle deliverable over any channel; recipients verify signatures and permissions locally (ADR-0027).

## 2. Components and Processes

```
meshctl (admin device): root/admin keys, master_secret, full replica, op signing, explain
   │ SubmitOp / Sync (over tunnel)
   ▼
meshd role=authority (N ≥ 1): chain + oplog + state (SQLite), creds/tokens, subscriptions, plans, quotas
   ├──► Slice (signed ops + K_N + uid_N list) ──► meshd role=node: reconcile DesiredNode → ServerEngine (C8), probe-sink, sub cache
   ├──◄ StateRecord (health, usage, capabilities, probes) ◄──┘
   └──► Subscription (multi-path) ──► third-party clients (v2rayN, Hiddify, ...)

meshvpn (native client, Linux/Windows): agent + core/path + embedded meshbox (C10 Dataplane) + OS kill switch
```

| Component | Process | Role | State |
|---|---|---|---|
| `meshctl` | Admin CLI / local UI | Sign ops, recovery, diagnostics | Full local encrypted replica |
| `meshd` authority | Server (`core/cmd/meshd`) | Replicate, sync, derive creds/tokens, subscriptions, plans, quotas | SQLite: chain, oplog, state stream |
| `meshd` node | Server (`core/cmd/meshd`) | Apply `DesiredNode` in-process, probe-sink, subscription cache | Oplog slice, desired/applied state |
| `meshvpn` | Client daemon/CLI (`client/`) | Bundle → `ClientView`, per-connection `core/path`, probes, kill switch | `ClientView`, device-local baselines |
| `meshbox` | Engine (`engine/`) | Client: protocols, `mesh` outbound, TUN/DNS; Server: Reality-Vision, XHTTP, Hysteria2, AmneziaWG, session kill (`uid_N:d`) | Stateless runtime |

Authority and node roles may co-reside on one host, though `meshctl doctor` warns when an authority serves as a public entry in censored regions (ADR-0004).

## 3. Contracts

Each contract defines a schema in `spec/`, reference test vectors, and a version (ADR-0002).

| # | Contract | Parties | Format | Specification |
|---|---|---|---|---|
| C1 | AUM, Op, Checkpoint, Reassert | All replicas | Canonical CBOR, Ed25519/ZIP-215 | CONTROL_PLANE §2–4 |
| C2 | Sync (`SubmitOp`, `SyncDigest`, `SyncOps`, `GetBundle`, `GetSubscription`, `Health`) | Replicas | HTTPS + canonical CBOR carrying C1 bytes (ADR-0031) | `spec/proto/authority/README.md`, CONTROL_PLANE §8 |
| C3 | Slice → agent: node desired state | Authority → node | CBOR (authority-signed) | CONTROL_PLANE §8.4, §4 below |
| C4 | StateRecord: health, usage, capabilities, probes | Node → authority | CBOR, keyed schemas, size budgets | CONTROL_PLANE §6, ROUTING §6 |
| C5 | Credential derivation | Authority, node, client | Test vectors (`spec/vectors/creds`) | CONTROL_PLANE §5 |
| C6 | Subscriptions | Authority → third-party clients | Xray/sing-box JSON, Clash, share URIs, AWG `.conf` | CONTROL_PLANE §5.5, golden files |
| C7 | Plan (templates → computed) | Authority → node / client | CBOR | ROUTING §8.5 |
| C8 | `ServerEngine` / `DesiredNode` | `meshd` → `meshbox` (`engine/`) | Go interface in `core/node` + conformance tests | ADR-0029, §4 below |
| C9 | Client API (enroll, tokens, creds, plans, telemetry) | Client → authority | HTTPS/CBOR (ADR-0031; post-MVP; pre-MVP uses C11 bundle) | CONTROL_PLANE §9 |
| C10 | `Dataplane`: per-connection decision, probes, close, `Migrate` | `core/path` ↔ client engine | Go interface + conformance tests | CLIENT.md §3.4 |
| C11 | `NetworkBundle` / `ClientView` | Authority / `meshctl` / node → client, `meshd` | Canonical CBOR (v0-draft) | ADR-0027, CLIENT.md §10 |

**Versioning:** `Network` records the minimum supported node version. Nodes below the minimum continue serving users from their last valid state and surface an upgrade alert.

## 4. Node Agent Reconcile Loop

```
loop:
  desired = Compile(bundle, ...)        // pure function -> core/node.DesiredNode
  engine.Apply(ctx, desired)            // atomic, idempotent, in-process
  sessions, _ = engine.Sessions(ctx)    // uid_N:d, inbound, address family (no IP)
  report(StateRecord{health, usage, capabilities})
```

- `Compile` is deterministic and covered by golden tests.
- `DesiredNode` is engine-agnostic: `NodeID`, bundle generation/digest, inbounds (`RealityVision`, `XHTTP`, `Hysteria2`, `AmneziaWG`, ports, key/parameter refs, `uid_N:d` user slots), and `ProbeSink` config.
- Contract C8 in `core/node`:

```go
type ServerEngine interface {
    Apply(ctx context.Context, desired DesiredNode) error // atomic, in-process, revocation <= 2s
    KillSessions(ctx context.Context, userKey string) (int, error)
    Sessions(ctx context.Context) ([]SessionInfo, error)  // never stores client IP
    Close() error
}
```

Conformance tests validate `meshbox` against Xray (Reality-Vision, XHTTP) and sing-box (Hysteria2) clients and enforce slot revocation ≤ 2 s. `meshctl status` reports drift when `Apply` fails.

## 5. Workspace Layout and Module Dependencies

Independent Go modules live in a single workspace (`go.work`) with an acyclic dependency graph: `spec ← core`; `engine/` does not import `core/*`; `core/` does not import `engine/`; `client/`, `server/` (`core/cmd/meshd`), and `lab/` compose `core/` and `engine/` (ADR-0013, ADR-0029).

```
MeshVpn/
├── spec/                  # canonical CBOR schemas, HTTPS/CBOR wire contracts (ADR-0031), test vectors + Go loader
├── core/                  # control/routing/node logic (no engine/ dependency)
│   ├── cmd/{meshctl,meshd}/
│   ├── crypto/ cbor/ hlc/
│   ├── chain/ oplog/ bundle/ creds/ sync/   # deterministic, interface-injected I/O only
│   ├── compile/ node/ path/                 # C8 DesiredNode, C10 core/path
│   └── sim/                                 # deterministic simulator
├── engine/                # meshbox (sing-box-lx fork; build profiles: full, client, server, awg)
├── client/                # native client (Linux, Windows): agent, engine adapter, platform/{linux,windows}
└── lab/                   # censor (netns + nftables), e2e, compat, meter
```

Core packages (`chain`, `oplog`, `creds`, `sync`, `path`) never access wall-clock time, network, filesystem, or global randomness directly—only via injected interfaces, enabling deterministic simulation.

## 6. Verification Strategy (ADR-0002)

| Layer | Location | Cadence |
|---|---|---|
| Spec test vectors | `spec/vectors` | Every commit |
| Invariant property tests | `core/*` | Every commit |
| Deterministic simulation | `core/sim` | Every commit (short), nightly (long) |
| Golden compile/sub tests | `core/compile` | Every commit |
| Engine/driver conformance | `engine/`, `client/engine/` (real Xray/AWG) | Every PR |
| Censorship emulation lab | `lab/censor` | Transport PRs, nightly full matrix |
| Third-party client matrix | `lab/compat` | Pre-release |

**Core property invariants:**
1. Any delivery order of the same op set yields an identical state digest.
2. Compaction followed by `full` revocation across divergent histories converges to identical state.
3. Revoked credentials/entities never return.
4. Unauthorized ops never mutate state.
5. Nodes never receive `user_id`, `pseudo_secret`, or `cred_secret`.
6. Authorities without `master_secret` cannot derive generation `g+1`.
7. Deferred future-dated ops do not advance node HLC.
8. Partitioned replicas merge to identical state digests.

## 7. Cross-Cutting Controls

| Area | Design | Reference |
|---|---|---|
| DNS leaks | Tunnel-only DNS (DoH/DoT inside tunnel), `fakeip` on client; LAN port 53/853 intercept on routers | CLIENT.md §11.2 |
| IPv6 | Tunnel when exit supports IPv6; otherwise block at client to prevent leaks | CLIENT.md §11.3 |
| Kill switch | Linux: agent-owned `nftables` table (survives daemon crash, cleared only by `meshvpn down`); Windows: WFP | CLIENT.md §11.1 |
| Time | HLC; fallback to authority time over the overlay when NTP is blocked | CONTROL_PLANE §4.5 |
| Upgrades & DR | Signed releases, `Network` min-version floor, `meshctl backup` (`root`, `recovery`, `master_secret`, replica) | ADR-0007 |
| Bootstrap | Signed `NetworkBundle` over any channel (in-tunnel, node cache, mirror, file, offline QR); older bundles never overwrite newer state | ADR-0027, CLIENT.md §10 |
