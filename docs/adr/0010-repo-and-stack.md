# ADR-0010: Technology Stack: Go, Canonical CBOR, Protobuf, and SQLite

**Status:** accepted (repository layout superseded by [ADR-0013](0013-repository-topology.md)) · 2026-12-11

## Context
The node daemon, CLI, client engine, and router builds need a cohesive systems stack without cgo cross-compilation friction.

## Decision
- **Go** for node daemon, CLI, and client agent; **Kotlin** only for Android UI.
- **Signed records** (`AUM`, `Op`, `StateRecord`, bundles): canonical CBOR (`fxamacker/cbor` deterministic mode), schemas in `spec/`.
- **Inter-process APIs:** gRPC/protobuf (authority sync uses HTTPS/CBOR per [ADR-0031](0031-authority-sync-v1.md)); signed CBOR records pass as raw bytes without re-encoding.
- **Storage:** SQLite (WAL) via pure-Go `modernc.org/sqlite` (no cgo); static `meshd` and `meshctl` binaries.

## Consequences
Repository topology is defined in [ADR-0013](0013-repository-topology.md); see [ARCHITECTURE.md](../ARCHITECTURE.md) §5.
