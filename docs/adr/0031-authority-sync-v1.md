# ADR-0031: Authority Wire Contract and Synchronization v1

**Status:** accepted · 2026-12-15 · Supplements [ADR-0003](0003-control-plane-crdt.md), [ADR-0004](0004-secrets-and-credentials.md), [ADR-0027](0027-control-plane-order-and-bundle.md) · Spec: [`spec/proto/authority/README.md`](../../spec/proto/authority/README.md)

## Context

[CONTROL_PLANE.md](../CONTROL_PLANE.md) §8–9 sketched gRPC authority sync without exact wire encodings, authentication rules, convergence guarantees, or abuse limits. Introducing `google.golang.org/grpc` solely for six RPCs conflicts with standard-library minimalism and complicates serving standard HTTPS subscription GETs and CDN-fronted mirrors alongside control-plane calls across `N ≥ 1` configurable authorities.

## Decision

1. **Transport & authentication:**
   - **Unified HTTPS (HTTP/1.1 & HTTP/2 over TLS 1.3)** using Go's `net/http` + `crypto/tls` (no external gRPC dependency). Works natively over tunnels, reverse proxies, and CDNs.
   - **Server auth:** Control-plane listeners present TLS 1.3 with a self-signed X.509 cert whose SPKI matches the authority's `Node.sign_key` (Ed25519) or pinned bootstrap key/`node_id`. Public subscription/mirror edges behind CDNs may use WebPKI TLS (bundle integrity remains end-to-end signed).
   - **Client auth:** Mutual TLS 1.3 (mTLS) with Ed25519 keys from the trust chain or log for `admin` (`root`/`admin`/`service`), `peer authority` (`Node.sign_key` with `"authority"` role, unrevoked), and `node` (`Node.sign_key`, unrevoked), verified during TLS handshake before CBOR parsing. Capability tokens from `sub_secret[g]` (HMAC-SHA256 with `L("bundle-token")` and `L("sub-token")`) authenticate `device` (`GetBundle`) and third-party clients (`GetSubscription`) without exposing `user_id`/`device_id`, immediately invalidating on `Device` revocation or `User` suspension while surviving `User.cred_gen` rotation.
2. **Encoding:** Canonical CBOR per [ADR-0016](0016-canonical-cbor-rules.md) (`Content-Type: application/cbor`, integer field keys, `Version = 1` in field 1), rejecting non-canonical input and preserving/ignoring unknown fields.
3. **`/v1/` endpoints:**
   - `POST /v1/ops` (`SubmitOp`; `admin`, `peer authority`): validates and stores signed `Op` (+ optional topological `AUM`s, staged and committed atomically with the op); idempotent by `op_hash` (`accepted` | `duplicate` | `rejected` | `stored`).
   - `POST /v1/sync/digest` (`SyncDigest`; `peer authority`, `admin`): returns `chain_head`, `chain_tree_digest`, `ops_digest`, `op_count` across four modes (`summary` with `AuthorFrontier`, `buckets` across 256 `op_hash[0]` prefixes, paginated `hashes`, `chain` `(aum_hash, sigs_hash)` list).
   - `POST /v1/sync/ops` (`SyncOps`; `peer authority`, `admin`): fetches missing topological AUMs and ops by `op_ids` or `(author, after_seq)` ranges, bounded by `max_ops` and `max_bytes`.
   - `POST /v1/bundle` (`GetBundle`; `node` mTLS for own `node_id`, `device` `bundle_token`, `admin` mTLS): conditional fetch (`known_seq`, `known_bundle_hash`, `known_chain_head`, `known_ops_digest`, `known_op_count`) → `ok` | `not_modified` | `stale` (enforcing monotonic `Seq ≥ known_seq + 1` or returning `stale` if behind).
   - `GET /v1/sub/{token}?format=...` (`GetSubscription`; `anonymous-with-token`): generates `links`, `xray`, `singbox`, `clash`, `awg` via `core/compile`.
   - `GET /v1/health` (`Health`): anonymous callers get only `ok`; mTLS-authenticated callers also get `network_id`, `authority_id`, `time_hlc`, `chain_head`, `ops_digest`, `proto_min..proto_max`. Unsigned, so liveness and clock skew only.
4. **Storage rule:** `SubmitOp` and sync store an op copy iff it decodes, its hashed integers are `< 2^63`, it belongs to the network, and its author pair verifies under a key declared in any known AUM. Everything else (`future`, `missing_deps`, `not_authorized`, …) is deferred evaluation, never a reason to drop. Copies are normalized to the author pair (at most 4 per op), and `ops_digest` / `bucket_hash` cover `(op_hash, copies_hash)`. Copies failing the rule go to a negative cache.
5. **Issuer keys:** each authority signs bundles and `AwgLease` re-leases with its own chain key (`service`, weight 0, scopes exactly `awg:lease` and `bundle:issue`, admitted by root), separate from its TLS identity `Node.sign_key`; revoked by `RemoveKey` together with `Revoke(node)`.
6. **Placement on a public entry:** the control-plane listener binds only to the overlay address or loopback (reached through the tunnel).
7. **Sync order & convergence:** Sync trust chain (`mode=chain`) before operations (`summary` → on gap/mismatch, 256 `buckets` → `hashes` → `SyncOps`). Across any `N ≥ 1` authorities once connectivity recovers, all authorities converge to identical `{aum_hash, normalized_sigs}` and `{op_hash}` sets (`chain_tree_digest`, `ChainHead`, `ops_digest`, `state_digest`). Remaining authorities continue serving ops, bundles, and subscriptions during partial outages.
8. **Threat model & limits:** Authorities cannot forge AUMs/ops or read `master_secret` ([ADR-0004](0004-secrets-and-credentials.md)); with the issuer key a compromised authority can under-serve or miscompile bundles and disturb AWG leases, and on an entry node it also exposes every entry address. Withholding/rollback is mitigated by client/node anti-rollback checks (`ChainHead`, `Seq`) and by comparing signed bundles from `≥ 2` authorities (not `Health`). A caller whose head is on a losing fork branch is served the winning branch, not `stale`. Spec enforces request limits (`4–256 KiB`), response caps (`4 MiB` `SyncOps`, `8 MiB` `GetBundle`), per-identity/IP token-bucket rate limits, and CBOR `ErrorResponse`.

## Consequences

Provides a single frozen HTTPS/CBOR wire contract across `core/sync`, `core/compile`, `meshctl`, `meshd`, and `meshvpn` with standard-library TLS and reference vectors in `spec/vectors/authority/`.
