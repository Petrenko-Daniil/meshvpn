# ADR-0033: Groups, Resource Policies and Quota Pacing

**Status:** accepted · 2026-12-16 (owner decisions of the second and third rounds applied) · Supplements [ADR-0003](0003-control-plane-crdt.md), [ADR-0032](0032-external-subscriptions.md) · Related: [ADR-0034](0034-admin-product-and-extensions.md) · Spec: [CONTROL_PLANE.md](../CONTROL_PLANE.md) §3.3, §4.6a, `spec/oplog/README.md` §5/§5.3, `spec/extsub/README.md` §4.5 · Refs: #8

## Context

[ADR-0032](0032-external-subscriptions.md) defines resources and seats. Who may use a resource, in which order seats are issued and shed, how a traffic quota is shared, and who may change all of this must be expressible without a new entity per feature: the project lead expects many settings that will be tuned finely. Requirements:

- user groups and server groups are separate, so limits can be set for each side separately; tags and subgroups may mix users and servers;
- seats are assigned to selections (groups, tags), not hand-picked people, so a shrink always has a sort key;
- a quota (500 GB on one subscription, 10 TB on another) is shared intelligently: aim to use most of it (about 70–80 %) by the end of the period; one heavy consumer may use a lot when others use little; limit only when the forecast says the quota will not last;
- the same mechanism must apply to our servers using seats as exits for the network;
- delegated administrators may manage all resources or only their own.

## Decision

### 1. Groups

`Group` (`spec/oplog` entity `9`, scope `users:write`) has a `name`, a `kind` (`1 user` | `2 node`), an optional `rank` (ordering key for shrinking and weighting) and `tags`. `kind` is fixed by the first `Put` that sets it (first-writer by op order); later different values are ignored and reported by `meshctl explain`.

Membership lives on the member: `User.groups` (new field, scope `users:write`) and `Node.groups` (new field, scope `nodes:write`), each a sorted whole-value list of group ids. A user listing a `node` group, or a node listing a `user` group, is ignored for that entry. User groups and node groups never mix, so limits for "our servers" and for "people" are always set separately.

### 2. Tags and selectors

A **tag** is a text label `[a-z0-9._:-]{1,64}`, conventionally `namespace:value` (`geo:de`, `tier:vip`, `use:ai`). Tags may be put on users (new field `User.tags`), nodes (`Node.tags`, existing), groups and resources. Tags are the mixed layer: one tag may select both users and servers (a "subgroup" across sides).

One `Selector` record is used everywhere a set of subjects is needed (`spec/oplog` §5.3):

```
Selector { users[], user_groups[], nodes[], node_groups[], tags[], all (users | nodes | both) }
```

It matches the union of its parts; an empty selector matches nothing. `ResourceSelector { resources[], tags[], kinds[] }` selects resources the same way. Exclusions are expressed with `deny` policies, not inside selectors.

### 3. `ResourcePolicy`

`ResourcePolicy` (`spec/oplog` entity `10`, scope `res:policy`) states who may do what with which resources:

| Field | Meaning |
|---|---|
| `resources` | `ResourceSelector` |
| `subjects` | `Selector` |
| `role` | `1 beneficiary` (may receive seats or access), `2 borrower` (may use idle lent seats), `3 holder_candidate` (node may hold `gateway` seats) |
| `effect` | `1 allow` \| `2 deny` |
| `priority` | higher is served first when seats are short; also the first shrink key |
| `max_seats` | per subject (user or node) |
| `classes` | allowed traffic classes (whole-value; omitted = default of ADR-0032 §10) |
| `shrink_order` | sort keys of ADR-0032 §8 |
| `lend` | `{ enabled, to: Selector, idle_window_sec, idle_bytes, return: immediate \| after_dwell, dwell_sec }` |
| `not_after` | the policy stops applying after this time |

Evaluation for `(subject, resource, role)`: collect matching policies; the highest `priority` decides; at equal priority `deny` beats `allow`; a `deny` written by a key without the `@own` qualifier always beats an `allow` written under `@own` (the network sets the ceiling, owners decide inside it). No matching `allow` means no access. Evaluation is a pure function in `core` used by the compiler (to check), the gateway (to enforce access and lending) and the allocator (to choose).

### 4. Quota pools and pacing

#### 4.1. `QuotaPool`

`QuotaPool` (`spec/oplog` entity `11`, scope `res:policy`) divides one resource's quota:

| Field | Meaning |
|---|---|
| `resources` | `ResourceSelector`; the pool applies to each selected resource separately |
| `side` | `1 users` \| `2 nodes` — user pools and server pools are separate trees |
| `parent` | optional parent pool (same side) for nested pools |
| `members` | `Selector` of consumers |
| `guaranteed_ppm` | share of the parent's entitlement guaranteed to this pool |
| `ceil_ppm` | borrow ceiling: the pool never gets more than this share of the parent's entitlement |
| `weight` | share of borrowed slack among pools that need more |
| `weight_mode` | `1 equal`, `2 by_group_rank`, `3 extension` (weights supplied by the admin product) |
| `member_cap_bytes` | optional hard cap per member per period |
| `lend_slack` | default `true`: a pool's expected unused entitlement may be borrowed by siblings |

The tree is: resource → side pools (`users`, `nodes`) → nested pools → consumers. A consumer is a holder × beneficiary pair; behind a `gateway` it is each user (`uid_N`) or node using the exit. Without any pool, all consumers of a resource share one implicit pool with equal weights.

#### 4.2. Pacing: `core/quota.Pace`

`Pace` is a pure, deterministic function in `core/quota` (integer arithmetic: bytes, bytes/s, ppm; no wall clock — `now` is an input). Authorities evaluate it every Δ = 15 min per resource and publish the result as `StateRecord` `pace/<resource_id>`; gateways shape by it, `direct` clients self-limit by it. Policy parameters (`Resource.pacing`, `spec/oplog` §5) with defaults:

| Parameter | Default |
|---|---|
| `lo` — lower bound of the target corridor | 70 % |
| `target` — set point | 75 % |
| `hi` — upper bound of the corridor | 85 % |
| `cap` — hard ceiling, the rest is an emergency reserve for beneficiaries | 95 % |
| `share` enabled, maximum cost bonus for needy consumers | yes, 5 % |
| burst window of token buckets | 30 min |

Inputs for resource r at time t: quota `Q` (the smaller of `quota_bytes` and provider `total`; no quota → mode `free`); period `[T_s, T_e)` (rolling 30 days when unknown); used bytes `U = max(provider used, Σ trusted gateway counters + attributed direct usage)` (ADR-0032 §14); per consumer i: demand `d_i` (EWMA over 1 h of traffic offered before shaping), weight `w_i`, pool; a weekly demand profile `h(τ)` per hour of week (smoothed over past periods, uniform without history).

**Step 1 — forecast and mode.** `P = U + Σ_{τ ∈ [t, T_e)} D̂ · h(τ) / h(t)`, where `D̂ = Σ d_i` is current demand. Demand is profile-normalised: each history bucket is first rescaled to the weight of the current hour (`bucket · h(t) / h(bucket)`) and only then smoothed by the EWMA; a plain EWMA lags the profile and overestimates demand right after a peak (measured: ≈ 5× at night after the evening peak). Then:

```
reserve  if U ≥ cap·Q          (only no_path traffic, only beneficiaries)
paced    if P > hi·Q   (leave paced only when P ≤ target·Q)
share    if P < lo·Q and share is enabled
free     otherwise
```

A mode change needs two consecutive evaluations, except entering `reserve`, which is immediate. Exiting `paced` uses the lower threshold `target` (hysteresis): with exit at `hi` the forecast re-enters the corridor near the period end, the mode turns `free` and usage runs up to `hi` (simulation: 84–85 % instead of 75 %).

**Step 2 — budget (`paced`).** Remaining entitlement `E = max(target·Q − U, 0)`, spread over the rest of the period by the profile: rate budget `R(τ) = E · h(τ) / Σ_{τ' ∈ [t, T_e)} h(τ')` per hour.

**Step 3 — hierarchical water-filling over pools.** At each level, with parent entitlement `E_parent` (`E` at the root):
1. each child pool c gets entitlement `E_c = guaranteed_ppm_c · E_parent`, minus its own usage this period;
2. its forecast need `F_c` is computed as in step 1 from its consumers;
3. slack `S_c = max(E_c − F_c, 0)` if `lend_slack`, else 0 — the expected unused part is lent, not lost (this is what lets a user pool and a server pool borrow from each other);
4. pools with `F_c > E_c` share `Σ S` in proportion to `weight`, each up to `ceil_ppm_c · E_parent`;
5. the pool's rate budget follows from its final entitlement as in step 2.

**Step 4 — consumers.** Inside a pool with rate budget `B`, find the level λ with `Σ min(d_i, λ · w_i) = B` and give `a_i = min(d_i, λ · w_i)` (also bounded by `member_cap_bytes` left). Light consumers (`d_i < λ · w_i`) are not limited at all; only the heaviest are. Sorting makes this O(n log n). Each `a_i` becomes a token bucket with burst `a_i × 30 min`, so short bursts are never cut.

**`free` and `share`.** No shaping (member caps still apply). A resource is **not** pushed on everyone merely because it is under-spent. Instead `share` hands the surplus to those who need it:
1. **Offer to the neediest.** Consumers whose own paths are poor (cohort flag `own_degraded`, tier T1, or worst recent cost) become eligible borrowers of gateway seats, and only for them the resource gets a small cost bonus (up to `ShareBonusMaxPPM`, default 5 %, proportional to the forecast shortfall `(lo·Q − P) / (lo·Q)`).
2. **Take from the least active.** When eligible needy users outnumber free seats, the allocator frees seats held by beneficiaries who use them least (shrink key `usage_asc`, trusted counters) — for `direct` seats by a loan with drain and rest ([ADR-0032](0032-external-subscriptions.md) §7), never by an abrupt swap.
`bulk`/`streaming` stay as policy sets them. This is consistent with "no penalty for being external": nothing is penalized, surplus is redistributed.

**Example.** 500 GB per 30 days; on day 10, 60 GB used, demand 20 GB/day: `P = 460 GB > 425 GB` → `paced`; `E = 375 − 60 = 315 GB` over 20 days ≈ 15.7 GB/day; two heavy consumers at 8 GB/day are cut to about 6 GB/day, the rest notice nothing. A 10 TB resource with the same demand is in `share`: its surplus is offered to users with poor own paths, not forced on everyone.

**Enforcement.**
- `gateway`: the gateway shapes per consumer by `pace/<id>` — trusted and exact.
- `direct`: the client receives its allowance and limits itself; a dishonest client is bounded only at resource level (provider counters drive the mode for all holders) and by down-ranking the resource in its next bundle.
- Probe traffic of monitoring tiers (ADR-0032 §11) is part of `U`.

The same `Pace` serves `node_traffic` resources (hosting caps on our own nodes).

**MVP.** `Pace` v0 computes modes and a whole-seat rate at resource level (steps 1–2); pools and step 3–4 follow.

### 5. Permissions

New scopes (CONTROL_PLANE §3.3):

| Scope | Allows |
|---|---|
| `res:write` | `Put`/`Tombstone`/`Revoke` of `Resource`; manual reset of a `manual_only` seat |
| `res:lease` | `Put`/`Tombstone` of `SeatLease` |
| `res:policy` | `Put`/`Tombstone` of `ResourcePolicy` and `QuotaPool` |

Each may be granted with the qualifier **`@own`** (`res:write@own`, `res:lease@own`, `res:policy@own`): the op is valid only on entities the author created. Because entity ids of `Resource`, `ResourcePolicy` and `QuotaPool` are derived from an immutable `creator_key` (ADR-0032 §1), the check is local and deterministic:

- `Resource`: `Entity.ID` derives from `Author.Key` and the op's (or its `Deps`' creation op's) `id_nonce`;
- `SeatLease`: the op carries its identity fields and its `Deps` contain the creation op of its resource with `creator_key = Author.Key`;
- `ResourcePolicy` / `QuotaPool`: the entity id derives from `Author.Key`, and `resources` lists only explicit resource ids whose creation ops (in `Deps`) have `creator_key = Author.Key` (no tag or kind selectors under `@own`).

Roles map onto these scopes:

| Role | Keys and scopes |
|---|---|
| Network owner | `root` / `admin` keys: everything |
| Delegated admin, all resources | admin key with `res:write`, `res:lease`, `res:policy` |
| Delegated admin, own resources | admin key with the `@own` variants |
| Hosted admin service | `service` key, weight 0, `res:lease` only (decided, ADR-0032 Q3); signs seat assignments and loan epochs |
| Member with own subscription | MVP: through an administrator; later a `session` key (`Op.Delegation`) with `@own` scopes in the admin app |
| Authority with `allocator_node` | its issuer key additionally holds `res:lease` (ADR-0031 §5) |

Finer business roles (for example "manager of group X may assign only within X") live in the admin product or its extensions ([ADR-0034](0034-admin-product-and-extensions.md)): the admin server simply does not sign what a role does not allow. Core guarantees the ceiling; the admin product decides inside it.

### 6. Storage

`Group`, `ResourcePolicy`, `QuotaPool` and the new fields `User.groups`, `User.tags`, `Node.groups` are Config Log entities and fields: they must be enforced by nodes and survive the loss of any admin server. Pacing state (`pace/<id>`) and per-consumer usage (`usage/res/<id>/…`) are `StateRecord`s; they change every few minutes and never enter the log.

## Decisions of the project lead (third round, 2026-12-16)

- **Groups are a separate feature** (who may use what); they do not define quotas by themselves.
- **Quotas are a "fair use" calculation per period.** Pacing computes how far usage may exceed the
  fair share within the month, both per group and for the resource (subscription) as a whole; the
  resource total is the hard bound, group shares are computed inside it.

## Open questions

See ADR-0032 for the full list. Relevant here (default in brackets):

Decided by the project lead (2026-12-16) and folded in above: corridor 70 / 85 / 95 % with target 75 %; moderate `share` instead of `boost` (Q2); hosted admin service key limited to `res:lease` (Q3); lending of `direct` seats by loans with drain (Q1).

No open questions remain specific to this ADR; see ADR-0032 for Q5–Q8.

## Consequences

- One selector language and three entities cover access, seat priority, lending and quota sharing; new knobs become fields, not entities.
- Quotas are used close to the target without punishing light users; heavy users are limited only when the forecast requires it.
- User and server pools are separate but can lend each other expected slack, so neither side wastes paid capacity.
- `@own` delegation is checked without global state, so it cannot be raced by back-dated ops.
- Whole-value lists (`groups`, `tags`) lose concurrent edits to the same list; acceptable for administrative fields in v0.
