# ADR-0042: Signed Authority List Delivered in the Bundle

**Status:** accepted · 2026-12-23 · Supplements [ADR-0027](0027-control-plane-order-and-bundle.md), [ADR-0031](0031-authority-sync-v1.md), [ADR-0036](0036-sealed-device-view-and-pop.md) · Refs: #23, #19

## 1. Context

Requirement #23: a network has one authority or many, and clients and nodes keep working while any one
is reachable. The list must arrive in signed bundles, never be replaced by an empty one, and be a wire
change made before the v1 freeze.

What the code does today:

- **Devices** copy the list from the invite into `state.json` (`client/enroll/authority.go:602`,
  `store.go:99`). Only a new enrollment changes it. The invite is built from the operator's local
  `meshctl` config (`core/internal/meshctl/invite.go:125`, `store.go:29`).
- **Nodes** use a static `node.authorities`; authorities sync with a static `authority.peers`
  (`server/config/config.go:145`, `server/node/daemon.go:373`, `server/authority/sync.go:69`).
- **The bundle** names no authority. `Mirrors` (field 13) is neither set nor read by the code.
- **Trust** comes from the chain: any issuer key with `bundle:issue` may sign a bundle
  (`core/bundle/verify.go`, step 5). TLS pins an Ed25519 `sign_key` or `node_id`.
- **Failover** walks the list in stored order, directly and then over fallback channels
  (`client/enroll/authority.go:729`). `ok` or `not_modified` ends the round. A round is capped at
  3 minutes (`client/enroll/updater.go:19`), so unresponsive first entries can starve later ones.
- **`Seq` survives failover:** an authority issues `max(its own, caller's known_seq) + 1`
  (`server/authority/server.go:1025`). It answers `stale` if it lacks the caller's chain head, or has
  the same head and fewer ops (`server.go:944`).

So a second authority helps only those who were told about it when they were enrolled.

## 2. Decision

### 2.1. The list is its own admin-signed record

A new Config Log entity `AuthorityList`, one per network, holding one whole-value LWW field, written
by an ordinary `Op` that needs the scope `network:write`. It is **not** compiled by the issuer.

```
AuthorityList  { entries[1..32] }                 // replaced as a whole, never merged per entry
AuthorityEntry { 1 node_id  (32 bytes),           // req
                 2 sign_key (32 bytes),           // req: Ed25519 TLS pin
                 3 urls     [1..4]{1 url, 2 webpki (opt)} }   // req: https
```

Entries are strictly ascending by `node_id`; an empty list is invalid. A URL may be public or an
overlay address reachable only through the tunnel; callers try both as they do now. With `webpki`, the
CA certificate replaces the key pin on that URL. The order of entries carries no priority.

Operators publish with `meshctl authority publish` from the admin machine. Ops already replicate
between authorities, so no new sync protocol is needed. The web key (ADR-0041) has no
`network:write` and cannot change the list.

### 2.2. Delivery

The bundle carries the **original signed op bytes**, so the recipient verifies the admin signature
itself and the serving authority only relays.

| Recipient | Field | Visibility |
|---|---|---|
| device | `ClientView` field 11 `authority_list` | inside `SealedView`; mirrors see nothing |
| trusted node or authority | `NetworkBundle` field 18 `authority_list` | over mTLS |
| untrusted / home node | omitted | keeps configured addresses (CONTROL_PLANE §5.3) |

The field is optional on the wire: absent means "keep what you have".

### 2.3. Acceptance rules

Using the chain of the verified bundle, the recipient accepts a list only if:

1. the op decodes canonically, matches `network_id` and is an `AuthorityList` put;
2. its signer holds `network:write` and is not revoked (same signer rules as CONTROL_PLANE §4.7);
3. `Time <= now + 5 min`;
4. `(Time, Author, op_hash)` is greater than that of the stored list.

A failing list is ignored and reported; the rest of the bundle is unaffected. The stored list is
checked again whenever the chain changes; if its signer was revoked in `full` mode, it loses its
version floor, so a list published with a stolen admin key can be undone.

When using the list, skip an entry whose node has no active issuer key in the chain (label
`authority <node_id>`, authority spec §2.4). Revoking an authority therefore removes it even before a
new list arrives. If this would leave nothing, ignore the filter.

The previous list stays as a last-resort fallback until an entry of the new one has answered with a
valid bundle. This protects against a published typo cutting everyone off.

### 2.4. Stale and hostile authorities

| Threat | Outcome |
|---|---|
| Forged list, or added attacker address | Rejected: needs an admin signature. |
| Older list (rollback) | Rejected by rule 4. |
| Withheld list | The stored list stays; another authority delivers the new one. |
| Honest lagging authority | Usually answers `stale`; the caller moves on. |
| Older chain | Rejected as `stale_chain`. |
| Hostile issuer: `not_modified` forever, or old content under a higher `Seq` | **Not fully prevented.** |

The last row is a real gap: a live authority with a valid issuer key can give a device an old or
reduced view, including a removed node. The list limits the damage (the device still knows the other
authorities), rotation (§2.5) makes it ask them, and revoking the issuer key ends it once the device
receives the new chain. Comparing op history between authorities is left to a later ADR.

Split view: partitioned authorities may serve different lists. Each recipient keeps the newest one it
has seen, so it converges without coordination. `meshctl status` should warn when authorities report
different `ops_digest` or a listed authority is unreachable.

### 2.5. Selection and failover

The same rules apply to clients, nodes and `meshctl`:

- Try the last successful entry first, then the rest in random order.
- Give each address a short connect timeout (5 s) and, if a round runs out of time, start the next
  round with the entries not yet tried.
- At least once an hour, start the round with a different entry, so one authority cannot hold a caller.
- On `stale`, rejection, HTTP error or `not_modified` without a local bundle, try the next entry.
- The PoP challenge and the bundle request go to the same authority.
- `bundle_token` derives from the shared `sub_secret[g]`, so any authority accepts it.

Nodes use the union of configured addresses and the list. Authorities add listed peers to
`authority.peers`, so a new authority needs no edit on the old ones; peers still authenticate by the
`Node` entity, not by the list.

## 3. When only a limited authority is reachable

Every `meshd` authority today must have an issuer key (`server/cmd/meshd/main.go:265`) and accepts
ops; there is no read-only role. "Limited" therefore means one of:

| Reachable | Still works | Stops until the others return |
|---|---|---|
| Authority cut off from admins and peers | Bundles, subscriptions, AWG leases from its own state | Arrival of new users, revocations, nodes and lists made elsewhere |
| Authority that is not a resource's `allocator_node` or `fetcher_node` | Bundles, admin ops | New seat leases; subscription refresh if no other fetcher is available |
| Only a static mirror or file (no authority) | Importing an already signed, unexpired bundle | Anything new: bundles, PoP, revocations, subscriptions |

With no authority at all, installed bundles keep working: `not_after` (24 h by default) limits only
new imports. Short-lived data inside a bundle still ages out.

## 4. Bootstrap when every listed address is blocked

In order: keep using the installed bundle; fetch through the current tunnel (overlay URLs work there);
import a bundle delivered as a file or QR code (ADR-0027); receive a new invite carrying fresh
addresses; later, bundle mirrors on entry nodes (#19), which need no new trust.

A device that was offline while **every** authority it knows was replaced needs a new invite or an
imported bundle. `INSTALL.md` must say so and advise keeping at least one old address during a
migration. The invite format does not change; `meshctl` fills it from the published list.

## 5. Privacy and detectability

- **Every enrolled device learns every authority address and pin.** A censor who enrolls one device
  can block them all, and a seized `state.json` reveals them. Sealing does not protect against a
  member. Mirrors still learn nothing, and `manual` third-party clients never receive the list.
- **Public listeners are probeable.** A self-signed Ed25519 certificate on a public address is a
  distinctive fingerprint, and a list of such addresses lets the censor scan them (see #28).
  Recommended: publish overlay URLs, plus public URLs only on hosts that are not entry nodes and are
  dispensable; never a public URL for an authority on an entry node (authority spec §2.5).
- **More dials mean more signal.** Failover over ten addresses is a visible pattern; keep rounds
  sequential and jittered, and do not probe all entries in parallel.

## 6. Options considered

| Option | Assessment |
|---|---|
| A. Issuer compiles the list from `Node` entities into each bundle | Simplest, but one hostile authority can redirect or isolate every device it serves. Rejected. |
| B. Admin-signed record in the Config Log, relayed in bundles | **Chosen.** Cannot be forged by authorities; reuses signing, sync and revocation. Costs a manual publish step. |
| C. Standalone signed file with its own counter | Same safety, but needs new replication and counter coordination between admins. |
| D. Derive from issuer keys in the chain, URLs in the key label | Changes need `root`; labels are not for addresses. Used only as the revocation filter. |
| E. Different subset per device bucket | Limits exposure, but breaks "any one reachable" for that device. Deferred. |

## 7. Implementation plan

Each step is its own commit; wire work comes first.

1. **Spec:** entity and field numbers in `spec/oplog`; `ClientView` 11, `NetworkBundle` 18 and the
   acceptance rules in `spec/bundle`; selection rules in the authority spec; `spec/CHANGELOG.md`.
2. **Vectors** (separate commit): valid, empty, unsorted, wrong scope, revoked signer, rollback,
   future time, absent field.
3. **`core`:** the entity, list verification and ordering, bundle fields; property test that any
   delivery order gives the same stored list; simulator case with a partitioned and a hostile authority.
4. **`core/compile` and `server/authority`:** attach the winning op by audience.
5. **`meshctl`:** `authority publish`, invites from the published list, `doctor` warnings (URL with no
   matching `authority` node, list differs from local config).
6. **`client`:** persist list and fallback atomically; new selection order.
7. **`server`:** node and peer use of the list, persisted beside node state.
8. **Docs and lab:** `INSTALL.md`; a scenario that replaces all original authorities one by one.

## 8. Questions put to the project lead

The ADR was accepted as written (decision comment on #23); the suggested answers below apply.

1. Is it acceptable that anyone who joins the network can see the addresses of all authorities?
   *Suggested:* yes for now, and keep authorities on addresses you can afford to lose.
2. Should adding or removing an authority need a separate publish command, or happen automatically?
   *Suggested:* a command, because automatic lists would let a compromised authority edit them.
3. Should servers you do not fully trust also receive the list? Without it, they stop working if all
   the authorities written in their config are replaced. *Suggested:* no; update their config by hand.
4. Who may publish the list: any admin with network settings rights, or only the offline root key?
   *Suggested:* admin, so a blocked address can be replaced quickly.
5. Can we accept for v1 that a taken-over authority may hand out outdated settings until you revoke
   it? *Suggested:* yes, and track a stronger check as a separate task.
