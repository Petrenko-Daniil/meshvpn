# ADR-0012: Licensing

**Status:** draft (core license pending; client and `meshd` fixed at GPL-3.0-or-later per [ADR-0029](0029-meshbox-engine.md)) · 2026-12-11 (updated 2026-12-15)

## Context

The project is fully open source (no closed client), while a separate commercial billing/admin layer over APIs may exist later. Dependency licenses constrain binary distribution: `sing-box` / `sing-box-lx` are `GPL-3.0` (and prohibit using "sing-box" in derivative names), `Xray-core` is `MPL-2.0`, and `amneziawg-go` is `MIT`.

## Decision

- **`engine/` (`meshbox`):** `GPL-3.0-or-later` (derived from `sing-box-lx`).
- **Binaries embedding `engine/` (`client/` `meshvpn` and `server/` `meshd`):** `GPL-3.0-or-later` ([ADR-0029](0029-meshbox-engine.md)). Names avoid "sing-box".
- **Specifications (`spec/` and test vectors):** `CC-BY-4.0` or `CC0` so third-party implementations remain unrestricted.
- **`core/` module (pending final selection):** `core/` does not import `engine/` and remains independently licensable among:
  - **Option A (recommended):** `AGPL-3.0-or-later` (blocks closed-source hosted forks; GPLv3 §13 allows combining AGPLv3 and GPLv3 in `meshvpn`/`meshd`, preserving AGPLv3 network-interaction terms on `core/`).
  - **Option B:** `Apache-2.0` (permissive reuse, allows closed-source forks).
  - **Option C:** `GPL-3.0-or-later` (uniform copyleft, does not cover network SaaS).

## Consequences

Both `meshvpn` and `meshd` binaries ship under `GPL-3.0-or-later`; choosing `core/` Option A with dual-licensing for external contributions would require a CLA or DCO.
