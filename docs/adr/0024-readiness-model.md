# ADR-0024: Continuous Path Readiness Model

**Status:** draft · 2026-12-12 · Related: [ADR-0022](0022-path-engine.md), [ADR-0023](0023-client-engine-embedded.md) · Spec: [CLIENT.md](../CLIENT.md) §3.4–3.5, §5, `core/path/contract.go`

## Context

State-level DPI causes both hard failures (`RST`, connect timeouts, `blackhole`) and silent post-handshake freezes (where intermediate relays emit TCP ACKs, blinding `TCP_INFO`) as well as latency degradation. Waiting for OS connect timeouts causes `> 2 s` stalls, whereas closing live streams on pure RTT spikes breaks healthy sessions.

## Decision

1. **State machine (tracked per `PathID` and per first edge `(me → entry, transport)`):**
   `healthy → suspect → failed → recovering → healthy` (plus `suspect → recovering`).
   - `healthy → suspect`: suspicion signal or hedged-dial timeout; new dials immediately shift to backup (`ReasonBackup`), existing connections stay open, and a confirmation probe runs (latency-only spikes omit closure-oriented probing).
   - `suspect → recovering`: confirmation probe passes and suspicion clears.
   - `suspect → failed`: hard `DialFailed` or `FailAfterProbeFailures` consecutive probe failures.
   - `failed`: excluded from selection; existing connections close via `Dataplane.ClosePath` (except `sticky`; `realtime` closes only per class policy/hung-connection `Dataplane.Close`). Probes use exponential backoff with `±30%` jitter.
   - `failed → recovering`: passing end-to-end deep probe (`ProbeDeep` after freezes).
   - `recovering → healthy`: `RecoverWindow` elapses with zero probe failures (window grows on repeated flaps; failure returns to `failed`).
2. **Signals & targets:**
   - Hard failure (`rst`, `handshake`, `timeout`): `DialFailed` + hedged dial → backup dial **p95 ≤ 1 s**.
   - External TCP freeze: `SocketSample` (`TCP_INFO` `Unacked > 0`, no ACK for `max(3·srtt, 500 ms)`, rising `Retrans`) → **p95 ≤ 2 s** diagnosis.
   - Internal stream freeze (blind `TCP_INFO`/relayed ACK): `ConnSample` (`PendingSince ≥ StallTimeout` or `RxBytes ≥ RxGapMinBytes` silent ≥ `RxGapTimeout`) → `ProbeDeep` → `failed` + close.
   - Idle-path freeze: jittered in-band mux/H2 keepalive PING → `suspect` + pause-time probe.
   - Latency growth: probes/keepalive/hedge → new connections move within seconds; **live connections stay open**.
   - Better path: `≥ 15%` cost improvement sustained `≥ 5 min` upgrades new connections.
   - Acceptance targets: short requests under `sni-block`/`ip-block`/`freeze-tcp` stall **p95 ≤ 3 s, max ≤ 5 s**; `0` simulation deadlocks.
3. **Failure classification & transport awareness:** Classify `ip_block`, `sni_block`, `volume_freeze`, `udp_blackhole`, `throttle` to steer replacement; calibrate `T_freeze` (`3–6 s` for XHTTP `packet-up`/long-polling vs 1.5 s baseline); keep confirmation `ProbeSpec.Timeout = max(3 × hedge, 1 s)` separate from `HedgeDelay`.
4. **Warm backup & probe budget:** Optional `PathSpec.Warm` maintains one idle connection per backup entry (`2×` server connections; disableable on constrained nodes) with jittered keepalive and periodic `ProbeDeep` (`≥ 64 KiB`). Inactive probes reuse open connections (`NewHandshake == false`); new TLS handshakes to non-active/non-warm entries are rate-limited (`≤ 2` concurrent TLS per SNI, staggered `250–500 ms` on startup/failover); `failed` paths use backoff ±30% jitter; `/generate_204` probes stay inside the tunnel.
5. **Local privacy:** Quality baselines, exit pins (`eTLD+1`/IP), and failure history remain **strictly local** (never uploaded) with bounded TTL and local network-key hashing.
6. **Baseline `tactics` parameters:** `TCPStallRTTMul=3`, `TCPStallFloor=500 ms`, `StallTimeout=1500 ms` (3–6 s for XHTTP/long-poll), `RxGapTimeout=1500 ms`, `ProbeDeep ≥ 64 KiB` (128 KiB baseline), `ProbeSpec.Timeout=max(3 × hedge, 1 s)`, `HedgeMul=3`, `HedgeMin=300 ms`, `HedgeMax=1 s` (`ProbeInterval`, `FailAfterProbeFailures`, `RecoverWindow`, and probe quotas subject to simulation/lab calibration).
7. **Live migration (`Migrate`):** `Dataplane.Migrate` returns `ErrUnsupported` initially (forced `ClosePath` triggers client reconnect). Post-MVP exit-side resumable sessions enable seamless migration without altering `core/path`.

## Consequences

Turns silent DPI freezes into bounded multi-second failovers without disrupting live streams on latency jitter, at the cost of probe overhead and optional `2×` connection state for warm backups.
