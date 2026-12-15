# Contributing

Read [AGENTS.md](AGENTS.md) first: it defines roles, binding decisions and hard rules.

## Issues are the work queue and the decision channel

| Label | Who opens it | Meaning |
|---|---|---|
| `decision` | project lead | A binding decision. Applies immediately; later folded into an ADR or spec. |
| `requirement` | project lead | A binding requirement for a feature or component. |
| `task` | anyone | A unit of work with scope and acceptance criteria. Work starts after the project lead accepts it. |
| `question` | anyone | Something unclear or conflicting. Work on the affected part waits for the answer. |
| `proposal` | anyone | A suggested change of design. Takes effect only when accepted (usually as a new ADR). |
| `bug` | anyone | A defect with reproduction steps. |

Agents should read open `decision` and `requirement` issues at the start of every session
(`gh issue list --label decision --label requirement --state open`, or the GitHub MCP server)
and re-check them before opening a pull request.

## Commit messages

```
<scope>: <imperative summary>

<body: what and why, wrapped at ~72 chars>

Refs: #<issue>
```

- `<scope>` — lowercase path-like area: `docs`, `docs/adr`, `spec`, `core/oplog`, `engine`,
  `client/engine`, `lab`, `tools`. Several scopes: `core/creds, spec: ...` (rare).
- Summary in English, imperative mood ("add", "fix", "split"), no trailing period, ≤ 100 chars.
- The body explains **why** and what a future reader of `git log` needs: decisions,
  trade-offs, verification done. Reference ADRs and spec sections where relevant.
- One commit = one logical step touching one component (top-level directory).
- Trailers: `Refs: #<n>` or `Fixes: #<n>`. No AI co-author trailers.

Example:

```
core/oplog: defer ops dated in the future

Ops with HLC > now+5m are stored but not applied until their time comes,
and they no longer advance the local HLC (CONTROL_PLANE §4.5). Covered by
property test "deferred op never moves local clock".

Refs: #42
```

The `commit-msg` hook enforces the format; the `pre-commit` hook enforces one component per
commit and scans for secrets. Enable the hooks once per clone: `make hooks`.

## Branches and pull requests

- Branch from `main`: `<issue>-<short-name>`, e.g. `57-xhttp-server`.
- Keep pull requests focused on one issue. CI (`make check`) must be green.
- The project lead reviews and merges. Changes to `docs/adr/`, `spec/` and `core/` interfaces
  always need the project lead's approval.

## Development setup

- Clone with the engine submodule: `git clone --recursive <url>` (or
  `git submodule update --init` in an existing clone).

- Go (see `go.work`), Python 3 (vector generators, stdlib only), `make`.
- `make tools` installs linters and scanners into `./.tools`.
- `make check` fetches the pinned engine sources (`engine/third_party/fetch.sh`) on first run.
