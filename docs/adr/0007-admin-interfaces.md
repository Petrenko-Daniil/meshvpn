# ADR-0007: Admin Interfaces: CLI and Local UI First, Web Admin Later

**Status:** accepted · 2026-12-11

## Context
Hosting WebAuthn on an authority inside the overlay requires internal DNS, a custom browser CA, and deterministic WebAuthn verification across nodes (overlay IPs cannot be RP IDs).

## Decision
- **v1:** `meshctl` CLI and `meshctl ui` (local web UI on `localhost` sharing the same code). Signing keys never leave the admin device.
- **Required v1 commands:** `init` (enforcing recovery/offline backup), `invite node|device`, `user add|import`, `plan`, `revoke`, `recover`, `key add|remove`, `status` (desired vs observed), `explain <entity|key>`, and `doctor` (authority count, authority-on-entry warning, stale backups).
- **Post-v1:** Overlay web admin with internal domain/TLS, `session` keys (`Op.Delegation`), and WebAuthn (key type reserved).

## Consequences
Administration runs from desktop/CLI in v1; mobile admin waits for the overlay web admin.
