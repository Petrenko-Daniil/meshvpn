# ADR-0036: Sealed Device View (`device-view`) and `GetBundle` Proof of Possession

**Status:** proposed · 2026-12-18 · Supplements [ADR-0020](0020-sealed-box-format.md), [ADR-0027](0027-control-plane-order-and-bundle.md), [ADR-0031](0031-authority-sync-v1.md) · Spec: [`spec/bundle/README.md`](../../spec/bundle/README.md), [`spec/proto/authority/README.md`](../../spec/proto/authority/README.md) · Refs: #8

## Context

Two gaps weaken protection against automated configuration and credential extraction on client devices and transport channels:

1. **Plaintext `ClientView` on the wire and on mirrors.** While `DeviceCreds` (`NetworkBundle` field `12`) is sealed to the device's X25519 key (`purpose = "device-creds"`, [ADR-0020](0020-sealed-box-format.md)), `ClientView` (field `11`) is currently sent as a plaintext CBOR map inside `NetworkBundle`. Any TLS-terminating MITM proxy (e.g., user-installed CA / HTTP debugging tools) or untrusted mirror sees entry node public IPs, ports, SNIs, Reality public keys and short IDs, Hysteria2 certificate pins and Salamander `obfs_password`, AmneziaWG server public keys and obfuscation parameters, and the device's logical topology. Because `ClientView` is plaintext, device bundles also cannot be hosted on public/unauthenticated mirrors without exposing entry infrastructure.
2. **Bearer-only `GetBundle` authorization.** Today `GetBundle` (`POST /v1/bundle`, [ADR-0031](0031-authority-sync-v1.md)) authenticates a `device` caller solely via `bundle_token` (`Authorization: Bearer <token>`), which is persisted in plaintext in client state (`state.json`) alongside the bundle. Anyone who copies `state.json` obtains a permanent clone that can fetch every future `NetworkBundle` across `NotAfter` expirations and `RotateSecret` transitions.

The goal is **not** mathematical impossibility against an attacker with root access or source-level instrumentation on a live device—which is impossible for an open-source client—but to eliminate trivial extraction ("MITM proxy + copy `state.json`") and force an attacker onto hardware-protected key usage and live-device presence, where short `NotAfter` lifetimes and concurrent-usage detection can act.

## Decision

### 1. Seal the entire `ClientView` (`device-view`)

In `NetworkBundle` (`spec/bundle/README.md` §4.1, §5.4):

- Retire plaintext field `11 View` on the wire (field number `11` is **never reused**; it becomes forbidden on `NetworkBundle` after cutover).
- Add field `17 SealedView []byte` (device audience only, required when `Audience.Kind == 1`, forbidden when `Audience.Kind == 2`), containing canonical CBOR `ClientView` sealed with sealed box v2 ([ADR-0020](0020-sealed-box-format.md)) to the device's X25519 `Device.box_key`:
  ```text
  purpose      = "device-view"
  aad          = L("sealedbox/device-view") ‖ lp(network_id) ‖ lp(device_id) ‖ u64(seq)
  recipient_id = device_id   (= Audience.ID)
  generation   = NetworkBundle.Seq
  ```
- Keep field `12 DeviceCreds` (`purpose = "device-creds"`) separate so `DeviceCreds` and `ViewFixture` schemas require no structural change, and both boxes share the same verify-before-decrypt boundary.
- **Signatures over ciphertext:** `NetworkBundle.Signatures` (field `23`) signs `bundle_hash` over the outer CBOR including `SealedView` and `DeviceCreds` ciphertexts. Verification (`spec/bundle/README.md` §6) checks static envelope fields, `NetworkID`, `Audience`, `Chain`, issuer signature, and `NotAfter` freshness **before** opening `SealedView` (§6.1) and `DeviceCreds` (§6.2) in step 7c, and checks `ClientView.DeviceID == Audience.ID` immediately after opening `SealedView`.
- `ViewFixture` (`spec/bundle/README.md` §4.5, unsigned local debug fixture) retains plaintext `ClientView` because it never travels over a network channel.

### 2. Require Proof of Possession (PoP) of `Device.box_key` on `GetBundle`

Device callers of `POST /v1/bundle` (`spec/proto/authority/README.md` §2.3, §4.4, §4.4a, §5.4.1) must prove possession of `Device.box_key` in addition to presenting `bundle_token`:

1. **Challenge (`POST /v1/bundle/challenge`, `GetBundleChallenge`):**
   - Device sends `{Version: 1, NetworkID, DeviceID}` with `Authorization: Bearer <bundle_token>`.
   - Authority verifies `bundle_token` (current `g` or `g - 1` during `g_grace`, active `User`, non-revoked `Device`, matching `DeviceID`, non-`manual` device with 32-byte `Device.box_key`).
   - Authority generates a 16-byte random `ChallengeID`, a 32-byte random `nonce`, and `ExpiresAt` (authority Unix seconds, default TTL `60 s`), seals raw `nonce` to `Device.box_key` with sealed box v2 (`purpose = "pop-challenge"`, `recipient_id = device_id`, `generation = ExpiresAt`), stores the pending challenge in a bounded single-use in-memory cache (capped per device and globally), and returns `{Version: 1, ChallengeID, Box (80 B), ExpiresAt}`.
2. **Proof (`POST /v1/bundle`, `GetBundleRequest` field `9 Pop`):**
   - Device opens `Box` via `KeyStore.Open` (`purpose = "pop-challenge"`, `network_id`, `device_id`, `generation = ExpiresAt`), computes:
     ```text
     request_hash = BLAKE2b-256(
         L("bundle-pop-req") ‖ lp(network_id) ‖ u64(audience.Kind) ‖ lp(audience.ID)
         ‖ u64(known_seq) ‖ lp(known_bundle_hash) ‖ lp(known_chain_head)
         ‖ lp(known_ops_digest) ‖ u64(known_op_count)
     )
     proof = HMAC-SHA256(key = nonce, msg = L("bundle-pop") ‖ lp(challenge_id) ‖ u64(expires_at) ‖ request_hash)
     ```
   - Device sends `GetBundleRequest` with `Authorization: Bearer <bundle_token>` and `Pop: {ChallengeID, Proof}`.
   - Authority atomically pops `ChallengeID` from its pending cache (single-use, deleted on lookup even on mismatch), checks `now <= ExpiresAt` (`401 pop_expired`), verifies `entry.device_id == Audience.ID` and `Proof` in constant time (`401 pop_invalid`), and then executes conditional bundle generation.
3. **Other callers & `bundle_token` role:**
   - `node` and `admin` callers authenticate with Ed25519 mTLS (which already proves key possession during the TLS 1.3 handshake) and MUST omit `Pop` (`400 bad_fields` if present).
   - `bundle_token` stays mandatory for `device` callers as a pre-PoP anti-DoS gate (unauthenticated callers cannot force the authority to perform X25519 seals or allocate challenge cache entries) and to preserve immediate `Device` revocation / `User` suspension / `RotateSecret` invalidation.
   - `manual = true` devices have no `box_key` and cannot use `GetBundle` (`403 forbidden`); they continue using `GetSubscription`.

## Alternatives Considered: Ed25519 Device Signing Key vs. X25519-Based PoP

| Criterion | Ed25519 device signing key (signed `GetBundleRequest`) | X25519 sealed-box challenge-response PoP (chosen) |
|---|---|---|
| **Round trips** | 1 RTT (if timestamp + nonce/seq window) | 2 RTT (`GetBundleChallenge` + `GetBundle`) |
| **`oplog` & invite impact** | Requires adding `Device.sign_key` to `spec/oplog`, enrolling a second keypair, and updating `meshctl device add` / `invite` / vectors | Zero `oplog` or `invite` schema change; uses existing `Device.box_key` |
| **Platform `KeyStore` support** | Poor hardware backing: iOS Secure Enclave and Windows TPM 2.0 lack Ed25519; Android Keystore added Ed25519 only in API 33; requires managing and attesting two separate keys | Uses a single `KeyStore.Open(box)` primitive; directly inherits future hardware-backed P-256 ECIES sealed-box suites across Android Keystore/StrongBox, TPM, and Secure Enclave |
| **Key-possession semantics** | Proves possession of a separate signing key, not the decryption key (`box_key`) | Directly proves possession of the `box_key` required to decrypt `SealedView` and `DeviceCreds` |
| **Clock & bootstrap sensitivity** | Timestamp-based replay window fails under client clock skew | Authority-clock challenge TTL; zero client clock dependency and works on first `meshvpn enroll` |

**Recommendation:** Adopt **X25519-based challenge-response PoP**. At a 5-minute `GetBundle` polling interval on an active TLS 1.3 / HTTP/2 connection, 1 extra RTT is negligible, whereas avoiding a second device key and keeping a single `KeyStore.Open` interface is decisive for mobile and desktop hardware-keystore integration.

## Effect on Mirrors

With `SealedView` (`purpose = "device-view"`), the entire per-device routing view (entry IPs, ports, SNIs, Reality/Hysteria2/AWG transport parameters, paths, and `DeviceCreds`) is encrypted to `Device.box_key` and signed over the ciphertext:

- **Public/untrusted mirrors become safe for confidentiality:** CDNs, static HTTP object stores, and untrusted node caches can store and serve device `NetworkBundle` files publicly (e.g., addressed by `device_id` or an opaque handle) without learning entry addresses, transport secrets, or device credentials.
- **Channel verification stays intact:** Recipients still verify `Chain`, issuer `bundle:issue` signature, `NotAfter`, and `Seq` anti-rollback locally before decryption.
- **Unsealed envelope metadata:** `NetworkID`, `Audience` (`device_id`), `Seq`, `Created`, `NotAfter`, `Chain`, `Ops` (own `User`/`Device` slice only—never `Node` entities), and optional `Mirrors` remain unsealed in the outer `NetworkBundle` so routing/verification works before decryption. Issuers should continue issuing per-bucket `Mirrors` lists (or omit `Mirrors` on mirror-hosted copies if mirror URLs themselves are sensitive).

## Migration from Current Format

Both `spec/bundle` and `spec/proto/authority` are `v0-draft` until the volunteer migration milestone (`spec/CHANGELOG.md`), so breaking wire refinements do not require `/v2/` URLs or a new `Version` number:

1. **Spec & vectors:** Land spec updates (`spec/bundle/README.md`, `spec/proto/authority/README.md`, `spec/CHANGELOG.md`) first, followed by regenerated `spec/vectors/bundle/*` and `spec/vectors/authority/*` in a separate commit.
2. **No field reuse:** `NetworkBundle` field `11` (`View`) is retired and never reused; field `17` (`SealedView`) carries the sealed view.
3. **Staged deployment sequence (if updating existing test networks without a flag day):**
   - Step 1: Update client bundle verifier (`core/bundle`, `client/`) to open `17 SealedView` and call `GetBundleChallenge` + send `Pop` on `GetBundle` (temporarily accepting legacy `11 View` only from un-upgraded test issuers, never accepting both `11` and `17`).
   - Step 2: Update issuers and authorities (`core/compile`, `server/`, `meshctl`) to emit `17 SealedView`, omit `11 View`, expose `/v1/bundle/challenge`, and enforce `Pop` (`401 pop_required` when omitted).
   - Step 3: Remove legacy `11 View` fallback in clients so `11` is rejected as `bad_fields` everywhere.

## Consequences

- **Positive:**
  - Passive or TLS-intercepting MITMs on `GetBundle` or mirrors learn neither credentials nor entry addresses/SNIs/transport parameters.
  - Device bundles can be cached and served on public static mirrors without exposing infrastructure.
  - Copying `state.json` (`bundle_token`) without access to `device_sk` (once moved into platform `KeyStore`) no longer creates a persistent clone able to fetch new bundles.
  - Zero `oplog` or `invite` schema changes; reuses [ADR-0020](0020-sealed-box-format.md) sealed box v2 and `KeyStore.Open`.
- **Negative / Costs:**
  - `GetBundle` for devices takes 2 RTTs instead of 1 RTT (1 challenge + 1 bundle fetch) when polling or enrolling.
  - Authorities maintain a bounded in-memory pending-challenge cache (per-authority; no cross-authority sync needed).
  - Existing `bundle/*` and `authority/*` test vectors must be regenerated in a separate commit before implementation.
- **Residual risks (out of scope here):**
  - Until `device_sk` moves into a platform `KeyStore` (and later hardware-backed P-256 ECDH), a local file copy of `device.key` + `state.json` still grants access; this ADR establishes the wire prerequisite so `KeyStore` + short `NotAfter` + concurrent-usage detection become effective.
  - `SubmitTelemetry` (`POST /v1/telemetry`, [ADR-0032](0032-external-subscriptions.md)) still uses `bundle_token` alone; it exposes no secrets or views and is rate-limited.

## Open Questions

1. Should `SubmitTelemetry` (`POST /v1/telemetry`) later adopt an optional PoP header/field or keep `bundle_token`-only authentication since it only writes untrusted k-anonymous reports?
2. When adding a hardware-backed P-256 `KeyStore` cipher suite in a future ADR supplementing [ADR-0020](0020-sealed-box-format.md), should `SealedView`, `DeviceCreds`, and `pop-challenge` share a single negotiated box version/suite ID?
3. For bundles exported specifically to public static mirrors, should `Mirrors` (field `13`) be moved/copied into `ClientView` or omitted by the mirror exporter so static mirrors do not advertise sibling mirror URLs?
