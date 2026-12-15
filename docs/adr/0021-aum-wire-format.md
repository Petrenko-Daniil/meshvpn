# ADR-0021: AUM Wire Format: `key_id`, Domain-Separated Signing Message, and `chain:*` Weight

**Status:** accepted (spec v0-draft) · 2026-12-12 · Updates [ADR-0017](0017-key-admission-and-signature-free-identity.md), [CONTROL_PLANE.md](../CONTROL_PLANE.md) §2, §3.4–3.7 · Vectors: `spec/vectors/chain/*.json`

## Context

[ADR-0017](0017-key-admission-and-signature-free-identity.md) left `KeyID` and field 23 encoding illustrative and signed the bare record hash. Implementing `core/chain` requires exact wire encodings, domain separation when the same key signs different record types, and strict chain-threshold accounting.

## Decision

1. **`key_id`:** `BLAKE2b-256(L("key-id") ‖ u64(type) ‖ lp(public))` (32 bytes for all key types, including reserved WebAuthn ES256; including `type` prevents cross-type collisions).
2. **Field 23 (`signatures`):** Array of `[key_id (32 B), sig (64 B)]`, normalized per [ADR-0017](0017-key-admission-and-signature-free-identity.md). Pairs with unknown `key_id` or wrong signature length are dropped during normalization rather than rejecting the record.
3. **AUM signing message:** `L("aum") ‖ aum_hash` (48 bytes). Record identity remains `aum_hash = BLAKE2b-256(CBOR without field 23)`, preserving `network_id = hash(genesis)`. Other record types define their own domain labels (`L("op")`, etc.).
4. **Chain threshold & weight:** Signature weight and threshold checks count only keys holding `chain:*` permission. Removing a key must keep active `chain:*` weight `≥` threshold (`unmanageable` otherwise).
5. **Chain revocation:** Both `forward` and `full` deactivate the key; revoked `key_id`s cannot be re-added; `forward` can escalate to `full` via a subsequent `RemoveKey`. Log signer validity uses `signer_status(head, trust_head, key_id)`.
6. **Genesis & updates:** `Genesis` declares exactly one `root` key and chain parameters; recovery keys follow in subsequent AUMs. `UpdateKey` replaces weight and permissions only (key rotation requires `AddKey` + `RemoveKey`).

## Consequences

`core/chain` implements §3.4–3.7 against `spec/vectors/chain/`. Format remains `spec` v0-draft until the v1 freeze (changed via separate vector regeneration and `spec/CHANGELOG.md`); `crypto/signature_identity.json` remains illustrative.
