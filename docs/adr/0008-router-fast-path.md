# ADR-0008: MT7621 Router Fast Path: Kernel AWG and Direct Bypass

**Status:** accepted (throughput targets subject to hardware benchmark) · 2026-12-11

## Context

Target OpenWrt `ramips/mt7621` routers (dual-core MIPS 1004Kc 880 MHz, 256 MB RAM, 128 MB NAND) require 1 Gbps LAN↔LAN, ≥ 300 Mbps direct split traffic, and ≥ 100 Mbps VPN traffic. Userspace TUN/TPROXY caps around ~40 Mbps, whereas kernel WireGuard achieves ~120–150 Mbps and MT7621 PPE hardware flow offloading provides 1 Gbps NAT.

## Decision

1. **LAN 1 Gbps:** Keep LAN↔LAN on the hardware switch without CPU rule traversal.
2. **Direct traffic ≥ 300 Mbps:** Bypass userspace completely. Populate `nftables` IP sets via the DNS resolver (`dnsmasq` `nftset` or custom resolver) and CIDR lists; send direct flows to hardware-offloaded `flowtable` and tunnel-marked flows to policy routing.
3. **VPN ≥ 100 Mbps:** Use kernel-module AmneziaWG (`kmod` matched to the OpenWrt kernel) to an entry node; multi-hop chaining happens on servers.
4. **Fallback path:** When AWG is blocked, run the userspace engine (`meshbox` `router-min` profile, ~30–40 Mbps, surfaced as slow fallback in UI) on demand with `GOMEMLIMIT` 64–96 MB.
5. **Compatibility & CI:** Support existing router subscription formats (`luci-proto-amneziawg`, `podkop`) before the native OpenWrt package; build target `kmod` packages in CI (`ramips/mt7621` first, then Filogic).

## Consequences

If kernel AWG on MT7621 falls short of 100 Mbps in benchmarks, the target baseline shifts to Filogic (3–4× headroom). Seamless phone-to-home-router handoff avoids double tunneling using the same LAN gateway detection.
