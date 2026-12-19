# ADR-0034: Admin Product and Extension Model

**Status:** proposed · 2026-12-16 (owner decisions of the second round applied) · Superseded in part by [ADR-0037](0037-admin-stack-laravel-for-go.md) (stack parts only) · Supplements [ADR-0007](0007-admin-interfaces.md), [ADR-0013](0013-repository-topology.md) · Related: [ADR-0032](0032-external-subscriptions.md), [ADR-0033](0033-policy-groups-quotas.md) · Refs: #8

## Context

[ADR-0007](0007-admin-interfaces.md) puts administration on `meshctl` and a local UI first, with a web admin later. Resources, seats, policies and quotas ([ADR-0032](0032-external-subscriptions.md), [ADR-0033](0033-policy-groups-quotas.md)) bring many settings that are impractical on a command line alone. The project lead requires:

- one public admin product that every network can use;
- a private business product built **on top of** it (not a fork), adding its own rules and screens, and updated by pulling new public versions;
- a React UI, and also a full desktop application that responds faster (local data, background prefetch) and can sign the operator's actions with a key read from the operator's own files.

The control plane must stay authoritative: no admin layer, public or private, may break invariants enforced by `core`.

## Decision

### 1. Layers

| Layer | Repository | Does | Does not |
|---|---|---|---|
| **Core** (public) | `spec`, `core`, `server`, `client`, `engine` | entity schemas; validation of invariants and scopes (one holder per seat, stickiness, cooldown, `@own`); bundle compilation; enforcement on gateways; pacing (`core/quota.Pace`); monitoring tiers; parser and fetcher; telemetry format | decide *who* gets a seat (it only checks that a choice is allowed); know anything about money or customers |
| **Admin product** (public) | `meshvpn-admin` (umbrella submodule `admin/`) | admin API, React UI, desktop shell, hosted mode; default allocator; import with preview; usage dashboards; audit log; drafts awaiting signature | hold the truth about network state (the log does); bypass core checks |
| **Business extension** (private) | separate private repository | its own allocation strategies, eligibility rules, screens, reports and database, through the extension points below | fork or patch the admin product; sign anything outside the scopes core enforces; change `core` |

The business extension is described here only by the interfaces it may use. Its rules are out of scope of the public repositories.

Placement rule for any new datum:
- must be enforced by nodes or clients, or must survive the loss of every admin server → Config Log entity (core);
- volatile, changes more often than hourly → `StateRecord` (core);
- needed only by people (UI, history, drafts, login accounts) → admin database;
- commercial or strategic → business database.

Decision flow: the business extension and the admin product **decide**, core **validates and enforces**:

```
extension strategy ─► admin Allocator ─► signed SeatLease / ResourcePolicy ops
                                              │ SubmitOp (ADR-0031)
                                              ▼
              authority: scopes + invariants ─► materialize ─► compile bundles ─► gateways, devices
```

A faulty or compromised extension can at worst distribute seats badly *within* allowed policies; it cannot give one seat to two holders, move credentials without cooldown or reveal a source URL.

### 2. Admin product composition

- **`adminapi`** (Go): REST/JSON API described by OpenAPI; reads a local replica of the log and `StateRecord`s, prepares ops, signs them with `core` code and submits them to authorities (ADR-0031). The same API backs the desktop shell and the hosted mode.
- **`@meshvpn/admin-ui`** (React, TypeScript): published as an npm package exposing `createAdminApp({ plugins })`, components and an API client generated from the OpenAPI description.
- **Desktop shell** (§3) and **hosted mode** (§4) are two ways to run the same `adminapi` + UI.
- Default allocator implementing ADR-0032 §8–9 and ADR-0033 §3 (priority, `max_seats`, coherence, `min_dwell`, shrink order).

### 3. Desktop shell

The desktop application is the `meshctl ui` of ADR-0007 in a native window, built with **Wails** (v2 now, v3 when stable). Reason: signing and canonical CBOR run on the same Go code of `core` that the spec vectors verify; no second implementation in Rust or TypeScript is introduced. Rejected: Tauri (third language, signing through a sidecar), Electron (size, attack surface, sidecar).

- **Keys.** Read from the operator's user directory (`~/.config/meshvpn/admin/keys/`, `%APPDATA%\MeshVPN\admin\keys\`), stored encrypted with a passphrase (Argon2id + XChaCha20-Poly1305); the passphrase may be cached in the OS keychain (open question Q7). Keys never leave the machine.
- **Local replica.** Full log and a `StateRecord` cache in SQLite; background sync every 30–60 s and on server-sent events from the hosted admin, so the UI reads locally, responds immediately and works offline (offline signing follows the incarnation rules of CONTROL_PLANE §4.2).
- **Drafts.** Changes prepared in the hosted mode by people without a suitable key appear in the app and are signed by an operator who has one.
- Tray, autostart and signed self-updates.

### 4. Hosted mode

`meshadmin` runs on a server for a round-the-clock allocator, telemetry dashboards and web access of delegated administrators and members. It holds a separate `service` key (weight 0) limited to `res:lease` (decided by the project lead); it signs seat assignments and the loan epochs of ADR-0032 §7, and may additionally hold `res:policy@own` for policies it creates. Dangerous operations (users, keys, network-wide policies) are signed only by people in the desktop app or `meshctl`. Web login accounts and sessions live in the admin database and grant nothing in the protocol by themselves.

### 5. Extension mechanism: compile-time composition

The business extension is a separate build that imports the admin product, in the manner of `xcaddy` or Grafana backend plugins:

- the admin product publishes a stable Go package `meshvpn-admin/ext/v1` (semantic versioning; only this package is API) and `app.Run(opts ...app.Option)`; the public binary `cmd/meshadmin` calls it with defaults;
- an extension has its own `main` calling `app.Run(app.WithPlugins(...))` and its own Vite build calling `createAdminApp({ plugins })`; updating is `go get` / `npm update`, never a patch.

Extension points of `ext/v1`:

| Interface | Purpose |
|---|---|
| `Allocator` | `Plan(ctx, Snapshot) ([]LeaseChange, error)`: who gets or loses seats; the default allocator is replaceable |
| `EligibilityFilter` | additional filter of candidates before allocation |
| `ShrinkOrder` | additional sort keys for shedding seats |
| `PacingWeights` | consumer or pool weights for `weight_mode = extension` (ADR-0033 §4.1) |
| `EventHook` | reactions to events: expiry, quota thresholds, suspected ban, seat contribution |
| `Migrations` | own tables in a separate schema or prefix |
| `Routes` | own HTTP handlers under `/api/x/<plugin>/` |
| `Roles` | roles on top of the base scopes (ADR-0033 §5) |
| `SettingsSchema` | JSON Schema of own settings; the UI renders forms from it |

UI slots: routes, menu items, tabs on entity cards (resource, user, node, group), table columns, actions, settings forms. No foreign JavaScript is loaded at run time.

Rejected: a fork (endless merges), Go `plugin` (`.so`, tied to Go versions, no Windows), RPC plugins such as HashiCorp go-plugin (extra process for a single consumer), OPA/Rego (heavy dependency and a second language; parameters and strategies are needed, not a policy language). CEL may be considered later for user-defined sort and filter expressions.

Compatibility: a breaking change of `ext/v1` is a new major version; the admin product keeps contract tests of `ext/v1` (golden `Snapshot` → `LeaseChange` fixtures for the default allocator); an extension is expected to build nightly against the admin product's main branch.

### 6. Stores

| Data | Store | Written by |
|---|---|---|
| `Resource`, `SeatLease`, `Group`, `ResourcePolicy`, `QuotaPool`, membership and tag fields | Config Log | people (keys); hosted admin `service` key for `SeatLease` only |
| Subscription snapshots, pacing state, usage counters, monitoring state, telemetry aggregates | `StateRecord` | fetcher authority, authorities, gateways |
| Raw client telemetry (14 days) | authority storage | authorities |
| Login accounts, sessions, drafts, import history, audit log ↔ `op_hash`, dashboard caches, notification settings | admin database (SQLite in the app; SQLite or PostgreSQL in hosted mode) | admin product |
| Commercial data and strategy parameters | business database | business extension |

### 7. Repositories and dependencies

- New public repository `meshvpn-admin`, checked out in the umbrella as submodule `admin/` (extends the table of ADR-0013). It imports `spec` and `core`, never `engine`.
- New dependencies, justified by this ADR: Wails (desktop shell), React and Vite (UI), a pure-Go SQLite driver for the replica. They live only in `meshvpn-admin`, never in `core`.

### 8. Phasing

- **MVP (by 2026-12-31):** none of the admin product; administration through `meshctl res …` (ADR-0032 §18).
- **Next (January–February):** `adminapi`, `ext/v1` and the default allocator; React UI; desktop shell; hosted mode with the `service` key; extension skeleton building against `ext/v1`.

## Open questions

See ADR-0032 for the full list. Relevant here (default in brackets):

- **Q7.** Desktop key storage in the MVP? [encrypted file + OS keychain]

## Consequences

- Every network gets a full admin product; a business can extend it without forking, and updates stay a version bump.
- Invariants stay in core, so neither the public allocator nor an extension can break seat or credential guarantees.
- Signing in the desktop app reuses vector-tested `core` code; the hosted mode never holds keys that can change users, keys or network-wide policies.
- The admin product adds a JavaScript toolchain and a desktop framework to the project, isolated in their own repository.
