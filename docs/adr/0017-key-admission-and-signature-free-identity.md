# ADR-0017: Ed25519 Key Admission and Signature-Independent Record Identity

**Status:** accepted · 2026-12-12 · Spec: [CONTROL_PLANE.md](../CONTROL_PLANE.md) §2, §3.5, §4.3 · Vectors: `spec/vectors/crypto/key_admission.json`, `signature_identity.json`

## Context

Signature verification uses ZIP-215 (`ed25519consensus`) for cross-implementation consensus, but ZIP-215 permits small-order public keys, non-canonical encodings (`y ≥ p`, `-0`), and malleable/non-canonical `R` in signatures. Without stricter key admission and signature-free hashing, attackers could forge signatures, bypass duplicate-key checks, or split record identities.

## Decision

1. **Key admission (`core/crypto.ValidatePublicKey`):** Every Ed25519 key declared in `KeyDef.Public`, node certificates, or certified roles must pass checks in strict deterministic order (returning the first failing error):
   - `0`: length == 32 bytes (`bad_length`)
   - `1`: decodes to an edwards25519 curve point per RFC 8032 §5.1.3 accepting ZIP-215 non-canonical encodings (`not_on_curve`)
   - `2`: canonical encoding (`y < p`, no `-0`: re-encoding equals input bytes) (`non_canonical`)
   - `3`: not small-order (`[8]P ≠ 0`; mixed-order points are accepted) (`small_order`)
   Records declaring an invalid key are rejected in full. Signature verification itself remains pure ZIP-215.
2. **Signature-independent identity:** `hash(record)` = `BLAKE2b-256` of canonical CBOR **excluding field 23 (`signatures`)**. Deduplication, `Prev`/`PrevByAuthor`/`Deps`, tie-break `(HLC, Author, hash(op))`, fork resolution, state digests, and `network_id = hash(genesis)` all use this hash.
3. **Signature normalization:** On ingest, drop invalid ZIP-215 signatures, keep at most one signature per `KeyID` (lowest 64-byte lexicographical signature on ties), and sort by `KeyID` bytewise. Signer weight uses the normalized set; merging additional signatures for the same record re-normalizes without altering identity.

## Consequences

`core/chain` and `core/oplog` enforce `ValidatePublicKey` on every declared key; ZIP-215 malleability and multi-signature collection cannot cause identity splits or digest divergence.
