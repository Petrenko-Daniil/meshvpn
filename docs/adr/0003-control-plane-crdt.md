# ADR-0003: Signed Log and Leaderless CRDT Control Plane from v1

**Status:** accepted · 2026-12-11 · Spec: [CONTROL_PLANE.md](../CONTROL_PLANE.md)

## Context

The network must remain operational as long as at least one authority node is alive, without quorum requirements, and a compromised server must not be able to alter network policy. Starting with a centralized single-sequencer model would prevent offline/partitioned writes and require a disruptive protocol migration later.

## Decision

Implement the full CRDT control plane from v1:
- **Trust chain** (Tailnet Lock model): `root`, recovery quorum, `admin`, and `service` keys with weights, deterministic fork resolution, and `forward`/`full` revocation.
- **Leaderless CRDT operation log:** Writable in any partition and merged deterministically.
- **Complexity-reducing invariants** (preserving full semantics):
  - Only chain keys and authority nodes author log operations; nodes and devices report via a state channel.
  - Security sets use whole-value LWW; convenience sets use LWW-map (no OR-set).
  - `full` revocation recovers via a single `Reassert` operation with deterministic cascade rules.
  - Compaction runs only via root-anchored checkpoints (`AnchorLog`), yielding identical history on all nodes.
  - Future-dated operations are applied deferred without advancing node HLC.
  - Key incarnations prevent false alarms after backup restores; node certificates do not expire (revocation-only).
- **Staged features (wire format reserved, implementation deferred):** Web admin with `session` keys and WebAuthn (ADR-0007), and AUM compaction.

## Consequences

Control-plane complexity lands upfront and is gated by [ADR-0002](0002-verification-first.md) (reference vectors, property tests, and partitioned simulation) plus operator diagnostics (`meshctl explain`, `meshctl recover`, digest comparison). Raft/etcd/BFT (quorum-dependent), single-sequencer replication, local heuristic compaction, and per-item `Endorse` are rejected.
