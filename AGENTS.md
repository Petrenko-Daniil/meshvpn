# Guide for contributors and coding agents

Much of this project's code is written with the help of coding agents. These rules exist so
that mistakes are caught by automation and review, not by users. Read this file fully before
any change. It applies equally to humans and agents.

## 1. Roles and decisions

- The **project lead** owns the architecture and all decisions. Other contributors (and their
  agents) implement within the accepted architecture; they do not change it on their own.
- **Binding decisions** live in two places:
  1. `docs/adr/` — accepted Architecture Decision Records. A decision changes only through a
     new ADR, never by silently editing an old one.
  2. GitHub issues labelled `decision` or `requirement`, written by the project lead. They are
     binding from the moment they are posted, until they are folded into an ADR or spec.
- **Before starting any task** read the open `decision` / `requirement` issues and the ADR
  index (`docs/adr/README.md`). Newer decisions override older ones and override anything an
  agent "remembers" from earlier sessions.
- **When something is unclear or seems wrong**, do not guess and do not redesign: open (or
  comment on) an issue labelled `question` and wait for the project lead's answer. Proposals
  are welcome as issues or draft ADRs; they take effect only after the project lead accepts them.

## 2. Language

Everything in the repository is English: code, identifiers, comments, commit messages,
documentation, issues and pull requests.

## 3. Sources of truth (in this order)

1. `docs/adr/` and `decision` / `requirement` issues — accepted decisions.
2. Specs: `spec/` (wire formats and test vectors), `docs/CONTROL_PLANE.md`, `docs/CLIENT.md`,
   `docs/ROUTING.md`, `docs/ENGINE.md`, `docs/ARCHITECTURE.md`.
3. The GitHub issue you are working on: scope and acceptance criteria.

## 4. Workflow

1. Work on a GitHub issue. If there is none, open one first and get it accepted.
2. **Contract before code.** If a change crosses a component boundary (`docs/ARCHITECTURE.md`
   §3), update the schema in `spec/` and its test vectors first, in separate commits.
3. Implement in small packages with narrow interfaces.
4. Run the tests of the packages you touched; run `make check` before opening a pull request.
5. Commit with the convention from `CONTRIBUTING.md` (`<scope>: <summary>`, `Refs: #<issue>`).
   One commit = one logical step touching one component (top-level directory).
6. Open a pull request that references the issue. The project lead reviews and merges.

## 5. Hard rules

- **Never commit private data**: server addresses, credentials, keys, hosting details,
  personal data. Examples use documentation ranges (192.0.2.0/24, 198.51.100.0/24,
  2001:db8::/32) and obviously fake keys. The pre-commit hook and `make secrets` scan for
  secrets.
- **Wire formats are `v0-draft`** until the v1 freeze. A format may change only if: (1) the
  vectors in `spec/vectors/` are regenerated in a **separate commit**, (2) `spec/CHANGELOG.md`
  has an entry, and (3) the spec text or defining ADR is updated. After v1 a format changes only
  with a new ADR. Never change vectors and the implementation that must satisfy them in the
  same commit.
- **Determinism in core logic.** Packages under `core/` that implement chain, oplog, creds,
  sync and the path kernel must not touch wall-clock time, network, filesystem or global
  randomness directly — only through injected interfaces (`Clock`, `Network`, `Storage`,
  `Rand`). This is what makes the deterministic simulator possible.
- **Module graph.** `engine/` never imports `core/`; `core/` never imports `engine/`;
  `client/` and `server/` assemble both (ADR-0029).
- **Submodules.** `spec/`, `core/`, `client/`, `server/`, `lab/`, `engine/` and `api/` are git submodules (separate
  repositories). Commit inside the submodule, push it, then commit the new submodule pointer in
  this repository (`<dir>: bump to <short sha>`). Keep the one-component-per-commit rule.
- **Engine.** `engine/` is the submodule: the `meshbox` repository
  (https://github.com/Petrenko-Daniil/meshbox), which has its own rules and issues. Engine
  changes are made there (pull request to meshbox); this repository only bumps the submodule
  pointer, in a separate commit (`engine: bump meshbox to <short sha>`).
- No new dependencies without a reason written in the commit body. Prefer the standard library.
- Never run tests or tools against servers you do not own or operate.

## 6. Verification layers

See `docs/adr/0002-verification-first.md`: spec vectors → property tests of invariants →
deterministic simulation → engine conformance tests (including against Xray) → censorship lab →
third-party client matrix → field measurements.

## 7. Useful commands

```sh
make check            # everything CI runs
make check-quick      # the same with -short (faster simulator runs)
make test-core        # tests for one module (also: test-spec, test-engine, test-client, test-lab)
make build            # linux/amd64 + windows/amd64 binaries into ./bin
make hooks            # enable the git hooks once per clone
```
