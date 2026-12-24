# MeshVPN Control Plane Specification (v0.2)

> Authoritative decisions: [adr/](adr/README.md). Format status: `spec/` v0-draft until volunteer migration.

The control plane manages identity, authorization, node/user configuration, and state distribution without carrying user data traffic. It consists of three replicated stores:

| Store | Contents | Churn | Consistency |
|---|---|---|---|
| **Trust Chain** | Root, recovery, admin, and service keys; weights and scopes | Low (monthly) | Linear hash chain with deterministic fork resolution |
| **Config Log** | Nodes, users, devices, groups, plans, policies, tactics | High (up to thousands/day) | Signed ops → CRDT (per-field LWW, monotonic sets) |
| **State Gossip** | Node endpoints, health, usage counters, probes, route plans | Continuous (seconds–minutes) | Latest value per `(origin, key)` with TTL; non-log |

Properties: only authorized keyholders mutate network state; no quorum or leader is required (the network operates while any single authority survives); every record verifies back to the genesis root key; admin devices hold a full encrypted replica for disaster recovery.

---

## 1. Terminology

| Term | Meaning |
|---|---|
| **Network** | Independent instance identified by `network_id = hash(genesis)` |
| **Authority** | Node with `authority` role: full replica, token/bundle issuance, API, subscriptions |
| **Node** | Server or device acting as `entry`, `relay`, `exit`, `home`, or `probe` |
| **Device** | End-user client device (phone, desktop, router in client mode) |
| **Signer** | Keyholder signing records: trust-chain key, node key, or device key |
| **Op** | Signed operation in the Config Log |
| **AUM** | Authority Update Message in the Trust Chain |
| **HLC** | Hybrid Logical Clock: 48-bit millisecond timestamp + 16-bit counter |

---

## 2. Cryptography and Encoding

| Primitive | Choice | Notes |
|---|---|---|
| Signatures | Ed25519 verified per **ZIP-215** (`hdevalence/ed25519consensus`) | Deterministic validation across all implementations |
| Hardware admin keys | WebAuthn (`ES256` / `Ed25519`) | Key types 2 and 3 reserved in wire format (ADR-0007) |
| Recipient encryption | X25519 + XChaCha20-Poly1305 (sealed box) | Distributes secrets to specific nodes/authorities |
| Hash (chain/log) | BLAKE2b-256 | Used for AUM/Op identity and digests |
| Serialization | **Canonical CBOR** (deterministic encoding, integer keys) | Identical bytes produce identical hashes |
| Identity & signing input | `hash(record without signatures)` — deduplication key, tie-breaker, state-digest input; signed message uses domain label `L(<record_type>) ‖ hash` | Prevents signature malleability from mutating record identity (ADR-0017, ADR-0021) |

Schema evolution: CBOR field keys are never reused; new fields are optional; floats are forbidden; unknown fields are **preserved and included in the hash** while ignored by older logic so relays forward newer records without invalidating signatures. Reference test vectors live in `spec/vectors/`.

---

## 3. Trust Chain

### 3.1. Overview

The Trust Chain is a hash-linked sequence of AUM records anchored at `Genesis`. Each AUM references `Prev` and must carry signatures of sufficient weight from keys active in the parent state.

### 3.2. Key Roles

| Role | Storage | Typical Weight | Purpose |
|---|---|---|---|
| `root` | Offline (hardware token / air-gapped backup) | 100 | Chain mutations: add/remove keys, update thresholds, anchor log checkpoints |
| `recovery` (0..N) | Trusted custodians / offline vaults | 50 each | M-of-N recovery quorum replacing `root` if lost |
| `admin` | Admin workstation | 10 | Sign Config Log ops within granted scopes |
| `service` | External system (e.g., billing) | 1 | Narrow automation scopes |
| `session` | Ephemeral environment (hours) | 0 | Off-chain delegated key inside `Op.Delegation` (§4.4) |

Only `root`, `recovery`, `admin`, and `service` keys live in the Trust Chain.

### 3.3. Scopes

```
chain:*         — mutate the trust chain (root or recovery quorum only)
nodes:write     — add/update nodes, roles, trust levels
nodes:revoke    — revoke nodes
users:write     — manage users, groups, devices
users:secrets   — hold master_secret, rotate secret generations, reissue pinned credentials
policy:write    — access and routing policies
tactics:write   — per-ASN transport parameters
billing:write   — plans, assignments, billing records
network:write   — global network settings
log:checkpoint  — sign Config Log checkpoints (§4.9)
bundle:issue    — sign ClientView bundles for devices (spec/bundle, ADR-0027)
awg:lease       — allocate and release AmneziaWG address leases (ADR-0018, ADR-0030)
res:write       — create, update and revoke resources (ADR-0032)
res:lease       — assign and release resource seats (ADR-0032)
res:policy      — resource policies and quota pools (ADR-0033)
```

Qualifier `@own` (ADR-0033 §5): a `res:*` scope written as `res:write@own`, `res:lease@own`
or `res:policy@own` applies only to entities whose immutable `creator_key` is the author's key
(`spec/oplog/README.md` §5.2).

### 3.4. AUM Wire Structure

Normative specification per [ADR-0021](adr/0021-aum-wire-format.md). Reference generator: `spec/vectors/chain/gen_reference.py`; vectors: `spec/vectors/chain/*.json` (vectors are authoritative on any discrepancy). Encoding follows [ADR-0016](adr/0016-canonical-cbor-rules.md): canonical CBOR map with unsigned integer keys; required ("req") fields are always encoded (even if `0`, `""`, or `[]`); optional ("opt") fields are omitted when empty and never encoded as empty or `null`. Unknown fields are preserved and hashed (§2).

```go
type AUM struct {
    Version    uint8        // 1, req: always 1
    Kind       AUMKind      // 2, req
    Prev       Hash         // 3, opt: previous AUM hash (32 bytes); omitted iff Genesis
    Key        *KeyDef      // 4, opt: Genesis, AddKey
    KeyID      KeyID        // 5, opt: RemoveKey, UpdateKey (32 bytes)
    Update     *KeyUpdate   // 6, opt: UpdateKey
    Revoke     *RevokeSpec  // 7, opt: RemoveKey
    Params     *ChainParams // 8, opt: Genesis, UpdateParams
    Checkpoint *ChainState  // 9, opt: Checkpoint snapshot (§3.8)
    Created    HLC          // 10, req: uint64, informational only (not used for ordering/validation)
    LogAnchor  *LogAnchor   // 11, opt: AnchorLog (§4.9)
    Signatures []Signature  // 23, opt: excluded from aum_hash (§2, ADR-0017)
}

type AUMKind uint8 // 1 Genesis, 2 AddKey, 3 RemoveKey, 4 UpdateKey, 5 UpdateParams, 6 Checkpoint, 7 AnchorLog, 8 NoOp

type KeyDef struct {
    Type     KeyType  // 1, req: 1 ed25519 | 2 webauthn-es256 | 3 webauthn-ed25519 (2,3 reserved)
    Public   []byte   // 2, req: 32 bytes for ed25519 (admitted per ADR-0017)
    Role     KeyRole  // 3, req: 1 root | 2 recovery | 3 admin | 4 service
    Weight   uint16   // 4, req
    Scopes   []string // 5, req (may be []): §3.3 scopes, strictly byte-ascending, unique
    Label    string   // 6, opt: non-secret human label (e.g. "admin laptop")
    NotAfter HLC      // 7, opt: ignored by chain validation; checked by Config Log (§4.7)
}

type KeyUpdate struct {   // replaces mutable key attributes in full
    Weight uint16   // 1, req
    Scopes []string // 2, req (may be []), same ordering/uniqueness rules as KeyDef.Scopes
}

type ChainParams struct {
    NetworkName    string // 1, req (may be "")
    ChainThreshold uint16 // 2, req, >= 1: total signature weight required per AUM
}

type RevokeSpec struct {
    Mode RevokeMode // 1, req: 1 forward | 2 full
}

type LogAnchor struct {
    CheckpointOp Hash // 1, req: Config Log Checkpoint op hash (§4.9), 32 bytes
    StateDigest  Hash // 2, req: matching state digest, 32 bytes
}

type ChainState struct { // state snapshot for Checkpoint and test vectors
    Params    ChainParams  // 1, req
    Keys      []KeyDef     // 2, req: active keys sorted ascending by KeyID
    Revoked   [][2]any     // 3, opt: [key_id, mode] sorted ascending by key_id
    LogAnchor *LogAnchor   // 4, opt: latest AnchorLog
}
```

**Signatures** (field 23): array of 2-element CBOR byte-string arrays `[key_id, sig]`, where `key_id` is 32 bytes and `sig` is 64-byte Ed25519 (`R ‖ S`). Omitted when empty; stored and relayed normalized (§3.5 step 7).

**Key identifier** (independent of declaration site):

```
key_id = BLAKE2b-256( L("key-id") ‖ u64(KeyDef.Type) ‖ lp(KeyDef.Public) )
```

`L`, `lp`, and `u64` are defined in §5.1a. The same `key_id` is used in `SignerID.Key` (§4.3).

**Hash and signing input:**

```
unsigned = canonical CBOR of AUM without field 23
aum_hash = BLAKE2b-256(unsigned)        // record identity, Prev, fork tie-break, network_id
sig_msg  = L("aum") ‖ aum_hash          // 48 bytes: 00 0e ‖ "meshvpn/v1/aum" ‖ aum_hash
sig      = Ed25519.Sign(priv, sig_msg)  // verified via ZIP-215
```

`network_id = aum_hash(Genesis)`. Domain separation prevents cross-protocol signature reuse without changing `aum_hash` ([ADR-0021](adr/0021-aum-wire-format.md)).

**Fields per `AUMKind`:** field 3 (`Prev`) is required for all kinds except `Genesis` (where it is forbidden). Only the listed fields from `4..9, 11` may appear:

| Kind | Fields | State Transition |
|---|---|---|
| 1 `Genesis` | 4, 8 | Initialize active key `Key` and `Params` |
| 2 `AddKey` | 4 | Add active key |
| 3 `RemoveKey` | 5, 7 | Remove active key, record `(key_id, mode)` in `Revoked` (`forward` → `full` upgrades mode) |
| 4 `UpdateKey` | 5, 6 | Replace key `Weight` and `Scopes` |
| 5 `UpdateParams` | 8 | Replace `Params` |
| 6 `Checkpoint` | 9 | Assert `Checkpoint` matches state before this AUM |
| 7 `AnchorLog` | 11 | Set latest `LogAnchor` |
| 8 `NoOp` | — | None |

### 3.5. AUM Validation Rules

**Chain state** at hash `h` is the `ChainState` resulting from applying Genesis through `h`. **Signature set weight** in state `S` is the sum of `Weight` (at least 32-bit unsigned, no overflow) over normalized signatures (§3.5 step 7) whose `key_id` is active in `S` and holds scope `chain:*` (§3.3). Keys without `chain:*` contribute zero chain weight.

An AUM is validated against parent state `S` at `Prev` (for Genesis: `S` initialized from its own `Key` and `Params`). Checks run in strict order; the first failure returns its error code:

1. **Decoding** (ADR-0016): `non_minimal`, `key_order`, …, `type`; non-canonical schema structure → `non_canonical_record`. Then `Version = 1` (`bad_version`), `Kind ∈ 1..8` (`bad_kind`), exact field set per §3.4 (`bad_fields`), 32-byte lengths for `Prev`, `KeyID`, and `LogAnchor` hashes (`bad_length`).
2. **Values** (`bad_value`): `KeyDef.Type ∈ 1..3`, `Role ∈ 1..4`, `Scopes` strictly byte-ascending, `RevokeSpec.Mode ∈ 1..2`, `ChainThreshold ≥ 1`. If `KeyDef.Type ≠ 1`, return `unsupported_key_type`.
3. **Key admission** ([ADR-0017](adr/0017-key-admission-and-signature-free-identity.md)): validate `KeyDef.Public` on `Genesis`/`AddKey`; failures (`bad_length`, `not_on_curve`, `non_canonical`, `small_order`) map to `key_not_admissible` (`spec/vectors/crypto/key_admission.json`). Public keys cannot be mutated via `UpdateKey` (rotate via `AddKey` + `RemoveKey`).
4. **Genesis**: `Key.Role = root`, else `bad_genesis`.
5. **Deduplication**: if `aum_hash` is already accepted, merge and re-normalize signature sets (ADR-0017) and return `merged`. Stop further checks.
6. **Parent** (`bad_prev`): non-Genesis `Prev` must reference an accepted valid AUM; `Genesis` is accepted only if the node has no Genesis yet (`bad_prev` for foreign Genesis).
7. **Signatures and weight**: normalize signatures by dropping pairs whose `key_id` is inactive in `S` or whose 64-byte `sig` fails ZIP-215 over `sig_msg`; keep at most one valid pair per `key_id` (smallest `sig` lexicographically), sorted ascending by `key_id`. If normalized weight in `S` < `S.ChainThreshold`: return `bad_signature` if any input pair had an active `key_id` with an invalid signature, else `insufficient_weight`. Extra, unknown, or duplicate signatures never alter `aum_hash` or weight (`spec/vectors/crypto/signature_identity.json`).
8. **Semantics** against `S`:
   - `AddKey`: `duplicate_key` if active; `key_revoked` if previously revoked (revoked keys are never re-admitted).
   - `RemoveKey`: if active → revoke; if revoked `forward` and `Mode = full` → upgrade; otherwise if revoked → `already_revoked`; if unknown → `unknown_key`.
   - `UpdateKey`: `unknown_key` if not active.
   - `Checkpoint`: `bad_checkpoint` if `Checkpoint` differs bytewise from `ChainState(S)`.
9. **Manageability** (`unmanageable`): post-transition sum of `Weight` across active `chain:*` keys must be ≥ new `ChainThreshold`.

Invalid AUMs are discarded; `Created` and `NotAfter` are ignored to keep chain validation clock-independent.

### 3.6. Fork Resolution

Valid AUMs sharing `Prev` form a tree rooted at `Genesis`. Every node deterministically selects `HEAD` by descending from `Genesis`, choosing at each branch:

1. Highest **normalized signature weight** of the child in the parent's state (§3.5, `chain:*` keys only).
2. Tie-break: `RemoveKey` over other kinds.
3. Tie-break: smallest `aum_hash` (256-bit unsigned big-endian / lexicographical).

Only direct children at the fork point are compared; subtree length and downstream weights are ignored.

### 3.7. Key Revocation and `Reassert`

| Mode | When | Effect on Config Log Ops |
|---|---|---|
| `forward` | Planned decommission (non-compromised) | Ops with `trust_head` (§4.3) prior to revocation remain valid; subsequent ops are invalid |
| `full` | Key compromise | **All** ops signed by the key become invalid unless covered by an anchored `Checkpoint` (§4.9) |

Within the Trust Chain itself, both modes deactivate the key immediately and permanently (`key_revoked` on re-add); `forward` may be upgraded to `full`, never downgraded. For Config Log validation, `signer_status(head, trust_head, key_id)` where `trust_head` lies on `Genesis..head` returns `revoked_full` if `key_id` is `full`-revoked in `head`, `valid` if active in `trust_head`, else `not_authorized` (`unknown_trust_head` if off-chain; `spec/vectors/chain/revoke.json`).

**Recovery via `Reassert`:** after publishing `RemoveKey{mode: full}`, `meshctl recover` computes the diff between pre-revocation and post-revocation states and signs a single batch `Reassert` op (from an active admin key) putting the selected entities back with create-if-absent semantics.

**Deterministic cascade rules:**
- An entity exists iff a valid create op or covering `Reassert` exists.
- Any op listing an invalid op in `Deps` is itself invalid (e.g., devices enrolled via a revoked key's `Invite`).
- Valid ops targeting a non-existent entity are retained and take effect again once `Reassert` restores the entity.
- A field value invalidated by revocation falls back to the next-highest valid op, or to the anchored checkpoint value (empty if that value was also authored by the revoked key).

**Root revocation:** requires an AUM signed by ≥ `ChainThreshold` weight from other keys (e.g., `recovery` quorum).

### 3.8. Compaction

`Checkpoint` snapshots `ChainState` (enabled when chain size warrants); `Genesis` is always retained to preserve `network_id`. `AnchorLog` anchors a Config Log `Checkpoint` (§4.9), allowing physical deletion of covered log ops.

---

## 4. Config Log

### 4.1. Overview

Configuration changes (users, nodes, plans, policies, leases) are signed operations (`Op`) replicated across nodes and materialized deterministically into entity state.

### 4.2. Author Chains and Incarnations

Each author maintains a hash-linked `seq = 1, 2, 3, …` chain (`PrevByAuthor`). Version vectors (`author → max seq`) drive sync; equivocation (two distinct ops with the same `(author, incarnation, seq)`) triggers an automatic compromise alert.

To avoid false-positive equivocation alerts after backup restores or VM snapshot rollbacks, an author is `(key_id, incarnation)` where `incarnation` is a random `uint64`:
- Before signing, `meshctl`/`meshd` queries an authority for its latest `author_head`; if the network is ahead of local state, the process starts a new `incarnation`.
- Explicit `--offline` signing always starts a new `incarnation`.
- Equivocation alarms fire only within the same `incarnation`; a spike in new incarnations raises a soft warning.

### 4.3. Op Wire Structure

```go
type Op struct {
    Version      uint8       // 1
    Network      NetworkID   // 2: replay protection across networks
    Author       SignerID    // 3: {trust-chain or authority-node key, incarnation} (§4.2, §4.4)
    Seq          uint64      // 4: sequence number within incarnation
    PrevByAuthor *Hash       // 5: previous op hash in this incarnation
    TrustHead    Hash        // 6: Trust Chain HEAD observed by author
    Time         HLC         // 7: LWW timestamp
    Delegation   *Delegation // 8: optional session-key delegation (reserved, ADR-0007)
    Body         OpBody      // 9: mutation payload (§4.5)
    Deps         []Hash      // 10: causal dependencies (e.g. Invite hash for enrollment)
    Signatures   []Signature // 23: excluded from op hash
}

type SignerID struct {
    Key         KeyID  // trust-chain key or node key
    Incarnation uint64 // §4.2
}

type Delegation struct {
    Parent   SignerID
    Session  PublicKey
    Scopes   []Scope
    NotAfter Time
    Sig      Signature // signed by Parent
}
```

### 4.4. Authorized Log Authors

| Author | Allowed Scopes | Typical Operations |
|---|---|---|
| Trust-chain `root` / `admin` / `service` (or delegated `session`) | Granted scopes | All administrative mutations |
| **Authority** (v1: own **issuer key** — chain key, role `service`, weight 0, scopes `awg:lease` and `bundle:issue`, plus `res:lease` while it is a resource's `allocator_node`, separate from `Node.sign_key`; post-MVP: node signing key for `devices:enroll`, `devices:rekey`, `nodes:enroll`) | `awg:lease`, `bundle:issue`, `res:lease` for an `allocator_node` (v1); post-MVP fixed narrow set: `devices:enroll` (requires valid `Invite` in `Deps`), `devices:rekey` (signed by old device key), `nodes:enroll` (valid node `Invite`) | AWG address leases and bundle issuance (v1); post-MVP enrollment and device rekey |

In v1 an authority signs ops and bundles with its own **issuer key**: a Trust Chain key of role `service`, weight 0, and scopes exactly `awg:lease` and `bundle:issue` (plus `res:lease` while it is the `allocator_node` of a resource, `spec/oplog/README.md` §5.2), added by `root` via `AddKey` and separate from `Node.sign_key` (`spec/proto/authority/README.md` §2.4). Revoking an authority revokes its issuer key with `RemoveKey` (`forward` for planned decommission, `full` on compromise) together with `Revoke(node)`.

Regular nodes and user devices are **not** Config Log authors; their status reports use State Gossip (§6), keeping the version vector small.

### 4.5. Data Model, CRDT Merge Rules, and HLC

State is a map of entities (`{Type, ID}`) to fields. Each `OpBody` carries `{Entity, Action (Put | Tombstone | SetAdd | SetRemove | Revoke), Fields map[FieldID]Value}`.

| Value Type | CRDT Rule | Semantics |
|---|---|---|
| Scalar field | LWW register | Highest `(HLC, Author, hash(op))` wins (`hash(op)` excludes `Signatures`) |
| **Security-critical set** (`roles`, `trust_level`, `allowed_traffic_classes`, `forbidden_transports`, invite scopes) | Whole-value LWW register | Replaced atomically by one op so concurrent edits never merge unsafe combinations |
| **Convenience set** (tags, user groups) | LWW-map (`elem → LWW(bool)`) | Per-element add/remove; remove wins on equal HLC |
| **Revocation** (node, device) | Monotonic set | Revoked entities never return |
| **Entity deletion** | Tombstone (LWW) | Retained until compaction horizon (§4.9) |

**Clock skew and HLC rules:**
- Admin clients verify time against NTP or an authority before signing and refuse if skew exceeds 2 minutes.
- **Deferred ops:** any op with `Time > now + Δ` (`Δ = 5 min`) is stored as `deferred` and not applied until `now ≥ Time`. Deferred ops **do not advance the local HLC** and trigger an admin alert.
- **16-bit counter overflow:** advancing from `(p, 65535)` increments the logical physical part to `(p + 1, 0)` without stalling on wall-clock time (preventing a `now + Δ` stamp from halting local writes). Advancing beyond `now + Δ + 1 ms` raises an admin alert.

### 4.6. Entities

```
Network          { name, settings, default_plan, overlay_prefix, ... }
Node             { sign_key (Ed25519), box_key (X25519), roles[], trust_level, tags[],
                   overlay, endpoints[], reality{public_key, short_ids[]},
                   hysteria2{cert_sha256, public_key}, awg{public_key, ipv4_pool, ipv6_pool, obfs{}},
                   allowed_traffic_classes[], forbidden_transports[], allowed_entry_for[],
                   owner_user, region_hint, enrolled_by, status }
                   // Node keys have no expiry (revoked explicitly); transport private keys stay local (`meshd init-keys`, ADR-0030)
User             { display_name, groups[], plan, status, created, cred_gen, cred_grace, contact (authority-encrypted) }
PinnedCredential { user, node_selector, protocol, value_sealed{recipient: ciphertext}, origin (imported|static), note }
Checkpoint       { cut (version vector), state_digest, snapshot_ref }
Device           { user, box_key (X25519, opt when manual=true), kind (android|windows|linux|openwrt),
                   label, slot (d), slot_gen (c_d), slot_grace, manual (bool), status, enrolled_via }
AwgLease         { node (node_id), uid (uid_N), slot (d), slot_gen (c_d), ipv4 }
Group            { name } // membership via User.groups
Plan             { quota_bytes, period, speed_limit, max_devices, client_types[],
                   rotation (none|events|timer:<interval>), soft_expiry,
                   allowed_exit_classes[], allowed_trust_levels[] }
Policy           { priority, match{users|groups, traffic_class}, via{node selector}, action allow|deny|prefer }
Tactic           { selector{country, asn[], network_type}, transport params, fingerprint, sni_pool, priority, expires }
Invite           { kind (node|device), scopes/roles, max_uses, not_after, pubkey_of_bearer }
Secret           { purpose (cred|pseudonym|subscription), generation, sealed_for{recipient: ciphertext} }
```

#### 4.6.1. Overlay links and chains (v0 gap, proposal for issue #7)

The v0 log carries each node's overlay address (`Node.overlay`) and the network's `overlay_prefix`, but no
overlay link identity and no entry→exit chain. Until the entities below are accepted (new ADR, new
`spec/oplog` fields and vectors in separate commits), every `meshd` of a network carries the same `overlay`
config section (`server/config.OverlayConfig`): node overlay public keys, UDP ports, public link endpoints and
the chains. Nodes compile `DesiredNode.Overlay`/`Outbounds` from it (`core/compile.DesiredNode`); authorities
issue each chain as a two-hop `CandidatePath` (`core/compile.ChainPaths`, id
`SHA-256("meshvpn/chain-path/v0" ‖ entry ‖ exit)[:16]`) so native clients select chains by end-to-end probes.
Third-party clients need nothing: the entry routes all egress of its inbounds to the exit.

Proposed entity text (not accepted; the field numbers are placeholders):

```
Node             { ..., overlay_link{public_key (X25519, 32 bytes), listen_port, endpoint (ip:port, opt),
                   keepalive_sec (opt)} }
                   // the overlay private key stays local (`meshd init-keys`, overlay.key)
Chain            { entry (node_id), exit (node_id), status }
                   // entry ≠ exit; exit has role exit; at most one active chain per entry (v0);
                   // a chain sends all egress of the entry's inbounds through the exit over the overlay
```

Open points for the ADR: per-endpoint chains (several exits per entry) need a binding from `EntryPoint` to
`CandidatePath` in `ClientView`; transit hops (`max_hops` 3) need route labels (ROUTING §9).

### 4.6a. Resources, Seats and Policies

Limited resources not operated by the network — third-party VPN subscriptions first — are defined in [ADR-0032](adr/0032-external-subscriptions.md); groups, policies and quota pacing in [ADR-0033](adr/0033-policy-groups-quotas.md); the admin product that drives them is proposed in [ADR-0034](adr/0034-admin-product-and-extensions.md). Wire schemas: `spec/oplog/README.md` §5, §5.2, §5.3, `spec/extsub/README.md`, `spec/bundle/README.md` §4.2, §5.3 (`v0-draft`); the seat projection (one current epoch per seat, sticky holder, cooldown, per-seat source budget) is `spec/oplog/README.md` §5.4.

```
Resource        { kind (ext_sub|node_traffic), label, provider, tags[], delivery (gateway|direct),
                  source_kind, source_sealed, secret_gen, source_gen, capacity_mode (fixed|unknown|unlimited),
                  capacity, owner_user, pool_seats, creator_key, id_nonce, lifetime (term|renewing|unknown),
                  period, quota_bytes, expire_at, coherence (none|country|asn), home_cohort,
                  rebind_policy, cooldown_sec, min_dwell_sec, allocator_node, fetcher_node,
                  refresh_sec, allow_insecure_tls, status, monitor{}, pacing{}, loan{},
                  exit_trust }                                                          // entity 7, res:write
SeatLease       { resource, seat_idx, lease_epoch, holder_kind (device|node), holder_id, slot,
                  state (active|cooldown|released|draining), cooldown_until, profile_sealed, secret_gen,
                  beneficiary, source_gen, not_after, loan_of_epoch }                                  // entity 8, res:lease
Group           { name, kind (user|node), rank, tags[] }                               // entity 9, users:write
ResourcePolicy  { resources, subjects, role, effect, priority, max_seats, classes[],
                  shrink_order[], lend{}, not_after, creator_key, id_nonce }            // entity 10, res:policy
QuotaPool       { resources, side (users|nodes), parent, members, guaranteed_ppm, ceil_ppm,
                  weight, weight_mode, member_cap_bytes, slack, creator_key, id_nonce } // entity 11, res:policy
User.groups[], User.tags[], Node.groups[], Node.exit_trust                              // membership, tags, exit trust
```

- **One seat, one client.** A seat is held by exactly one device slot or one gateway node; the holder is sticky and changes only through a new `lease_epoch` after cooldown. `beneficiary` (whose seat it is) is separate from the holder, so usage can be shared through a gateway without moving credentials; a user's `direct` seat can be lent temporarily only through drain → loan → rest (default 30 min) → return (ADR-0032 §7).
- **State Gossip & secrets.** Subscription snapshots (`res/<id>/snap`, encrypted), pacing state (`pace/<id>`), trusted usage (`usage/res/…`) and monitoring state (`mon/…`) are `StateRecord`s (§6), never Config Log ops. `extsub_secret[g]` extends the secrets hierarchy (§4.8) for authorities only. With `gateway` delivery (default), credentials go solely to the holding node (`NetworkBundle` field `16 NodeExtCreds`, sealed box `purpose = "node-ext-creds"`) and never to users.

### 4.7. Op Validation Order

1. Valid signature (ZIP-215).
2. Author exists and is not revoked:
   - Trust-chain key: valid at `TrustHead` on the winning branch; if `full`-revoked, invalid unless covered by an anchored checkpoint (§4.9).
   - Authority node key: node holds `authority` role and is not revoked (or op precedes a `forward` revocation in its author chain).
3. Author holds the required scope (or fixed authority permission).
4. `Seq` and `PrevByAuthor` are consistent within `(Author.Key, Author.Incarnation)`.
5. All `Deps` exist and are valid.
6. `Time ≤ now + Δ` (else defer per §4.5).
7. Structurally valid `Body`.

Invalid ops are retained and re-evaluated if fork resolution changes `HEAD`. Materialized state is a pure function of `(trust_chain, anchored_checkpoint, ops, now)`.

### 4.8. Secrets Hierarchy

Plaintext secrets never enter the Config Log. Authorities receive sealed copies only for current generations; `master_secret` never leaves admin devices and offline backups.

```
master_secret                      admin devices + offline backup only
 ├─ cred_secret[g]   = HKDF(master, "cred-secret"   || network_id || g)   sealed for authorities
 │    └─ K_N[g]      = HKDF(cred_secret[g], "node-key" || node_id)        delivered to node N over sync (never logged)
 ├─ pseudo_secret    = HKDF(master, "pseudo-secret" || network_id)        sealed for authorities (never given to nodes)
 └─ sub_secret[g]    = HKDF(master, "sub-secret"    || network_id || g)   subscription tokens (hash stored)

PinnedCredential: random values sealed directly for target nodes and authorities (outside hierarchy)
```

Exact byte encodings are specified in §5.1a.

- **Compromise isolation:** an authority compromise exposes `cred_secret[g]` and `pseudo_secret`, never `master_secret` or generation `g+1`.
- **Generation rotation (`RotateSecret{purpose, generation}`):** requires `users:secrets` and is used only on authority compromise or suspicious decommission (normal user credential rotation uses `c`/`c_d` in §5.2).
- **Minimal authority footprint:** the protocol allows any `N ≥ 1` authorities ([ADR-0031](adr/0031-authority-sync-v1.md)); deploy 2–3 across jurisdictions, isolated from public censored entries ([ADR-0004](adr/0004-secrets-and-credentials.md)); `meshctl doctor` warns if >5 authorities or if an authority is a public entry.
- **Node blindness:** node `N` knows only `K_N[g]` and authorized `uid_N` values; it cannot invert `uid_N` to `user_id` without `pseudo_secret`.

### 4.9. Compaction and Horizon

Compaction is log-synchronized so every node retains identical rollback history for `full` revocations:
1. `Checkpoint` (admin op, `log:checkpoint`) records version vector `cut`, materialized `state_digest`, and a CBOR snapshot blob (with per-field winning author metadata).
2. Logically, `Checkpoint` replaces ops ≤ `cut` across all nodes immediately; physically, covered ops remain until anchored.
3. `AnchorLog` AUM (signed by `root` or `recovery` quorum) anchors the `Checkpoint`. Covered ops may then be physically pruned (retaining `(author, incarnation, seq, hash)` author anchors for `PrevByAuthor` checks).
4. `AnchorLog` caps `full`-revocation retroactivity at the anchored cut; revoked authors whose values reside in the snapshot roll back deterministically to empty until `Reassert` (§3.7).

---

## 5. User Credentials

### 5.1. Scheme

Everything derived on node `N` depends strictly on pseudonym `uid_N(u)` and device slot index `d` ([ADR-0030](adr/0030-device-slots.md)):

```
uid_N(u)                   = HMAC(pseudo_secret, "uid" || node_id || user_id)[:16]
cred_N(u, d, g, c, c_d, s) = HMAC(K_N[g], "cred" || uid_N(u) || d || c || c_d || s)
    d   = Device.slot
    g   = Secret generation (§4.8)
    c   = User.cred_gen (global user credential revocation)
    c_d = Device.slot_gen (single-device slot rotation/revocation)
    s   = floor(now / interval) for timer rotation, else 0
```

- **Node `N`** receives sealed `K_N[g]` in its `NetworkBundle` (field 14, `spec/bundle/README.md`) and authorized slot entries with window parameters via `NodeSlots` (field 15). It never sees `user_id`, names, or contacts.
- **Engine username** (Xray/meshbox `email`, AWG peer label, `naive` user): `<uid_N hex>:<d decimal>` (32 lowercase hex chars + `:` + canonical decimal `d`, e.g., `0123456789abcdef0123456789abcdef:0`).
- **Slot limits** are enforced by `Plan.max_devices`, not wire format.

| Protocol | Derived Material | Notes |
|---|---|---|
| VLESS / VMess | 16 bytes → UUIDv4 | Auth only; transport provides ephemeral PFS (Reality/TLS) |
| Trojan, Hysteria2, naive | 24 bytes → base64url password | Auth only |
| Shadowsocks-2022 | 16 or 32 bytes → user PSK | **PSK encrypts payload directly (no PFS)**; compromise exposes recorded traffic |
| AmneziaWG | 32 bytes → clamped X25519 private key | Authority derives client keys (ADR-0004); IPv4 pinned via `AwgLease`, IPv6 derived deterministically ([ADR-0018](adr/0018-awg-address-pinning.md)) |

### 5.1a. Byte Layout

Reference implementation: `spec/vectors/creds/gen_reference.py` (Python stdlib); test vectors: `spec/vectors/creds/*.json` (authoritative on discrepancy; v0-draft until v1 freeze).

**Primitives:**

| Notation | Encoding |
|---|---|
| `lp(x)` | `u16be(len(x)) ‖ x` (2-byte big-endian length prefix) |
| `u64(n)` | 8-byte big-endian; valid range `0 ≤ n ≤ 2^63−1`, else `bad_integer` |
| `L(name)` | `lp("meshvpn/v1/" ‖ name)` (ASCII, e.g. `L("uid") = 00 0e ‖ "meshvpn/v1/uid"`) |
| `‖` | Byte concatenation |

**Fixed input sizes** (any mismatch returns `bad_length`):

| Field | Bytes | Notes |
|---|---|---|
| `master_secret` | 32 | Random bytes |
| `network_id` | 32 | `BLAKE2b-256(Genesis)` (§1) |
| `node_id` | 32 | `SHA-256` of enrollment Ed25519 key (ADR-0019) |
| `user_id` | 16 | User ID |
| `cred_secret[g]`, `pseudo_secret`, `sub_secret[g]`, `K_N[g]` | 32 | HKDF outputs |
| `uid_N` | 16 | Node-scoped user pseudonym |
| `cred_N` | 32 | Slot base secret |
| `g`, `d`, `c`, `c_d`, `s` | `u64` | Secret gen, slot index, user cred gen, slot gen, timer slot |

**Secrets** (HKDF-SHA256, RFC 5869; empty salt = 32 zero bytes; 32-byte output):

```
cred_secret[g] = HKDF(ikm = master_secret,  info = L("cred-secret")   ‖ lp(network_id) ‖ u64(g))
pseudo_secret  = HKDF(ikm = master_secret,  info = L("pseudo-secret") ‖ lp(network_id))
sub_secret[g]  = HKDF(ikm = master_secret,  info = L("sub-secret")    ‖ lp(network_id) ‖ u64(g))
K_N[g]         = HKDF(ikm = cred_secret[g], info = L("node-key")      ‖ lp(node_id))
```

**Pseudonym and credential** (HMAC-SHA256, [ADR-0030](adr/0030-device-slots.md)):

```
uid_N  = HMAC(key = pseudo_secret, msg = L("uid")  ‖ lp(node_id) ‖ lp(user_id))[0:16]
cred_N = HMAC(key = K_N[g],        msg = L("cred") ‖ lp(uid_N) ‖ u64(d) ‖ u64(c) ‖ u64(c_d) ‖ u64(s))
```

`s = floor(now_unix_s / interval_s)` for timer rotation (UTC Unix epoch aligned), else `0` (and always `0` for `awg`).

**Protocol subkeys and formatting:**

```
proto_key(p) = HMAC(key = cred_N, msg = L("proto/" ‖ p)) // 32 bytes
```

| Protocol | `p` | Value | Formatting |
|---|---|---|---|
| VLESS | `vless` | `proto_key[0:16]`, `b[6] = (b[6] & 0x0f) \| 0x40`, `b[8] = (b[8] & 0x3f) \| 0x80` | Lowercase UUIDv4 string (`8-4-4-4-12`) |
| VMess | `vmess` | Same (`alterId = 0`) | Same |
| Trojan, Hysteria2, naive | `trojan`, `hysteria2`, `naive` | `proto_key[0:24]` | Unpadded base64url (RFC 4648 §5), 32 chars |
| Shadowsocks-2022 | `ss2022/<method>` | `proto_key[0:n]`: `n=16` (`2022-blake3-aes-128-gcm`), `n=32` (`2022-blake3-aes-256-gcm`, `2022-blake3-chacha20-poly1305`) | Standard base64 with `=` (24 or 44 chars) |
| AmneziaWG | `awg` | `k = proto_key`; `k[0] &= 248; k[31] &= 127; k[31] \|= 64`; pub `X25519(k, 9)` | Standard base64, 44 chars each |

Unknown protocol → `unknown_protocol`; unknown SS method → `unknown_method`.

**Node ID and server keys** ([ADR-0019](adr/0019-node-id-and-server-psk.md), `node.json`):

```
node_id    = SHA-256(L("node-id") ‖ lp(pk_ed25519_enroll))                                 // 32 bytes
server_psk = HMAC(key = K_N[g], msg = L("ss2022-server/" ‖ method) ‖ lp(inbound_tag))[0:n] // inbound iPSK
awg_psk    = HMAC(key = proto_key("awg"), msg = L("awg-psk"))                              // 32-byte AWG PSK (before clamping)
```

`pk_ed25519_enroll` must be 32 bytes (`bad_length`); `inbound_tag` matches `[A-Za-z0-9._-]{1,64}` (`bad_tag`). `node_id` stays fixed across node key rotations.

**AmneziaWG tunnel addresses** ([ADR-0018](adr/0018-awg-address-pinning.md), [ADR-0030](adr/0030-device-slots.md)). Node configures a `/16` IPv4 pool (e.g. `10.77.0.0/16`) and `/64` ULA IPv6 pool (`bad_prefix` otherwise). Candidate for attempt `k = 0, 1, 2, …`:

```
h4(k) = SHA-256(L("awg-addr/ipv4") ‖ lp(uid_N) ‖ u64(d) ‖ u64(c_d) ‖ u64(k));  host = u16be(h4[0:2]);  addr = prefix4 | host
h6(k) = SHA-256(L("awg-addr/ipv6") ‖ lp(uid_N) ‖ u64(d) ‖ u64(c_d) ‖ u64(k));  iid  = u64be(h6[0:8]);  addr = prefix6 | iid
```

Reserved addresses (never assigned): IPv4 `host ∈ {0x0000, 0x0001, 0xffff}`; IPv6 `iid ∈ {0, 1}`.

- **IPv4 pinning (`AwgLease`):** `lease_id = BLAKE2b-256(L("awg-lease") ‖ lp(node_id) ‖ lp(uid_N) ‖ u64(d) ‖ u64(c_d))`.
  1. *Allocation:* the author—an admin or an authority using its issuer key (`awg:lease`, §4.4)—picks the lowest `k` whose `h4(k)` is unreserved and unused by active leases on that node (`pool_exhausted` if all 65,533 hosts are taken; `awg_address.json`).
  2. *LWW per peer:* `AwgLease` merges via LWW; tombstone frees the address; invalid or reserved IPv4 → `bad_addr`.
  3. *Conflict, automatic re-lease, and HLC lower bound (`spec/oplog/README.md` §5.1):* a lease `Put` setting `ipv4` is **anchored** iff its `Deps` contain the valid `Node` op winning `Node.awg` (and for a re-lease, both conflicting leases) and its `Time` is strictly greater than `Time` of every op in `Deps`. If two active leases collide on one IPv4, an anchored lease beats any unanchored one regardless of HLC; within the same class, the smaller `(HLC, hash(op))` (tie-break `(uid_N, d, c_d)`) keeps the IP while the loser is omitted and triggers an alert until a new lease op assigns a free IP (`awg_pinned.json`). The authority detecting the conflict while computing `NodeSlots` (`spec/bundle/README.md` §4.1.1) re-leases automatically using its issuer key: after a random 0–30 s delay, it re-checks that the conflict persists and writes a new `AwgLease` for the loser (concurrent re-leases collapse by LWW; residual collisions resolve on the next round).
  4. Nodes never self-reassign addresses; deleting a peer never shifts other peers.
- **IPv6:** lowest unreserved `h6(k)` (same collision rule without lease).
- During `c_d_grace`, `(uid_N, d, c_d − 1)` and `(uid_N, d, c_d)` hold separate leases. Because the AWG address depends only on `(uid_N, d, c_d)` while the peer key also depends on `g` and `c`, **`g_grace` and `c_grace` do not apply to `awg`**: changing `c` or `g` moves AWG to the new key immediately; smooth AWG transitions increment `c_d` with `c_d_grace > 0` so each slot gets a new peer on its own lease.

**Acceptance window and `installed_set`:** Given current `g, c, c_d`, rotation timestamps/graces (`g_rotated_at, g_grace`, `c_changed_at, c_grace`, `c_d_changed_at, c_d_grace`, Unix seconds), `interval`, and `soft_expiry`, tuple `(g', c', c_d', s')` is accepted iff:

```
secret_gen:  g'   = g   or (g   >= 1 and g_grace   > 0 and g'   = g   - 1 and now < g_rotated_at   + g_grace)
cred_gen:    c'   = c   or (c   >= 1 and c'   = c   - 1 and now < c_changed_at   + c_grace)
slot_gen:    c_d' = c_d or (c_d >= 1 and c_d' = c_d - 1 and now < c_d_changed_at + c_d_grace)
slot:        interval = 0: s' = 0
             interval > 0: max(0, now_slot - W) <= s' <= now_slot + 1,
                           now_slot = floor(now / interval), W = max(2, ceil(soft_expiry / interval))
```

Grace upper bounds are exclusive; timer slot bounds are inclusive; `awg` always uses `s' = 0`. Because nodes do not see raw tuples, they materialize the sorted Cartesian product into the engine (`window_set.json`):

```
installed_set(state, now, protocol) = G × C × C_d × S,  sorted by (g, c, c_d, s)
  G   = {g},                                               if protocol = awg
        {g}   ∪ {g   − 1 | g   ≥ 1, now < g_rotated_at   + g_grace},  otherwise
  C   = {c},                                               if protocol = awg
        {c}   ∪ {c   − 1 | c   ≥ 1, now < c_changed_at   + c_grace},  otherwise
  C_d = {c_d} ∪ {c_d − 1 | c_d ≥ 1, now < c_d_changed_at + c_d_grace}
  S   = {0},                                               if interval = 0 or protocol = awg
        {max(0, now_slot − W) … now_slot + 1},             otherwise
```

For protocols other than `awg`, membership in `installed_set` matches the acceptance predicate above; for `awg`, `installed_set` is narrower than the predicate (only current `g` and `c`, and `s = 0`). Nodes recompute `installed_set` immediately on ops and at the next boundary (`next_change_at`):
- timer slot boundary `(now_slot + 1) × interval` (except `awg`): adds `now_slot + 2`, removes `now_slot − W`;
- `g_rotated_at + g_grace`: removes `g − 1` tuples (does not apply to `awg`);
- `c_changed_at + c_grace`: removes `c − 1` tuples (does not apply to `awg`);
- `c_d_changed_at + c_d_grace`: removes `c_d − 1` tuples.

Removing a slot immediately triggers engine session termination for `uid_N:d`.

*(Design notes: SHA-256/HMAC/HKDF are used across §5.1a for universal client stdlib support; `lp(x)` prevents length-extension ambiguity; versioned `L("meshvpn/v1/...")` separates domains; empty HKDF salt suffices because inputs are uniformly random and `network_id` is in `info`; per-protocol subkeys isolate VLESS UUID leaks from SS-2022/AWG keys; UUIDv4 avoids fingerprinting; 24-byte passwords yield 32-char unpadded base64url; `u64 < 2^63` matches signed 64-bit JSON/Go/Kotlin integers.)*

### 5.2. Event-Driven Rotation and Soft Expiry

| Trigger | Scope | Mechanism |
|---|---|---|
| Single device leak / manual slot swap | One slot `(u, d)` | `Device.slot_gen = c_d + 1` (`c_d_grace`: 0 on leak, e.g. 24h planned) or `Revoke(device)` |
| Account compromise | All slots of user `u` | `User.cred_gen = c + 1` (`c_grace`: 0 on revocation) |
| Timer plan (`rotation: timer:<interval>`) | Time-bounded third-party configs | `s` advances every `interval` (default ≥ 24h) with `soft_expiry` (default 72h, `W = max(2, ceil(soft_expiry/interval))`) |
| Authority compromise | All users | `RotateSecret{g+1, g_grace}` (§4.8) |

Timer rotation bounds leaked third-party config lifetimes without breaking clients during temporary subscription blocks; immediate revocation always uses `cred_gen`/`slot_gen`. AmneziaWG is never timer-rotated: old and new AWG peers overlap on distinct addresses only during `c_d_grace`; changes to `c` or `g` take effect for AWG immediately without grace (§5.1a).

### 5.3. Third-Party Node Visibility

Untrusted and trusted nodes alike see only `uid_N`, slots `d`, and window parameters from `NodeSlots` (node bundle field 15, `spec/bundle/README.md` §4.1.1) for authorized traffic classes—never `user_id`, names, contacts, or identities across nodes. Because `entry` nodes observe client source IPs and session timing, `Node.allowed_entry_for` restricts entry eligibility (empty by default for `untrusted`). Third-party nodes do not learn authority addresses (§8).

### 5.4. `PinnedCredential`

Imported legacy credentials (`origin: imported`) and static router configs (`origin: static`) are stored as `PinnedCredential` blobs sealed for target nodes and authorities. Secret rotation (`RotateSecret`) leaves them intact; on authority compromise, admins choose whether to reissue them (`meshctl creds reissue --pinned`).

### 5.5. Subscription Delivery

Third-party clients fetch subscriptions from `GET /v1/sub/{token}?format=<fmt>` (or `GET /v1/sub?format=<fmt>` with `Authorization: Bearer <token>` when the path token is empty), appended to the authority's **subscription path** — a secret base path distinct from the API path and given only to these clients (§8, [ADR-0043](adr/0043-authority-api-secret-base-path.md)). Authorities expose it on the main TLS 1.3 listener and, when `PublicSubListenAddr` is set, on a dedicated TLS 1.3 listener serving only `{sub}/v1/sub` and single-segment `{sub}/v1/sub/<token>` paths under the accepted subscription path(s) (unmatched paths return the operator's configured static site, or otherwise plain `404` for `GET`/`HEAD` and `405` with `Allow: GET, HEAD`). If `PublicTLSCertPath` and `PublicTLSKeyPath` are both configured, that listener reloads the certificate/key pair when the bounded SHA-256 content digest (up to 1 MiB per file, detecting atomic symlink swaps and same-mtime/same-size replacements) changes (checked at most every 5 s, loaded directly from the read bytes with key bytes cleared after parsing, keeping the previous valid certificate on reload error). Non-loopback `PublicSubListenAddr` refuses to start without both `PublicTLSCertPath` and `PublicTLSKeyPath`; only a loopback listener falls back to the authority's self-signed Ed25519 leaf (reissued within 30 days of `NotAfter`). Redundant delivery paths remain planned: (1) inside the active VPN tunnel, (2) encrypted/signed cache on `entry` nodes, and (3) CDN/mirror external URLs.

- **Tokens and scoping.** Tokens are 32-char unpadded base64url strings derived as `HMAC-SHA256(sub_secret[g], L("sub-token") ‖ lp(user_id) ‖ lp(device_id))[:24]`. An empty `device_id` denotes a user-scoped token, which resolves to the active device with the lowest `(Slot, ID)`. If a hypothetical collision occurs, user-scoped tokens take precedence. Lookup runs against a lazily rebuilt immutable snapshot indexed by a per-process random keyed SHA-256 hash with full-bucket constant-time comparison.
- **Formats and `Content-Type`.** Default `format` is `links`. Supported values are `links` (`text/plain; charset=utf-8`), `xray` (`application/json; charset=utf-8`), `singbox` (`application/json; charset=utf-8`), `clash` (`text/yaml; charset=utf-8`), and `awg` (`text/plain; charset=utf-8`). See [CLIENT_MATRIX.md](CLIENT_MATRIX.md) §1 and §4 for exact payloads, unsupported combinations, and the AWG single-config limitation. Responses are capped at 1 MiB (`MaxGetSubscriptionResponseBytes`).
- **Headers, `ETag`, and `304`.** On `200 OK` and `304 Not Modified`, responses set:
  - `ETag`: strong quoted 64-hex SHA-256 of the rendered body (deterministic per state and format; distinct across formats).
  - `Cache-Control: private, no-store`
  - `Vary: Authorization`
  - `Profile-Update-Interval: <hours>` (`SubscriptionUpdateIntervalHours`, default `12`).
  `If-None-Match` uses RFC 9110 §13.1.2 weak comparison (exact strong tags, `W/` weak tags with no space after `W/`, comma-separated lists, and `*`). A match returns `304 Not Modified` with an empty body and the headers above (without `Content-Type`).
- **Status codes and rate limits.** Per-IP (`ip:<host>`) and per-token (`tok:<sha256-hex>`) token buckets default to 30 req/min, burst 5 (`429` with `Retry-After`). Per-token limits are charged only after checking token length and matching an active token, so arbitrary probes cannot grow `RateLimiter.buckets`. Non-`GET` returns `405`; missing token returns `401`; unknown, revoked, suspended, or tombstoned token (and any user-scoped token whose user has no active devices) returns `404`; unknown `format` returns `400`; unavailable state/snapshot, compile failure, missing renderable entries (for `xray`, `clash`, and `awg`), or payload > 1 MiB returns `503`. All auth and validation checks run before `If-None-Match`, so rejected tokens never return `304`.
- **Revocation and `sub_secret[g]` / `cred_secret[g]` rotation.** Snapshot keys include `(chainHead, opsDigest, stateDigest(now), secretsVer, secretGen, graceActive)`. Revoked devices, revoked users, users with `UserStatus != 1`, and tombstoned users/devices are excluded immediately (`404`). Revoking one device invalidates its device-scoped token while leaving a user-scoped token active if the user still has another active device; suspending or tombstoning the user rejects both immediately. On `UpdateSecrets`, `firstSeq` is reset so callers holding pre-rotation bundles receive a fresh `BundleOK`. Previous-generation `sub_secret[g - 1]` (subscription tokens) and `cred_secret[g - 1]` (via `prev_cred_secret_hex`, sealing `K_N[g - 1]` into node bundle `NodeKeys` and populating `CredSecrets[g - 1]`) stay active only when `g >= 1`, `g_grace > 0` (zero-length grace is rejected even before `g_rotated_at`), and `nowSec < g_rotated_at + g_grace` (overflow-safe subtraction). Once grace expires, `graceActive` flips the snapshot key (old subscription tokens return `404`) and the cached `BundleCompiler` (keyed on `g_rotated_at`, `g_grace`, and the active `PrevCredSecret` copy) rebuilds without `K_N[g - 1]`.

### 5.6. Client `UserToken`

```go
type UserToken struct {
    Network  NetworkID
    Device   DeviceID
    User     UserID
    Plan     PlanSnapshot
    NotAfter Time
    Issuer   NodeID
    Sig      Signature
}
```

Any node verifies `UserToken` offline against the authority's public key from the Trust Chain/Config Log. Nodes isolated from authorities stop admitting devices once their token TTL (e.g., 24–72h) expires.

---

## 6. State Gossip

Ephemeral operational data uses last-writer-wins `StateRecord` entries per `(Origin, Key)` with TTL, outside the Config Log:

```go
type StateRecord struct {
    Network NetworkID
    Origin  SignerID
    Key     string // "endpoints", "health", "usage/<period>/<incarnation>", "capabilities", "device/<id>", "probe/<edge>", "plan/<scope>"
    Version HLC
    TTL     Duration
    Value   []byte // CBOR payload keyed by Key
    Sig     Signature
}
```

- **Quotas:** authorities sum `usage/<period>/<incarnation>` per `uid_N` across nodes and publish `quota/<user>` state records. Period close (`UsageFinal`) deterministically sums per-`(node, incarnation)` maxima with `Version ≤ T_end + 1h`.
- **Self-report trust:** `usage` from `trust_level < trusted` nodes is capped by node bandwidth and applies only to that node's local limits; probe metrics for edges touching untrusted nodes are taken from the trusted endpoint (ROUTING §6).

---

## 7. Lifecycle Flows

- **Network init:** `meshctl init` generates offline `root` key (plus optional 2–3 `recovery` keys), local `admin` key, `Genesis` + `AddKey(admin)` + `Network` op, and the first node `Invite` (signed installer verification embedded).
- **Node join:** admin signs `Invite{kind: node, roles, trust_level, max_uses: 1, not_after, bearer_pubkey}`. Self-contained invite token (`network_id`, `bootstrap[]`, `bearer_secret`, `invite_op_hash`) avoids TOFU; `meshd join` connects via bootstrap, sends `NodeEnroll`, and receives a signed log slice + sealed `K_N[g]`.
- **Device enroll:** in MVP (`ADR-0027`), `meshctl device add` provisions a `NetworkBundle` + credentials sealed for the device (`purpose = "device-creds"`); post-MVP adds `Invite{kind: device}` + `DeviceEnroll` → `UserToken`.
- **Node replacement:** provision replacement nodes with identical tags (`region:*`, `role:*`) and `Revoke(node)` the old ones; tag-based policies adapt without touching client configs.
- **Node recovery (censorship):** `meshctl node revoke --id <node_id>` emits `Revoke(node)` for a blocked node. No bundle/server change is needed: a revoked node's entity is absent from the materialized oplog state (same rule as `Revoke(device)`), so it is left out of the next compiled `ClientView` and offered to no device. A client already routing through it drops the path at its next bundle update, through ordinary config-driven path selection (ROUTING §4) rather than waiting for the node to actually go unreachable.
- **Compromise blast radius:**

| Compromised Asset | Exposed Scope | Response |
|---|---|---|
| Regular node | Node `K_N[g]`, authorized `uid_N` list, client IPs (if `entry`), payload (if `exit`) | `Revoke(node)` |
| Authority node | Current `cred_secret[g]`, `pseudo_secret`, `sub_secret[g]`, `PinnedCredential`s, issuer key (`bundle:issue`, `awg:lease`) | `RemoveKey(issuer key, full)` + `Revoke(node)` + `RotateSecret{g+1, grace}` + optional pinned reissue |
| Admin / Service key | Ops within key scopes prior to revocation | `RemoveKey{mode: full}` + `Reassert` (§3.7) |
| `root` / `master_secret` | Full chain (`root`) or all generations (`master_secret`) | Recovery quorum rotation / `RotateMaster` |
| User device | User credentials/tokens | `Revoke(device)` + `cred_gen+1` (`grace: 0`) |

- **Planned key rotation (MESH-366):** "rotate via `AddKey` + `RemoveKey`" (§3) applies directly to a planned (non-compromise) swap of any key, including `root` itself, with `mode: forward` (not `full`, which also invalidates the key's unanchored past ops — reserve `full` for actual compromise, per the table above): `meshctl key add --role admin|service|root [--public-key <hex> | (generate locally)]`, `meshctl sync push`, then `meshctl key revoke --id <old_key_id> --mode forward`, `meshctl sync push`. Proven end to end — including that an already-enrolled device needs no re-enrollment through either swap, and that the revoked key can no longer sign new ops — by `lab/e2e/authority_key_rotation_doc_test.go` (`TestKeyRotationDocEndToEnd`). `meshctl key add --role root`/`--root` (added for MESH-366) only extends the existing `chain.RoleRoot` admission path already used by `meshctl init`; it does not change wire format, `core/chain`, or `core/oplog`.
  - **Open gap, not solved by the above:** rotating `root` when the *old* `root` key is unavailable (lost or compromised) — the case the table above calls "Recovery quorum rotation" — has no implementation. `meshctl key add`/`key revoke`/`key grant-res` sign every chain mutation exclusively with the single `owner.key` file `meshctl init` writes once; there is no CLI path to point future chain signing at a newly added root key's own saved material (so even a planned rotation, once done, leaves that workspace unable to make any further chain mutation without new tooling), and no multi-party ceremony to combine partial signatures from recovery keys into one AUM meeting `ChainThreshold`. `RotateMaster` (for `master_secret`) has no op kind in `core/oplog` either. `meshctl init --recovery` defaults to, and `server/docs/INSTALL.md`'s documented flow always leaves at, 0 recovery keys, so a network bootstrapped exactly as documented has no compromise-recovery path for `root` today. This needs the project lead's decision (how recovery keys are distributed and how their partial signatures are combined, a default recovery count, and whether to add `RotateMaster`) before it is built.
- **Backup/restore (MESH-366):** `meshd backup`/`meshd restore` (`docs/PILOT.md` §9) are proven end to end — real authority, real already-enrolled device, full destruction of `key_dir`/`data_dir`/`authority.secrets_file` and restore onto a fresh instance — by `lab/e2e/authority_backup_restore_doc_test.go` (`TestAuthorityBackupRestoreDocEndToEnd`).
- **Total server loss / Partition:** admin replica restores full network state to a fresh server on join; partitioned authorities merge automatically via CRDT rules without manual conflict resolution (`meshctl explain` shows losing writes). The admin-replica path described here is distinct from, and not yet proven the way, `meshd backup`/`restore` above is: `meshctl` has no `sync pull` (only `sync push`), so an admin's local workspace never holds a full replica of ops it did not itself author, and restoring a fresh authority from one is unimplemented.

---

## 8. Sync Protocol

Control traffic uses **no dedicated public port**; it runs inside data-plane tunnels to overlay addresses (`ctl.<network>.internal`) over **HTTPS (TLS 1.3) with canonical CBOR payloads** and Ed25519 mTLS (plus `sub_secret[g]` capability tokens for devices and subscriptions) per [ADR-0031](adr/0031-authority-sync-v1.md) and `spec/proto/authority/README.md`. mTLS protects traffic from relay nodes on the path; [ADR-0027](adr/0027-control-plane-order-and-bundle.md) also distributes `NetworkBundle` over any untrusted channel—in-tunnel, node cache, mirror, file, QR—verified locally by signature and generation.

- **Secret base paths ([ADR-0043](adr/0043-authority-api-secret-base-path.md)):** each authority carries two independent secret base paths, never derived or synchronized with each other: an **API path** (every endpoint in the table below, given to devices, nodes, peer authorities, and admins) and a **subscription path** (only `GetSubscription`, §5.5, given to users of third-party clients). Endpoint paths here and in §5.5 are relative to whichever base path serves them. A request whose path does not match an accepted API or subscription path is answered as an ordinary website — the operator's configured static site, or a plain `404` — never with API semantics (`spec/proto/authority/README.md` §2.6). An authority accepts a list of each path (current first) to rotate without an outage; the subscription path rotates independently of the API path since subscription links reach third-party apps that cannot be updated by the network. Clients and trusted nodes learn current authority URLs (carrying the current API path) from the admin-signed list ([ADR-0042](adr/0042-authority-list-in-bundle.md)).
- **Endpoints (`spec/proto/authority/README.md` §4):** HTTPS/CBOR v1 endpoints are `SubmitOp` (`POST /v1/ops`), `SyncDigest` (`POST /v1/sync/digest`), `SyncOps` (`POST /v1/sync/ops`), `GetBundle` (`POST /v1/bundle`), `GetSubscription` (`GET /v1/sub/{token}`), and `Health` (`GET /v1/health`).
- **HTTP limits, timeouts, and rate-limiter bounds:** authority and public subscription `http.Server` instances enforce `ReadHeaderTimeout` 5 s, `ReadTimeout` 15 s, `WriteTimeout` `max(45 s, SyncOpsTimeout + 15 s)`, and `IdleTimeout` 60 s, with `ErrorLog` discarded (probe sink uses 5 s / 10 s / 60 s, leaves `WriteTimeout` unset for streaming `GET /hold`, rejects `NaN` `seconds`, cancels active holds via `BaseContext` on `Close`, rejects double `Start`, and discards `ErrorLog`). CBOR `POST` handlers require a single `application/cbor` `Content-Type` header, reject unauthenticated or unauthorized callers on `SubmitOp`/`SyncDigest`/`SyncOps` before reading bodies (bootstrap `SubmitOp` still requires an mTLS cert while the store has no head), and bound request bodies via `http.MaxBytesReader` with a `Content-Length` short-circuit (`Connection: close` on `413`). `GetBundle` applies the pre-auth per-source-IP (`bundle-ip:`) rate limit before authenticating client certificates or bearer tokens. `core/sync.RateLimiter` caps tracked buckets at `DefaultMaxRateLimitBuckets` (65,536), evicting only refilled-to-full buckets in a deterministic `(fullAtMs, seq)` min-heap and failing closed with `Retry-After` when all slots are active.
- **Topology:** authorities sync every ~10s with peers and push new ops; trusted nodes connect to 1–2 nearest authorities; untrusted/home nodes fetch bundles exclusively through a trusted proxy node without learning authority addresses.
- **Slices and `NodeSlots`:** slices carry **original signed ops** verified independently by recipients; authorities can withhold ops, not forge them. `User` and `Device` ops never reach nodes (they carry `user_id`). Instead, nodes receive users only as **`NodeSlots`** (bundle field 15, `spec/bundle/README.md` §4.1.1: `uid_N`, `d`, `c`, `c_d`, grace moments and windows, `interval`, `soft_expiry`, AWG addresses per `c_d`, plus `g`, `g_rotated_at`, `g_grace`). `NodeSlots` is a derived record signed by the authority's issuer key; nodes cannot verify completeness (an accepted consequence of pseudonymity).

| Recipient | Chain | Log Scope | Secrets |
|---|---|---|---|
| Authority | Full | Full | `cred_secret[g]`, `pseudo_secret`, `sub_secret[g]`, pinned creds |
| Trusted node | Full | `Network`, own `Node`, `TransportProfile`, policies, tactics; users and their AWG addresses only as `NodeSlots` (bundle field 15) — never `User`/`Device`/`AwgLease` ops | Own `K_N[g]` via field 14 `NodeKeys` (incl. `g − 1` during `g_grace`), node-targeted pinned creds |
| Untrusted / Home node | Verification keys | Own `Node`, permitted classes/devices; users only as `NodeSlots` (bundle field 15) — never `User`/`Device` ops | Own `K_N[g]` via field 14 `NodeKeys` (incl. `g − 1` during `g_grace`) |
| Device | Verification keys | Own `User`/`Device`/`Plan`, allowed tactics | Derived creds + `BundleToken` / `UserToken` |

---

## 9. APIs

| API | Caller | Transport | Function |
|---|---|---|---|
| **Node API** | Nodes | HTTPS/CBOR over overlay (ADR-0031) | §8 sync and slices |
| **Admin API** | `meshctl` / local web UI | REST/JSON over overlay | Read state; `PrepareOp` → local sign → `SubmitOp` |
| **Client API** | Native client | HTTPS/CBOR in tunnel (ADR-0031; post-MVP) | Enroll, tokens, creds, plans, telemetry |
| **Subscription** | Third-party clients | Tunnel / entry cache / CDN | Token → Xray/sing-box/Clash/URI/AWG config |
| **Billing API** | External billing | REST + `service` key | Users, plans, quota webhooks |

---

## 10. Node Storage

SQLite (WAL): `chain_aum`, `ops` (with local-only `first_seen_at/from` audit hints), `op_deps`, `author_heads` (including `anchor_seq/hash`), `checkpoints`, `state_records`, plus materialized `entities` and `revoked`. Target budget (2 vCPU / 2 GB RAM): ≤ 50 MB log, < 100 ms full recompute, a few KB/s idle sync.

---

## 11. Non-Goals and Accepted Anomalies

**Non-goals:** Raft/Paxos/BFT consensus (breaks single-authority survivability), PostgreSQL replication, Negentropy/Merkle set reconciliation (author count is small), `hashicorp/memberlist` (requires UDP+TCP port & shared key), automatic key revocation on alarms (human-triggered only).

**Accepted quorum-free anomalies:**
- *Invite overuse during partition:* node invites pin `redeem_at: node_id`; device invites allow bounded burst up to `1.5 × max_uses` with alert.
- *Duplicate display names:* 128-bit random entity IDs; duplicate names flagged in admin UI.
- *Quota drift:* second/minute lag across nodes before `quota/<user>` converges.
- *Billing idempotency:* billing is source of truth; log ops carry idempotent `payment_id`.
- *Bounded `full` revocation:* anchored checkpoints bound retroactivity (§4.9).
- *Live session revocation:* `ServerEngine.KillSessions` (`uid_N:d`) terminates active sessions on revocation/quota exhaust; on shared multiplexed/UDP connections or kernels lacking `CONFIG_INET_DIAG_DESTROY`, the driver explicitly reports partial/unapplied live-kill instead of silently succeeding (ADR-0015, ADR-0029).

---

## 12. Entry Node Visibility and Connection-Data Retention

An entry node is a public-facing `meshd` process: the thing a censor or an adversary who seizes the host can read directly. This section states, precisely, what such a node sees, logs, and retains about a person's connections, and what it deliberately does not — in response to the 2026-12-24 architecture review's finding that person-linked connection surveillance is a direct safety risk during the pilot (real users under Russia/Ukraine state-level censorship). It distinguishes **connection metadata** (who connected, when, to what) from **account/entitlement state** (which device exists, which key generation is active, which resource a seat is bound to) — the latter is control-plane state the network needs to function and is not the problem this section addresses.

### 12.1. What an entry node sees and how long it keeps it

| Data | Seen by entry node? | Logged? | Retained | Reference |
|---|---|---|---|---|
| Active session identity (`uid_N:d`, inbound tag, IPv4/IPv6/unknown family) | Yes, in-memory | No | In-memory only; gone when the session closes | `core/node/contract.go` `SessionInfo`: documented privacy invariant — "must never store or expose client IP addresses or source ports" |
| Client source IP / port | No (by contract) | No | Not retained anywhere in the dataplane contract | `core/node/contract.go:207-216` |
| Probe-sink requests (liveness/path-quality probes) | Yes (connection accepted) | No — aggregate counters only (`RequestsTotal`, `Bytes`, ...) | Counters only, process lifetime, never written to disk | `server/probesink/probesink.go` (package doc: "never logs or stores client IP addresses or request metadata"); `ErrorLog` explicitly discarded to stop the stdlib server from leaking `RemoteAddr`; enforced by `probesink/audit_test.go` |
| Source IP of API/bundle requests | Yes, transiently | No — used only as an in-memory rate-limit bucket key (`"ip:" + host`) | Bucket state only, capped at `DefaultMaxRateLimitBuckets` (65,536), evicted on refill; never written to a log or to disk | `authority/server.go` (`s.cfg.RateLimiter.Allow(...)` call sites); `core/sync.RateLimiter` |
| Oversized-bundle event (`audience_kind`, `audience_id`, byte size) | Yes | Yes, `Warn`, only when a bundle exceeds 4 MiB | Per deployment's log retention (no in-code rotation/TTL) | `authority/server.go` `warnLargeBundle` — ties a *node or device identifier* (account/entitlement identity, not an end-user's traffic) to an event and timestamp; kept as a deliberate ops diagnostic for config bloat, not traffic surveillance |
| AWG lease commits (kind, lease id, sequence) | Yes | Yes, `Debug` | Per deployment's log retention | `authority/leases.go` — the assigned overlay IPv4 was deliberately **removed** from this log line (this task): it duplicated the signed `AwgLease` op already in the oplog and added only a redundant, address+timestamp log-stream copy with no operational benefit |
| Account/device/credential/resource state (`Network`, `Node`, `TransportProfile`, `User`, `Device`, `AwgLease`, `Group`, `Resource`, `ResourcePolicy`, `QuotaPool`, `AuthorityList` ops) | Yes (full or scoped replica per §8 table) | N/A — it's signed, CRDT-merged state, not a log | Per §4.9 compaction/horizon rules | `core/oplog/op.go`, `body.go`, `resource.go` — none of these entity types has a client-IP, connection-timestamp, session-duration, or per-connection-bytes field |
| `SeatLease` holder/time-window history (which device/node held which resource seat, over which epochs) | Yes (synced like any op) | N/A — oplog state | **Retained indefinitely until an admin anchors a checkpoint** (§4.9); no automatic time-based pruning | `core/oplog/resource.go`, `seats.go` — this is allocation/assignment history, not raw traffic (no destination, no payload, no bytes), but any authority or node that syncs the full log can reconstruct which identity held which exit capacity over which time ranges |
| Per-seat bandwidth totals (`server/usage.Collector`) | Only if wired up | N/A — persisted KV state, not a log line | **Indefinite** — no TTL/eviction in the current code | `server/usage/collector.go:279-289`. **Confirmed dormant**: no `usage.Open`/`usage.Collector` call site exists anywhere in `server/` or `client/` today, so this does not run in the pilot. Flagged below. |

### 12.2. What an entry node explicitly does NOT retain

- Raw client IP addresses or source ports of VPN sessions (contract-enforced, `core/node/contract.go`).
- Per-client request metadata at the probe sink (code- and test-enforced).
- A persisted log of client IPs for API/bundle requests (rate-limit key is in-memory only, never logged).
- Any field, in the oplog or in State Gossip, that ties a specific destination, a connection's start/end time, or bytes transferred to a specific person.

### 12.3. Open items — flagged for the project lead, not resolved here

These are genuine product/architecture tradeoffs, not logging bugs; they are described here rather than decided unilaterally:

1. **`SeatLease` retention cadence.** Seat-holder history is bounded only by *when an admin anchors a checkpoint* (§4.9), not by elapsed time. For a seized entry node (which is also typically a `trusted node` replica, §8 table), this means seat/device-holder history can accumulate indefinitely between checkpoints. Whether to add an automatic, time-boxed compaction cadence (and what horizon) is an architecture decision belonging in an ADR, not a change made in this task.
2. **`server/usage.Collector` retention before it is wired up.** The collector's current design persists per-seat bandwidth totals with no expiry. It is not wired into any binary today, so it poses no live risk, but it must not be activated for the commercial/metering direction without an explicit retention/eviction policy first — otherwise it reproduces exactly the "person-linked passive monitoring" pattern the 2026-12-24 review said to drop as currently conceived.
3. **Nested-TLS gap between entry and exit hops** (`docs/ENGINE.md:103-105`, `core/compile/gateway.go:36`): a chained entry node can observe the next hop's address in transit despite `docs/CLIENT.md`'s stated node-isolation model. This is a transport-layer isolation gap, a *different* problem from what an entry node logs/retains about a person (this section's scope), and is non-trivial to fix — it is noted here only for completeness and remains open, as already raised in the 2026-12-24 review's finding #7.
