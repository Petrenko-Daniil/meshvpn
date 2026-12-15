# ADR-0018: Pinning AmneziaWG Tunnel Addresses in the Operation Log

**Status:** accepted (extended by [ADR-0030](0030-device-slots.md)) · 2026-12-12 · Updates [CONTROL_PLANE.md](../CONTROL_PLANE.md) §5.1a · Vectors: `spec/vectors/creds/awg_address.json`, `awg_pinned.json`

## Context

Computing AWG peer IPv4 addresses dynamically from the sorted active peer set caused peer displacement on additions, address shifts when unrelated peers were revoked, and subscription-vs-node mismatches during CRDT partitions.

## Decision

1. **Log-pinned IPv4 leases:** When granting AWG access, the log author pins the peer's IPv4 lease (`awg_addr`, formalized as `AwgLease` with `awg:lease` permission in [ADR-0030](0030-device-slots.md)). Nodes never allocate or reassign addresses locally; peers without a lease are not installed.
2. **Candidate selection:** Compute `h4(k)` per §5.1a / [ADR-0030](0030-device-slots.md) and select the first `k` that is unreserved and unused in the author's view.
3. **Per-peer merge and release:** Operations for the same peer merge via LWW `(HLC, Author, hash(op))`; tombstoning releases the address.
4. **IPv4 collision resolution:** On concurrent partitioned leases for the same IPv4, the peer with the **smaller `(HLC, hash(op))`** wins. The loser is not installed (raising an alert in `meshctl explain`) until assigned a new lease operation or until the winner releases the address.
5. **No cascade on removal:** Removing any peer never changes other peers' addresses.
6. **Computed IPv6:** First `k` with unreserved 64-bit IID `h6(k)` (collision probability `≈ n² / 2^65`); on collision, lower `(HLC, hash(op))` keeps IPv6 while the other runs without IPv6 and alerts.
7. **Node overlay vs client pools:** Node overlay addresses use per-author subranges to avoid collisions by construction; client AWG addresses follow the lease rules above.

## Consequences

After CRDT convergence, subscriptions and nodes agree on every peer IP. Unleased or conflicting peers are surfaced via alerts until resolved; wire format changes before the v1 freeze follow `spec` v0-draft rules (separate vector commit + `spec/CHANGELOG.md`).
