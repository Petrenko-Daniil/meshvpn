# ADR-0001: Record Architectural Decisions in ADRs and Document Hierarchy

**Status:** accepted · 2026-12-11

## Context

Specifications across control plane, routing, and engines can diverge without a single authoritative decision record.

## Decision

Authority hierarchy (highest to lowest):
1. **ADRs** (`docs/adr/`) — accepted architectural decisions.
2. **Specifications** (`docs/ARCHITECTURE.md`, `docs/CONTROL_PLANE.md`, `docs/CLIENT.md`, `docs/ROUTING.md`, `docs/ENGINE.md`) and `spec/` contracts.

Decisions change only via a new ADR (`supersedes ADR-NNNN`); replaced ADRs become stubs. Specifications cite justifying ADRs; on conflict, accepted ADRs win.

## Consequences

Low overhead per decision in exchange for a single unambiguous source of truth.
