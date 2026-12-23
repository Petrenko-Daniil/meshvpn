# ADR-0043: Authority API Under a Secret Base Path

**Status:** accepted · 2026-12-23 · Decision of the project lead on #28 · Supplements [ADR-0031](0031-authority-sync-v1.md), [ADR-0042](0042-authority-list-in-bundle.md) · Refs: #28

## 1. Context

Requirement #28: the source code is public, so knowing it must not be enough to tell that a server runs
MeshVPN. The project lead decided that the authority API is served under a secret path and that
everything else behaves like an ordinary website.

This decision covers the HTTP layer of authority listeners. It does not change TLS parameters or
certificates, node data-plane listeners, the in-tunnel probe sink, or the web admin backend. The wire
contract is in `spec/proto/authority/README.md` §2.6.

## 2. Decision

### 2.1. Two secret base paths per authority

| Path | Serves | Given to |
|---|---|---|
| **API path** | every endpoint of the authority API (`{api}/v1/...`) | devices, nodes, peer authorities, admins |
| **Subscription path** | only `GetSubscription` (`{sub}/v1/sub[/{token}]`) | users of third-party clients |

Each is `/` followed by the unpadded base64url encoding of 16 bytes from the operating system CSPRNG
(22 characters). The authority host generates them (`meshd init-keys` or setup) and keeps them in its
configuration. They are independent of each other, of other authorities and of all network keys, and
are never derived or synchronized.

Two paths because a subscription link travels to third-party applications and cannot be updated by the
network: it must not reveal the API path, and rotating the API path must not break it.

### 2.2. Carried inside the existing URL

The API path is part of the authority URL (`https://host[:port]/<secret>`). Callers append the
endpoint path to the URL, keeping its path. No new field is needed in the invite, in the
`AuthorityList` (ADR-0042), in `authority.peers`, in `node.authorities` or in `meshctl`. The invite
version stays `1`.

The path is not a credential: authentication of every endpoint is unchanged and knowing the path
grants nothing. It is handled as a secret anyway: redacted to `scheme://host:port` in logs, error
messages, `status` and `doctor` output.

### 2.3. Requests outside the paths

A request whose path does not start with `{api}/v1/` and is not `{sub}/v1/sub` or `{sub}/v1/sub/{token}`
is a **site request**. It is answered by the website alone:

- the static site the operator configures (`authority.site_dir`), or, without one, a plain `404`
  (`text/plain; charset=utf-8`, body `404 page not found\n`) for every path and method;
- the response depends only on the site content and the method, never on how close the path is to a
  secret one;
- no `ErrorResponse`, no `401`, `403`, `405` or `415` taken from the API, no `WWW-Authenticate`,
  `Allow`, `Retry-After` or project-specific headers, no API rate limiter, no reading of the body as an
  API message, no redirect produced by API routing.

This replaces the previous behaviour, in which `401`, `403`, `405`, `415` and the CBOR `404` could be
returned for any caller of the listener. **Inside** a secret path they are unchanged, so callers keep
their failover and diagnostics, and anonymous `Health` still returns `{Version, OK}`.

The request path is compared as received (no percent-decoding, no cleaning), in constant time over the
secret part.

No page is built into the binary: a page identical on every installation would itself identify the
software. `meshctl doctor` warns when no site is configured.

### 2.4. Node and authority-to-authority traffic

The same rule applies on every authority listener, including overlay-only and loopback ones. Nodes
and peer authorities use the full URL of the target authority from their configuration or, once
published, from the `AuthorityList`.

### 2.5. Rotation

An authority accepts a list of API paths (current first) and likewise of subscription paths.

1. Add the new path, keeping the old one.
2. Publish an `AuthorityList` with the new URL (`meshctl authority publish`); update URLs that are not
   taken from the list.
3. After a transition period, remove the old path.

Rotation is manual, on suspicion of a leak or when the operator chooses. A device that fetched no
bundle during the transition needs a new invite, as when all its authorities are replaced
(ADR-0042). Without a published list, a new path reaches devices only through new invites. A rotated
subscription path requires re-issuing subscription links.

### 2.6. Compatibility

- The empty string in the list of paths means "served at the root", the previous layout.
- Invites whose URL has no path keep working only while the authority accepts the root. Existing
  clients already keep a URL path, so a new invite with a secret path needs no client upgrade.
- A new installation always generates both paths and never serves the root.
- An existing configuration without the setting keeps serving at the root, so that an upgrade cuts
  nobody off; `meshd` warns at start and `meshctl doctor` reports an error. Such a server does not yet
  meet #28.
- Migration: add the secret path beside `""`, publish the list, then remove `""`.

## 3. Consequences

- Anyone without a URL of an authority sees only the website.
- Every enrolled device, and anyone who obtains an invite, learns the paths. This protects against
  scanning by outsiders, not against members (ADR-0042 §5).
- A lost or wrong path looks like a missing page; callers try their next authority.
- Reverse proxies in front of an authority must forward the path unchanged and must not log it.

## 4. Options considered

| Option | Assessment |
|---|---|
| Secret header or client certificate as the gate | Not usable by third-party subscription clients, and would change every caller and the invite. |
| One path for the API and subscriptions | Simpler, but subscription links would disclose the API path and break on rotation. |
| One network-wide path | A leak from one host exposes all of them; needs synchronization. |
| Built-in default website | Same content on every installation identifies the software. |
| Refuse to start without a path | Cuts off deployed clients on upgrade. |
