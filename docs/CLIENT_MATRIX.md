# Third-Party Client and Subscription Compatibility Matrix (v0-draft)

> **Status:** v0-draft (GitHub issue #13). Verification layer 5 of [ADR-0002](adr/0002-verification-first.md). Related: [CLIENT.md](CLIENT.md), [ENGINE.md](ENGINE.md), [ADR-0031](adr/0031-authority-sync-v1.md), [core/compile/sub.go](../core/compile/sub.go), [spec/proto/authority/README.md](../spec/proto/authority/README.md).
>
> **Verification disclaimer:** Most support cells below remain **`expected` (`exp:`)**, compiled from public documentation and changelogs. Cells marked **`verified` (`ver:`)** were verified in `lab/compat` headless core runs against an in-process `meshbox` node on loopback (date and core version noted per cell). GUI apps and device flows still require manual/device verification before MVP acceptance.

---

## 1. MVP Subscription Formats Produced (`core/compile/sub.go`)

`GET /v1/sub/{token}?format=<fmt>` (ADR-0031) currently emits three payloads from `compile.Subscribe` (golden files in `core/compile/testdata/`):

| Format | Payload emitted in MVP | MVP omissions / constraints |
|---|---|---|
| `links` (`sub-b64` / single `link`) | Base64 newline-separated URIs: `vless://` (REALITY+Vision `type=tcp&flow=xtls-rprx-vision`, REALITY+XHTTP `type=xhttp&mode=...&path=...`) and `hysteria2://` (`pinSHA256=<64-hex cert SHA-256>&sni=...`) | Skips Hysteria2 entries with `obfs=salamander` (obfs password is node-local). Never emits `insecure=1`. |
| `singbox` (`json`) | JSON fragment `{"outbounds": [...]}` containing VLESS (Vision + `"transport":{"type":"xhttp"}`) and Hysteria2 (`certificate_public_key_sha256` base64 SPKI pin) | Fragment only (no `inbounds`/`dns`/`route`). Skips Hysteria2 without `Node.hysteria2.public_key` (SPKI). Omits AWG. Emits `"type":"xhttp"`, which upstream `sing-box` rejects (see §4). |
| `awg` (`.conf`) | `wg-quick`-style `.conf`: `PrivateKey`, `Address` (v4 `/32`, v6 `/128`), `MTU`, AWG **v1.0** (`Jc, Jmin, Jmax, S1, S2, H1..H4`), `PublicKey`, `AllowedIPs = 0.0.0.0/0, ::/0`, `Endpoint`, `PersistentKeepalive = 25` | No AWG v1.5 (`I1..I5`) or v2.0 (`S3, S4`, ranged `H1..H4`). No `DNS` or `PresharedKey` line. |
| `xray`, `clash` | **Not produced in MVP** (reserved in `spec/proto/authority/README.md` §4.5) | Clash Verge Rev / mihomo cannot import MVP subscriptions directly. |

---

## 2. Client Compatibility Matrix

**Legend:** `exp:` = expected from public docs/changelogs (unverified); `ver:` = verified in lab/device test. XHTTP modes: `su` = `stream-up`, `pu` = `packet-up`, `so` = `stream-one`. Imports list only *our* emitted formats (`sub-b64`, `link`, `json`, `.conf`).

### 2.1. Android

| Client | Core | Our formats imported | VLESS REALITY Vision | VLESS XHTTP (`su`/`pu`/`so`) | Hysteria2 (`obfs`, pin) | AmneziaWG (`v1`/`v2`) | Source |
|---|---|---|---|---|---|---|---|
| **v2rayNG** | Xray-core (+ Hy2 plugin) | `sub-b64`, `link` | `exp: yes` | `exp: yes` (`su`/`pu`/`so`) | `exp: yes` (salamander, `pinSHA256`) | `exp: no` (WG only) | [S1],[S4] |
| **NekoBox / Husi** | sing-box (fork) | `sub-b64`, `link`, `json`\* | `exp: yes` | `exp: no` | `exp: partial` (salamander; URI `pinSHA256` inconsistent) | `exp: no` (WG only) | [S2],[S5] |
| **Hiddify** | sing-box (`hiddify-sing-box`) | `sub-b64`, `link`, `json`\* | `exp: yes` | `exp: partial` (fork XHTTP; modes to verify) | `exp: partial` (salamander; pin depends on base) | `exp: partial` (`v1` via JSON/URI, no `.conf`; `v2` unconfirmed) | [S6] |
| **sing-box (SFA)** | sing-box (upstream) | `json`\* (full profile only) | `exp: yes` | `exp: no` (schema error on `xhttp`) | `exp: partial` (salamander; SPKI pin `≥ 1.13`, no cert pin) | `exp: no` (WG only) | [S2] |
| **AmneziaVPN / AmneziaWG** | own (`amneziawg-go`) + Xray (VPN app) | `.conf` (both), `link` (`vless://` VPN app) | `exp: yes` (VPN) / `exp: no` (AWG) | `exp: partial` (VPN via Xray) / `exp: no` (AWG) | `exp: no` | `exp: yes` (`v1`, `v2`) | [S7] |

### 2.2. iOS / macOS

| Client | Core | Our formats imported | VLESS REALITY Vision | VLESS XHTTP (`su`/`pu`/`so`) | Hysteria2 (`obfs`, pin) | AmneziaWG (`v1`/`v2`) | Source |
|---|---|---|---|---|---|---|---|
| **Streisand** | Xray-core (+ Hy2/WG) | `sub-b64`, `link` | `exp: yes` | `exp: partial` (depends on bundled Xray) | `exp: partial` (salamander; `pinSHA256` to verify) | `exp: no` (WG only) | [S8] |
| **FoXray** | Xray-core (+ Hy2) | `sub-b64`, `link` | `exp: yes` | `exp: yes` (modes to verify) | `exp: partial` (salamander; `pinSHA256` w/o `insecure` to verify) | `exp: no` | [S9] |
| **Shadowrocket** | own | `sub-b64`, `link`, `.conf` (WG only) | `exp: yes` | `exp: partial` (added; `su`/`pu`/`so` parity to verify) | `exp: partial` (salamander; `pinSHA256` to verify) | `exp: no` (ignores AWG params) | [S10] |
| **V2Box** | Xray-core + sing-box | `sub-b64`, `link` | `exp: yes` | `exp: partial` (via Xray; modes to verify) | `exp: partial` (salamander; `pinSHA256` to verify) | `exp: no` | [S11] |
| **sing-box (SFI/SFM)** | sing-box (upstream) | `json`\* (full profile only) | `exp: yes` | `exp: no` (schema error on `xhttp`) | `exp: partial` (salamander; SPKI pin `≥ 1.13`) | `exp: no` (WG only) | [S2] |
| **Hiddify** | sing-box (`hiddify-sing-box`) | `sub-b64`, `link`, `json`\* | `exp: yes` | `exp: partial` (fork XHTTP; iOS NE RAM limits) | `exp: partial` (salamander; pin depends on base) | `exp: partial` (`v1` via JSON/URI, no `.conf`; `v2` unconfirmed) | [S6] |
| **AmneziaWG** | own (`amneziawg-go`) | `.conf` | `exp: no` | `exp: no` | `exp: no` | `exp: yes` (`v1`, `v2`) | [S7] |

### 2.3. Windows / Linux

| Client | Core | Our formats imported | VLESS REALITY Vision | VLESS XHTTP (`su`/`pu`/`so`) | Hysteria2 (`obfs`, pin) | AmneziaWG (`v1`/`v2`) | Source |
|---|---|---|---|---|---|---|---|
| **v2rayN** | Xray-core + sing-box (+ Hy2) | `sub-b64`, `link`, `json`\* | `exp: yes` | `exp: yes` (`su`/`pu`/`so` on Xray) | `exp: yes` (salamander, `pinSHA256` in v7.x) | `exp: no` (WG only) | [S1],[S12] |
| **Hiddify** | sing-box (`hiddify-sing-box`) | `sub-b64`, `link`, `json`\* | `exp: yes` | `exp: partial` (fork XHTTP; modes to verify) | `exp: partial` (salamander; pin depends on base) | `exp: partial` (`v1` via JSON/URI, no `.conf`; `v2` unconfirmed) | [S6] |
| **NekoRay / Throne** | sing-box (fork; Throne active) | `sub-b64`, `link`, `json`\* | `exp: yes` | `exp: partial` (no in NekoRay; patched in Throne, verify) | `exp: partial` (salamander; pin depends on build) | `exp: no` | [S2],[S13] |
| **sing-box** | sing-box (upstream) | `json`\* (full profile only) | `ver: yes` (`v1.14.9`, 2026-12-16, `lab/compat` w/ `tun`→`mixed`) | `ver: no` (`v1.14.9`, 2026-12-16, rejects `type:xhttp`) | `ver: partial` (`v1.14.9`, 2026-12-16, SPKI pin ok; no salamander) | `exp: no` (WG only) | [S2] |
| **Clash Verge Rev / mihomo** | mihomo | **none in MVP** (YAML only) | `exp: yes` (YAML) | `exp: partial` (YAML; modes to verify) | `exp: yes` (YAML: salamander + `fingerprint`) | `exp: partial` (YAML `amnezia-wg-option`: `v1`, `v2` to verify) | [S3],[S14] |
| **AmneziaVPN** | own (`amneziawg-go`) + Xray | `.conf`, `link` (`vless://`) | `exp: yes` | `exp: partial` (via bundled Xray) | `exp: no` | `exp: yes` (`v1`, `v2`) | [S7] |

*\*`json` note:* `core/compile` currently outputs `{"outbounds":[...]}` only; official `sing-box` clients (SFA/SFI/SFM/CLI) and Hiddify require a full profile (`inbounds`, `dns`, `route`, `outbounds`), and upstream `sing-box` rejects `"type":"xhttp"`.

**Public sources (as of knowledge; verify against live releases):**
[S1] XTLS/Xray-core releases & XHTTP docs · [S2] SagerNet/sing-box changelog (`1.13.0` `certificate_public_key_sha256`; no XHTTP/AWG) · [S3] MetaCubeX/mihomo docs (`fingerprint`, `xhttp-opts`, `amnezia-wg-option`) · [S4] 2dust/v2rayNG releases · [S5] MatsuriDayo/NekoBoxForAndroid & xchacha20-poly1305/husi releases · [S6] hiddify/hiddify-app & hiddify-sing-box docs · [S7] amnezia-vpn docs & AmneziaWG v1/v2 spec · [S8] Streisand App Store/docs · [S9] FoXray App Store/docs · [S10] Shadowrocket App Store release notes · [S11] V2Box App Store/docs · [S12] 2dust/v2rayN v7 releases · [S13] Mahdi-zarei/Throne releases · [S14] clash-verge-rev docs.

---

## 3. Minimum Required Versions (Expected)

| Core / Client | Minimum version | Reason |
|---|---|---|
| **Xray-core** | `v25.x` (`v26.x` for native Hy2) | XHTTP (`stream-up` / `packet-up` / `stream-one`) stability; native Hysteria2 in `v26.x`. |
| **sing-box** (SFA/SFI/SFM/CLI) | `1.13.0` | Introduces TLS `certificate_public_key_sha256` (SPKI pin) needed for self-signed Hysteria2 without `insecure: true`. |
| **mihomo** (Clash Verge Rev) | `1.19.x` (latest) | `amnezia-wg-option`, VLESS XHTTP, Hysteria2 `fingerprint` cert pinning. |
| **v2rayNG / v2rayN** | `v2rayNG ≥ 1.10 / 2.x`, `v2rayN ≥ 7.x` | XHTTP URI parsing (`type=xhttp&mode=...`) and Hysteria2 `pinSHA256` handling. |
| **Hiddify** | Latest `2.x`+ (`hiddify-sing-box`) | XHTTP and AWG support; check bundled sing-box base for SPKI pinning. |
| **AmneziaWG / AmneziaVPN** | Latest v2-capable build (AWG app `≥ 1.5` for v1.5, `≥ 2.0` for v2) | Full AWG v1.0 (`Jc..H4`) and future v2.0 (`S3, S4`, ranged `H1..H4`) parsing. |
| **iOS clients** (Streisand, FoXray, Shadowrocket, V2Box) | Latest App Store release | Bundled Xray-core XHTTP support and Hysteria2 `pinSHA256` parsing. |

---

## 4. Known Incompatibilities and `core/compile` Rules per Client Family

1. **Upstream `sing-box` rejects `type: "xhttp"` and bare `outbounds` fragments.**
   `core/compile/sub.go` currently places XHTTP outbounds inside `Subscription.SingBox` and omits `inbounds`/`dns`/`route`. Upstream `sing-box` (SFA/SFI/SFM/CLI) fails to parse the entire file on `"type": "xhttp"` or missing top-level sections.
   *Rule:* Emit a complete runnable profile for `format=singbox` (with `selector`/`urltest`, TUN/mixed inbound, tunnel DNS) and **omit XHTTP outbounds** from standard `singbox` output (keep XHTTP only in `links`, `xray`, or an opt-in `singbox-lx` / `hiddify` profile).
2. **Hysteria2 certificate pinning (`pinSHA256` vs SPKI) and `insecure=1`.**
   MeshVPN never emits `insecure=1` / `insecure: true`. `links` uses leaf-cert SHA-256 hex (`pinSHA256`, no colons), while `singbox` uses base64 SHA-256 of DER SPKI (`certificate_public_key_sha256`, requiring `Node.hysteria2.public_key` and `sing-box ≥ 1.13.0`). Sing-box-based GUI apps importing `hysteria2://` URIs often ignore `pinSHA256` and fail TLS handshake against self-signed certs; some URI parsers may expect colon-separated or base64 `pinSHA256`.
   *Rule:* Require `Node.hysteria2.public_key` on all Hysteria2 nodes; test `pinSHA256` format across URI clients in `lab/compat`; if a client family cannot pin via URI, direct it to `format=singbox` (SPKI) or CA-signed Hysteria2 certs when WebPKI is acceptable.
3. **Hysteria2 `salamander` obfuscation is unavailable to third-party clients.**
   `KeyHysteria2Obf` is node-local and absent from the log/`ClientView`, so `compile.Subscribe` skips salamander entries.
   *Rule:* Either keep salamander native-only (`meshvpn` once shared) or publish a per-endpoint obfuscation secret in the log/`ClientView` (new issue/decision before changing `spec/`).
4. **Clash / mihomo YAML (`format=clash`) and Xray JSON (`format=xray`) are absent in MVP.**
   Clash Verge Rev and mihomo cannot import base64 URI lists or sing-box JSON.
   *Rule:* Document Clash/mihomo as post-MVP; when implemented, emit full YAML (`proxies`, `proxy-groups`, `rules`) with Hysteria2 `fingerprint` (hex cert SHA-256) and `amnezia-wg-option`.
5. **AmneziaWG v1 vs v2 parameters and missing `DNS`.**
   `core/compile/transport.go` parses only AWG v1.0 (`Jc, Jmin, Jmax, S1, S2, H1..H4`). Enabling AWG v2.0 (`S3, S4`, ranged `H1..H4`) or v1.5 (`I1..I5`) on a node will break generated `.conf` files. `awgConf` also omits `DNS =`, risking host DNS leaks on mobile AWG apps.
   *Rule:* Pin MVP AWG entry profiles to v1.0 parameters until `core/compile` adds v2 fields; add a tunnel `DNS` line to `awgConf` (e.g. `1.1.1.1` or exit overlay DNS).
6. **XHTTP mode coverage (`stream-up` / `packet-up` / `stream-one`).**
   `core/compile/transport.go` targets `stream-up` and `packet-up`; `stream-one` is supported by `meshbox` but less uniformly supported across non-Xray clients and CDNs.
   *Rule:* Default third-party XHTTP profiles to `packet-up` (or `stream-up`); treat `stream-one` as Xray-verified only.
7. **Subscription endpoint TLS.**
   Third-party apps validate subscription URLs against system WebPKI CAs; self-signed Ed25519 control-plane listeners cannot serve third-party `GetSubscription` directly (use WebPKI mirror/edge or in-tunnel fetch per ADR-0031 §2.2).

---

## 5. Verification Test Plan (`lab/compat`)

### 5.1. Automated Headless Lab Tests (CI / Pre-Release)

Run pinned upstream core binaries inside `lab/compat` against a real `meshd` (`meshbox`) entry → exit test stand using outputs generated directly by `compile.Subscribe`:

| Core binary | Subscription input | Automated checks | Latest `lab/compat` status |
|---|---|---|---|
| `xray` (pinned `v25.x` / `v26.x`) | Parsed `links` (`vless://`, `hysteria2://`) and future `format=xray` | VLESS REALITY Vision, XHTTP (`stream-up`, `packet-up`, `stream-one`), native Hy2 (`pinSHA256`); TCP + UDP + `/generate_204`; grace rotation (`c_grace`, timer `s`); revocation (`KillSessions ≤ 2 s`). | **Partial (`xray v26.11.9`, 2026-12-16):** `ver: yes` for Vision, XHTTP (`su`, `pu`), native Hy2 (`pinSHA256`), and wrong-pin rejection over TCP HTTP probe. Not yet tested: `stream-one` (unsupported in `core/node`), UDP, grace rotation, revocation. |
| `sing-box` (pinned `≥ 1.13.0`) | `format=singbox` (wrapped profile, no `xhttp`) | VLESS REALITY Vision, Hysteria2 with SPKI pin (`certificate_public_key_sha256`); strict JSON decode pass; revocation `≤ 2 s`. Negative test: verify `xhttp` rejection if accidentally emitted. | **Partial (`sing-box v1.14.9`, 2026-12-16):** `ver: yes` for strict JSON `check`, Vision, Hysteria2 SPKI pin (with `tun`→`mixed`), and negative `xhttp` rejection. Not yet tested: revocation `≤ 2 s`. |
| `hysteria` CLI (pinned v2) | `links` `hysteria2://` URI | Verify exact `pinSHA256` colonless-hex acceptance without `insecure=1` and rejection on wrong pin. | **Failed (`hysteria v2.14.1`, 2026-12-16):** wrong-pin rejected, but positive connection failed (`x509: certificate relies on legacy Common Name field, use SANs instead` on `server/keys` self-signed `hy2.crt` without SANs / `insecure=1`). |
| `amneziawg-go` / kernel AWG | `format=awg` `.conf` | Handshake with v1.0 `Jc..H4`, dual-stack v4/v6 routing, `MTU`, `c_d_grace` dual-peer overlap, revocation teardown. | Unverified (`exp`). |
| `mihomo` (pinned `≥ 1.19`) | Post-MVP `format=clash` (MVP: fixture sanity only) | Validate YAML parse + Vision, XHTTP, Hy2 `fingerprint`, AWG `amnezia-wg-option`. | Unverified (`exp`). |

### 5.2. Manual Device Checks (Pre-Release Release Gate)

Automated core runs cannot catch GUI URI parsers, OS VPN sandboxes, or store-build core lag. Before release, test one representative client per platform family (Android: `v2rayNG`, `Hiddify`, `AmneziaWG`; iOS/macOS: `Shadowrocket` or `Streisand`, `SFI/SFM`, `AmneziaWG`; Windows/Linux: `v2rayN`, `Throne`, `AmneziaVPN`):

1. Import `GET /v1/sub/{token}?format=links` (and `singbox` / `awg`) over WebPKI HTTPS and via QR.
2. Confirm every emitted entry parses without manual edits (specifically `%2F` in XHTTP `path` and colonless `pinSHA256` without `insecure=1`).
3. Verify TCP browsing, UDP (QUIC/WebRTC), IPv4/IPv6 + DNS leak check, and subscription refresh after `User.cred_gen` rotation and `Device` revocation (`HTTP 404` handled cleanly).
4. Record client version, OS version, `meshbox` commit, and date; promote matching matrix cells from `exp:` to `ver:`.
