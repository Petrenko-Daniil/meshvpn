# ADR-0041: Restricted Signing Key Held by the Web Server

**Status:** proposed · 2026-12-23 · Supplements [ADR-0034](0034-admin-product-and-extensions.md) §4, [ADR-0037](0037-admin-stack-laravel-for-go.md) §3 · Resolves ADR-0037 Q-C (format of the web key) · Refs: #25

## 1. Context

ADR-0034 §4 and ADR-0037 §3 say the hosted web admin never holds the `root` key and signs only through a scoped key, but they leave the "format of delegation" to a future proposal (ADR-0037 Q-C). Issue #25 asks for that proposal.

State of `core` today:
- `Op.Delegation` (field 8) and the `session` role are **reserved and rejected**: `core/oplog` returns `unsupported_delegation`. Nothing in this ADR enables them.
- The Trust Chain already supports `service` keys (weight 0) with explicit scopes, `@own` qualifiers for `res:*` scopes, `NotAfter`, `UpdateKey`, and `RemoveKey` in `forward` / `full` modes with `Reassert` recovery ([CONTROL_PLANE.md](../CONTROL_PLANE.md) §3.2, §3.3, §3.7).

## 2. Decision

The web server holds **one ordinary Trust Chain key**, not a delegation:

- Type `ed25519`, role `service`, **weight 0**, label `web` (non-secret), added by `root` with `AddKey`.
- It is **not** a `session` key and uses no `Op.Delegation`. Authorization is the existing rule "author holds the required scope" ([CONTROL_PLANE.md](../CONTROL_PLANE.md) §4.7), so the web key is a different instance of the key model used by authority issuer keys.
- The private key is generated on the web server host, never leaves it, and the public key is submitted to the operator, who adds it with `meshctl` on the operator machine. No key material is ever transported to the server by the operator.
- One key per web deployment. Several instances use several keys, each independently revocable.

## 3. Exact scope

| Scope | Purpose | Notes |
|---|---|---|
| `res:lease` | assign / release resource seats and sign loan epochs ([ADR-0032](0032-external-subscriptions.md) §7) | network-wide; seat invariants are enforced by `core`, not by the web server |
| `res:policy@own` | policies and quota pools for entities the web key itself created | bound to the immutable `creator_key` |
| `res:write@own` | **optional**, only if the web product creates resources itself | omitted by default |
| ~~`users:write`~~ `users:create` | lets the web key add users from the hosted web UI (owner decision, 2026-12-23: add users from the web, global/network settings from the app) | **Superseded 2026-12-24 by the Addendum below (meshvpn#34).** The paragraph that followed described `users:write` as broader than "add users" and asked the project lead to decide; the lead ordered a narrower scope instead of accepting it as-is. The granted scope is now `users:create`, not `users:write`: see the Addendum for its exact semantics and why. |

The key carries exactly these strings in `KeyDef.Scopes` (strictly byte-ascending, unique). Anything else requires a new chain `UpdateKey` by `root` and a new ADR if it widens the list above.

## 4. What the key can never do

Enforced by `core` validation, not by web code:

- Mutate the Trust Chain: add, remove or update keys, change thresholds or params (`chain:*`). Weight 0 contributes nothing toward `ChainThreshold`.
- Sign `users:secrets`, `nodes:write`, `nodes:revoke`, `policy:write`, `tactics:write`, `billing:write`, `network:write` operations, i.e. everything ADR-0034 §4 reserves for people except the `users:create` grant in §3 (owner decision, 2026-12-23: users are managed from the web; global network settings stay app-only; owner decision, 2026-12-24: that grant is the narrower `users:create`, see the Addendum).
- **Since the Addendum (2026-12-24):** edit or tombstone a `User`/`Device` it did not itself create, revoke any `Device`, or touch `Group` at all — `users:create` authorizes creation only (README `spec/oplog/README.md` §5.2, §6 step 8c).
- Hold or derive `master_secret`, `sub_secret[g]`, `K_N[g]`, or any node/device key; rotate secret generations.
- Issue bundles (`bundle:issue`), allocate AWG leases (`awg:lease`), or sign Config Log checkpoints (`log:checkpoint`, `AnchorLog`).
- Touch resources created by other keys under an `@own` scope, or change `creator_key`.
- Give one seat to two holders, bypass cooldown/stickiness, or reveal a source URL (invariants of ADR-0032/0033 hold for every author).
- Act as another author or create `Op.Delegation`/`session` keys (rejected in core).

The web backend also never holds the `root` or any `recovery` key, and never shells out to `meshctl` (ADR-0037 §3).

## 5. Revocation

- **Planned rotation:** `AddKey` for the new key, then `RemoveKey{mode: forward}` for the old key; earlier ops stay valid.
- **Suspected compromise:** `RemoveKey{mode: full}` signed by `root`/quorum. All ops by the key become invalid unless covered by an anchored `Checkpoint` (§3.7); `meshctl recover` computes the diff and signs a `Reassert` of the legitimate entities from an `admin` key. Revocation is deactivating and permanent; a revoked key cannot be re-added.
- **Bounded lifetime:** the key is created with `NotAfter` (default 90 days). Config Log validation rejects ops after it, so a forgotten or leaked key expires even if nobody notices.
- **Emergency pause without chain change:** the operator can stop the web service and delete the key file; this is not a revocation and does not replace `RemoveKey`.
- Anchored checkpoints are made regularly, so a `full` revocation bounds the invalid window.

## 6. Audit

- Every op signed by the web key records its `SignerID`, so the Config Log itself proves which ops the web key authored; no web-side claim is needed.
- The admin database keeps an append-only audit log: web user (login account), request id, op hash, time. Web accounts and sessions grant nothing in the protocol (ADR-0034 §4); the audit log links people to ops, the chain proves the signer.
- `meshctl` can list all ops by key id (`web` label) and detect ops outside the expected scopes, which must not occur because `core` rejects them.
- Audit entries and logs contain no private keys, secrets or credentials.

## 7. Compromise analysis

| Compromise | Attacker can | Attacker cannot | Response |
|---|---|---|---|
| Web process or host (key readable) | sign `res:lease` ops and `res:policy@own` for own entities until revoked: reassign seats within policy, release seats, create bad policies on own entities, spam ops; and, **since the Addendum, `users:create` ops only:** add users and their first device, and re-`Put` (amend) a `User`/`Device` it created itself | everything in §4; reach `root`; read user secrets or credentials (`users:secrets` stays reserved — no `master_secret` or credential access); alter policies of entities created by others; **edit or tombstone a `User`/`Device` it did not create, revoke any `Device`, or touch `Group` at all (closed by the Addendum: this row previously also listed these as things the attacker could do, when the grant was `users:write`)** | `RemoveKey{full}`, `Reassert`, rotate key, review audit |
| Web database leak | read audit log, accounts | sign anything (key is not in the database) | rotate account credentials |
| Web login account stolen | request actions the account's UI permits | exceed the web key's scope | disable the account; revoke key only if the key was exposed |
| Operator machine / root key | everything | n/a | out of scope; see [CONTROL_PLANE.md](../CONTROL_PLANE.md) §3.7 |

Worst case is bounded: seats are distributed badly **within allowed policies**, as ADR-0034 §1 already states for a faulty extension. No loss of confidentiality of user secrets, no chain takeover.

Residual risks: seat denial of service by mass release; op spam (mitigated by authority rate limits and bounded ops per key, see §9); a key file stolen without detection until `NotAfter`.

## 8. Relation to other decisions

- **Delegation in core:** `Op.Delegation` and `session` stay reserved and rejected. This ADR needs no change to them. If delegation is later enabled, it is a separate ADR and may serve per-member `@own` access (ADR-0033 §5), not the web server's own key.
- **ADR-0034 §4:** this is the hosted-mode `service` key "limited to `res:lease`" made concrete, including the optional `res:policy@own` and, by owner decision 2026-12-23 (narrowed by owner decision 2026-12-24, see the Addendum), `users:create`. The wording "delegated administrators" there refers to web accounts, not to protocol delegation. ADR-0034 §4's own sentence "Dangerous operations (users, keys, network-wide policies) are signed only by people in the desktop app or `meshctl`" predates that decision and, for the `users` part only, is superseded by this ADR, the normal way a later ADR narrows an earlier one (AGENTS.md §1: "a decision changes only through a new ADR, never by silently editing an old one"; newer decisions override older ones). ADR-0034's text itself is left untouched here — this ADR is the new decision — but whoever next revises ADR-0034 or folds it into a spec should update that sentence to read "keys and network-wide policies" (drop "users") so the two documents stop disagreeing in prose. `keys` and `network-wide policies` remain people-only, unchanged.
- **ADR-0037 §3:** "scoped delegated admin or service keys" is read as "scoped chain `service` keys" and Q-C is closed by this ADR. Q-B (local instance holding a root key) is unaffected.
- **ADR-0032 / 0033:** scopes and `@own` semantics are unchanged.

## 9. Format changes

As originally written, none were required beyond existing wire formats (`KeyDef`, `AddKey`, `RemoveKey`, `UpdateKey`, `NotAfter`, scopes); that stayed true for `res:lease`, `res:policy@own` and `res:write@own`. **The Addendum below changed this for the `users:*` grant**: `users:create` is a new `spec/oplog` scope with two new optional fields each on `User` and `Device` (`creator_key`, `id_nonce`), done the `v0-draft` way — vectors regenerated in a separate commit, `spec/CHANGELOG.md` entry, spec text updated, implementation last (meshvpn#34). ADR-0021 and ADR-0016 are untouched. Further candidates, only if needed and each by its own issue:

- a per-key rate cap in chain params (not proposed now);
- a validation vector for "service key with weight 0 cannot sign chain AUMs" and "web key cannot sign `bundle:issue`" if not already covered by `spec/vectors/chain` and `spec/vectors/oplog`.

## 10. Implementation steps

1. Review and accept this ADR (project lead).
2. `spec/`: confirm existing vectors cover the §4 negatives; add missing ones in a separate commit before any code change.
3. `core/`: implement and test the scope matrix of the `web` key: allowed `res:lease`, `res:policy@own`, `users:create` (create-only, §6 step 8c, meshvpn#34); rejected set of §4; `NotAfter` expiry; `full` revocation and `Reassert`.
4. `meshctl`: command to add the web key from a public key with the scope set and `NotAfter`; command to rotate and to revoke.
5. Admin backend: generate and store the key on the server (file mode `0600`, service user only); sign through Go core packages; write the audit log.
6. Document operator runbook (rotation, compromise) in docs without real addresses.
7. Update ADR-0034 / ADR-0037 cross references after acceptance.

## 11. Consequences

- The web product can run a round-the-clock allocator without ever holding a key that can harm the chain, users or secrets.
- No new cryptographic format and no delegation machinery in v1.
- Per-member web signing (`@own` by session keys) stays unsolved until delegation is separately decided; members use the administrator-mediated path.

## 12. Open questions

- **Q1.** Is `res:write@own` part of the default web key or only on request? Default: omitted.
- **Q2.** Default `NotAfter`: 90 days with a manual rotation, or shorter with automated rotation? Default: 90 days.
- **Q3.** Do we want an on-chain per-key rate limit, or is authority-side rate limiting enough? Default: authority side.

## Addendum (2026-12-24): `users:create` replaces the `users:write` grant

**This section amends §3's `users:write` row and §4, §7, §8, §9, §10 above** (each marked in place),
rather than silently rewriting them (AGENTS.md §1). Follow-up to meshvpn#34 and the §3/§8 flags this
ADR already carried: §3 named `users:write` as "broader than 'add users'" and left narrowing it to "a
`core`/`spec` change and a separate ADR"; §8 likewise flagged it for a later pass. The project lead's
decision (2026-12-24): do not accept `users:write` as-is; commission the narrower scope instead
(meshvpn#34).

**Decision.** The web key's grant in §3 is `users:create`, not `users:write`. `users:create` is a new
`spec/oplog` scope (`spec/oplog/README.md` §5.2, §6 steps 3, 8c; `spec/CHANGELOG.md`) that
authorizes only `Put` of a `User` and `Put` of a `Device`, and only when the op is self-created: it
must carry `creator_key = Author.Key` and `id_nonce` (so `Entity.ID` is derived the same way as
`Resource`/`ResourcePolicy`/`QuotaPool` already are), and a `Device` additionally needs its named
`User`'s own creation `Put` (by the same author) among `Deps`. Concretely the web key can:

- create a new `User` and enroll its first `Device` in one logical step (two ops linked by `Deps`);
- re-`Put` (amend) a `User`/`Device` id it created itself, by repeating its own `creator_key`/
  `id_nonce` on every such op — the same boundary `res:write@own` already has elsewhere in this
  scope family: it proves it created that id, not that this is the first `Put` of it, so it can
  amend only what it created, nothing it did not create;

and, unlike `users:write`, it can never: edit or tombstone a `User`/`Device` it did not create,
revoke any `Device`, or touch `Group` at all (`no_scope`/`not_creator`, never reaching that data).

**Why not `users:write@own`.** The existing `@own` qualifier (§5.2) only ever narrows an
already-granted scope to entities the holder created; it does not by itself remove `Tombstone`,
`Revoke` or `Group` access, all of which `users:write` carries. A bespoke scope name
(`users:create`) was clearer to define and to audit than trying to make `@own` do double duty here.

**Implementation.** Spec text + `spec/CHANGELOG.md` (meshvpn-spec, separate commit), vectors
(meshvpn-spec, separate commit: `resources.json` `webkey-*` cases), `core/oplog` (meshvpn-core,
separate commit: `not_creator` check, `TestCreateScope`). Both the vector generator
(`gen_reference.py --check`) and the independent reader (`read_reference.py`) agree with the Go
implementation.

**Consequence for §7's compromise table.** A compromised web host can now add users and their own
first device and amend what it created; it can no longer edit/tombstone other users, revoke
devices or touch groups — closing the gap §3 and §7 originally flagged as open.
