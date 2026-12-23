# Third-Party Client and Subscription Compatibility Matrix (v0-draft)

> **Status:** v0-draft (GitHub issue #13). Verification layer 5 of [ADR-0002](adr/0002-verification-first.md). Related: [CLIENT.md](CLIENT.md), [CONTROL_PLANE.md](CONTROL_PLANE.md) §5.5, [ENGINE.md](ENGINE.md), [ADR-0031](adr/0031-authority-sync-v1.md), [ADR-0043](adr/0043-authority-api-secret-base-path.md), [core/compile/sub.go](../core/compile/sub.go), [core/compile/sub_formats.go](../core/compile/sub_formats.go), [spec/proto/authority/README.md](../spec/proto/authority/README.md).
>
> **Verification disclaimer:** Most support cells below remain **`expected` (`exp:`)**, compiled from public documentation and changelogs. Cells marked **`verified` (`ver:`)** were verified in `lab/compat` headless core runs against an in-process `meshbox` node on loopback (date and core version noted per cell). GUI apps and device flows still require manual/device verification before MVP acceptance.

---

## 1. Subscription Formats Produced (`core/compile/sub.go`, `core/compile/sub_formats.go`)

`GET /v1/sub/{token}?format=<fmt>` (or `Authorization: Bearer <token>` on `GET /v1/sub`; see [CONTROL_PLANE.md](CONTROL_PLANE.md) §5.5 for headers, `ETag`/`304`, rate limits, revocation, and secret rotation) produces five formats in `ClientView.Entries` ref order (byte-identical for equal inputs; entries without a matching `NodeCred` are omitted silently; `insecure=1` / `insecure: true` is never emitted):

| `format` | `Content-Type` | Payload emitted | Omissions / constraints |
|---|---|---|---|
| `links` *(default)* | `text/plain; charset=utf-8` | Standard (padded) base64 of newline-separated `vless://` (REALITY+Vision `type=tcp&flow=xtls-rprx-vision`, REALITY+XHTTP `type=xhttp&mode=...&path=...`) and `hysteria2://` (`pinSHA256=<hex cert SHA-256>`, optional `sni`) URIs. | Omits AWG (`.conf` only). Skips Hysteria2 with `obfs=salamander`. Errors (`503`) if a Hysteria2 entry lacks `ParamPin`. Default `fp=chrome`, `flow=xtls-rprx-vision`. |
| `xray` | `application/json; charset=utf-8` | Complete runnable Xray-core JSON profile: `log` (`warning`), `socks-in` (`127.0.0.1:10808`, `udp: true`), VLESS (REALITY Vision + XHTTP) and native Hysteria2 (`protocol: "hysteria"`, `version: 2`, `pinnedPeerCertSha256: <hex>`) outbounds + `direct` (`freedom`), `routing` (`geoip:private` → `direct`, `socks-in` → first proxy tag). | Omits AWG (no AWG obfs in Xray). Skips Hysteria2 with `obfs=salamander`. XHTTP `mode` must be `stream-up`, `packet-up`, or `auto`; empty `path` defaults to `/`. Errors (`503`) if no entries remain or `ParamPin` is missing. |
| `singbox` | `application/json; charset=utf-8` | Complete runnable `sing-box` (≥ 1.13) JSON profile: `log` (`warn`), TCP `dns` resolver (`1.1.1.1:53`, detoured via `proxy`), `tun-in` (`172.19.0.1/30`, `fdfe:dcba:9876::1/126`, `auto_route`, `strict_route`), `selector` `proxy` + `urltest` `auto` (`generate_204`, `3m`, tolerance `50`) + `direct`, `route` (sniff, `hijack-dns`, `ip_is_private` → `direct`). Hysteria2 pins DER SPKI via base64 `certificate_public_key_sha256`. | Omits XHTTP (unsupported in upstream `sing-box`) and AWG (`.conf` only). Skips Hysteria2 with `obfs=salamander` or without `Node.hysteria2.public_key` (`ParamSPKI`). |
| `clash` | `text/yaml; charset=utf-8` | Complete runnable Clash / `mihomo` (≥ 1.19) YAML profile: `mixed-port: 7890`, `allow-lan: false`, `mode: rule`, `dns` (`1.1.1.1`), `proxies`, `proxy-groups` (`proxy` `select` + `auto` `url-test` `180s`, tolerance `50`), `rules: MATCH,proxy`. Covers VLESS (REALITY Vision + XHTTP), Hysteria2 (hex cert `fingerprint`, `alpn: [h3]`), and AmneziaWG (`type: wireguard`, optional `amnezia-wg-option`). | Skips Hysteria2 with `obfs=salamander`. XHTTP `mode` must be `stream-up`, `packet-up`, or `auto`; empty `path` defaults to `/`. Errors (`503`) if no entries remain, Hy2 lacks `ParamPin`, or AWG lacks public key/address or has invalid `ParamDNS`/obfs. AWG `DNS` and `PresharedKey` are not emitted. |
| `awg` | `text/plain; charset=utf-8` | Single `wg-quick`-style AmneziaWG **v1.0** `.conf`: `[Interface]` (`PrivateKey`, `Address` v4 `/32` and/or v6 `/128`, optional `DNS` from `ParamDNS`, optional `MTU`, optional `Jc, Jmin, Jmax, S1, S2, H1..H4`), `[Peer]` (`PublicKey`, `AllowedIPs = 0.0.0.0/0, ::/0`, `Endpoint`, `PersistentKeepalive = 25`). | **First AWG entry only** (see §4.4). No AWG v1.5 (`I1..I5`) or v2.0 (`S3, S4`, ranged `H1..H4`). No `PresharedKey` line. `DNS` omitted unless `ParamDNS` is set. Errors (`503`) when no AWG entries exist. |

**Empty-entry behavior:** `compile.RenderSubscription` returns an error when no entries can be expressed in *any* format. In `server/authority`, `DefaultCompiler.CompileSubscription` calls `RenderSubscription` for `xray` and `clash` (and checks `len(sub.AWG) == 0` for `awg`), returning `503 Service Unavailable`; for `links` and `singbox`, it calls `compile.Subscribe` directly, so zero matching entries return `200 OK` with an empty body (`links`) or a profile whose `proxy` selector contains only `direct` (`singbox`).

---

## 2. Client Compatibility Matrix

**Legend:** `exp:` = expected from public docs/changelogs (unverified); `ver:` = verified in lab/device test. XHTTP modes: `su` = `stream-up`, `pu` = `packet-up`, `so` = `stream-one`. Imports list only *our* emitted formats (`sub-b64`, `link`, `json`, `yaml`, `.conf`).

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
| **sing-box** | sing-box (upstream) | `json` (full profile) | `ver: yes` (`v1.14.9`, 2026-12-22, `lab/compat` w/ `tun`→`mixed`) | `ver: no` (`v1.14.9`, 2026-12-22, rejects `type:xhttp`; omitted by `core/compile`) | `ver: partial` (`v1.14.9`, 2026-12-22, SPKI pin ok; no salamander) | `exp: no` (WG only) | [S2] |
| **Clash Verge Rev / mihomo** | mihomo | `yaml` (`format=clash`) | `ver: yes` (`v1.19.35`, 2026-12-22, `lab/compat`) | `ver: partial` (`v1.19.35`, 2026-12-22, `lab/compat`: `su`/`pu` ok; `so` unsupported in `core/node`) | `ver: partial` (`v1.19.35`, 2026-12-22, `lab/compat`: hex `fingerprint` ok + wrong-pin rejected; no salamander) | `ver: partial` (`v1.19.35`, 2026-12-22, `lab/compat`: `v1` `amnezia-wg-option` ok; `v2` not emitted) | [S3],[S14] |
| **AmneziaVPN** | own (`amneziawg-go`) + Xray | `.conf`, `link` (`vless://`) | `exp: yes` | `exp: partial` (via bundled Xray) | `exp: no` | `exp: yes` (`v1`, `v2`) | [S7] |

*\*`json` note:* `format=singbox` now outputs a complete runnable profile (`log`, `dns`, `inbounds`, `outbounds`, `route`) and omits `xhttp` outbounds so upstream `sing-box` clients (SFA/SFI/SFM/CLI) can decode it directly.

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

1. **Upstream `sing-box` rejects `type: "xhttp"` (omitted by `core/compile`).**
   `compile.Subscribe` emits a complete runnable profile for `format=singbox` (with `tun-in`, `selector`/`urltest`, tunnel DNS, and `route`) and excludes VLESS+XHTTP outbounds (recorded in `Subscription.Skipped`) as well as AWG. XHTTP remains available in `links`, `xray`, and `clash`.
2. **Hysteria2 certificate pinning (`pinSHA256` / `fingerprint` vs SPKI) and `insecure=1`.**
   MeshVPN never emits `insecure=1` / `insecure: true`. `links` (`pinSHA256`), `xray` (`pinnedPeerCertSha256`), and `clash` (`fingerprint`) use lowercase colonless hex of `Node.hysteria2.cert_sha256` (`ParamPin`); a missing `ParamPin` fails rendering (`503`). `singbox` uses base64 SHA-256 of DER SPKI (`certificate_public_key_sha256`, requiring `Node.hysteria2.public_key` and `sing-box ≥ 1.13.0`) and omits entries without `ParamSPKI` (listed in `Subscription.Skipped`). Sing-box-based GUI apps importing `hysteria2://` URIs often ignore `pinSHA256` and fail TLS handshake against self-signed certs; direct those clients to `format=singbox` or CA-signed certs when WebPKI is acceptable.
3. **Hysteria2 `salamander` obfuscation is unavailable to third-party clients.**
   `KeyHysteria2Obf` is node-local and absent from the log/`ClientView`, so `compile.Subscribe` skips salamander entries across all formats (`links`, `xray`, `singbox`, `clash`) and records them in `Subscription.Skipped`.
   *Rule:* Either keep salamander native-only (`meshvpn` once shared) or publish a per-endpoint obfuscation secret in the log/`ClientView` (new issue/decision before changing `spec/`).
4. **AWG single-config limitation (`format=awg`).**
   `GET /v1/sub/{token}?format=awg` (and `compile.RenderSubscription(..., "awg")`) returns **only the first** AmneziaWG entry in `ClientView.Entries` ref order, because `wg-quick` and Amnezia allow only one `[Interface]` section per `.conf` file. There is no index or name query parameter on `/v1/sub` yet; callers that need additional AWG configs must use `compile.RenderAWG(view, creds, index)` or `compile.Subscribe(view, creds).AWG` directly, or import `format=clash` (which lists every AWG entry under `proxies`).
5. **AmneziaWG v1 vs v2 parameters, `PresharedKey`, and optional `DNS`.**
   `core/compile/transport.go` (`parseObfs`) parses only AWG v1.0 parameters (`Jc, Jmin, Jmax, S1, S2, H1..H4`, case-insensitive unsigned integers). AWG v1.5 (`I1..I5`) and v2.0 (`S3, S4`, ranged `H1..H4`) parameters are ignored and omitted from `.conf` and `clash` output; `PresharedKey` is never emitted. `awgConf` emits `DNS =` only when the view entry supplies `ParamDNS` (`"dns"`, comma-separated IP literals without zones) and omits it otherwise, because `bundle.ClientView` has no dedicated tunnel-resolver field and entry nodes do not run a DNS listener on AWG host 1. `clash` validates `ParamDNS` if present but does not emit a per-proxy `dns` key.
6. **XHTTP mode coverage (`stream-up` / `packet-up` / `auto` / `stream-one`).**
   Node-side compilation (`serverParams`) accepts only `stream-up` and `packet-up` (`stream-one` is rejected). In subscription rendering, `xray` and `clash` accept `stream-up`, `packet-up`, and `auto` (other modes return an error), and `links`, `xray`, and `clash` all default an empty `path` to `/`.
7. **Subscription endpoint TLS.**
   Third-party apps validate subscription URLs against system WebPKI CAs. `server/authority` supports a dedicated `PublicSubListenAddr` TLS 1.3 listener serving only `{sub}/v1/sub` and single-segment `{sub}/v1/sub/<token>` paths under the authority's accepted **subscription path(s)** — a secret base path distinct from the API path, given only to subscription clients ([ADR-0043](adr/0043-authority-api-secret-base-path.md); CONTROL_PLANE.md §5.5, §8). Paths outside the accepted subscription (or API) path(s) are answered as an ordinary website — the operator's configured static site, or otherwise plain `404`/`405` — never with subscription semantics. TLS is hot-reloaded from `PublicTLSCertPath`/`PublicTLSKeyPath` (checked every 5 s). Non-loopback `PublicSubListenAddr` requires both `PublicTLSCertPath` and `PublicTLSKeyPath`; only a loopback listener falls back to the authority's self-signed Ed25519 leaf cert (suitable for pinned or in-tunnel fetch per ADR-0031 §2.2).

---

## 5. Verification Test Plan (`lab/compat`)

### 5.1. Automated Headless Lab Tests (CI / Pre-Release)

Run pinned upstream core binaries inside `lab/compat` against a real `meshd` (`meshbox`) entry → exit test stand using outputs generated directly by `compile.Subscribe`:

| Core binary | Subscription input | Automated checks | Latest `lab/compat` status |
|---|---|---|---|
| `xray` (pinned `v25.x` / `v26.x`) | Parsed `links` (`vless://`, `hysteria2://`) and `format=xray` | VLESS REALITY Vision, XHTTP (`stream-up`, `packet-up`, `stream-one`), native Hy2 (`pinSHA256`); TCP + UDP + `/generate_204`; grace rotation (`c_grace`, timer `s`); revocation (`KillSessions ≤ 2 s`). | **Partial (`xray v26.11.9`, 2026-12-22):** `ver: yes` for both `links` and `format=xray` (Vision, XHTTP `su`/`pu`, native Hy2 `pinSHA256`, wrong-pin rejection, and `xray run -test` without `geoip:private`) over TCP HTTP probe via node `ProbeSink`. Revocation (live `/hold` stream cut off `≤ 2 s`, new request rejected, unaffected `user2` still ok), `CredGen`+`CGrace` rotation, and `SecretGen`+`GGrace` rotation (old ok in grace and rejected post-grace, refetched ok) all pass across all 4 transports. `format=xray` unmodified `run -test` skipped (`geoip.dat` not bundled next to cached `xray`). Not yet tested: `stream-one` (unsupported in `core/node`), UDP. |
| `sing-box` (pinned `≥ 1.13.0`) | `format=singbox` (wrapped profile, no `xhttp`) | VLESS REALITY Vision, Hysteria2 with SPKI pin (`certificate_public_key_sha256`); strict JSON decode pass; revocation `≤ 2 s`. Negative test: verify `xhttp` rejection if accidentally emitted. | **Pass (`sing-box v1.14.9`, 2026-12-22):** `ver: yes` for strict JSON `check`, Vision, Hysteria2 SPKI pin (with `tun`→`mixed` via node `ProbeSink`), negative `xhttp` rejection, revocation (live `/hold` stream cut off `≤ 2 s`, new request rejected, unaffected `user2` still ok), `CredGen`+`CGrace` rotation, and `SecretGen`+`GGrace` rotation. |
| `hysteria` CLI (pinned v2) | `links` `hysteria2://` URI | Verify exact `pinSHA256` colonless-hex acceptance without `insecure=1` and rejection on wrong pin. | **Partial / known upstream limit (`hysteria v2.14.1`, 2026-12-22):** unmodified URI against self-signed `hy2.crt` without `insecure=1` still fails (`x509: certificate signed by unknown authority`: `hysteria` enforces CA chain verification alongside `pinSHA256`; recorded as `fail` in report). With `tls.ca` pointing at `hy2.crt` (still no `insecure=1`), positive HTTP probe passes and wrong `pinSHA256` is rejected (`hysteria2-with-ca`, `hysteria2-with-ca-wrong-pin`). |
| `amneziawg-go` / kernel AWG | `format=awg` `.conf` | Handshake with v1.0 `Jc..H4`, dual-stack v4/v6 routing, `MTU`, `c_d_grace` dual-peer overlap, revocation teardown. | **Partial (`lab/compat`, 2026-12-22):** live matrix node now carries an AWG entry and single-node overlay (so `ProbeSink` is reachable at `100.64.0.10`). **Userspace `meshbox` AWG client** (`amneziawg-userspace`, gVisor netstack, no sudo, no host network) parses `Subscription.AWG[0].Conf` and passes live loopback HTTP GET. `TestSubscriptionFormats/awg/check` and the matrix `amneziawg` cell load the wg-quick-stripped config with `awg setconf` inside an unprivileged user+net namespace (skipped when `unshare` or the `amneziawg` module is unavailable; previously passed on host). Not yet verified: kernel AWG handshake/traffic, dual-stack v6, `c_d_grace` dual-peer overlap, AWG revocation teardown. |
| `mihomo` v1.19.35 (pinned by `lab/compat/fetch-mihomo.sh`, SHA-256 verified) | `format=clash` | Validate YAML parse + Vision, XHTTP, Hy2 `fingerprint`, AWG `amnezia-wg-option`. | **Pass (`mihomo v1.19.35`, 2026-12-22):** unmodified `Subscription.Clash` passes `mihomo -t` (`profile-check`), and live loopback HTTP GET through `mixed-port` passes for `reality-vision`, `xhttp-stream-up`, `xhttp-packet-up`, `hysteria2` (hex `fingerprint` + wrong-pin rejection), and `awg` (`amnezia-wg-option` against `ProbeSink` at `100.64.0.10`). One transient `hysteria2` EOF occurred during initial dev run and did not reproduce on subsequent runs. Not yet tested: `stream-one`, UDP, AWG v2, revocation/rotation. |

### 5.2. Manual Device Checks (Pre-Release Release Gate)

Automated core runs cannot catch GUI URI parsers, OS VPN sandboxes, or store-build core lag. Before release, test one representative client per platform family (Android: `v2rayNG`, `Hiddify`, `AmneziaWG`; iOS/macOS: `Shadowrocket` or `Streisand`, `SFI/SFM`, `AmneziaWG`; Windows/Linux: `v2rayN`, `Throne`, `AmneziaVPN`):

1. Import `GET /v1/sub/{token}?format=links` (and `xray` / `singbox` / `clash` / `awg`) over WebPKI HTTPS and via QR.
2. Confirm every emitted entry parses without manual edits (specifically `%2F` in XHTTP `path` and colonless `pinSHA256` without `insecure=1`).
3. Verify TCP browsing, UDP (QUIC/WebRTC), IPv4/IPv6 + DNS leak check, conditional `ETag`/`If-None-Match` (`304 Not Modified`) and `Profile-Update-Interval` refresh, and clean handling of `HTTP 404` after `Device` revocation, user suspension, or `sub_secret[g]` grace expiry.
4. Record client version, OS version, `meshbox` commit, and date; promote matching matrix cells from `exp:` to `ver:`.
