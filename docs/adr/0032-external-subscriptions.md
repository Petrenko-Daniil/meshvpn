# ADR-0032: Importing Third-Party VPN Subscriptions

**Status:** proposed · 2026-12-15 · Supplements [ADR-0004](0004-secrets-and-credentials.md), [ADR-0020](0020-sealed-box-format.md), [ADR-0022](0022-path-engine.md), [ADR-0027](0027-control-plane-order-and-bundle.md), [ADR-0030](0030-device-slots.md) · Spec: [CONTROL_PLANE.md](../CONTROL_PLANE.md) §4.6a, `spec/extsub/README.md`, `spec/oplog/README.md` §5.2, `spec/bundle/README.md` §5.3 · Refs: #8

## Context

MeshVPN networks need to import third-party VPN subscriptions—for backup egress capacity, additional regions, migration from legacy proxy panels, or personal bring-your-own subscriptions. Unlike owned MeshVPN nodes, third-party providers enforce strict device (`x-hwid`) limits, concurrent IP limits, and traffic/expiration quotas, and ban subscriptions when credentials appear from multiple users or rotating devices.

Project-lead requirement: a subscription's credentials must **never** be handed to users other than those it is assigned to, must **never** be moved between users, and assignment can be restricted to user groups. In addition, imported subscription feeds come from untrusted external servers—creating both a correlated failure-domain problem in path selection and a parser/SSRF attack surface.

## Decision

### 1. Storage split and Config Log entities (`spec/oplog`, `StateRecord`)

To keep periodic subscription refreshes (every 15–60 min) from bloating the Config Log ([CONTROL_PLANE.md](../CONTROL_PLANE.md) §10), durable policy and seat ownership live in `oplog`, while volatile endpoint lists and quota/health counters live in encrypted `StateRecord` entries ([CONTROL_PLANE.md](../CONTROL_PLANE.md) §6):

- **`ExternalSubscription` (`spec/oplog` entity `7`, scope `extsub:write`):** 16-byte random `sub_id`; carries sanitized `label`, optional logical `provider` identifier, `source_kind` (`http_url` | `static_inline`), AEAD-encrypted `source_sealed` and `secret_gen`, `mode`, `owner_user` (for `owner_only`), security-critical whole-value LWW sets `allowed_groups` and `allowed_classes`, `device_limit` (conservative default `1` when `limit_known` is false), `rebind_policy`, `cooldown_sec`, `allocator_node`, `fetcher_node`, `refresh_sec` (clamped to `[900, 86400]`), `allow_insecure_tls` (default `false`), `status` (`active` | `paused` | `drained`), and `tags`. `Revoke` is monotonic.
- **`ExternalLease` (`spec/oplog` entity `8`, scope `extsub:lease`):** deterministic 32-byte `lease_id = BLAKE2b-256(L("ext-lease") ‖ lp(sub_id) ‖ u64(seat_idx) ‖ u64(lease_epoch))`; binds one seat `(sub_id, seat_idx)` at `lease_epoch` to `target_kind` (`1 device` with `Device.slot`, `2 user` for `owner_only`, `3 node` for `node_gateway`), `target_id`, `state` (`active` | `cooldown` | `released`), `cooldown_until`, and an AEAD-encrypted synthetic `DeviceProfile` (`profile_sealed`).
- **`ExternalSubSnapshot` (`StateRecord` key `extsub/<sub_id_hex>`):** AEAD-encrypted under `extsub_secret[g]` with an unencrypted `{version, secret_gen, ciphertext}` envelope (`spec/extsub/README.md` §4.3); stores allowlist-validated, per-subscription-deduplicated `ExternalEndpoint`s, `subscription-userinfo` quota/expiry counters, `ETag`, and health (`active` | `degraded` | `quota_exhausted` | `expired` | `banned_suspected`).
- **Single-fetcher rule:** To prevent `N` authorities from polling an upstream URL from `N` distinct IPs, only `fetcher_node` (or the live authority with the lowest `node_id`, failing over only if no fresh snapshot exists for `max(2 × refresh_sec, 30 min)`) fetches `http_url` sources. Fetchers honor `If-None-Match` (`ETag`), `profile-update-interval` clamped to `[15 min, 24 h]`, ±20% jitter, and a fixed synthetic `DeviceProfile` (`x-hwid`, neutral `x-device-os` / `x-ver-os` / `x-device-model`, never real hardware IDs). Operators can also refresh locally via `meshctl extsub refresh` when a URL is unreachable from authorities. Transient refresh errors retain the last valid snapshot for up to 24–72 h (`degraded`).

### 2. Operating modes (`node_gateway` default, `owner_only`, `direct_sticky`)

All three modes share one schema from day one:

1. **`node_gateway` (default):** A MeshVPN gateway node holds the `ExternalLease` (`target_kind = node`) and dials the third-party provider as an outbound. Credentials are delivered solely to that gateway node via `NetworkBundle` field `16 NodeExtCreds` (`spec/bundle/README.md` §5.3, sealed box v2 `purpose = "node-ext-creds"`). End users **never receive** provider credentials or subscription URLs; clients connect over MeshVPN's own entry/overlay and see only a logical exit (`LogicalNode`). The provider sees one gateway egress IP and one synthetic device profile regardless of user count. Access is restricted to user groups via `allowed_groups` and policy/exit-class sharding (with per-outbound bandwidth/connection caps on the gateway).
2. **`owner_only`:** A single `owner_user` imports a personal subscription used exclusively on that user's own device slots within `device_limit`. No other user sees, routes through, or receives credentials for the subscription.
3. **`direct_sticky`:** Client devices dial the external endpoint directly using credentials sealed into their own `DeviceCreds` (`purpose = "device-creds"`). Each seat binds strictly `1 seat ↔ 1 device slot` (`target_kind = device`, `slot = Device.slot`); `allowed_groups` restricts which users are eligible to be allocated a seat from a pool and **never** shares one seat among multiple users. To preserve the IP-only kill-switch invariant (`CLIENT.md` §11.2), the fetcher resolves upstream domains over DoH into IPv4/IPv6 `EntryPoint.Address` with short `EntryPoint.NotAfter` (`min(3 × refresh_sec, 6 h)`), preserving the domain in `Transport.Params["sni"]` / `host`.

### 3. Sticky assignment, cooldown instead of reassignment, and N-authority safety

- **Sticky invariant:** An active `(sub_id, seat_idx)` is pinned for the lifetime of its lease and is **never moved between users at runtime**. Round-robin sharing, dynamic load shifting across users, and automatic eviction of idle users are forbidden. When demand exceeds `device_limit`, unassigned users remain on native MeshVPN nodes rather than displacing existing lease holders.
- **Cooldown instead of reassignment:** When a holder is revoked or decommissioned, its lease transitions to `state = cooldown` with `cooldown_until = now + cooldown_sec` instead of reassigning credentials to another user:
  - `rebind_policy = 1 (never)`: the seat is permanently retired once released; credentials are never handed to another user.
  - `rebind_policy = 2 (manual_only)`: the seat remains blocked until an explicit operator reset (`extsub:write`, e.g. after provider-side credential/HWID reset).
  - `rebind_policy = 3 (after_cooldown)`: a new lease at `lease_epoch + 1` becomes eligible only after `now >= cooldown_until` (recommended defaults: 14–30 days for `direct_sticky` pools where provider windows expire or rotate; 24 h—or confirmed outbound stop plus a short grace window preserving `DeviceProfile`—for `node_gateway` failover to a replacement gateway node).
- **Two-layer partition protection (leaderless CRDT, [ADR-0003](0003-control-plane-crdt.md)):** Unlike `AwgLease` ([ADR-0018](0018-awg-address-pinning.md)), where our own node prevents duplicate peers after merge, an external provider will ban a subscription if two partitioned authorities hand out one seat before syncing:
  1. *Preventive (`allocator_node`):* If set, only that single authority's issuer key may author `ExternalLease` ops for the subscription (pools of subscriptions are statically sharded across authorities). When omitted (MVP default), only admin keys (`extsub:lease`) author leases.
  2. *Reactive CRDT tie-break (`spec/oplog/README.md` §5.2):* If concurrent active leases for one `(sub_id, seat_idx)` ever exist (e.g. `--offline` admin writes), anchored leases (with `Deps` covering the winning `ExternalSubscription` op and any prior epoch's `cooldown`/`released` op, and `Time > max(Deps.Time)`) beat unanchored ones; within the same class, smallest `(HLC, op_hash)` wins. The loser is never projected and raises `ext_sub_seat_conflict` (with optional strict seat hold pending operator review).

### 4. `Provider` as a failure domain and routing integration (`core/path`, [ADR-0022](0022-path-engine.md))

- **Fifth failure domain (`Provider`):** `LogicalNode` adds optional field `7 Provider` carrying a 16-byte opaque `provider_domain_id = BLAKE2b-256(L("ext-provider") ‖ lp(provider_or_sub_id))[0:16]` (`spec/extsub/README.md` §3.3; omitted for native nodes). `core/path` extends `PathSpec.Domain` from four fields `{Endpoint, L4, Family, SNI}` to five `{Endpoint, L4, Family, SNI, Provider}` (`SharedDomains` range `0..5`; empty keys never match). Multiple subscriptions sharing one `ExternalSubscription.provider` label share one failure domain. When one endpoint fails due to subscription ban or quota exhaustion, `core/path` selects backups and hedged dials from native MeshVPN nodes or an independent provider rather than stepping through remaining dead endpoints of the same provider.
- **Trust, classes, and quota tiers:** External exits carry `trust:external` (`untrusted`, [ROUTING.md](../ROUTING.md) §2), are excluded by default from `banking` and `control-plane` (except emergency bootstrap of end-to-end signed `NetworkBundle`s, [ADR-0027](0027-control-plane-order-and-bundle.md)), and incur `trust_penalty` so healthy native nodes are preferred unless policy explicitly requires a tag (e.g. `geo:*`) or sets `prefer`. Tiered `quota_penalty` from `subscription-userinfo` and gateway counters:
  - `0%–75%`: `normal` (standard `trust_penalty`, all allowed classes);
  - `75%–90%`: `conserve` (drop `bulk`, `torrent`, `streaming`; double `quota_penalty`);
  - `90%–98%`: `emergency_only` (used only on `no_path` across native nodes; operator alert);
  - `≥ 98%` or `now ≥ expire`: `quota_exhausted` (omitted from `ClientView` and `NodeExtCreds`).
- **Probing without `probe-sink` ([ADR-0030](0030-device-slots.md)):** External servers do not run MeshVPN's in-tunnel `probe-sink`. Paths with non-empty `Provider` use: (a) light probes via neutral configurable HTTPS `generate_204` targets from `Tactics` (no cookies/identifiers); (b) on-demand freeze probes only on live `rx-gap` symptoms (never periodic timers); (c) **no throughput probes** (avoids wasting quota and triggering anti-abuse); (d) reduced budget—cold external paths are not probed while native primary paths are `healthy`, and warm/active external paths probe at most once per 5 min, relying primarily on passive telemetry.
- **Suspected ban quarantine:** Repeated HTTP `401`/`403`/`404`/`410` (or empty device-limit error responses) on refresh, or simultaneous auth/handshake failures across `≥ 80%` of a subscription's endpoints while native paths work, marks the snapshot `banned_suspected`, drops it from active projection, and alerts the operator. Consistent with [CONTROL_PLANE.md](../CONTROL_PLANE.md) §11, automatic irreversible `Revoke` is never performed.

### 5. Strict allowlist parser (`spec/extsub/README.md` §5)

Raw imported configurations are **never** handed to `meshbox`. A pure, I/O-free, fuzz-tested allowlist parser (`core/extsub/parse`) translates supported inputs into canonical `[]ExternalEndpoint` records:

- **Accepted MVP formats & schemes:**
  - Base64 (std/raw/url) or newline-delimited URI lists: `vless://` (`reality` or `tls` with `tcp`/`vision`, `ws`, `grpc`, `httpupgrade`, `xhttp`), `trojan://` (`tls`, `ws`, `grpc`), `hy2://` / `hysteria2://` (with optional `salamander` obfs and `pinSHA256`), `ss://` (SIP002 AEAD and `2022-blake3-*` only), `vmess://` (base64 JSON, AEAD `alterId = 0` only), `tuic://` (v5), and `wireguard://`.
  - `sing-box` JSON subset: only proxy entries inside `outbounds[]` matching the supported types above; `inbounds`, `route`, `dns`, `experimental`, `endpoints`, `selector`, `urltest`, `direct`, `block`, and `dns` outbounds are ignored/dropped.
  - WireGuard / AmneziaWG `.conf` INI subset: only `[Interface]` (`PrivateKey`, `Address`, `MTU`, and AWG scalars `Jc`, `Jmin`, `Jmax`, `S1`, `S2`, `H1`–`H4`, `I1`–`I5`) and `[Peer]` (`PublicKey`, `PresharedKey`, `Endpoint`, `PersistentKeepalive`); `DNS`, `PreUp`, `PostUp`, `PreDown`, `PostDown`, `Table`, and `SaveConfig` are rejected/stripped.
- **Hard limits:** `https://` fetch only (plaintext `http://` only under an explicit local test flag), ≤ `3` redirects, `5 s` connect / `15 s` total timeout, ≤ `2 MiB` raw body, ≤ `4 MiB` decoded payload, nesting depth ≤ `16`, URI line ≤ `4096` bytes, ≤ `2048` raw entries, ≤ `256` deduplicated endpoints per subscription, sanitized printable UTF-8 labels ≤ `64` runes (ANSI escapes and control characters stripped; info-stub entries such as `127.0.0.1:1` dropped).
- **Mandatory rejections:** no remote includes (`proxy-providers`, `rule-providers`, nested URLs), no filesystem paths (`*_path`), no `detour` chaining, no `allowInsecure` / `insecure: true` unless `allow_insecure_tls = true` is explicitly set on the subscription, no plaintext VLESS / legacy VMess (`alterId > 0`) / weak Shadowsocks ciphers / SIP003 plugins, and strict rejection of loopback, RFC 1918, link-local (including cloud metadata `169.254.169.254`), CGNAT, ULA, multicast, unspecified, and `overlay_prefix` addresses **both at parse time and at dial time (`DialContext` / `net.Dialer.Control` after DNS resolution)** to defeat SSRF and DNS rebinding.
- **Deduplication:** Within one `sub_id`, duplicate mirrors collapse by canonical `(protocol, host, port, transport, sni, path_or_sid, cred_hash)`. Across distinct subscriptions, endpoints with different credentials are **never** merged (preserving lease isolation), though they still share `Endpoint` in `core/path`.

### 6. Security, privacy, and ethical boundary

- **Secrets hierarchy and visibility:** Adds one branch to [CONTROL_PLANE.md](../CONTROL_PLANE.md) §4.8 without altering existing vectors:
  ```text
  extsub_secret[g] = HKDF-SHA256(master_secret, L("extsub-secret") ‖ lp(network_id) ‖ u64(g))
  ```
  Sealed only to authorities (`purpose = "authority-secrets"`, [ADR-0020](0020-sealed-box-format.md)). `source_sealed`, `profile_sealed`, and `ExternalSubSnapshot` use XChaCha20-Poly1305 keyed from `extsub_secret[g]` with context-bound AAD (`spec/extsub/README.md` §3.2), keeping one compact ciphertext in the log regardless of authority count.

  | Participant | Subscription URL | All endpoints | Assigned endpoint creds | Quota/health |
  |---|---|---|---|---|
  | Admin (`meshctl`) | Yes | Yes | Yes | Yes |
  | Authority (with `extsub_secret[g]`) | Yes | Yes | Yes (for bundle compilation) | Yes |
  | Regular node (non-gateway) | No | No | No | No |
  | Gateway node (`node_gateway`) | No | Own lease only | Own lease only (`NodeExtCreds` box) | Own lease only |
  | Client (`node_gateway`) | No | No | **No** (opaque `LogicalNode` only) | Region/tags in `ClientView` |
  | Client (`direct_sticky` / `owner_only`) | No | Own lease only | Own lease only (`DeviceCreds` box) | No |

  Authority compromise exposes `extsub_secret[g]` (same blast radius as `PinnedCredential`, [CONTROL_PLANE.md](../CONTROL_PLANE.md) §7); remediation is `RemoveKey(issuer, full)` + `Revoke(node)` + `RotateSecret(g+1)` and rotating affected upstream subscription URLs.
- **Untrusted provider & DNS privacy:** Third-party providers are treated as untrusted exits (and untrusted entries in `direct_sticky`): they observe destination domains/IPs, volumes, and timing, and could MITM plaintext HTTP (not WebPKI HTTPS). `node_gateway` shields user source IPs behind the gateway egress IP. Native clients always resolve DNS via DoH/DoT inside the tunnel ([CLIENT.md](../CLIENT.md) §11.2); gateway nodes strip upstream `DNS` fields and route RFC 1918, loopback, link-local, `overlay_prefix`, and authority addresses away from external outbounds (`blackhole`).
- **Ethical and ToS boundary:** Stable synthetic `x-hwid` headers exist solely so legitimate subscription refreshes do not register phantom devices. MeshVPN deliberately does **not** rotate `x-hwid` or `User-Agent` to evade provider device limits or bans, does **not** spray one subscription across multiple IPs, respects `subscription-userinfo` and `profile-update-interval`, and requires explicit operator confirmation when enabling multi-user `node_gateway` sharing (intended for operator-owned legacy panels, federated partners, or multi-user tariffs—not covert commercial reselling of personal accounts).

### 7. Out of MVP

- Clash / Mihomo YAML subscription parsing (phase 2; avoids adding a YAML dependency to `core/`).
- Amnezia `vpn://` container decoding (phase 2) and proprietary encrypted client formats (not planned).
- External protocols outside the MVP `meshbox` profile: AnyTLS, NaiveProxy, Mieru (phase 2); OpenVPN, IPSec, SSR, and arbitrary `detour` chains (not planned).
- Automated authority-side lease issuance via `allocator_node` (deferred to multi-authority federation; MVP uses admin-signed `meshctl` leases per [ADR-0027](0027-control-plane-order-and-bundle.md)).
- Automated `direct_sticky` pool distribution (may be staged after `node_gateway` + `owner_only` while retaining all three modes in the wire schema).
- Dynamic DNS providers with sub-15-minute TTLs or strict regional GeoDNS in `direct_sticky` (use `node_gateway` instead).
- Automatic irreversible `Revoke` on suspected ban.
- Reference test vectors (`spec/vectors/extsub/` and `oplog`/`bundle` extensions): deferred to a separate commit once this ADR is accepted.

## Consequences

- Satisfies the strict non-sharing and non-reassignment guarantees for device-limited third-party subscriptions while letting `node_gateway` serve user groups safely without exposing provider credentials or user IPs.
- `node_gateway` incurs an extra hop, double encryption, and gateway egress bandwidth; selective class routing and per-outbound rate/connection limits bound this cost and reduce provider abuse flags.
- `direct_sticky` avoids gateway bandwidth cost and preserves direct first hops when needed, at the cost of exposing user IPs (including mobile CGNAT churn) to the provider and requiring authority-side DoH resolution for kill-switch compatibility.
- Wire schemas in `spec/oplog`, `spec/bundle`, and `spec/extsub` remain `v0-draft` without test vectors until this ADR is accepted by the project lead.
