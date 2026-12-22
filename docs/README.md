# MeshVPN Documentation

Index of public architecture documents and protocol specifications.

## Specifications

| Document | Scope |
|---|---|
| [ARCHITECTURE.md](ARCHITECTURE.md) | System overview, component boundaries, contracts (C1–C11), module layout, verification layers |
| [CONTROL_PLANE.md](CONTROL_PLANE.md) | Trust model, authority chain, CRDT oplog, credential derivation, subscriptions, sync protocol |
| [ROUTING.md](ROUTING.md) | Metrics, network telemetry, path selection, routing plans, failover |
| [CLIENT.md](CLIENT.md) | Native client architecture, embedded `meshbox` engine, readiness model, multi-hop paths, kill switch |
| [ENGINE.md](ENGINE.md) | Data-plane engine (`meshbox`), build profiles, protocol matrix, Xray conformance bridge |
| [DIST.md](DIST.md) | Packaging per-platform release archives and `SHA256SUMS` via `make dist` |
| [PILOT.md](PILOT.md) | Short tester checklist for the Linux client and server pilot |

## Architecture Decision Records

| Document | Scope |
|---|---|
| [adr/README.md](adr/README.md) | Accepted ADRs (authoritative source of truth when specifications diverge) |
