# ADR-0004: Secret Hierarchy, Pseudonymous `uid_N`, and Event-Driven Rotation

**Status:** accepted · 2026-12-11 (updated by [ADR-0029](0029-meshbox-engine.md), [ADR-0030](0030-device-slots.md)) · Spec: [CONTROL_PLANE.md](../CONTROL_PLANE.md) §4.8, §5, §7.5

## Context

Deriving credentials directly from `user_id`, placing a shared `net_secret` on every authority, and enforcing short timer-based rotation windows leak user identities, expose future epochs upon single-authority compromise, and disconnect users whose subscription URLs are blocked.

## Decision

- **Pseudonymous credentials:** `uid_N = HMAC(pseudo_secret, "uid" ‖ node_id ‖ user_id)[:16]`. Nodes see only `uid_N` (extended with device slots `d`, `c_d` in [ADR-0030](0030-device-slots.md)), never `user_id`.
- **Secret hierarchy:** `master_secret` remains offline with the admin → `cred_secret[g]`, `pseudo_secret`, and `sub_secret[g]` reside on authorities → `K_N[g]` is sealed to each node. Only the admin can issue generation `g+1`.
- **Rotation:** Event-driven (`User.cred_gen`) by default. Optional timer rotation (`≥ 24 h`, soft grace `72 h` default) applies per plan; AmneziaWG does not rotate on timers.
- **`PinnedCredential`:** Supports imported or static external credentials outside the derivation hierarchy.
- **Multi-path subscription delivery:** Via tunnel, entry cache, CDN/mirror, or migration URLs.
- **Authority count and placement:** Configurable (`N ≥ 1`, typically 2–3 across jurisdictions). Placing an authority on a public entry node is permitted, though `meshctl doctor` emits a blast-radius warning (per [ADR-0029](0029-meshbox-engine.md)).
- **Accepted trade-off:** Authorities know client AWG private keys; SS-2022 credentials act as encryption keys without PFS, carrying higher impact on leak than VLESS.

## Consequences

Compromise blast radius is strictly bounded and test-verified (`node` never learns `user_id`; an authority without `master_secret` cannot derive generation `g+1`). Shared `net_secret`, fixed N-epoch pre-generation, and mandatory monthly secret epochs are rejected.
