# MeshVPN

A federated, censorship-resistant VPN system where each independent network is rooted in a single offline owner key. Authority and node servers operate as interchangeable replicas without quorum or a single leader: the network keeps running as long as at least one authority is reachable, and a compromised server cannot reconfigure the network.

> **Status:** pre-alpha, under active development.

## Overview

- **Offline root of trust:** the owner key authorizes admins and nodes via a signed authority chain; servers store and forward signed state without holding root authority.
- **Pluggable data plane (`meshbox`):** a custom `sing-box`-based engine supporting VLESS+Reality, XHTTP, Hysteria2, and AmneziaWG, paired with deterministic per-connection path selection (`core/path`).
- **Native and third-party clients:** native `meshvpn` client for Linux and Windows (`client/`), plus generated subscriptions for third-party clients.
- **Measurement-driven routing:** passive telemetry and active probes drive entry, transit, and exit selection per traffic class and client network.

## Components and Module Graph

The workspace is split into independent Go modules (`go.work`), each in its own repository checked out here as a git submodule, with an acyclic dependency graph:

```
spec  ◀──  core  ◀──┐
                    ├──  client / server / lab
           engine ◀─┘
```

- `spec/` ([`meshvpn-spec`](https://github.com/Petrenko-Daniil/meshvpn-spec)) — Wire contracts: canonical CBOR schemas, protobuf definitions, and reference test vectors.
- `core/` ([`meshvpn-core`](https://github.com/Petrenko-Daniil/meshvpn-core)) — Deterministic control plane (`chain`, `oplog`, `creds`, `sync`), routing (`path`, `plan`, `probes`), node compiler (`compile`, `node`), deterministic simulator (`sim`), `meshctl`, and `meshd`. Depends only on `spec/`.
- `engine/` — git submodule: the standalone [`meshbox`](https://github.com/Petrenko-Daniil/meshbox) data-plane engine (Go library, local API, CLI) with build profiles (`full`, `client`, `server`, `awg`). Does not import `core/`.
- `client/` ([`meshvpn-client`](https://github.com/Petrenko-Daniil/meshvpn-client)) — Native `meshvpn` client for Linux and Windows: agent loop, `ClientView` projection, `core/path` integration, TUN/DNS, OS kill switch, and a read-only Flutter desktop status app in `client/ui/` (polls `meshvpn status --json`; no connect/disconnect yet). Imports `core/`, `engine/`, and `spec/`.
- `server/` ([`meshvpn-server`](https://github.com/Petrenko-Daniil/meshvpn-server)) — Server daemon `meshd`: node and authority roles; assembles `core/` and `engine/`.
- `lab/` ([`meshvpn-lab`](https://github.com/Petrenko-Daniil/meshvpn-lab)) — End-to-end test harnesses, `netns` + `nftables` censorship emulation, and throughput/probe meters.
- `api/` ([`meshvpn-api`](https://github.com/Petrenko-Daniil/meshvpn-api)) — General-purpose MeshVPN control API built on Laravel for Go (v0.4.0), under `/api/v1`; the admin UI is one of its clients.

## Build and Test

Requirements: Go 1.26+, git, Linux (Docker and root/netns for conformance and censorship lab tests).

```sh
git clone --recursive https://github.com/Petrenko-Daniil/meshvpn.git
make tools   # install gitleaks, golangci-lint, buf into ./.tools
make check   # format check, vet, lint, all tests, secret scan, vector check
make build   # build linux/amd64 and windows/amd64 binaries into ./bin
```

Per-module test targets are also available: `make test-spec`, `make test-core`, `make test-engine`, `make test-client`, `make test-lab`.

## Documentation

See [docs/README.md](docs/README.md) for the index of architecture documents, protocol specifications, and Architecture Decision Records ([docs/adr/README.md](docs/adr/README.md)).

To install and run MeshVPN (Linux and Windows clients, server operator steps), see [docs/INSTALL.md](docs/INSTALL.md).
