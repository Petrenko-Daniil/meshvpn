# ADR-0015: Xray Live Session Revocation via Netlink SOCK_DESTROY

**Status:** superseded by [ADR-0029](0029-meshbox-engine.md) · 2026-12-11 (superseded 2026-12-15)

## Context
Defined `KillSessions` for external Xray via access-log correlation and `netlink SOCK_DESTROY` (with XHTTP/mux and UDP limitations).

## Decision
Superseded by [ADR-0029](0029-meshbox-engine.md). New nodes revoke live sessions in-process inside `meshbox` keyed by `uid_N:d` (`ServerEngine.KillSessions` and `Apply` revocation ≤ 2 s).

## Consequences
See [ADR-0029](0029-meshbox-engine.md).
