# ADR-0013: Multi-Repository Public Topology with Unified Local Workspace

**Status:** accepted · 2026-12-11 (updated by [ADR-0029](0029-meshbox-engine.md)) · Supersedes [ADR-0010](0010-repo-and-stack.md) single-monorepo rule

## Context

Public release splits control plane, engine, clients, and specs into separate GitHub repositories, while early development needs atomic local commits across contracts and implementations.

## Decision

Use one local git workspace partitioned into independent Go modules (`go.work`) structured for lossless extraction (`git filter-repo --subdirectory-filter`):

| Directory | Public repository | Go module (temporary path) | Contents |
|---|---|---|---|
| `/`, `docs/` | `meshvpn` | — | Umbrella docs, ADRs, workspace scripts, `go.work` |
| `spec/` | `meshvpn-spec` | `meshvpn.local/spec` | CBOR/protobuf schemas, test vectors, vector loader |
| `core/` | `meshvpn-core` | `meshvpn.local/core` | Control plane, node logic, `meshctl`, simulator |
| `engine/` | `meshbox` | `meshvpn.local/engine` | Unified client/server engine based on `sing-box-lx` |
| `server/` | `meshvpn-server` | `meshvpn.local/server` | Thin assembler building `meshd` (`core/` + `engine/`) |
| `client/` | `meshvpn-client` | `meshvpn.local/client` | Native Linux/Windows client `meshvpn` |
| `lab/` | `meshvpn-lab` | `meshvpn.local/lab` | Censorship lab, e2e tests, compatibility matrix |

Future repositories: `meshvpn-android`, `meshvpn-openwrt`, `meshvpn-billing`.

Invariants:
1. **Acyclic dependencies:** `spec` ← `core`; `engine/` never imports `core/*`; `core/` never imports `engine/`; `client/` and `server/` import both `core/` and `engine/`.
2. **One component per commit:** Enables clean history extraction per directory.
3. **Module paths:** `meshvpn.local/...` paths rewrite to public import paths upon repository split.

Publication: each component is its own public repository, and the umbrella repository `meshvpn` checks them out as git submodules at the directories above, keeping the local `go.work` workspace. Module paths stay `meshvpn.local/*` (resolved through workspace `replace` directives) until they are rewritten to public import paths.

## Consequences

Preserves unified local refactoring while keeping every component cleanly separable with its own CI and history.
