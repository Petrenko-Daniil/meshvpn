# ADR-0040: Central Routing Rules with Ordered Action Chains

**Status:** proposed · 2026-12-22 (project lead decisions, 2026-12-22) · Supplements [ADR-0009](0009-routing-staging.md), [ADR-0028](0028-r0-client.md), [ADR-0033](0033-policy-groups-quotas.md) · Related: [ADR-0037](0037-admin-stack-laravel-for-go.md), [ADR-0038](0038-node-to-authority-reports.md) · Refs: #8

## 1. Context

Today's routing plane ([ROUTING.md](../ROUTING.md)) models traffic classes (`generic`, `messaging`, `streaming`, `gaming`, `torrent`, `geo-local`, `banking`, `lan-home`, `direct`), transport profiles, tactics, and authority-signed `Plan` records containing primary and backup tunnel paths. On Linux, the native client additionally supports static geo-split routing ([CLIENT.md](../CLIENT.md) §11.6) backed by `ru-cidr.txt` and `ru-domains.txt` with routing mark `0x4d57` (`direct` vs. `mesh`).

This leaves several gaps for real-world deployments with heterogeneous clients and mixed censorship/geo-restriction conditions:

- No unified rule model with explicit priority, scoping (group, client, network), expiration, or decision explanation.
- No ordered fallback chain spanning **different execution mechanisms** (for example, trying direct or a lightweight strategy before falling back to a tunnel or residential proxy).
- No standardized path to configure residential proxies centrally in the admin backend or to steer region-refused but unfiltered services through a transparent SNI relay.
- No explicit contract for local client overrides or privacy-safe reporting of working strategies.

On 2026-12-22 the project lead decided:

1. Central routing rules use a **match → ordered action chain with fallback** model covering: `direct`, `tunnel` path class, transparent SNI `relay`, residential `proxy`, `zapret2` strategy, and `block`.
2. Residential proxies are configured **primarily in the admin backend** and apply to any rule, not only a single service.
3. Clients **may override central rules locally**.
4. Clients **may report which full strategy worked, including site addresses**, subject to explicit user consent, no identity binding, and short retention.
5. The first implementation step covers **`direct` and `tunnel` only**, migrating today's geo-split into the new rule format.

This ADR defines the proposed architecture before any `spec/` schema, vector, or code changes are made.

## 2. Rule Model

A routing rule maps traffic and context conditions to an ordered list of actions:

```text
match + scope  ->  [action_1, action_2, ..., action_n]  ->  fallback
```

Conceptual fields (exact wire encoding and field keys are deferred to `spec/` as `v0-draft`):

| Field | Purpose |
|---|---|
| `id`, `version` | Stable rule identifier and revision for updates, audit, and feedback |
| `priority` | Explicit evaluation order (higher priority evaluated first) |
| `scope` | Target audience: global, user/node group or tag selector ([ADR-0033](0033-policy-groups-quotas.md)), client platform/capabilities, or network cohort (`country`, `ASN`, `network_type`) |
| `match` | Destination domains/geosite suffixes, CIDRs/geoip, L4 protocol/ports, and application/process where the platform supports it |
| `actions` | Ordered list of candidate action entries (type + bounded parameters) |
| `fallback` | Terminal behavior when all candidate actions fail or are unavailable on the client (for example, a `tunnel` class or `block` to preserve fail-closed behavior) |
| `expires_at` | Optional expiry for temporary overrides, experiments, or learned rules |
| `source` | Provenance: `central_manual`, `central_learned`, or `local_override` |

**Evaluation invariants:**

- **Deterministic local matching:** Given the same rule set, capability flags, and connection metadata, the matcher produces the same action chain and a structured explanation (matched rule ID, source, selected action, and skipped actions with reasons) for diagnostics.
- **Capability-aware skipping:** Clients vary in supported executors (desktop Linux/Windows, Android, routers). Unsupported actions are skipped in order and fall through to the next action or `fallback`; an unsupported action must never silently disable the kill switch.
- **Fail-closed default:** When a rule's chain is exhausted without a working action and no safe `fallback` succeeds, traffic follows the session's kill-switch policy rather than leaking in plaintext.
- **Reuse of `ROUTING.md`:** `tunnel` actions reference `TrafficClass` IDs and delegate path selection, readiness checks, freeze detection, and fast failover to the existing `Plan` / R0-client machinery ([ADR-0009](0009-routing-staging.md), [ADR-0028](0028-r0-client.md), [CLIENT.md](../CLIENT.md) §3–§5).

## 3. Action Types

| Action | Role | Availability |
|---|---|---|
| `direct` | Bypass tunnel over the physical interface | Stage 1 |
| `tunnel` | Route through a `TrafficClass` using the active `Plan` / R0-client | Stage 1 |
| `zapret2` | Apply a signed local DPI-desynchronization strategy | Stage 3 (after lab & license checks) |
| `relay` | Forward via a DNS-steered transparent SNI relay | Stage 3 (after benchmark & controls) |
| `proxy` | Forward via an admin-configured residential proxy (optional IP pinning) | Stage 3 |
| `block` | Explicitly reject/drop matching traffic | Stage 1+ (contract ready; policy TBD) |

### 3.1 `direct`

Sends traffic directly over the physical interface (matching today's `geo-direct` outbound and `0x4d57` routing mark on Linux). Used for domestic services and allowed bulk destinations to reduce latency and avoid exit IP bans.

### 3.2 `tunnel`

Routes traffic into a named `TrafficClass` (e.g., `generic`, `streaming`, `banking`, `geo-local`). Path selection, transport tactics, exit capabilities, and failover remain governed by [ROUTING.md](../ROUTING.md) and [CLIENT.md](../CLIENT.md).

### 3.3 `relay` (Transparent SNI Relay)

Steers selected domains via DNS to an external transparent SNI relay so traffic avoids full tunnel encapsulation.

- **Scope boundary — not a primary anti-DPI mechanism:** A transparent SNI relay does **not** protect against SNI-based filtering: the real SNI crosses the censor in plaintext, traffic gains no additional tunnel encryption or IP hiding from observers, non-TLS traffic is unsupported, and ECH interferes with SNI routing. Academic analysis also documents client-exposure risks in SNI-proxy/Smart-DNS designs (arXiv:2012.07944).
- **Where it fits:** For services that **refuse the user's region** on the service side but are **not blocked by network DPI filters**, an abroad transparent relay can be faster and simpler than a full tunnel. It is therefore modeled as a `relay` action **with fallback to `tunnel`**, never as a universal replacement for tunneling.
- **Prerequisites before Stage 3:**
  - Separate handling for UDP/QUIC and real-time voice protocols (TCP TLS alone is insufficient for modern web/voice services).
  - Client authorization and strict domain allow-listing so the relay cannot be abused as an open proxy.
  - Relay IP reputation management (for example, chaining a residential proxy behind the relay where required).
  - Controlled comparison experiment (one relay vs. one tunnel on the same target network) measuring connection success, TTFB, throughput, drops, and inspecting ClientHello behavior.

### 3.4 `proxy` (Residential Proxy)

Routes matching traffic through a residential proxy with optional exit/IP stickiness (pinning) for services sensitive to datacenter IPs or IP churn.

- Configured **primarily in the admin backend** ([ADR-0037](0037-admin-stack-laravel-for-go.md)) and usable by any rule, not hard-coded to a single service.
- Provider credentials must stay server-side or be delivered only through authorized sealed channels; raw credentials are never embedded in shared rule documents or repository configs.

### 3.5 `zapret2` (Local Packet-Manipulation Strategy)

References a named strategy for `zapret2` (Linux: `NFQUEUE` via `nftables`; Windows: `WinDivert`; Lua strategy scripts).

- **Signed executable code only:** `zapret2` strategies are written in Lua and execute locally on the client. They **must** be cryptographically signed and verified before loading, with domain separation from non-executable routing rules so a rule-editing key cannot implicitly distribute arbitrary code.
- **Known technical constraints:** Packet-hook matching operates on IP, port, and hostname; reliable per-application attribution is not available at that layer alone. ECH interferes with hostname inspection. Antivirus and EDR products may flag packet-injection drivers on Windows.
- **Unverified TUN/kill-switch interaction:** Compatibility between `zapret2`, the client TUN interface, and kernel kill switches (`nftables` / persistent WFP) is **not yet verified** and must be tested in the censorship lab before shipping.
- **Discovery and fallback:** Candidate strategies may be selected via `blockcheck2` plus bounded local control probes, always paired with fallback to `tunnel` if probes or live connections fail.
- **License review:** Verify `zapret2` and `WinDivert` licensing compatibility against [ADR-0012](0012-license.md) before bundling or distributing them.

### 3.6 `block`

Explicitly rejects or drops matching connections (for example, unwanted telemetry or policy-denied destinations).

## 4. Local Client Overrides

Clients may override central routing rules locally. For example, a central rule may mark a service as `direct`, while on a specific user's network that service is filtered; the client can locally override it to `tunnel` (or another available action).

- Local overrides take precedence over central routing preferences for matching traffic on that client.
- Local overrides must not weaken platform safety invariants (for example, disabling the kill switch while connected or bypassing server-side access/seat limits).
- Overrides stay local by default and are not uploaded unless the user opts into feedback (§5).
- Diagnostics (`status` / `explain` outputs) must indicate whether the winning decision originated from a central rule or a local override.

## 5. Strategy Feedback and Privacy Risks

The client may report which full strategy succeeded for a destination, including the destination site addresses (hostnames or IPs), to help operators identify working strategies and improve central rules.

> [!WARNING]
> **Privacy and safety risk:** Destination site addresses combined with a user or device identifier form browsing history. In jurisdictions with censorship or active monitoring, a server compromise, misconfiguration, or seizure exposing attributable browsing history poses serious personal safety and legal risks to users.

To mitigate this risk, feedback reporting is subject to all of the following mandatory controls:

1. **Explicit user consent (opt-in):** Off by default. Users must explicitly opt in after a clear disclosure that working strategies and site addresses are sent, and may disable reporting at any time.
2. **No identity binding:** Reports must omit `user_id`, `device_id`, `uid_N`, account identifiers, client source IPs, and persistent correlation tokens. Coarse vantage metadata (`country`, `ASN`, `network_type` per [ROUTING.md](../ROUTING.md) §7) may be included only under k-anonymity thresholds.
3. **Short retention and aggregation:** Raw reports are kept only briefly to compute aggregate strategy effectiveness and are then deleted. Long-term storage retains only aggregated results without per-user timelines.
4. **Unlinkable transport and bounds:** Submission must minimize network-layer attribution (separate from authenticated per-device control requests or relayed so backend storage never sees the user's source IP) and enforce strict payload and rate caps.
5. **Untrusted input:** Client reports may inform `central_learned` candidates only; `central_manual` rules take precedence, and reported Lua scripts are never automatically trusted or redistributed without explicit signing.

## 6. Distribution, Signing, and Conflict Resolution

- Central rule sets are encoded deterministically (canonical CBOR per [ADR-0016](0016-canonical-cbor-rules.md)) and signed with Ed25519 keys using domain separation ([ADR-0017](0017-key-admission-and-signature-free-identity.md), [ADR-0021](0021-aum-wire-format.md)).
- Clients verify signatures, expiry, and local policy constraints before atomically replacing active rules (matching [ADR-0009](0009-routing-staging.md) and the invalid-reload preservation behavior in [CLIENT.md](../CLIENT.md) §11.6). Invalid updates retain the last known-good rule set and surface an error code.
- Rule-signing and executable-strategy-signing (`zapret2` Lua) use distinct key scopes/domain labels.
- Conflicts resolve deterministically by `priority`; exact tie-breaking rules (specificity, scope, `source`, rule ID) will be frozen in the `spec/` contract with test vectors before implementation.

## 7. Staged Rollout

1. **Stage 1 — Format, local matcher, and geo-split migration (`direct` and `tunnel` only):**
   - Define the `v0-draft` rule schema and test vectors in `spec/`.
   - Implement a deterministic local matcher and decision explanation supporting `direct` and `tunnel`.
   - Migrate today's Linux geo-split (`ru-cidr.txt` / `ru-domains.txt`, [CLIENT.md](../CLIENT.md) §11.6) into this format without behavioral regression (and track Windows support parity separately).
2. **Stage 2 — Feedback, failover, and signed central distribution:**
   - Implement opt-in, identity-free strategy feedback (§5) and action-level failover.
   - Add authority signing and client delivery/atomic reload with signature verification.
3. **Stage 3 — Additional executors, one at a time:**
   - `zapret2`: only after lab verification of TUN/kill-switch compatibility, signed-Lua loader, and `zapret2`/`WinDivert` license review.
   - Transparent SNI `relay`: only after the controlled relay-vs-tunnel comparison, client auth/allow-list, IP-reputation plan, and QUIC/voice handling design.
   - Residential `proxy`: admin-managed configuration, credential isolation, and IP-pinning support.
4. **Stage 4 — Management UI and reporting:**
   - Admin interface ([ADR-0037](0037-admin-stack-laravel-for-go.md)), delegated permissions, rule-conflict preview, and aggregated strategy reports.

## 8. Open Questions

The following details must be resolved before moving this ADR to `accepted` and freezing `v1` schemas:

- **Policy home:** Whether central rules live in the oplog as a new entity, in a separate signed policy artifact distributed by authorities, or both (and how they reference `Group` / `Tag` / `ResourcePolicy` from [ADR-0033](0033-policy-groups-quotas.md)).
- **Conflict resolution:** Exact tie-breaking order at equal `priority`, and whether any central `block` rules can disallow local override (versus allowing local overrides for all routing rules).
- **Residential proxies:** Provisioning/ownership model, billing/quota tracking, credential delivery, and acceptable IP-rotation frequency.
- **Feedback parameters:** Concrete transport unlinkability mechanism, k-anonymity threshold `k`, exact short-retention TTL, and field-level schema for strategy reports.
- **Lab & legal gates:** Results of the `zapret2` + TUN + kill-switch tests, `zapret2`/`WinDivert` license review, and the transparent SNI relay vs. tunnel benchmark.

## 9. Consequences

- **Unified evolution:** Today's hard-coded geo-split becomes the first instance of the same rule format that later carries failover chains, relays, residential proxies, and `zapret2` strategies without rewriting the matcher.
- **Honest scope per mechanism:** Transparent SNI relays are positioned strictly for region-refused unfiltered traffic (with tunnel fallback), avoiding false security assumptions against SNI DPI.
- **Explicit risk trade-offs:** Allowing site addresses in opt-in feedback improves operational visibility at the cost of real privacy exposure if mishandled; mandatory consent, unlinkability, and short retention keep that risk bounded.
- **Deferred complexity:** Stage 1 delivers immediate structure with `direct` and `tunnel` only, keeping executable Lua signing, kernel hook compatibility, and relay/proxy operations gated behind dedicated verification stages.
