# ADR-0019: `node_id` Derivation and Server-Side Protocol Keys (SS-2022 iPSK, AWG PSK)

**Status:** accepted · 2026-12-12 · Spec: [CONTROL_PLANE.md](../CONTROL_PLANE.md) §5.1a · Vectors: `spec/vectors/creds/node.json`

## Context

Credential derivation (`K_N[g]`, `uid_N`) depends on `node_id`, and server configurations require deterministic Shadowsocks-2022 inbound PSKs (`iPSK`) and per-peer AmneziaWG preshared keys without storing additional random secrets in the log.

## Decision

1. **`node_id`:** `SHA-256(L("node-id") ‖ lp(pk_ed25519_enroll))` (32 bytes), where `pk_ed25519_enroll` is the 32-byte enrollment Ed25519 key (otherwise `bad_length`). `node_id` is immutable for the node's lifetime; rotating its signing key does not change `node_id`, `K_N[g]`, `uid_N`, or user credentials.
2. **Node X25519 key:** Separate keypair (not converted from Ed25519) for sealed boxes ([ADR-0020](0020-sealed-box-format.md)), certified in the `Node` record and independently rotatable.
3. **SS-2022 server PSK (`iPSK`) per inbound:**
   ```text
   server_psk = HMAC-SHA256(key = K_N[g], msg = L("ss2022-server/" ‖ method) ‖ lp(inbound_tag))[0:n]
   ```
   (`n = 16` or `32` per method, standard base64 with `=`). `inbound_tag` is ASCII `[A-Za-z0-9._-]`, 1–64 bytes (`bad_tag`); unknown methods return `unknown_method`.
4. **Per-peer AWG PSK:**
   ```text
   awg_psk = HMAC-SHA256(key = proto_key("awg"), msg = L("awg-psk"))
   ```
   (32 bytes, standard base64), derived from `proto_key("awg")` before X25519 clamping so it rotates automatically with `c`/`c_d` and `g`.
5. **Rotation:** Both server keys derive from `K_N[g]` and rotate solely on secret generation `g` (`RotateSecret`).

## Consequences

No extra secrets are added to the log, and authorities compute `iPSK` directly for subscriptions. During `g_grace` after an authority-compromise rotation, an SS-2022 inbound holds a single `iPSK`, so clients with stale `g−1` subscriptions fail SS-2022 until subscription refresh. Any formula change requires a new `v2` domain label and a new ADR.
