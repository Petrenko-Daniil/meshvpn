# ADR-0016: Canonical CBOR Rules for Signed Records

**Status:** accepted · 2026-12-11 · Spec: [CONTROL_PLANE.md](../CONTROL_PLANE.md) §2 · Vectors: `spec/vectors/cbor/canonical.json`, `spec/vectors/cbor/records.json`

## Context

Signed records (`AUM`, `Op`, `StateRecord`, bundles) must have a single canonical byte encoding so signatures remain valid across relays and re-serialization.

## Decision

Encode signed records under RFC 8949 §4.2 (Core Deterministic Encoding) and **reject** non-canonical inputs rather than normalizing:

| Rule | Error code |
|---|---|
| Record keys (including unknown fields): unsigned integers only | `record_key` |
| Map keys (anywhere): integer, byte string, or text string only | `key_type` |
| Negative integers ≥ −2⁶³ (`int64` range); minimal integer/length encoding | `int_range`, `non_minimal` |
| Map keys sorted bytewise lexicographically, no duplicates | `key_order`, `duplicate_key` |
| No floats, tags, or simple values other than `false`/`true`/`null`; no indefinite lengths | `float`, `tag`, `simple`, `indefinite` |
| Text strings valid UTF-8; no trailing or truncated bytes | `utf8`, `trailing`, `truncated` |
| Schema canonicality: re-encoding decoded record (known fields + `Unknown`) matches input byte-for-byte (required fields present, empty `omitempty` omitted, no `null` in known fields; recursive) | `non_canonical_record` |

Unknown record fields are preserved in `Unknown cbor.Unknown` and re-emitted in sorted key order; structs without `Unknown` reject unknown keys.

## Consequences

Every logical signed record has exactly one accepted byte representation; any rule change requires a new ADR and regenerated vectors.
