# ADR-0014: Platform Priorities

**Status:** accepted · 2026-12-11

## Context

Client and server delivery must sequence target platforms to validate end-to-end censorship resistance early without blocking on mobile or embedded packaging.

## Decision

| Priority | Platform | Role | Strategy |
|---|---|---|---|
| **1** | **Linux** | Servers (`authority`, nodes) and first desktop client | Primary development, `netns` lab, native client |
| **1 (parallel)** | **Windows** | Native desktop client | Cross-compiled on every build; portable core tested on Linux; adapters (`wintun`, WFP kill switch, service) behind interfaces, verified on Windows VM/CI |
| 2 | Android | Native mobile client | Later in `meshvpn-android`; architecture preserves single `gomobile` AAR compatibility |
| Separate (low) | OpenWrt / routers | Gateway client, home node | Separate `meshvpn-openwrt` track; prior participation via existing subscription formats ([ADR-0008](0008-router-fast-path.md)) |
| Unsupported | iOS, macOS | — | Third-party subscription clients only |

## Consequences

Desktop clients (Linux + Windows) precede Android; client code splits into a portable core (agent, profiles, telemetry, control plane) and OS adapters (`tun`, DNS, kill switch, autostart).
