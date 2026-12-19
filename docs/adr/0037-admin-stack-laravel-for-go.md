# ADR-0037: Admin Backend on Laravel for Go; Vue Web Admin

**Status:** proposed · 2026-12-19 (decision of the project lead, 2026-12-18) · Supersedes in part [ADR-0034](0034-admin-product-and-extensions.md) (technology stack parts only) · Supplements [ADR-0034](0034-admin-product-and-extensions.md) · Refs: #8

## Context

[ADR-0034](0034-admin-product-and-extensions.md) fixed the admin product's layers and rules, and chose a Go `adminapi`, a React UI and a Wails desktop shell. The project lead has since chosen a different stack for the admin product. The layers, the placement rule, the hosted-mode key limits and the extension model of ADR-0034 are unchanged by this ADR.

The stack decision is made by the project lead; this ADR records it and its risks. The Go core packages (`spec`, `core`) remain the only place where control-plane operations are built and signed.

## Decision

### 1. Admin backend: official Laravel for Go

The admin backend is built on the official **Laravel for Go** framework (`github.com/laravel/go`):

- licence MIT; version line 0.x (beta), so breaking changes are possible before 1.0;
- requires Go 1.27 or newer;
- builds to a single binary;
- PostgreSQL is the default database.

Only the official framework is meant here. PHP Laravel and third-party Laravel-like Go frameworks (for example Goravel) are not part of this decision.

The backend exposes the admin HTTP API and the WebSocket channel of §2.

### 2. Admin frontend: Vue 3 single-page application

- The web admin is a **Vue 3** single-page application (Vite, TypeScript).
- It talks to the backend only through a documented **OpenAPI 3.1** contract (the contract is the source for the client code) and a **WebSocket** channel for live updates (sync state, operation status, usage counters).
- The Vue code may later be packaged in a WebView for desktop and mobile shells. That packaging is not decided here and does not change the contract.

### 3. Signing: Go core packages, no shell-outs, no root key on the web backend

- The backend signs control-plane operations by **importing the project's Go core packages** (`spec`, `core`) directly. It does not call `meshctl` as a subprocess.
- The web backend never holds the **root key**. It holds only **scoped delegated admin or service keys**, whose scopes are enforced by `core` as in ADR-0034 §4. The exact format of delegation is a separate future proposal and is not defined here.
- Operations that ADR-0034 §4 reserves for people (users, keys, network-wide policies) are signed only with a root key on the operator's machine, never by the web backend.

### 4. Stack parts of ADR-0034 that are superseded

| ADR-0034 part | Status after this ADR |
|---|---|
| §2 `adminapi` in Go (REST/JSON) | Superseded: the backend is Laravel for Go. The OpenAPI-described API and its contract tests stay. |
| §2 `@meshvpn/admin-ui` in React, `createAdminApp({ plugins })` | Superseded: the UI is a Vue 3 SPA. The extension-point model of §5 stays; its React entry point and the Go package path `ext/v1` are re-expressed on the new stack by a follow-up ADR. |
| §3 desktop shell built with Wails | Superseded: Wails is not chosen. Vue code may later go into a WebView (§2). The key rules of §3 (keys stay on the operator's machine, encrypted, never leave it) stay. |
| §3 local SQLite replica in the desktop app | Open question Q-A below. |
| §7 new dependencies: Wails, React, Vite, pure-Go SQLite driver | Superseded: Laravel for Go, Vue 3, Vite, TypeScript. Still only in the admin repository, never in `core`. |
| §8 phasing ("`adminapi`, `ext/v1`…") | Re-read as: §6 spike first, then the backend and the Vue UI. Dates unchanged. |

Everything else in ADR-0034 stays: the layers and the placement rule (§1), hosted mode and the `service` key limit (§4), the extension model and its interfaces (§5), the stores (§6), the repository `meshvpn-admin` that imports `spec` and `core` but never `engine` (§7), and the MVP scope (§8).

### 5. Repository

The admin product stays in the public repository `meshvpn-admin` (umbrella submodule `admin/`). The Laravel for Go application and the Vue application live there; the backend imports `spec` and `core`.

### 6. First task: import spike

Before any feature work, a spike must prove that a Laravel for Go application can import the core module:

- a minimal Laravel for Go app in `meshvpn-admin` imports `core` (and `spec` if needed) through a `go.mod` `replace` directive or a `go.work` workspace;
- it builds to a single binary on Linux and Windows;
- it signs one test operation with `core` code and checks the signature with the vector tests of `spec`;
- the Go toolchain required by the framework (1.27+) is checked against the Go version of the core modules;
- the result (working setup, pinned framework version, problems) is recorded in an issue and, if it changes this ADR, in a follow-up ADR.

## Risks

- **Beta framework churn.** Pin exact framework versions and upgrade deliberately. Keep a thin adapter layer around framework APIs so that a breaking change touches only the adapter. Keep domain logic (allocation, invariants, signing, scopes) in plain Go packages that do not import the framework.
- **Import of `core` is not yet verified.** The spike in §6 is the first task; until it passes, no feature depends on this stack.
- **Go toolchain.** The framework needs Go 1.27 or newer. If core modules must move to that toolchain, that is a repository-wide change and needs its own commit.
- **Two languages in the web tier.** PHP is not involved (the framework is Go); the new stack adds a TypeScript and Vue toolchain, as ADR-0034 already did for React.
- **Database default.** The framework defaults to PostgreSQL, while ADR-0034 assumed SQLite in the app. See Q-A.

## Open questions

- **Q-A.** Admin database engine for the single-user or desktop mode: PostgreSQL (framework default) or SQLite (ADR-0034 §3). Default: PostgreSQL for hosted mode; the local mode is decided after the spike.
- **Q-B.** May a local instance (desktop or single-user) hold an operator's root key, or must it always use a delegated key issued by a root key holder? Default: delegated keys only, as in §3, until the delegation proposal is accepted.
- **Q-C.** Format of delegated admin and service keys and their scopes. Separate future proposal.

## Consequences

- The admin backend becomes a single Go binary with the framework's conventions, and the web UI becomes a Vue application with a generated API client.
- Control-plane signing stays in vector-tested `core` code. The web backend never holds a root key.
- The admin product's layers, placement rules and extension model from ADR-0034 remain valid; only the stack parts listed in §4 change.
- Framework beta status adds upgrade work; thin adapters and pinned versions limit its reach.
