# ADR-0038: Node-to-Authority Authenticated Reports

**Status:** proposed · 2026-12-20 · Supplements [ADR-0016](0016-canonical-cbor-rules.md), [ADR-0017](0017-key-admission-and-signature-free-identity.md), [ADR-0021](0021-aum-wire-format.md), [ADR-0031](0031-authority-sync-v1.md), [ADR-0032](0032-external-subscriptions.md), [ADR-0033](0033-policy-groups-quotas.md) · Refs: #8

## 1. Context

Nodes currently have a one-way control channel from authorities (`POST /v1/bundle` over Ed25519 mTLS: `server/node/daemon.go:254-301, 477-519`; `spec/proto/authority/README.md:332-399`), with no authenticated channel to report operational state back. Two features need it immediately: per-seat external-subscription traffic accounting (`SeatUsage`, `spec/extsub/README.md:274-289`) and node health/status for the admin backend ([ADR-0037](0037-admin-stack-laravel-for-go.md)).

Verified gaps in the current tree:
- **No report endpoint:** `core/sync/wire.go:15-20` and `server/authority/server.go:370-377` expose only `SubmitOp`, `SyncDigest`, `SyncOps`, `GetBundle`, `GetSubscription`, and `Health`. Draft `POST /v1/telemetry` (`spec/proto/authority/README.md:656-779`) has neither vectors nor implementation and models unsigned batch telemetry rather than transferable `StateRecord`s.
- **Local-only usage counters:** `server/engine/ext_usage.go:7-14` exposes cumulative counters and `server/usage/accumulate.go:1-175` + `server/usage/collector.go:80-289` persist and encode `SeatUsage`, but `usage.Publisher` (`server/usage/collector.go:33-38`) has no implementation and `usage.Collector` is not wired in `server/cmd/meshd/main.go:365-410`.
- **Undefined `StateRecord` signing and unimplemented gossip:** `docs/CONTROL_PLANE.md:591-606` sketches `StateRecord` without CBOR field keys or signing input; `server/extsub/authfetch/store.go:25-33` is single-authority local disk only.
- **Missing billing period on gateways:** `NodeExtOutbound` (`spec/extsub/README.md:208-221`, `core/extsub/records.go:105-118`, `core/compile/gateway.go:216-226`) omits `Resource.period` (`spec/oplog/README.md:172, 393-396`), and node bundles strip `Resource` ops (`docs/CONTROL_PLANE.md:677-686`), so a gateway cannot compute `PeriodStart` (`server/usage/accumulate.go:173-175`).
- **No admin visibility:** `meshctl res status` (`core/internal/meshctl/res_cli.go:637-715`) reads only the local oplog and displays no usage counters.

## 2. Options Considered

| Option | Works when an authority is blocked/down? | NAT / firewall & OPSEC | Complexity & blast radius |
|---|---|---|---|
| **A. Direct authenticated push** (node → any live authority over mTLS + peer authority sync) | Yes: node fails over across configured authorities; authorities reconcile | Node initiates outbound over overlay/tunnel; no inbound port on node; authorities stay off public ports | Minimal: reuses `server/node` mTLS client, `server/authority` HTTPS server, and `peerSyncLoop` |
| **B. Authority pull** (authority dials nodes) | Partially: requires live authority to initiate inbound to every node | Fails for NATed/home nodes; forces nodes to expose a control port; active polling reveals authority IPs | Medium: adds listener/auth on every node and authority-side node scheduler |
| **C. Inter-node State Gossip** (`CONTROL_PLANE.md` §6) | Yes, via multi-hop forwarding | Untrusted/home nodes must not learn authority addresses (`CONTROL_PLANE.md:572-574`); needs overlay peer discovery and anti-DoS | High: new gossip topology, peer membership, and routing before v1 needs it |

**Decision: Option A (direct authenticated push of signed `StateRecord`s to any reachable authority, replicated across authorities).** It is the smallest design that survives blocked or downed authorities without opening node listeners or building a gossip mesh.

**Path to gossip without wire changes:** Because every `StateRecord` is self-contained, canonical CBOR, and Ed25519-signed by its origin, a future gossip or proxy-relay layer simply forwards the exact same `StateRecord` bytes and merges them with the identical `(OriginID, Epoch, Key)` rule. Neither the record format nor its signature changes.

## 3. `StateRecord` Format and Signing

`StateRecord` uses canonical CBOR (ADR-0016, integer keys, no floats, unknown keys preserved and hashed, `u64 <= 2^63-1`):

```go
type StateRecord struct {
    Version    uint8  // 1, req: always 1
    NetworkID  []byte // 2, req: 32 bytes (Genesis aum_hash)
    OriginKind uint8  // 3, req: 1 node | 2 chain_key (reserved for authority records)
    OriginID   []byte // 4, req: 32 bytes (node_id for kind 1; key_id for kind 2)
    Epoch      uint64 // 5, req: 1..2^63-1, state-file incarnation
    Seq        uint64 // 6, req: 1..2^63-1, strictly monotonic per (OriginID, Epoch, Key)
    Key        string // 7, req: 1..128 ASCII [a-z0-9/_:-] (e.g. "usage/res/<id>/<period>/<seat>", "node/health")
    ObservedAt uint64 // 8, req: 1..2^63-1, Unix seconds when Value was observed
    TTLSec     uint32 // 9, req: 60..15552000 (1 min..180 d)
    Value      []byte // 10, req: 1..16384 bytes, canonical CBOR payload keyed by Key
    Sig        []byte // 23, req on wire: 64-byte Ed25519 signature, excluded from record_hash
}
```

- **Signing key:** Regular nodes (`OriginKind = 1`) sign with their existing Ed25519 `Node.sign_key` (`OriginID = node_id`, verified against the active, non-revoked `Node` entity in oplog; key admission per ADR-0017). No new keypair is required.
- **Domain-separated signing input** (ADR-0017, ADR-0021, `CONTROL_PLANE.md` §5.1a):
  ```text
  unsigned    = canonical CBOR of StateRecord without field 23
  record_hash = BLAKE2b-256(unsigned)
  sig_msg     = L("state-record") ‖ record_hash    // 00 17 ‖ "meshvpn/v1/state-record" ‖ record_hash
  sig         = Ed25519.Sign(priv, sig_msg)        // verified via ZIP-215 (core/crypto.Verify)
  ```
- **Epoch, sequence, restart, and lost state:**
  - `Epoch` and per-key `Seq` persist in the node's atomic `0600` state file (`server/usage/collector.go:70-75`, extended to a shared node-report state). Normal restarts keep `Epoch` and increment `Seq`.
  - If the state file is missing or corrupt, the node creates a new `Epoch = max(local_now_unix_s, authority_time_unix_s)` (or `server_epoch + 1` if rejected with `stale_epoch`) and starts `Seq = 1`.
  - **Replace keys (`node/health`, `mon/*`):** authority keeps the single winner with highest `(Epoch, Seq, record_hash)` per `(OriginID, Key)`.
  - **Cumulative counter keys (`usage/res/<id>/<period>/<seat>`):** losing the state file resets `Accumulator` to zero (`server/usage/accumulate.go:68-75`). To avoid erasing earlier bytes from the same period, authorities store the highest `(Seq, record_hash)` **per `(OriginID, Epoch, Key)`** and sum the winning `Up`/`Down` across distinct `Epoch`s for the same `(OriginID, resource, period, seat)` (matching `CONTROL_PLANE.md:604`). Within one `Epoch`, `Up` and `Down` are non-decreasing (`bad_value` if decreased).

Minimal `node/health` payload (`Key = "node/health"`, `TTLSec = 900`, emitted every 60 s or on state change):

```go
type NodeHealth struct {
    Version      uint8             // 1, req: always 1
    EngineVer    string            // 2, req: 1..64 ASCII (meshd/meshbox version)
    BundleSeq    uint64            // 3, req: last applied NetworkBundle.Seq (0 if none)
    ApplyOK      bool              // 4, req: true iff last engine.Apply succeeded
    ApplyErrCode string            // 5, opt: short bounded error code (<= 64 ASCII, never raw IPs/secrets)
    UptimeSec    uint64            // 6, req: process uptime in seconds
    Sessions     uint32            // 7, req: aggregate active sessions (no user or IP detail)
    Inbounds     []InboundHealth   // 8, opt: <= 16 items, {1 Tag, 2 Active bool, 3 Sessions uint32}
}
```

## 4. Transport, Delivery, and Multi-Authority Merge

- **Endpoints** (HTTPS/TLS 1.3 + canonical CBOR, extending `spec/proto/authority/README.md` §4):
  - `POST /v1/state` (`SubmitState`): callers are **node** (mTLS `Node.sign_key`; every record's `OriginID` must match mTLS `node_id`, else `403 forbidden`) and **peer authority** (mTLS authority `Node.sign_key`; may forward records of any non-revoked node). Request: `{1 Version, 2 NetworkID, 3 Records []StateRecord (1..32)}`. Response: `{1 Version, 2 ServerTime uint64, 3 Results []StateRecordResult}` where each result has `{1 RecordHash, 2 Status (1 accepted | 2 duplicate | 3 rejected), 3 Reason (opt), 4 AcceptedEpoch (opt), 5 AcceptedSeq (opt)}`.
  - `POST /v1/state/query` (`QueryState`): callers are **admin** (`meshctl`, admin backend) and **peer authority** (mTLS). Request: `{1 Version, 2 NetworkID, 3 KeyPrefix (opt), 4 OriginID (opt), 5 SinceReceivedAt (opt), 6 Cursor (opt), 7 Limit (opt, cap 256)}`. Response: `{1 Version, 2 Records []StateRecord, 3 NextCursor (opt)}` returning original signed bytes so callers verify signatures end-to-end.
- **Mutual authentication:** Reuses existing TLS 1.3 Ed25519 mTLS in both directions (`server/authority/server.go:255-261`, `server/node/daemon.go:477-496`), verifying peer SPKI against pinned authority keys and active oplog `Node.sign_key`.
- **Replay protection & freshness:** Verified per `(OriginID, Epoch, Key)`:
  - `Seq > stored_seq` → `accepted`;
  - `Seq == stored_seq` and `record_hash == stored_hash` → `duplicate` (idempotent);
  - `Seq <= stored_seq` with different hash → `rejected` (`stale_seq`);
  - `ObservedAt > authority_now + 600` → `rejected` (`clock_skew`);
  - `ObservedAt + TTLSec <= authority_now` → `rejected` (`expired`).
  Past timestamps within TTL are accepted so store-and-forward survives long partitions.
- **Size & rate limits:** Request body ≤ `64 KiB` (`413`), ≤ `32` records/batch, `Value` ≤ `16 KiB`, response ≤ `8 KiB` (`SubmitState`) / `1 MiB` (`QueryState`), timeout `15 s`. Token buckets: `180 req/h` (burst `10`) per `node_id` on `SubmitState` (one health report a minute uses 60 of them); `300 req/min` (burst `30`) for peer authorities; `60 req/min` for `QueryState` (`429 rate_limited` + `Retry-After`).
- **Retry, jitter & store-and-forward bounds:** Node retries failed pushes with exponential backoff (`15 s` base, `2×`, max `15 min`, jitter `±25%`, matching `server/node/daemon.go:200-209`). Local queue is capped at `256` records / `512 KiB`, coalesced by `(Epoch, Key)` keeping highest `Seq`, persisted atomically (`0600`). When full, expired records drop first, then oldest `node/health`, preserving closed-period `SeatUsage`.
- **Several authorities & merge:** Node tries configured authorities in order (sticky to last healthy, rotating on network/`5xx`/`429` error) and stops at the first authority accepting the batch. During `peerSyncLoop` (`server/authority/sync.go:25-97`), authorities exchange new records via `QueryState(SinceReceivedAt)` or push via `SubmitState`. Merge is a pure join-semilattice per `(OriginID, Epoch, Key)` picking highest `(Seq, record_hash)` — associative, commutative, idempotent — so all authorities converge identically regardless of which authority the node reached.

## 5. Billing-Period Start in `NodeExtOutbound`

Extend `NodeExtOutbound` (`spec/extsub/README.md:208-221`, `v0-draft`) with one optional field copied from `Resource.period` (`spec/oplog/README.md:172, 393-396`):

```go
// Field 11 in NodeExtOutbound (opt): billing period spec (identical wire layout to oplog.Period).
Period *Period // 11, opt: {1 Anchor uint64, 2 Unit uint8 (1 calendar_month | 2 days | 3 rolling), 3 Days uint32}
```

Carrying the `Period` rule (~15 B) instead of a single precomputed `PeriodStart` timestamp lets a gateway roll over periods deterministically even while disconnected from authorities.
- **Default for old/unset records:** When field `11` is absent (old bundles or resources without `Resource.period`), default to UTC calendar month anchored on day 1 `00:00:00 UTC` (`Unit = 1, Anchor = 0`).
- **Month-length rules (UTC only, no DST):** For `Unit = 1`, let `d = day(Anchor)` (`1..31`) and `tod = Anchor % 86400`. In any `(year, month)`, the boundary day clamps to `min(d, daysInMonth(year, month))` at `tod` UTC (e.g., Jan 31 → Feb 28/29 → Mar 31; never skips February). `PeriodStart(now)` is the greatest boundary `<= now`. For `Unit = 2` (`days`), `L = Days * 86400` and `PeriodStart = Anchor + floor((now - Anchor) / L) * L`. For `Unit = 3` (`rolling`), nodes emit daily UTC buckets (`floor(now / 86400) * 86400`) and authorities sum the trailing `Days` buckets.
- **Clock skew:** Nodes estimate `offset = ServerTime - local_now` from `SubmitStateResponse.ServerTime` / `Health.TimeHLC`. If `|offset| <= 120 s` (matching `CONTROL_PLANE.md:309`), use local UTC; if `|offset| > 120 s`, raise a health warning and compute `PeriodStart` using `local_now + offset`. Closed-period finals arriving within `T_end + 1 h` (`CONTROL_PLANE.md:604`) are folded into that period.

## 6. Threat Model and Privacy

- **Compromised node inflating usage:** Could prematurely push a shared resource into `paced`/`reserve`. Mitigation: authorities cross-check gateway totals against `ExternalSubSnapshot` (`QuotaUpload+QuotaDownload`); untrusted nodes (`trust_level < trusted`) only affect local limits (`CONTROL_PLANE.md:606`); `sum_gateways > 1.2 * provider_delta` raises an operator alert; revoke via `Revoke(node)`.
- **Compromised node hiding usage:** `core/quota.Pace` uses `U = max(provider_used, sum_gateways)` (`spec/proto/authority/README.md:761`), so provider counters still cap spend; persistent shortfall (`< 0.8 * provider_delta`) triggers `attribution_unreliable`.
- **Reporting for an unheld seat:** Authority verifies `oplog.SeatProjection` (`core/oplog/seats.go`): a `usage/res/<id>/<period>/<seat>` record is accepted only if `OriginID` held `(resource, seat)` at some point during that period (active or released within the period); otherwise rejected (`403 forbidden`) and logged as an anomaly.
- **Flooding / epoch spam:** Bounded by per-`node_id` rate limit (`180 req/h`), `64 KiB` batch cap, max `8` epochs per `(OriginID, Key)` per period, and max `512` live keys per `OriginID`.
- **Compromised authority:** Cannot forge `StateRecord`s (lacks node `Node.sign_key`). Can withhold/delay reports; mitigated by multi-authority comparison in `meshctl` and remediated by `RemoveKey(issuer, full) + Revoke(node) + RotateSecret(g+1)` (`spec/proto/authority/README.md:615-635`).
- **Network observer / traffic analysis:** Reports travel over the overlay / data-plane tunnel (no dedicated public port, `spec/proto/authority/README.md:107-115`) with jittered `15 min` usage / `60 s` health intervals to prevent synchronized fleet beacons; Ed25519 certs stay behind the overlay.
- **Privacy (must NEVER be reported):** Destination IPs, domains, URLs, SNIs, DNS queries, client source IPs/ports, or raw `user_id`/names/contacts (`docs/ARCHITECTURE.md:83`, `CONTROL_PLANE.md:572`). Only aggregate per-seat / `uid_N` byte totals and coarse node health counts are reported, so seizing a node or authority never yields a browsing or client-IP log.

## 7. Bounded Storage and Retention on the Authority

Authorities persist verified `StateRecord`s in SQLite `state_records(origin_id, epoch, key, seq, observed_at, received_at, expires_at, raw_cbor)` (or bounded `FileStore` until SQLite lands, `CONTROL_PLANE.md:691`):
- **Quotas:** ≤ `512` active keys per `OriginID`, ≤ `8` epochs per `(OriginID, Key)` for cumulative usage (≤ `1` for replace keys), ≤ `16 KiB`/value → ≤ `8 MiB` worst-case per node; global cap `64 MiB` evicting expired then oldest health records.
- **Retention:** `node/health` TTL `15 min`, pruned `24 h` after expiry (keeps offline nodes visible in admin UI); `usage/res/*` retained `180 days` (`spec/proto/authority/README.md:779`), then purged; revoked nodes' non-usage records pruned after `30 days`.

## 8. Implementation Plan

Following "spec and vectors first, in separate commits" (`AGENTS.md` §4–5):
1. **Spec update (`spec/`):** Add `StateRecord`, `NodeHealth`, `SubmitState`, `QueryState` to `spec/proto/authority/README.md`, field `11 Period` to `spec/extsub/README.md`, and an entry in `spec/CHANGELOG.md`. *Accept:* spec review pass, no code changes.
2. **Test vectors (`spec/`):** Separate commit regenerating `spec/vectors/authority/` (`state_record.json`) and `spec/vectors/extsub/` (`encoding.json`, `period.json` covering Jan 31→Feb 28/29, fixed days, rolling, defaults). *Accept:* `gen_reference.py --check` and `read_reference.py` pass.
3. **Core primitives (`core/extsub`, `core/sync`):** Implement `StateRecord` encode/decode/ZIP-215 sign/verify, `NodeHealth`, pure `PeriodStart(period, now)`, wire types, and semilattice state store. *Tests:* spec vector tests, property tests (idempotence/commutativity/epoch-sum), deterministic sim (`core/sim`). *Accept:* `make test-core` green.
4. **Bundle compiler (`core/compile`):** Copy `Resource.period` into `NodeExtOutbound.Period` in `core/compile/gateway.go`. *Tests:* `core/compile/gateway_test.go` golden/unit tests. *Accept:* old/new decode vectors and compile tests pass.
5. **Authority server & peer sync (`server/authority`):** Add `POST /v1/state`, `POST /v1/state/query`, mTLS + seat-holder validation, rate limits, bounded retention, and peer state sync in `sync.go`. *Tests:* `server/authority/state_test.go` (multi-authority failover + convergence, replay, unheld seat rejection). *Accept:* `go test ./authority/...` green.
6. **Node publisher & `meshd` wiring (`server/usage`, `server/node`, `server/cmd/meshd`):** Implement `usage.Publisher` with retry/jitter/bounded queue, wire `usage.Collector` and `node/health` reporter in `meshd run`, compute `PeriodStart` from `NodeExtOutbound.Period`. *Tests:* `server/usage`, `server/node` (restart, lost state file, offline rollover). *Accept:* `go test ./usage/... ./node/...` green.
7. **Admin CLI visibility (`core/internal/meshctl`):** Fetch `usage/res/*` and `node/health` via `POST /v1/state/query` in `meshctl res status` and `meshctl status`. *Tests:* `core/internal/meshctl/res_test.go`. *Accept:* `meshctl res status` displays verified per-seat usage and period.

## 9. Open Questions for the Project Lead

1. **Push to one authority or all configured authorities?**
   *Recommendation:* Push to **one reachable authority** and rely on authority-to-authority sync (~10 s). Pushing to all authorities multiplies node traffic and code without stronger durability; the only trade-off is a ~10–30 s visibility lag if an admin queries a different authority right after a push.
2. **Per-inbound breakdown in `node/health` or only a single total session count?**
   *Recommendation:* Include **per-inbound active flag and session count** (`Inbounds[]`, field 8). Without it, the admin panel cannot tell whether Reality works while Hysteria2 is down; it adds ~200 B and exposes no user data.
3. **Overlap with draft `POST /v1/telemetry` (`SenderKind = 2`, node)?**
   *Recommendation:* Route **all signed node reports** (usage, health, `mon/*`) through `POST /v1/state` and limit `POST /v1/telemetry` to untrusted client devices (`SenderKind = 1`). Keeps one node-reporting path to maintain; requires trimming `SenderKind = 2` from draft `spec/proto/authority/README.md` §10 before vectors freeze.
4. **Default billing period when `Resource.period` is omitted?**
   *Recommendation:* **UTC calendar month starting day 1 at 00:00 UTC.** Matches most subscription providers and needs no backfill ops on existing resources; consequence: resources whose provider resets mid-month must set `Resource.period` explicitly for exact alignment.
