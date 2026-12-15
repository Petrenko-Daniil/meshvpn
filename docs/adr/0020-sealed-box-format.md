# ADR-0020: Sealed Box v2 Format with Context-Bound AAD

**Status:** accepted · 2026-12-12 · Vectors: `spec/vectors/sealedbox/sealedbox.json`, `spec/vectors/bundle/*`

## Context

Sealed boxes v1 used XChaCha20-Poly1305 with empty AAD (`aad = nil`), allowing ciphertext addressed to an X25519 key to be transplanted across purposes, networks, or key generations.

## Decision

Define sealed box v2 with mandatory AAD context binding and domain-separated KDF:

1. **Primitives & KDF:**
   - Ephemeral keypair: random 32-byte `esk`; `epk = X25519(esk, basepoint)`.
   - Shared secret: `shared = X25519(esk, recipient_pk)` (seal) / `X25519(recipient_sk, epk)` (open); reject immediately if `shared == 0x00^32`.
   - `key = HKDF-SHA256(ikm = shared, salt = epk ‖ recipient_pk, info = "meshvpn/sealedbox/v2", len = 32)`.
   - AEAD: `XChaCha20-Poly1305(key, nonce = 0x00^24, plaintext, aad)` (zero nonce is safe due to fresh per-box ephemeral key).
2. **Wire layout:** `epk (32 B) ‖ ciphertext (N B) ‖ tag (16 B)`; constant `BoxOverhead = 48` bytes.
3. **AAD construction** (`lp(b) = u16be(len(b)) ‖ b`, `L(name) = lp("meshvpn/v1/" ‖ name)`, `u64(g) = u64be(g)`):
   ```text
   aad = L("sealedbox/" ‖ purpose) ‖ lp(network_id) ‖ lp(recipient_id) ‖ u64(generation)
   ```
   Defined `purpose` values: `"k-node"` (sealing `K_N[g]` to `node_id`), `"authority-secrets"` (sealing `cred`/`pseudo`/`sub` secrets to an authority), and `"device-creds"` (sealing device credentials in `ClientView` with `recipient_id = device_id` and `generation = bundle.seq`).
4. **Rejection rules on `Open`:** `< 48` bytes (`bad_length`), `shared == 0x00^32` including zero/low-order `epk` (`low_order_epk`), Poly1305 failure (`auth_failed`), or AAD mismatch (`wrong_aad`).
5. **Key separation:** Node X25519 encryption keys are separate from Ed25519 signing keys and certified in the `Node` record.

## Consequences

Sealed boxes cannot be replayed across purposes, networks, recipients, generations, or bundle sequences; v2 is wire-incompatible with v1 (`core/crypto/sealedbox.go`).
