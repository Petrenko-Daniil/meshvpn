# ADR-0028: R0-client: Autonomous Client-Side Path Selection

**Status:** accepted · 2026-12-12 · Supplements [ADR-0009](0009-routing-staging.md) · Spec: [CLIENT.md](../CLIENT.md) §4–5

## Context

[ADR-0009](0009-routing-staging.md) defers centralized k-path planning to R2 until multi-node telemetry matures, leaving the native client without path selection in early deployments—even though the client itself directly observes local censorship and path performance.

## Decision

1. **Enable `R0-client` from v1:** The native client selects paths per connection autonomously using its own measurements (live traffic, end-to-end probes, warm backup, freeze detection, failure classification, hysteresis, local network memory) with k-path graph selection and per-class costs ([ADR-0022](0022-path-engine.md), [ADR-0024](0024-readiness-model.md)).
2. **Inputs:** Signed `ClientView` from `NetworkBundle` ([ADR-0027](0027-control-plane-order-and-bundle.md)), filtered inter-node edge estimates, and local measurements—requiring zero outbound client telemetry.
3. **Authority planner (R2+) is advisory:** Authority plans provide candidate-order hints (`ExitClassFallback`); the client enforces all trust, tag, and class constraints against its own `ClientView`.
4. **Third-party clients:** R0 provides subscription ordering/grouping (`urltest`/`selector`); R1–R3 in [ADR-0009](0009-routing-staging.md) continue to govern third-party clients and network-wide planning.

## Consequences

Decouples native client failover from centralized R2 rollout and preserves client privacy (no outbound telemetry unless explicitly opted in for R1).
