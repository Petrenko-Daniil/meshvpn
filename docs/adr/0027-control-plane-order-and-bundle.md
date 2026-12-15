# ADR-0027: Staged Control-Plane Delivery and Channel-Independent `NetworkBundle`

**Status:** accepted · 2026-12-12 · Supplements [ADR-0003](0003-control-plane-crdt.md) · Spec: [CONTROL_PLANE.md](../CONTROL_PLANE.md), [CLIENT.md](../CLIENT.md) §10, `spec/bundle/README.md` · Vectors: `spec/vectors/bundle/*`

## Context

Implementing full multi-admin CRDT sync, `AnchorLog` compaction, and device enrollment before shipping working nodes and clients delays end-to-end validation, while restricting control-plane delivery to in-tunnel sync creates a bootstrap deadlock when all known entry nodes are blocked.

## Decision

1. **Final wire format from day one, staged capabilities:**
   - **Initial stage:** final `Op` schema ([CONTROL_PLANE.md](../CONTROL_PLANE.md) §4.3) with single owner author (`Seq`, `PrevByAuthor`, `TrustHead`, HLC populated); LWW `(HLC, Author, hash)` + monotonic `Revoke` (order-independent digest property-tested); chain `Genesis` + `AddKey` + `RemoveKey(forward)`; direct `meshctl device add` provisioning; state delivered via `NetworkBundle`.
   - **Later stages (no wire-format break):** multi-admin, `service` keys, authority-authored `devices:enroll`/`Invite`/`DeviceEnroll`, key incarnations/equivocation alerts, deferred future ops, live recovery quorum, `full` revocation + `Reassert` + cascade, incremental multi-authority sync ([ADR-0031](0031-authority-sync-v1.md)), checkpoints/`AnchorLog`/compaction.
2. **Channel-independent `NetworkBundle`:** Signed bundle carrying trust-chain AUMs, log operations, filtered edge snapshots (omitting non-entry public addresses/transports for devices), and sealed device credentials ([ADR-0020](0020-sealed-box-format.md), `purpose = "device-creds"`). Deliverable over tunnels, node caches, CDN/static mirrors, files, or QR codes; recipients verify signatures and permissions locally.
3. **Signed `ClientView`:** Issued and signed by a key holding `bundle:issue` (owner key initially, authority later), because per-bucket device log slices omit nodes in other buckets. Devices verify signature, `bundle:issue` permission, validity window, and trust chain.
4. **Rollback protection:** Rejects bundles with older/diverged chain heads (`stale_chain`, `chain_diverged`) or stale `seq` (`rollback`, `duplicate`, `seq_conflict`; superseded by operation vectors under multi-issuer sync). `not_after` blocks importing expired bundles without discarding an already-installed bundle.

## Consequences

Preserves [ADR-0003](0003-control-plane-crdt.md) security properties from v1 while solving bootstrap under total entry blocking; bundle format remains `spec` v0-draft until the v1 freeze.
