# ADR-0035: AmneziaWG in the default desktop client and server builds

**Status:** accepted · 2026-12-16 · Amends [ADR-0023](0023-client-engine-embedded.md) item 4 · Spec: [ENGINE.md](../ENGINE.md) §4

## Context

ADR-0023 item 4 fixed the client build tags at `with_utls,with_quic,with_xhttp`. Since then the
client gained an in-process AmneziaWG hop (issue #16) and authorities allocate per-device AWG
leases (issue #17). AmneziaWG is the bulk-traffic transport and a fallback when TLS-like
transports are blocked; a desktop client without it loses a whole transport class. The cost is
about +4.3 MiB of binary size (userspace WireGuard and gVisor netstack).

## Decision

1. The default desktop client build (`meshvpn`, Linux and Windows) includes
   `with_wireguard,with_awg,with_gvisor` in addition to `with_utls,with_quic,with_xhttp`.
2. The server build (`meshd`) includes AmneziaWG, as before.
3. Mobile and router builds choose their tags separately (decided with those platforms).

## Consequences

The client binary grows by about 4.3 MiB. A bundle with AWG entries works with the default
client; builds without the AWG tags still reject AWG entries with a clear error.
