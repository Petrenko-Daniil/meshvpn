# ADR-0039: Local Agent IPC API

**Status:** accepted · 2026-12-23 (decisions of the project lead, 2026-12-22 and issue #26) · Supplements [ADR-0023](0023-client-engine-embedded.md), [ADR-0029](0029-meshbox-engine.md) · Refs: #8

## 1. Context

The desktop client (`client/ui`, Flutter) runs without elevated privileges, while the Go client agent (`meshvpn`) requires root / `CAP_NET_ADMIN` on Linux and Administrator / the `MeshVPN` Windows service on Windows to manage TUN interfaces, routing tables, DNS rules, and kernel kill switches ([CLIENT.md](../CLIENT.md) §11–12).

Today, `client/ui` is read-only: `CliVpnClient` polls `meshvpn status --json` every 2 seconds, `connect()` and `disconnect()` throw `UnsupportedError`, and there is no control channel between the unprivileged app and the privileged agent ([CLIENT.md](../CLIENT.md) §12.3).

On 2026-12-22 the project lead decided:
- Every component boundary has an explicit API contract.
- The unprivileged desktop app controls the privileged Go agent over a **local IPC API** (Unix domain socket on Linux, named pipe on Windows).
- Desktop does **not** use FFI, because linking the Go engine directly into the UI process would blur the privilege boundary and require elevating the UI.
- Android is handled separately: Go builds via `gomobile` (`client/androidvpn`) into an AAR called through a Flutter platform channel with `VpnService` in the Android layer ([CLIENT.md](../CLIENT.md) §11.7).

This ADR defines the v1 local IPC contract before any server or adapter code is implemented. It does **not** implement the server.

## 2. Options Considered

| Option | Privilege boundary | Browser / remote exposure | Complexity |
|---|---|---|---|
| **A. Local IPC (Unix socket / named pipe)** | Strong: OS ACL + per-connection kernel peer check | None (no TCP port, no SMB remote clients) | Low: stdlib + thin platform adapter |
| **B. Loopback HTTP / gRPC** | Weak without extra secret token plumbing | Exposed to local browsers, SSRF/DNS rebinding, firewall prompts | Medium: token rotation, CORS, extra deps (gRPC) |
| **C. In-process FFI** | Broken: UI must run elevated | N/A | High: CGO/crash coupling, violates boundary rule |
| **D. Shelling out to privileged CLI** | Weak/awkward: repeated UAC/polkit prompts, no event stream | N/A | Poor UX, hard to sanitize argv/env |

**Decision: Option A — Unix domain stream socket on Linux and named pipe on Windows.**

## 3. Transport and Framing

### 3.1 Endpoints

| OS | Default endpoint | Creation & ownership |
|---|---|---|
| Linux | `/run/meshvpn/agent.sock` (`AF_UNIX`, `SOCK_STREAM`) | Parent directory `/run/meshvpn` owned by `root:<ipc-group>`, mode `0750`. Socket mode `0660`, created under restrictive umask before accepting connections. Must refuse symlinks and non-socket files when cleaning up a stale path. |
| Windows | `\\.\pipe\meshvpn-agent` (byte stream) | Created with `FILE_FLAG_FIRST_PIPE_INSTANCE`, `PIPE_TYPE_BYTE \| PIPE_READMODE_BYTE \| PIPE_WAIT`, and `PIPE_REJECT_REMOTE_CLIENTS`. Protected DACL (`D:P`): full access for `SYSTEM` (`SY`) and `Administrators` (`BA`); read/write only (no `WRITE_DAC`, `WRITE_OWNER`, or `CREATE_PIPE_INSTANCE`) for authorized local SIDs. Explicitly excludes `Everyone`, `Anonymous`, `Network`, and `Remote Interactive Logon`. |

No TCP or loopback listener is opened. Both `AF_UNIX` sockets and Windows named pipes are unaffected by the agent's IP kill switches (`nftables` on Linux, persistent WFP on Windows).

On the Go side, transport adapters live behind a narrow interface in `client/platform/{linux,windows}` and use the standard library (plus OS syscalls / Win32 APIs already used by platform code). No new third-party RPC dependencies are introduced.

On the Flutter side, Dart's `dart:io` supports Unix domain sockets natively on Linux; on Windows, the named pipe client uses a thin native adapter in the Windows runner so Win32 pipe flags and server-identity checks are enforced properly.

### 3.2 Framing

All messages use **length-prefixed UTF-8 JSON**:

```text
[4-byte big-endian uint32 length][length bytes of UTF-8 JSON object]
```

- Default maximum **request** frame size: `128 KiB` (`131072` bytes).
- Elevated maximum request frame size for `import` with `kind: "bundle"`: `12 MiB` (`12582912` bytes), accommodating an `8 MiB` canonical CBOR `NetworkBundle` (matching `spec/proto/authority/README.md`) after base64 encoding. Any frame declaring a length above `12 MiB` is rejected immediately without allocating the body buffer.
- Maximum **response / event** frame size: `64 KiB` (`65536` bytes).
- Non-object JSON, invalid UTF-8, trailing garbage, or zero-length frames are protocol errors and close the connection.
- Read/write deadlines apply to every frame (default `10 s` for request/response; `events` streams send periodic heartbeats so stalled peers are detected and dropped).

Length-prefixed framing avoids unbounded newline scanning, keeps parsing trivial in both Go and Dart, and lets the agent enforce hard size caps before allocating or decoding payloads.

## 4. Peer Authentication per OS

Both endpoints verify peer identity on every connection. Authentication runs **before** reading or allocating any request body.

### 4.1 Linux

**Agent authenticates client:**
1. Socket directory permissions (`0750`, `root:<ipc-group>`) and socket mode (`0660`) gate connect access at the kernel VFS layer.
2. Immediately after `accept`, the agent queries `SO_PEERCRED` (`struct ucred { pid, uid, gid }`).
3. If `getsockopt` fails, the connection is closed immediately (fail closed).
4. A peer is authorized only if `uid == 0` or its `uid`/`gid` matches the configured authorized IPC group or allow-listed UID. (Supplementary group membership may be checked when the peer's primary `gid` differs.)
5. `/proc/<pid>/exe` is **not** used as an authorization primitive because of TOCTOU races and user-controlled wrappers; it may be logged only if needed for debugging without leaking secrets.

**Client authenticates agent:**
- Before opening the socket or transmitting any data (especially `import` payloads), the client verifies the parent directory and socket are not symlinks, are owned by `uid == 0`, and are not group/world-writable by untrusted principals.

### 4.2 Windows

**Agent authenticates client:**
1. `PIPE_REJECT_REMOTE_CLIENTS` and the protected DACL prevent remote, anonymous, and unauthorized local connects.
2. Immediately after `ConnectNamedPipe`, the agent calls `ImpersonateNamedPipeClient`, reads the client token (`OpenThreadToken` + `GetTokenInformation` for `TokenUser`, `TokenGroups`, and `TokenIntegrityLevel`), and unconditionally calls `RevertToSelf` before doing any work.
3. Connections are rejected (fail closed) if impersonation or token inspection fails, if the token represents `Anonymous` (`S-1-5-7`) or `Network` (`S-1-5-2`), if integrity level is below `Medium` (e.g. untrusted/low-integrity/AppContainer callers unless explicitly enabled), or if neither the user nor an enabled group SID matches the authorized set (`SYSTEM`, `Administrators`, or configured local user/group SID).
4. `GetNamedPipeClientProcessId` is audit-only, never an authentication primitive.

**Client authenticates agent:**
- Before sending any payload (especially `import`), the client opens the pipe with `SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION` and verifies the pipe server token/process owner is `SYSTEM` or `Administrators`.

### 4.3 Authorization Tiers

All five v1 commands require an authenticated peer. Default policy grants all five to the authorized local operator principal. Deployments may optionally restrict mutating commands (`connect`, `disconnect`, `import`) to elevated principals (`uid == 0` / `Administrators` or a separate control group) while allowing `status` and `events` to the broader UI group; unauthorized calls return `unauthorized`.

## 5. Versioning

- Every envelope (request, response, error, event) carries an integer protocol version field `"v": 1`.
- Supported range is exposed in error details for `unsupported_version` and as `api_min` / `api_max` in the `status` response (optional fields).
- If a request omits `"v"`, sends a non-integer, or requests a version outside `[api_min, api_max]`, the agent returns `unsupported_version` with `{ "min_v": 1, "max_v": 1 }`.
- **Additive evolution within `v = 1`:**
  - Clients **must** ignore unknown optional fields in responses and events.
  - The agent **must** reject unknown fields in requests (`invalid_request`) to catch typos and prevent parameter smuggling.
- **Breaking changes** (removing/renaming required fields, changing command semantics, framing, or auth) require incrementing `v` via a new ADR.

## 6. Command Set

The v1 command set is intentionally small and fixed to five commands:

| Command | Mutating | Description |
|---|---|---|
| `status` | No | Return the current secret-free runtime status snapshot (matching `client/cmd/meshvpn/status.go`). |
| `connect` | Yes | Request starting or maintaining the active TUN session using the currently enrolled bundle. Idempotent when already `starting`, `connecting`, or `connected`. |
| `disconnect` | Yes | Request a clean stop of the active session (tearing down routes, DNS, engine, and kill switch after engine shutdown, matching `meshvpn down`). Idempotent when already `stopping` or `stopped`. |
| `events` | No | Subscribe the connection to a server-pushed stream of secret-free lifecycle, path, bundle, and warning events. |
| `import` | Yes | Import an enrollment invite (`kind: "invite"`) or an offline `NetworkBundle` (`kind: "bundle"`) passed inline as bounded data. |

**Explicitly excluded from v1:** arbitrary CLI flag passthrough, shell execution, filesystem path arguments for the agent to open, raw `paths.json` injection, disabling the kill switch while connected, key export/keygen, and raw `explain` snapshot dumps.

## 7. Message Schema

### 7.1 Envelopes

**Request:**

```json
{
  "v": 1,
  "id": "req-1",
  "cmd": "status",
  "params": {}
}
```

- `v` (`int`, required): protocol version (`1`).
- `id` (`string`, required): caller-chosen correlation ID, `1..64` ASCII chars matching `[A-Za-z0-9._-]`.
- `cmd` (`string`, required): one of `"status"`, `"connect"`, `"disconnect"`, `"events"`, `"import"`.
- `params` (`object`, optional): command-specific object; defaults to `{}` if omitted. Unknown fields are rejected.

**Success response:**

```json
{
  "v": 1,
  "id": "req-1",
  "ok": true,
  "result": {}
}
```

**Error response:**

```json
{
  "v": 1,
  "id": "req-1",
  "ok": false,
  "error": {
    "code": "not_enrolled",
    "message": "device is not enrolled",
    "retryable": false
  }
}
```

**Event frame** (sent after an `events` subscription succeeds; reuses the subscription `id`):

```json
{
  "v": 1,
  "id": "sub-1",
  "event": "status_changed",
  "seq": 42,
  "ts": "2026-12-22T12:00:00Z",
  "dropped": 0,
  "data": {}
}
```

- `seq` (`uint64`): strictly increasing per subscription starting at `1`.
- `ts` (`string`): RFC 3339 UTC timestamp.
- `dropped` (`uint64`): count of earlier non-terminal events dropped since the previous delivered frame due to slow consumption.

### 7.2 `status`

- **Params:** `{}` (empty object).
- **Result:** secret-free snapshot matching `statusReport` in `client/cmd/meshvpn/status.go` ([CLIENT.md](../CLIENT.md) §12.2), plus optional `api_min` / `api_max`:

| Field | Type | Omitted when | Notes |
|---|---|---|---|
| `state` | `string` | never | `starting`, `connecting`, `connected`, `degraded`, `no_path`, `stopping`, `stopped`, or `error` |
| `mode` | `string` | empty | `tun` or `proxy` |
| `pid` | `int` | zero/unset | Agent process ID |
| `running` | `bool` | never | Whether a session is currently active |
| `started_at` | `string` | zero/unset | RFC 3339 UTC |
| `updated_at` | `string` | zero/unset | RFC 3339 UTC |
| `uptime_seconds` | `int64` | never | Whole seconds elapsed (`0` when stopped) |
| `path_id` | `string` | empty | Selected logical path identifier |
| `server` | `string` | never | Selected entry node logical ID (`""` when none) |
| `exit` | `string` | empty | Selected exit node logical ID |
| `transport` | `string` | never | Transport profile identifier (`""` when none) |
| `path_state` | `string` | empty | Selected path kernel readiness state |
| `last_error` | `string` | never | Sanitized error text, ≤ 512 bytes |
| `bundle_seq` | `uint64` | zero/unset | Applied bundle sequence number |
| `bundle_soft_expired` | `bool` | false | True when past bundle soft expiry |
| `bundle_soft_expiry_at` | `string` | zero/unset | RFC 3339 UTC soft-expiry timestamp |
| `warning` | `string` | empty | Non-secret warning message |
| `api_min` | `int` | optional | Lowest supported IPC protocol version (`1`) |
| `api_max` | `int` | optional | Highest supported IPC protocol version (`1`) |

### 7.3 `connect`

- **Params:** `{}` (no path, DNS, LAN, or flag overrides are accepted in v1).
- **Result:** `{ "accepted": true, "status": <StatusReport> }`.
- Transitions happen asynchronously; callers observe progress through `events` or subsequent `status` calls. Fails synchronously with `not_enrolled` if no valid enrollment/bundle is installed, or `busy` if another state transition or `import` is already executing.

### 7.4 `disconnect`

- **Params:** `{}`
- **Result:** `{ "accepted": true, "status": <StatusReport> }`.
- Triggers clean teardown in reverse order (engine/routes/DNS while kill switch holds, then kill switch removal on clean stop). Crash or hard error keeps the kill switch armed (fail closed).

### 7.5 `events`

- **Params:** `{ "types"?: [string, ...] }` (optional allow-listed filter; omitting subscribes to all event types).
- **Initial response:** `{ "subscribed": true, "status": <StatusReport> }`.
- **Event types:**
  - `status_changed` — `data`: `<StatusReport>` (emitted on lifecycle state changes).
  - `path_changed` — `data`: `{ "path_id", "server", "exit"?, "transport", "path_state", "reason"? }` (logical IDs and reason code only; never raw dial detail).
  - `bundle_updated` — `data`: `{ "bundle_seq", "bundle_soft_expired"?, "bundle_soft_expiry_at"? }`.
  - `warning` — `data`: `{ "code", "message" }` (sanitized, ≤ 512 bytes).
  - `error` — `data`: `{ "code", "message" }` (sanitized, ≤ 512 bytes).
  - `heartbeat` — `data`: `{}` (keepalive frame, e.g. every 15 s).
- **Lifecycle & backpressure:** An `events` subscription owns its connection until either side closes it (clients send other commands on a separate connection). Each subscriber has a bounded queue (default `64` events). When full, the agent drops the oldest non-terminal event, increments `dropped`, and reports it on the next delivered frame; if a client cannot keep up with writes within the write deadline, the agent closes the connection.

### 7.6 `import`

- **Params:**
  ```json
  {
    "kind": "invite",
    "payload": "<invite URI or JSON>",
    "replace": false
  }
  ```
  - `kind` (`string`, required): `"invite"` or `"bundle"`.
  - `payload` (`string`, required):
    - For `"invite"`: UTF-8 `meshvpn-invite:...` URI or invite JSON, max `64 KiB` (matching `maxInviteInputBytes` in `client/cmd/meshvpn/enroll.go`).
    - For `"bundle"`: standard base64-encoded canonical CBOR `NetworkBundle`, decoded max `8 MiB`.
  - `replace` (`bool`, optional, default `false`): whether replacing an existing enrollment is requested when `kind == "invite"`. Over IPC the agent always rejects `replace: true` with `unauthorized` (§12, D3); replacement is possible only through the elevated CLI.
- **No file paths:** The unprivileged UI reads any user-selected file itself (with size limits) and transmits the bytes inline. The privileged agent never opens caller-supplied paths.
- **Result:**
  ```json
  {
    "kind": "bundle",
    "result": "updated",
    "bundle_seq": 43,
    "bundle_soft_expiry_at": "2027-01-15T00:00:00Z"
  }
  ```
  - `result` (`string`): `"enrolled"`, `"updated"`, or `"not_modified"`.
  - `bundle_seq` (`uint64`): installed bundle sequence number.
  - `bundle_soft_expiry_at` (`string`, optional): RFC 3339 UTC timestamp when known.
- The agent serializes `import` with the existing state-directory lock (`state.lock`) and never logs or echoes `payload`, tokens, URLs, or keys.

## 8. Errors

Every failed call returns `ok: false` with a structured `error` object:

- `code` (`string`): stable machine-readable code from the table below.
- `message` (`string`): sanitized English text (control characters collapsed, secrets/URLs/IPs redacted, ≤ 512 bytes). Never contains stack traces, raw dial errors, private paths, or tokens.
- `retryable` (`bool`): whether retrying the same request later may succeed.
- `details` (`object`, optional): small non-secret structured fields (e.g. `min_v`, `max_v`, `max_bytes`).

| Code | Retryable | Meaning |
|---|---|---|
| `invalid_request` | No | Malformed envelope, invalid JSON/UTF-8, bad `id`, unknown field, or wrong param type. |
| `unknown_command` | No | `cmd` is not one of the five v1 commands. |
| `unsupported_version` | No | `v` is missing or outside `[min_v, max_v]` (`details` carries `min_v`, `max_v`). |
| `unauthorized` | No | Caller is not authorized for the endpoint or command. (Agent may also drop the connection immediately during handshake.) |
| `payload_too_large` | No | Frame or `import.payload` exceeds the hard cap (`details` carries `max_bytes`). |
| `rate_limited` | Yes | Per-peer or global request limit exceeded. |
| `busy` | Yes | Another mutating command or state transition is currently in progress. |
| `not_enrolled` | No | `connect` requested before a valid enrollment/bundle is installed. |
| `already_enrolled` | No | `import` with `kind: "invite"` when already enrolled and `replace` is `false`. |
| `invalid_input` | No | Invite or bundle failed syntax, signature, chain, or authorization verification. |
| `stale_bundle` | No | Imported bundle is older than the installed chain head or op vector. |
| `unsupported` | No | Requested behavior is unavailable on this OS, build, or mode. |
| `timeout` | Yes | Request or enrollment/transition deadline expired. |
| `internal_error` | Yes | Unexpected internal failure (details stay in privileged logs, never raw on IPC). |

## 9. Threat Model

| Threat | Attacker | Mitigation |
|---|---|---|
| Unauthorized local user controls tunnel | Other unprivileged OS account | OS ACL on socket/pipe + mandatory `SO_PEERCRED` (Linux) / impersonation token SID & integrity check (Windows). Fail closed. |
| Browser, CSRF, SSRF, or DNS rebinding | Malicious web page / local HTTP client | No TCP or HTTP listener exists; only Unix socket / named pipe. |
| Remote SMB attack (Windows) | LAN/remote host | `PIPE_REJECT_REMOTE_CLIENTS` + DACL excluding `Network`, `Everyone`, `Anonymous` + rejecting `S-1-5-2` / `S-1-5-7` tokens. |
| Socket/pipe squatting & impersonation | Unprivileged local process stealing `import` payload | Root-owned `0750` dir on Linux; `FILE_FLAG_FIRST_PIPE_INSTANCE` + restrictive DACL on Windows; client checks server UID/SID before sending data. |
| Confused deputy (arbitrary file read / exec) | Compromised UI process | No file paths, CLI flags, shell commands, or raw configs in schema; strict unknown-field rejection; inline bounded payloads only. |
| Symlink / reparse-point swap | Local attacker with write access to temp/parent dir | Refuse symlinks and reparse points when creating or cleaning up socket/state paths (matching `enroll` / Windows `EnsureDir`). |
| DoS (huge frame, connection flood, slow reader) | Authorized or racing peer | Peer auth before allocation; max frame cap enforced before alloc; read/write deadlines; connection cap (e.g. `16` total, `4` `events` streams); rate limiting on mutating commands; bounded subscriber queues with drop counter. |
| Secret / infrastructure leakage to UI | Compromised UI or screen/log scraping | Strict allow-list response/event schema; sanitized `last_error` and `error.message`; raw dial details and `Transition.Detail` excluded. |
| **Residual risk:** same-user malware | Malware running as the authorized UI user | Can invoke the 5 allowed commands (`connect`, `disconnect`, `import`, `status`, `events`), but cannot read private keys, node credentials, server IPs, or disable the kill switch while connected. |

## 10. What Never Crosses the API

### Never agent → app (responses, events, errors)
- Private keys (`device.key`, Ed25519/X25519), `master_secret`, `pseudo_secret`, `sub_secret[g]`, `K_N[g]`.
- Protocol credentials (`cred_N`, UUIDs, SS-2022 keys, AWG private keys/PSKs, Hysteria2 auth strings), `bundle_token`, `sub_token`, control proxy credentials, or invite secrets.
- Server public IPs, ports, hostnames, SNIs, Reality public keys / short IDs, XHTTP paths, `paths.json`, or compiled `meshbox` configs.
- Authority URLs, raw `NetworkBundle` / `ClientView` contents, internal graph edges, or `network_id` / `device_id` (consistent with `meshvpn doctor` redaction, [CLIENT.md](../CLIENT.md) §12.4).
- Raw dial errors, `Transition.Detail`, stack traces, or privileged filesystem paths.

### Never app → agent
- Arbitrary filesystem paths for the agent to open.
- Arbitrary CLI flags, environment variables, shell commands, or raw engine configs.
- Flags to bypass or disable the kill switch while connected.

### Single one-way exception (`import`)
- User-supplied invite data (`meshvpn-invite:...` URI or JSON) or offline `NetworkBundle` bytes flow **only** client → agent on `import`, **only** after both sides have authenticated the socket/pipe, are held in memory only for verification/installation, and are **never** logged or echoed back in any response, event, or error.

## 11. Consequences and Phasing

- Establishes a single, narrow, secret-free contract between the unprivileged desktop UI and the privileged Go agent without FFI or loopback HTTP.
- Matches the existing `statusReport` schema and redaction posture in `client/cmd/meshvpn/status.go` and `doctor.go`.
- Keeps `core/` free of IPC/UI code and `engine/` free of `core/` imports ([ADR-0029](0029-meshbox-engine.md)).
- Next steps (contract before code, separate commits):
  1. Resolve open questions below and accept this ADR.
  2. If promoted to a cross-component wire spec, add schema and test vectors in `spec/` before implementation (`AGENTS.md` §4).
  3. Implement transport adapters in `client/platform/{linux,windows}` and the listener in `client/agent` / `client/cmd/meshvpn`.
  4. Replace `CliVpnClient` in `client/ui` with the IPC client while retaining `FakeVpnClient` for widget tests.
  5. Keep Android on `client/androidvpn` (`gomobile` AAR + Flutter platform channel), mirroring the same logical command/event model without sockets or pipes.

## 12. Decisions (issue #26)

Former open questions are resolved by the project lead:

1. **D1 (Linux group):** the authorized group is `meshvpn`, created at package install. `/run/meshvpn` is `root:meshvpn`, mode `0750`; the socket is `0660`. Installers do not add users silently beyond what the package policy states; membership is an explicit administrator action or an installer step the user confirms.
2. **D2 (Windows principals):** the pipe DACL grants exactly `SYSTEM`, `Administrators` and the SID of the user who ran `service install` (recorded at install time). No broader group, no `Everyone`/`Users`.
3. **D3 (`import` replacement):** `replace: true` is never honored over IPC. Replacing an enrollment is done only by the elevated CLI (`meshvpn enroll --force`). The field stays in the schema; the agent answers `unauthorized`.
4. **D4 (diagnostics):** read-only `explain` / `doctor` summaries are deferred. They may be added later as additive `v = 1.x` commands or by a follow-up ADR, with the redaction rules of §10.
5. **D5 (spec first):** the JSON schema and frame test vectors are written in `spec/` before the Go listener and the Dart client (contract before code, `AGENTS.md` §4).

Next steps in §11 now start from step 2 (spec schema and vectors).
