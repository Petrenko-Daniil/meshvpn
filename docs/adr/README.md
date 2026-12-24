# Architecture Decision Records

An ADR records a single architectural decision: its context, chosen design, and consequences.

- **Authoritative source:** If any specification contradicts an accepted ADR, the accepted ADR takes precedence.
- **Immutable history:** Decisions change only by introducing a new ADR (`supersedes ADR-NNNN`); the replaced ADR becomes a short stub pointing to its replacement.
- **Statuses:** `accepted` · `proposed` (awaiting project lead review) · `draft` (pending calibration or final selection) · `superseded by ADR-NNNN`.

| # | Decision | Status |
|---|---|---|
| [0001](0001-decision-records.md) | Record architectural decisions in ADRs and document hierarchy | accepted |
| [0002](0002-verification-first.md) | Verification-first architecture (vectors, property tests, simulation, lab, matrix) | accepted |
| [0003](0003-control-plane-crdt.md) | Signed log and leaderless CRDT control plane from v1 | accepted |
| [0004](0004-secrets-and-credentials.md) | Secret hierarchy, pseudonymous `uid_N`, and event-driven rotation | accepted (updated by ADR-0029, ADR-0030) |
| [0005](0005-server-data-plane.md) | Server data plane via Xray + AWG `EngineDriver` | **superseded** by [ADR-0029](0029-meshbox-engine.md) |
| [0006](0006-client-engine.md) | Client engine based on `sing-box-lx` fork and single `gomobile` AAR | **superseded** by [ADR-0023](0023-client-engine-embedded.md) |
| [0007](0007-admin-interfaces.md) | Admin interfaces: CLI and local UI first, web admin later | accepted |
| [0008](0008-router-fast-path.md) | MT7621 router fast path: kernel AWG and direct bypass | accepted |
| [0009](0009-routing-staging.md) | Staged routing rollout: manual templates to data-driven planner | accepted (supplemented by ADR-0028) |
| [0010](0010-repo-and-stack.md) | Technology stack: Go, canonical CBOR, protobuf, and SQLite | accepted (layout superseded by ADR-0013) |
| [0011](0011-opsec-and-publication.md) | Repository OPSEC: secrets and addresses excluded from git | accepted |
| [0012](0012-license.md) | Licensing (`GPL-3.0-or-later` binaries; `core/` selection pending) | draft |
| [0013](0013-repository-topology.md) | Multi-repository public topology with unified local workspace | accepted (updated by ADR-0029) |
| [0014](0014-platform-priorities.md) | Platform priorities: Linux and Windows first, Android later, OpenWrt separate | accepted |
| [0015](0015-xray-session-revocation.md) | Xray live session revocation via netlink `SOCK_DESTROY` | **superseded** by [ADR-0029](0029-meshbox-engine.md) |
| [0016](0016-canonical-cbor-rules.md) | Canonical CBOR rules for signed records | accepted |
| [0017](0017-key-admission-and-signature-free-identity.md) | Ed25519 key admission and signature-independent record identity | accepted |
| [0018](0018-awg-address-pinning.md) | Pinning AmneziaWG tunnel addresses in the operation log | accepted (extended by ADR-0030) |
| [0019](0019-node-id-and-server-psk.md) | `node_id` derivation and server-side protocol keys (SS-2022 iPSK, AWG PSK) | accepted |
| [0020](0020-sealed-box-format.md) | Sealed box v2 format with context-bound AAD | accepted |
| [0021](0021-aum-wire-format.md) | AUM wire format: `key_id`, domain-separated signing, `chain:*` weight | accepted (`spec` v0-draft) |
| [0022](0022-path-engine.md) | Path engine: topology-aware per-connection path selection | draft |
| [0023](0023-client-engine-embedded.md) | Embedded client engine (`meshbox`) | accepted (updated by ADR-0029) |
| [0024](0024-readiness-model.md) | Continuous path readiness model | draft |
| 0025 | *Reserved:* multi-hop paths, logical addressing, and address roles | — |
| 0026 | *Reserved:* inter-node edge snapshots | — |
| [0027](0027-control-plane-order-and-bundle.md) | Staged control-plane delivery and channel-independent `NetworkBundle` | accepted |
| [0028](0028-r0-client.md) | R0-client: autonomous client-side path selection | accepted |
| [0029](0029-meshbox-engine.md) | Unified `meshbox` engine for client and server | accepted |
| [0030](0030-device-slots.md) | Per-device credential slots, AWG leases, node transport keys, `K_N[g]`, `probe-sink` | accepted |
| [0031](0031-authority-sync-v1.md) | Authority wire contract and synchronization v1 | accepted |
| [0032](0032-external-subscriptions.md) | Resources, seats and external subscriptions | accepted |
| [0033](0033-policy-groups-quotas.md) | Groups, resource policies and quota pacing | accepted |
| [0034](0034-admin-product-and-extensions.md) | Admin product and extension model | proposed |
| [0035](0035-awg-in-default-builds.md) | AmneziaWG in the default desktop client and server builds | accepted |
| [0036](0036-sealed-device-view-and-pop.md) | Sealed device view (`device-view`) and `GetBundle` proof of possession | accepted |
| [0037](0037-admin-stack-laravel-for-go.md) | Admin backend on Laravel for Go; Vue web admin (supersedes stack parts of ADR-0034) | proposed |
| [0038](0038-node-to-authority-reports.md) | Node-to-authority authenticated reports (`StateRecord`, `POST /v1/state`, billing period) | proposed |
| [0039](0039-local-agent-api.md) | Local agent IPC API (Unix socket / named pipe) | accepted |
| [0040](0040-central-routing-rules.md) | Central routing rules with ordered action chains | proposed |
| [0041](0041-web-server-restricted-signing-key.md) | Restricted signing key held by the web server (no delegation) | proposed |
| [0042](0042-authority-list-in-bundle.md) | Signed authority list delivered in the bundle | accepted |
| [0043](0043-authority-api-secret-base-path.md) | Authority API under a secret base path | accepted |
| [0044](0044-field-test-full-traffic-mode.md) | Full-traffic mode of the field-test agent: privileges, consent, bounds | proposed |
| [0045](0045-root-key-recovery-quorum.md) | Root key recovery quorum: 3 recovery keys, any 2 sufficient to rotate root | proposed |
