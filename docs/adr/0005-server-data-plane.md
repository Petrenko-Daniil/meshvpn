# ADR-0005: Server Data Plane via Xray + AWG EngineDriver

**Status:** superseded by [ADR-0029](0029-meshbox-engine.md) · 2026-12-11 (superseded 2026-12-15)

## Context
Early design ran Xray, AmneziaWG, and a temporary `hysteria` process under a node agent `EngineDriver` interface.

## Decision
Superseded by [ADR-0029](0029-meshbox-engine.md). New nodes embed the unified `meshbox` engine (`engine/`) via contract C8 (`core/node`).

## Consequences
See [ADR-0029](0029-meshbox-engine.md).
