# ADR-0009: Staged Routing Rollout: Manual Templates to Data-Driven Planner

**Status:** accepted (supplemented by [ADR-0028](0028-r0-client.md)) · 2026-12-11

## Context

A centralized planner driven by ASN cohorts and Wilson LCB is ineffective in small networks (2–5 servers) or when third-party clients provide no telemetry.

## Decision

Define the full routing schemas (`Plan`, edges, metrics) upfront and enable levels as data becomes available:

| Level | Capabilities | Activation condition |
|---|---|---|
| **R0** | Admin route templates (country/global cohort → entry → exit, backups), static chains, observatories, inter-node and exit probes, edge states (`up`/`degraded`/`down`), freeze detection | v1 (native client uses local **R0-client** per [ADR-0028](0028-r0-client.md)) |
| **R1** | Country + network-type cohorts, passive native-client telemetry, Wilson LCB, failure classification | Native client active with ≥ N daily observations per cohort |
| **R2** | k-shortest-path planner, per-class costs, signed plans | ≥ 8–10 nodes + R1 data |
| **R3** | Route tags, learned tactics, anti-enumeration buckets | ≥ 10 entry nodes |

Mandatory invariants across all levels:
- Recipients validate plans against local policy (`allowed_entry_for`, trust levels, allowed classes) rather than trusting authority signatures blindly.
- Edge metrics toward an untrusted node are taken only from the opposite endpoint.

## Consequences

R0 templates use the same `Plan` structure as R2, allowing progression without format or agent rewrites.
