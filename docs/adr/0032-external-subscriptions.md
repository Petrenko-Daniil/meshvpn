# ADR-0032: Resources, Seats and External Subscriptions

**Status:** accepted · 2026-12-16 (owner decisions of the second and third rounds applied) · Supplements [ADR-0004](0004-secrets-and-credentials.md), [ADR-0020](0020-sealed-box-format.md), [ADR-0022](0022-path-engine.md), [ADR-0027](0027-control-plane-order-and-bundle.md), [ADR-0030](0030-device-slots.md) · Related: [ADR-0033](0033-policy-groups-quotas.md) (policies, groups, quotas), [ADR-0034](0034-admin-product-and-extensions.md) (admin product) · Spec: [CONTROL_PLANE.md](../CONTROL_PLANE.md) §4.6a, `spec/extsub/README.md`, `spec/oplog/README.md` §5/§5.2, `spec/bundle/README.md` §4.2/§5.3 · Refs: #8

## Context

Networks need to use capacity they do not operate: third-party VPN subscriptions bought for backup egress, extra regions or a migration period, and subscriptions that members bring and share. Such subscriptions differ from our own nodes:

- the provider limits devices (`x-hwid`), concurrent IPs, traffic per period and lifetime, and bans accounts whose credentials appear from many users or rotating devices;
- one **seat** of a subscription is one client of the provider: exactly one A–B connection, one device or one of our servers;
- capacity may be fixed, unknown or unlimited; lifetime may be a fixed term, a renewing period or unknown (the subscription may stop at any moment, or never);
- the feed comes from an untrusted server (parser and SSRF surface) and its endpoints form a correlated failure domain.

The project lead requires that a subscription can be issued to users or servers, revoked, replaced by another source without losing its settings, limited by traffic per subscription, monitored through client and node statistics, and that unused seats can be lent to others with priority return to their owner. A subscription must not get a routing penalty for being external; it is chosen when it is measurably better. These needs are not specific to subscriptions: the same model must later cover other limited resources (for example a hosting provider's traffic cap on our own VPS).

The 2026-12-15 draft of this ADR (`ExternalSubscription` / `ExternalLease`, three operating modes, fixed quota steps, a trust penalty, symptom-only probing) is replaced by this text. Its parser rules, secret hierarchy, single-fetcher rule, conflict resolution and `Provider` failure domain are kept.

## Decision

### 1. `Resource`: a generic limited resource

A **resource** is a durable Config Log entity (`spec/oplog` entity `7 Resource`, scope `res:write`) with a stable 16-byte `resource_id`. Its `kind` selects the semantics:

| `kind` | Meaning | Status |
|---|---|---|
| `1 ext_sub` | third-party VPN subscription: endpoints from a sealed source, seats, quota, lifetime | this ADR |
| `2 node_traffic` | traffic cap of a hosting provider on our own node(s); no seats, same pacing | reserved, later |

All settings, policies ([ADR-0033](0033-policy-groups-quotas.md)), seat assignments, tags and counters hang on `resource_id`, never on the source. A resource is owned either by the network (`owner_user` omitted) or by a member who contributed it (`owner_user` set, with `pool_seats` = how many seats the member hands to the network pool; the rest stay under the member's control).

`resource_id` is derived from its creator: `resource_id = BLAKE2b-256(L("resource-id") ‖ lp(creator_key) ‖ lp(id_nonce))[0:16]`. The first `Put` carries `creator_key` (the author's chain `key_id`) and a random 16-byte `id_nonce`; any `Put` carrying them must match the derivation. The creator is thereby fixed by the id itself, which makes the `@own` scope qualifier ([ADR-0033](0033-policy-groups-quotas.md) §5) a local, deterministic check.

### 2. Replaceable source

The source (subscription URL or an inline file) is a replaceable field, AEAD-sealed under `extsub_secret[g]` (`source_sealed`, §15). Replacing it (`meshctl res source set`) increments `source_gen` and writes a new `source_sealed`; nothing else changes:

- policies, quota pools, tags, seat indices and their holders stay;
- synthetic device profiles (`x-hwid`) are re-derived with `source_gen`, so a new provider sees new devices rather than identifiers used elsewhere;
- credentials of the old source leave bundles at the next compilation (gateway projections carry a short `NotAfter`);
- if the new capacity is below the number of active seats, seats are shed by the shrink order (§8);
- traffic accounting starts a new period by default; the operator may keep the current period.

### 3. Capacity

| `capacity_mode` | Behaviour |
|---|---|
| `1 fixed` (N) | At most N active seats. A lower N sheds seats by the shrink order (§8). |
| `2 unknown` | Seats are issued up to a soft cap (`capacity`, default 4). Provider signals of a device limit (refusal on refresh, auth failures at a new holder) set `observed_capacity` in the snapshot to the current count minus one, put the newest seat into cooldown and alert. |
| `3 unlimited` | Any eligible subject may use it (policy decides who). Seats are still created, lazily on first issue, so each holder keeps a stable profile, its own accounting and can be revoked individually. |

### 4. Lifetime

| `lifetime` | Behaviour |
|---|---|
| `1 term` | `expire_at` (operator value, or provider `expire=` from `subscription-userinfo`, whichever is earlier). Alerts 7/3/1 days before. After expiry the resource leaves delivery; settings remain until renewal or source replacement. |
| `2 renewing` | Periodic quota (`period`). A new period starts when the operator moves it, or when the fetcher sees a new `expire=` or a reset of `upload + download`. |
| `3 unknown` | No expiry known. The resource is considered dead only by health: refresh failures or empty feed for ≥ 24 h **and** all endpoints failing at holders → `dead_suspected`, alert, nothing deleted. |

### 5. Seats: one client per seat, sticky holder

A **seat** `(resource_id, seat_idx)` is bound by a `SeatLease` (`spec/oplog` entity `8`, scope `res:lease`). The lease separates two things:

- `holder` — the single participant of the A–B connection with the provider: one device slot (`holder_kind = device`) or one of our nodes acting as a gateway (`holder_kind = node`). This is what the provider sees.
- `beneficiary` — whose seat it is (a user, or the network pool when omitted). This is internal access and decides priority return (§7); the provider never sees it.

Invariants, checked by authorities when materializing the log and by the bundle compiler:

1. At most one `active` lease per seat. Concurrent leases (offline writes, partitions) are resolved as in the draft: anchored leases (`Deps` cover the winning `Resource` op and the previous epoch's `cooldown`/`released` op, `Time > max(Deps.Time)`) beat unanchored ones; within a class the smallest `(HLC, op_hash)` wins; the loser is never compiled and raises `seat_conflict`.
2. Seat credentials are compiled for the holder only: `DeviceCreds` of one device (`direct`) or `NodeExtCreds` of one node (`gateway`).
3. A gateway opens provider connections for a seat from one egress address and one synthetic profile (on multi-address hosts the bind address is fixed).
4. Holders never export seat credentials (no share links, no export to third-party clients).
   A loan (§7) moves a seat between devices only through the drain protocol, never with two holders at once.
5. **Sticky holder.** A holder changes only through a new `lease_epoch`, under the resource's `rebind_policy` (`never` / `manual_only` / `after_cooldown`) and `cooldown_sec`; never automatically for load or fairness. A new assignment also stays for at least `min_dwell_sec` (default 7 days for `direct`) unless revoked or banned. Loans (§7) are the only automatic holder change, and they always return the seat to its owner.
6. If `allocator_node` is set, only that authority's issuer key (besides admin keys with `res:lease`) may write leases for the resource; otherwise only admin and admin-service keys do. This prevents two partitioned authorities from issuing one seat twice.

The lease id stays deterministic: `lease_id = BLAKE2b-256(L("seat-lease") ‖ lp(resource_id) ‖ u64(seat_idx) ‖ u64(lease_epoch))`.

### 6. Delivery: `gateway` (default) and `direct`

The draft's three modes collapse into two delivery methods; "only the owner" is a policy with one subject, not a mode.

1. **`gateway` (default).** One of our nodes holds the seat and dials the provider as an outbound. Credentials go only to that node (`NetworkBundle` field `16 NodeExtCreds`, sealed box `purpose = "node-ext-creds"`). Users never receive provider credentials or URLs; clients see a logical exit (`LogicalNode` with `Provider`). The provider sees one egress IP and one device per seat, however many users are behind it. Access, shaping and lending are enforced by our node, which is trusted.
2. **`direct`.** One device holds the seat and dials the provider with credentials sealed into its own `DeviceCreds`. A seat assigned to a user is delivered this way: its configs are available to that user's device directly, at any time. Also used when our entries are blocked but the provider is reachable. To keep the IP-only kill switch (`CLIENT.md` §11.2), the fetcher resolves endpoint names over DoH and delivers addresses with a short `NotAfter`; the name stays in `sni`/`host`.

### 7. Lending, loans and priority return

How a seat is shared depends on who holds it.

**Gateway seats (held by one of our servers): shared use.** Any users may use the exit, as policies allow; the provider still sees one device.

1. A seat with a beneficiary U is marked for U's devices as `Standing = reserve` (`LogicalNode` field 8): U's path engine does not offer it while U's own paths are good — the owner's balancer ranks it down.
2. When U does not use it (trusted gateway counters below `idle_bytes` and no sessions for `idle_window_sec`, default 2 h), access opens to borrowers named by policy (`ResourcePolicy.lend`, [ADR-0033](0033-policy-groups-quotas.md) §3): a group, or users whose own paths are currently degraded (a cohort flag set by authorities from aggregated telemetry).
3. As soon as U needs it (U's traffic reaches the gateway outbound — observed by our node), the gateway gives U priority locally within milliseconds: borrowers are shaped to the remainder and, with `return = immediate`, their sessions on this outbound are closed so they fail over to their own paths. Authorities only record the event.

**Direct seats (held by a user's device): temporary loan with drain.** The seat's credentials move to another device for a while, so the provider must never see two devices at once and never a rapid back-and-forth. A loan is a sequence of lease epochs (`spec/oplog` §5.2), written automatically by the hosted admin's `service` key or the `allocator_node` (`res:lease`), and enabled per resource by `Resource.loan` (`LoanParams`):

| Step | Lease state | What happens | Who confirms | Timeout (default) |
|---|---|---|---|---|
| 1. Drain owner | owner epoch `e` → `draining` | the seat leaves the owner device's balancer; its client removes the outbound from `meshbox` on the fly and closes its connections | the owner device reports `seat_drained` to an authority (signed with its bundle token); the authority publishes it as `seat/<id>/<seat>` | `drain_timeout_sec` 600: no confirmation → loan aborted, epoch `e` returns to `active` |
| 2. Lend | `e` → `released`; epoch `e+1` `active`, holder = borrower device, `beneficiary` = owner, `loan_of_epoch = e`, `not_after` = loan end | the borrower receives the credentials in its next bundle | — | `max_loan_sec` 86400 |
| 3. End of need | `e+1` → `draining` | when the borrower's own paths have been healthy for 15 min, `not_after` passes, or the owner reclaims: same drain as step 1 on the borrower | borrower `seat_drained`, or credential expiry (`NotAfter` in its bundle) | `drain_timeout_sec`; without confirmation the step waits for credential expiry |
| 4. Rest | `e+1` → `cooldown`, `cooldown_until = now + loan_cooldown_sec` | the seat is frozen, nobody holds it, so the provider does not see a quick device swap | — | `loan_cooldown_sec` 1800 |
| 5. Return | epoch `e+2` `active`, holder = the owner device of epoch `e` | the owner gets the seat back | — | — |

- **Owner priority.** If the owner needs the seat during a loan (its own paths are `suspect`/`failed` or `no_path`, reported by its client), the authority starts step 3 immediately; the rest of step 4 is shortened to `reclaim_gap_sec` (default 300). The owner may also always take the seat back by an explicit request.
- **Who is lent to.** Borrowers come from the same `ResourcePolicy.lend.to` selector; with `own_degraded`, the neediest devices first (worst own paths), within the coherence rule (§9).
- **Engine requirement.** Steps 1 and 3 need `meshbox` to remove and add outbounds without a restart; this is a requirement on the engine.
- Loans never bypass the one-holder invariant: each epoch is written only with the previous epoch's `draining`/`released`/`cooldown` op in its `Deps`.

Mechanism (marks, drain protocol, idle detector, local priority on the gateway) is core; who may borrow, thresholds and any compensation for lending are policy or business-layer parameters ([ADR-0034](0034-admin-product-and-extensions.md)).

### 8. Shrinking

The allocator never rebalances for fairness. Seats change only on events: a holder is revoked, capacity changes, an operator assigns or releases, a policy's `not_after` passes, priority return fires. When seats must be shed, candidates are sorted by the policy's `shrink_order` and removed from the tail. Built-in keys: `policy_priority desc`, `beneficiary_is_owner desc`, `last_active desc` (trusted counters only), `lease_age desc`, `group_rank asc`, tie-break `lease_id asc`. No randomness. A member reducing `pool_seats` triggers a release notice (default 24 h) before the seats are released. Contributed seats are assigned to selections (policies over groups and tags), not to hand-picked people, so that a shrink always has a sort key.

### 9. ASN and region coherence

`Resource.coherence` makes all holders of one resource look like one customer:

- `none` — no constraint (a single gateway already has one IP);
- `country` / `asn` — all holders share one cohort (country, or country + ASN). For `direct`, only devices whose cohort equals the resource's home cohort (set by the operator or by the majority of current holders) are eligible; for multi-seat `gateway`, all gateways of the resource come from one country/ASN.

A device's cohort comes from our entry nodes (`ROUTING.md` §7: IP → `(country, ASN, network_type)` in memory; the IP is not stored), not from client self-report. The typical case "one person, phone and laptop in one city" is a policy with `max_seats = 2..3` per beneficiary plus `coherence = asn`. The allocator chooses within the cohort; the compiler treats coherence as a hard condition (a holder outside the cohort gets no credentials, and an alert is raised). The default for multi-seat subscriptions is open question Q5.

### 10. Routing: no penalty for being external

- External exits have `trust_penalty = 0` by default. Differences come only from the existing uncertainty penalty of `core/path` (`CLIENT.md` §4.3): an exit measured less often is less certain, and an unprobed path cannot become primary. Once tier T1 (§11) has produced measurements, the external exit competes on equal terms.
- Traffic classes (`banking`, …) are restricted only by explicit policy (`ResourcePolicy.classes`) and by the global routing settings. Default: everything except `control-plane` (emergency fetch of an end-to-end signed bundle stays allowed).
- **Exit trust level.** Sensitive classes (banking and similar) are governed by the global routing settings, not by a fixed rule for external exits. The principle: keep one stable exit IP per user and class, and prefer exits that look legitimate. Every exit, own or external, gets an `exit_trust` level (`Node` field 12, `Resource` field 33, carried as `LogicalNode` field 9): how legitimate its IP looks — a residential or business address used by few people ranks high, an address obviously serving a VPN to thousands of users ranks low. Class policies may require a minimum `exit_trust` and IP stickiness. This is different from the existing node trust levels (`owned`/`trusted`/`untrusted`, `ROUTING.md` §2), which say who controls a node. How `exit_trust` is measured and set is specified later; until then the operator sets it.
- The `Provider` failure domain (fifth field of `PathSpec.Domain`, `LogicalNode` field 7) stays. It diversifies backups and hedged dials; it is not a penalty.
- Quota state affects routing only through pacing ([ADR-0033](0033-policy-groups-quotas.md) §4): in `reserve` mode the exit is used only on `no_path`; `paced` does not change selection, the gateway shapes; `share` offers unused traffic to the neediest users, with only a small cost bonus for them — an under-spent resource is not pushed on everyone.
- **Switching primary** between our path and an external one is symmetric: switch when the new cost is ≤ 0.85 × the current one **and** at least 10 ms better on the RTT component, sustained for 5 min with ≥ 5 measurements in the window; stay at least 10 min on a primary; switch at once when the current path fails. Example: ours at 70 ms, external at 40 ms → 43 % better → switch.

### 11. Monitoring tiers

External seats are monitored by their **holder** only (gateway node, or holding device for `direct`); authorities and testers never connect with a seat's credentials unless they are its holder — otherwise the provider sees an extra device. Probes go round-robin over the resource's endpoints with ±30 % jitter. All numbers below are defaults of the resource's monitor parameters (`Resource.monitor`, `spec/oplog` §5).

| Tier | When | Light ping (handshake + in-tunnel ping) | Connect check (full connect + `generate_204`) | Page load (TTFB + load of neutral pages from `Tactics`) | Heavy probe (256 KiB–1 MiB) |
|---|---|---|---|---|---|
| **T0 baseline** | always; our paths are fine | 1 / 30 s per resource | 1 / 2 min | 1 / 10 min | 1 / 1 h |
| **T1 watch** | our paths degraded | 1 / 10 s | 1 / 30 s | 1 / 3 min | 1 / 20 min |
| **T2 active** | external exit is primary or warm standby | as an active own path (`ROUTING.md` §6.2); passive telemetry of live traffic is the main signal | | | |

- **Budget.** Probe traffic is counted against the resource quota and capped per seat (default T0 ≤ 5 MiB/h, T1 ≤ 20 MiB/h). When the cap is reached, heavy probes stop first, then page loads.
- **Frugal profile.** For small quotas (default: quota < 1 TiB per period, or when the T0 budget would exceed 0.5 % of the quota) the frugal profile applies: ping 1 / 60 s, connect 1 / 5 min, one page 1 / 30 min, no heavy probe, ≤ 1 MiB/h per seat.
- **T0 → T1** when, for ≥ 60 s, the best own path is `suspect`/`failed` with no healthy alternative within 20 % of its cost, or its cost is ≥ 1.3 × the 24 h median for this network, or authorities flag the cohort `own_degraded`; immediately on `no_path` in any class. **T1 → T0** after 15 min of healthy own paths while the external exit is unused. **T1 → T2** when the exit is selected; **T2 → T1/T0** after 10 min unused.
- For `gateway` seats the gateway node runs the tiers; T1 is entered when any cohort eligible for the resource is flagged `own_degraded` or clients start selecting the exit.

### 12. Health and ban suspicion

The fetcher records health in the snapshot: `active`, `degraded` (last valid snapshot kept up to 24–72 h on transient errors), `quota_exhausted`, `expired`, `dead_suspected`, `banned_suspected`. Repeated `401/403/404/410` or device-limit responses on refresh, or simultaneous auth failures on ≥ 80 % of endpoints while our paths work, mark `banned_suspected`, drop the resource from delivery and alert. No automatic irreversible `Revoke`.

### 13. Fetching and parsing

- **Single fetcher.** Only `fetcher_node` (or the live authority with the lowest `node_id`, failing over only when no fresh snapshot exists for `max(2 × refresh_sec, 30 min)`) fetches `http_url` sources, so the provider sees one IP. Fetches honour `ETag`, `profile-update-interval` (clamped to 15 min–24 h), ±20 % jitter and a stable synthetic profile; never real hardware identifiers. `meshctl res refresh` refreshes from the admin machine when authorities cannot reach the URL.
- **Parser.** Raw payloads never reach `meshbox`. A pure, I/O-free, fuzz-tested allowlist parser (`core/extsub/parse`) turns input into canonical endpoints under hard limits. MVP formats: base64 or plain URI lists (`vless`, `vmess`, `trojan`, `ss`, `hysteria2`/`hy2`, `tuic`, `wireguard`, `awg`), sing-box JSON and Xray JSON (`outbounds[]` only), WireGuard/AmneziaWG `.conf`; by URL on any host, port and path, by file upload or pasted text. Next step: Clash/Mihomo YAML, `socks`, `http(s)` proxies, `anytls`, Amnezia `vpn://`. Exact grammar, limits and mandatory rejections: `spec/extsub/README.md` §5. Protocols not in the `meshbox` profile are parsed and shown as `unsupported_by_engine`, not silently dropped.
- **Plain `http://` source URLs** are allowed with a warning and the same SSRF filter (open question Q6).

### 14. Telemetry: trust and privacy

Holders and clients report per resource/exit: connection successes and failures by reason, RTT p50/p95, instantaneous goodput samples of live flows, bytes up/down per 15-minute window, monitoring tier, and the "own paths degraded" flag. No domains, destination IPs or network names. Transport: authority endpoint `POST /v1/telemetry` (canonical CBOR, authenticated by the device's `bundle_token`, batched every 15 min, every 5 min in T1/T2); before the client MVP the `meshmon` collector uses the same report format.

Trust model — client reports are **untrusted**:

1. For accounting, trusted sources win: gateway counters (our node) and provider counters. In `direct`, client bytes only **split** the provider's delta among holders; if `Σ client < 0.8 × provider delta` for ≥ 3 windows, the resource is marked `attribution_unreliable`, the delta is split equally among active holders, and an alert is raised.
2. For quality, a cohort value is the median over ≥ 5 devices, each device weighing ≤ 1/5, outliers removed (MAD).
3. A single user's reports affect only that user's own hints, never other users' views.
4. Reports are signed by the device key; revoking the device ends its telemetry.

Privacy: the sender IP is mapped to a cohort `(country, ASN, network_type)` in memory and discarded; timestamps are rounded to 60 s; raw reports are kept 14 days, aggregates 180 days. Operators see per user only traffic and quality per resource, not behaviour.

### 15. Secrets and visibility

Unchanged from the draft: `extsub_secret[g] = HKDF-SHA256(master_secret, L("extsub-secret") ‖ lp(network_id) ‖ u64(g))`, sealed only to authorities. `source_sealed`, `profile_sealed` and the snapshot use XChaCha20-Poly1305 keyed from it with context-bound AAD (`spec/extsub/README.md` §3).

| Participant | Source URL | All endpoints | Seat credentials | Quota/health |
|---|---|---|---|---|
| Admin (`meshctl`, admin app) | yes | yes | yes | yes |
| Authority | yes | yes | yes (to compile) | yes |
| Regular node | no | no | no | no |
| Gateway node (holder) | no | own seats | own seats | own seats |
| Client behind a gateway | no | no | no (logical exit only) | region/tags, `Standing` |
| Client holding a `direct` seat | no | own seat | own seat | own allowance |

Authority compromise exposes `extsub_secret[g]`; remediation is `RemoveKey(issuer, full)` + `Revoke(node)` + `RotateSecret(g+1)` and replacing the affected sources (§2).

### 16. What is enforced where

| Rule | Enforced by |
|---|---|
| One active lease per seat, sticky holder, cooldown, `allocator_node`, `@own` | authorities when materializing the log (`core/oplog` projection) and the bundle compiler |
| Credentials only to the holder; URL only to authorities and admins | `core/compile` + sealed boxes |
| One egress address and profile per seat | gateway node (`meshd` → `meshbox` outbound) |
| Coherence | allocator chooses; compiler refuses holders outside the cohort |
| Lending, priority return | gateway node, locally, from `ResourcePolicy.lend` |
| Loan of a `direct` seat (drain, cooldown, return) | allocator writes epochs; owner and borrower clients drain `meshbox` on the fly and confirm; compiler projects one holder |
| Pacing | authorities compute (`core/quota.Pace`), gateways shape, `direct` clients self-limit ([ADR-0033](0033-policy-groups-quotas.md)) |
| Monitoring tiers, switching hysteresis | path engine of clients (`core/path`) and gateways |
| Who gets a seat, shrink candidate choice | allocator of the admin product (default) or an extension ([ADR-0034](0034-admin-product-and-extensions.md)); core only validates |

Storage: `Resource`, `SeatLease` and the entities of ADR-0033 are Config Log entities; snapshots (`res/<id>/snap`), pacing state (`pace/<id>`), usage counters (`usage/res/<id>/…`), monitoring state (`mon/<id>`) and telemetry aggregates (`tele/<id>/…`) are `StateRecord`s (`CONTROL_PLANE.md` §6, `spec/extsub/README.md` §4.5). Refreshes never write to the Config Log.

### 17. Ethical and ToS boundary

Stable synthetic `x-hwid` values exist so that legitimate refreshes do not register phantom devices. MeshVPN does **not** rotate `x-hwid` or `User-Agent` to evade device limits or bans, does not spray one seat across several IPs, and respects `subscription-userinfo` and `profile-update-interval`. Multi-user `gateway` sharing of a subscription requires explicit operator confirmation and is meant for operator-owned panels, partners and multi-user tariffs.

### 18. Phasing

- **MVP (by 2026-12-31):** CLI path (`meshctl res import|source set|assign|release|policy|status|explain`); parser for URI lists/base64, sing-box and Xray JSON, `.conf`, `awg://`; `Resource`/`SeatLease` materialization with invariants; single fetcher and snapshots; `gateway` delivery; `direct` for the resource owner's devices; no external penalty and tiers T0/T1 in `core/path`; resource-level pacing modes (ADR-0033 §4, without pools); lab e2e against our own test panel.
- **Later:** admin product and extensions (ADR-0034); pools and hierarchical water-filling; lending, loans of `direct` seats and priority return; `exit_trust` measurement; client telemetry endpoint; Clash YAML and further formats; `node_traffic`.

Reference vectors (`spec/vectors/extsub/`, extensions of `oplog` and `bundle`) are added in a separate commit after this ADR is accepted.

## Decisions of the project lead (second round, 2026-12-16)

Earlier open questions Q1–Q4 are answered and folded into the Decision above:

- **Q1 lending** — `gateway` seats are shared per policy; a user's `direct` seat may be lent temporarily through the drain protocol with a configurable rest (default 30 min) and owner priority (§7).
- **Q2 pacing** — corridor 70 / 85 / 95 % with target 75 % accepted; `boost` is moderate and becomes `share`: surplus goes to the neediest users, seats are taken from those who use them least ([ADR-0033](0033-policy-groups-quotas.md) §4).
- **Q3 hosted admin service key** — may sign seat assignments, limited to `res:lease` ([ADR-0033](0033-policy-groups-quotas.md) §5).
- **Q4 banking through external exits** — decided by global routing settings using `exit_trust` and IP stickiness (§10), not by a fixed default.

## Decisions of the project lead (third round, 2026-12-16)

- **Seat limits are limits on a stable set of devices.** A provider limit such as "6 devices" means
  the devices of one person, family or small group, not 6 concurrent slots that may rotate. Over a
  billing period the provider must see a small, stable set of sources per seat, never hundreds of
  distinct IPs or devices. Consequences:
  1. `gateway` stays the default: the provider sees one egress IP and one synthetic device per seat
     for the whole lifetime of the seat, whoever is behind it.
  2. Every holder change visible to the provider (a `direct` holder change, a `direct` loan, a
     gateway node change, a new `x-hwid`) counts against a per-seat **source budget**
     (`max_sources_per_period`, default 2 new sources per 30 days). When the budget is spent, the
     allocator does not lend or rebind the seat (only revocation or a ban may still change it) and
     raises `seat_source_budget`.
  3. The gateway node of a seat is chosen once and kept (`allocator_node` sticky); moving a seat to
     another gateway is a holder change for this budget.

## Open questions

Pending project-lead decisions; the bracketed default applies until answered. ADR-0033 and ADR-0034 refer to these numbers.

| # | Question | Default |
|---|---|---|
| Q5 | Default coherence rule for multi-seat subscriptions? | [`country`] |
| Q6 | `http://` subscription URLs? | [allowed with a warning + SSRF filter] |
| Q7 | Key storage of the desktop admin app in the MVP? | [encrypted file + OS keychain] |
| Q8 | How `exit_trust` is measured (operator only, or also derived from observed user counts and IP reputation)? | [operator-set in MVP] |

## Consequences

- Seats can be issued, revoked, lent and replaced without the provider ever seeing more devices than seats: gateway seats share usage without moving credentials, and `direct` loans move credentials only through drain and rest.
- The same entities and pacing serve future limited resources (`node_traffic`), so subscriptions are not a special case in the control plane.
- `gateway` costs an extra hop and gateway bandwidth; it buys trusted accounting, shaping and lending. `direct` avoids that cost but exposes user IPs to the provider and relies on client self-limiting.
- External exits compete on measured quality; tiered monitoring keeps probe traffic small while our own paths are healthy.
- Schemas in `spec/oplog`, `spec/bundle` and `spec/extsub` stay `v0-draft` without vectors until this ADR is accepted.
