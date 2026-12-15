# ADR-0030: Per-Device Credential Slots, AWG Leases, Node Transport Keys, `K_N[g]` Delivery, and `probe-sink`

**Status:** accepted · 2026-12-15 · Supplements [ADR-0004](0004-secrets-and-credentials.md), [ADR-0018](0018-awg-address-pinning.md), [ADR-0020](0020-sealed-box-format.md), [ADR-0027](0027-control-plane-order-and-bundle.md) · Spec: [CONTROL_PLANE.md](../CONTROL_PLANE.md) §3.3, §4.4, §4.6, §5.1–§5.2; `spec/oplog/README.md`; `spec/bundle/README.md`

## Context

User-wide credentials prevented single-device revocation and per-device session tracking; AWG leases lacked a formal `oplog` schema; `Node` and `Device` records lacked transport public parameters and slot fields; `K_N[g]` bundle delivery and `probe-sink` / `Bucket` projection needed formal wire schemas.

## Decision

1. **Device slots in credential derivation (`CONTROL_PLANE.md` §5.1a):**
   `uid_N(u) = HMAC-SHA256(pseudo_secret, L("uid") ‖ lp(node_id) ‖ lp(user_id))[0:16]` remains per-user per-node (nodes see slot grouping under `uid_N`, never `user_id` or cross-node correlation).
   ```text
   cred_N(u, d, g, c, c_d, s) = HMAC-SHA256(K_N[g], L("cred") ‖ lp(uid_N) ‖ u64(d) ‖ u64(c) ‖ u64(c_d) ‖ u64(s))
   ```
   All integers (`g, d, c, c_d, s`) encode as big-endian `u64` with `0 ≤ n ≤ 2^63 − 1` (`bad_integer` otherwise); `msg` is fixed at 67 bytes.
   - **Engine user key:** `<uid_N hex>:<d decimal>` (32 lowercase hex chars `uid_N`, `:`, canonical decimal `d` without leading zeros).
   - **Slot limits:** Enforced via `Plan` policy (recommended defaults: 6 personal, 12 family, 1 for router), not wire format.
   - **Acceptance & `installed_set`:** Checked strictly in order `secret_gen` → `cred_gen` → `slot_gen` → `slot`, with independent `c_d` grace (`c_d_changed_at`, `c_d_grace`); pre-installed set is `G × C × C_d × S`.
2. **Per-slot AWG leases (`spec/oplog` entity `6 AwgLease`, extends [ADR-0018](0018-awg-address-pinning.md)):**
   Peer identity becomes `(uid_N, d, c_d)` for `k = 0, 1, 2, …`:
   ```text
   h4(k) = SHA-256(L("awg-addr/ipv4") ‖ lp(uid_N) ‖ u64(d) ‖ u64(c_d) ‖ u64(k));  host = u16be(h4[0:2]);  addr = prefix4 | host
   h6(k) = SHA-256(L("awg-addr/ipv6") ‖ lp(uid_N) ‖ u64(d) ‖ u64(c_d) ‖ u64(k));  iid  = u64be(h6[0:8]);  addr = prefix6 | iid
   ```
   Reserved values (`host ∈ {0x0000, 0x0001, 0xffff}`, `iid ∈ {0, 1}`), pinning, and collision resolution follow [ADR-0018](0018-awg-address-pinning.md). The AWG address depends only on `(uid_N, d, c_d)`, while the peer key also depends on `g` and `c`, so peers of `g − 1` or `c − 1` would share the current peer's tunnel IP. Therefore `installed_set` for `protocol = awg` always uses `G = {g}` and `C = {c}` and honours only `c_d_grace`; a smooth AWG transition increments `c_d` with `c_d_grace > 0` (each slot gets a new peer with its own lease).
   Deterministic ID: `lease_id = BLAKE2b-256(L("awg-lease") ‖ lp(node_id) ‖ lp(uid_N) ‖ u64(d) ‖ u64(c_d))`. Fields: `1 node` (32 B), `2 uid` (16 B), `3 slot` (`d`), `4 slot_gen` (`c_d`), `5 ipv4` (4 B). `Put`/`Tombstone` require `awg:lease` permission (also granted to authority nodes).
3. **`spec/oplog` `Device` (type 5) & `Node` (type 2) extensions:**
   - `Device`: retains `2 box_key`; adds `5 slot` (`uint`), `6 slot_gen` (`uint`), `7 manual` (`bool`, third-party/router slots where `box_key` may be omitted), `8 slot_grace` (`uint` seconds, `c_d_grace`, only in a `Put` that also sets `6`).
   - `User`: adds `4 cred_grace` (`uint` seconds, `c_grace`, only in a `Put` that also sets `3 cred_gen`). Change moments (`c_changed_at`, `c_d_changed_at`) are the time of the op that wins the generation field, so a later `Put` cannot move a granted window.
   - `Node`: retains `1 sign_key`, `2 box_key`; adds independent LWW fields `8 reality` (`RealityPub`: `1 public_key` 32 B req, `2 short_ids` sorted 1..8 B opt), `9 hysteria2` (`Hysteria2Pub`: `1 cert_sha256` 32 B req, `2 public_key` 1..256 B DER SPKI opt), `10 awg` (`AWGPub`: `1 public_key` 32 B req, `2 ipv4_pool` `/16` opt, `3 ipv6_pool` `/64` opt, `4 obfs` `text → Scalar` map opt). Transport private keys are generated locally (`meshd init-keys`) and never enter the log.
4. **`spec/bundle` extensions (`k-node`, `probe-sink`, `Bucket`):**
   - `14 NodeKeys []NodeKeyBox` (audience `2 node` only; rejected for `1 device` → `bad_fields`), sorted ascending by `1 generation` (`u64 ≤ 2^63 − 1`), `2 box` sealed per [ADR-0020](0020-sealed-box-format.md) (`purpose = "k-node"`, `recipient_id = node_id`, plaintext = 32-byte `K_N[g]`).
   - `10 ProbeSink` in `ClientView`: `1 address` (4/16 B opt, defaults to `LogicalNode.Overlay`), `2 port` (`uint16` `1..65535` req), `3 paths` (sorted `[]string` starting with `"/"`, default `["/bytes/<n>", "/generate_204", "/hold", "/ping"]`). Endpoints: `/generate_204` → `204`; `/ping` → `200` (`ok\n`); `/bytes/<n>` → `200` `n` bytes (`0 ≤ n ≤ 256 MiB`); `/hold?seconds=S&rate=B` → sustained stream.
   - `15 NodeSlots` (audience `2 node` only): the node's window input, computed by the issuer — `secret_gen`, `g_rotated_at`, `g_grace`, and per slot `(uid_N, d, c, c_d, change moments and graces, interval, soft_expiry, AWG ipv4/ipv6 per c_d)`. Nodes never receive `User`/`Device` ops, which carry `user_id`. The node deletes `K_N[g − 1]` at `g_rotated_at + g_grace` even when no authority is reachable.
   - `Bucket` projection: `Endpoint` is included in `ClientView.Entries` iff `Endpoint.Bucket` is set and equals `ClientView.Bucket` (`b"default"` initially while preserving wire schema).

## Consequences

Enables per-device `uid_N:d` revocation, unified bundle delivery of `K_N[g]`, and complete `core/compile` inputs; regenerates `spec/vectors/creds/*` under `spec` v0-draft rules.
