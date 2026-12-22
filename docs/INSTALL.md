# Installing MeshVPN

> **Status: pre-alpha.** This guide describes what the code supports today. Several parts are
> not ready; read [Not ready yet](#7-not-ready-yet) before you try anything on a real network.

All addresses in this guide are documentation ranges (`192.0.2.0/24`, `198.51.100.0/24`,
`2001:db8::/32`). All keys are fake placeholders. Replace them with your own values.

## 1. What is shipped

There are three binaries:

| Binary | Role | Platforms |
|---|---|---|
| `meshvpn` | Client: enroll, connect (`up`), `down`, `status`, Windows service mode | Linux, Windows |
| `meshctl` | Owner/admin CLI: create the network, add users, devices and nodes, export bundles and invites | Linux, Windows |
| `meshd` | Server daemon: `authority` and `node` roles | Linux only |

`make dist` packages them (see [DIST.md](DIST.md)):

- `dist/meshvpn-<VERSION>-linux-amd64.tar.gz` contains `meshctl`, `meshd`, `meshvpn`, and every
  file of the client's systemd package (`client/packaging/systemd`): the unit `meshvpn.service`,
  `install.sh`, `uninstall.sh`, and `README.md`.
- `dist/meshvpn-<VERSION>-windows-amd64.zip` contains `meshctl.exe`, `meshvpn.exe` (no `meshd`),
  and every file of `client/packaging/windows`: `install.ps1`, `uninstall.ps1`,
  `fetch-wintun.ps1`, and `README.md`.
- `dist/SHA256SUMS` lists the digests. Check them with `cd dist && sha256sum -c SHA256SUMS`.

The archives are not signed and there are no package repositories yet.

## 2. Build from source

Requirements: Go 1.26 or newer, git, Python 3 (for `make dist`). The engine sources are fetched
by `make engine-src`, which the build targets call.

```sh
git clone --recursive https://github.com/Petrenko-Daniil/meshvpn.git
cd meshvpn
make build   # writes ./bin/linux-amd64/ and ./bin/windows-amd64/
make dist    # writes ./dist/ (archives and SHA256SUMS)
```

`make build` cross-compiles the Windows binaries from Linux. Their CLIs are not tested on Windows
yet (see section 6). `make clean` removes `./bin` and `./dist`.

Run `make help` to list the other targets.

## 3. Linux client (laptop)

Use the Linux binary from `make dist` (or `make build`). The steps below assume the binary is
`./meshvpn` and you run them as root with `sudo` where noted.

### 3.1 Install the binary

```sh
sudo install -m 0755 meshvpn /usr/bin/meshvpn
meshvpn help   # prints the usage summary
```

### 3.2 Create a device key and enroll

1. On the device, generate the keypair. Only the public key is printed:

   ```sh
   sudo meshvpn keygen
   ```

   The printed `box_public_key` is the value the operator passes to `meshctl device add --box-key`
   (see section 4.4). This flow (`keygen` -> `device add --box-key` -> `device invite` -> `enroll`)
   is verified end to end on loopback by `TestInstallDocEndToEnd` in `lab/e2e`.

2. The operator sends you an invite, either a file (`invite.json`) or a `meshvpn-invite:...`
   URI. Enroll with it:

   ```sh
   sudo meshvpn enroll invite.json
   ```

   The invite carries a bundle token. Treat it as a secret. Enrollment stores sealed
   credentials in the state directory. As root that is `/var/lib/meshvpn` (see
   `enroll/dir.go`). Use `--state-dir DIR` to override it.

   Enrollment needs the authority to be reachable. Without it, the command fails after
   `--timeout` (default `30s`).

### 3.3 Connect and disconnect

```sh
sudo meshvpn up                       # uses the active enrolled bundle
sudo meshvpn up --paths /etc/meshvpn/paths.json   # legacy/debug path config (contains credentials)
sudo meshvpn status --json            # secret-free status
sudo meshvpn down                     # removes routes, DNS rules, kill switch, stale TUN
```

Useful `up` flags (from `meshvpn up --help`): `--lan auto|off|CIDR,...`, `--dns HOST[:PORT]`
(default `1.1.1.1`), `--geo-split=false` (tunnels everything), `--explain-log FILE`,
`--log-level`.

`up` installs a kill switch (nftables table `inet meshvpn_client`) before it brings up the TUN.
If `meshvpn` crashes or is killed, the kill switch stays in place, so traffic stays blocked.
`sudo meshvpn down` removes it.

`bundle update` fetches a newer signed bundle when the client is online:

```sh
sudo meshvpn bundle update
```

A running enrolled client also polls for bundle updates on its own (see `docs/CLIENT.md` §10.1).

For proxy-only mode without TUN or root privileges, run the local mixed SOCKS5/HTTP inbound:

```sh
meshvpn run --state-dir DIR --listen 127.0.0.1:1080
```

### 3.4 Run as a systemd service (Linux)

The Linux archive contains the unit file and an installer. Run them from the extracted archive,
where `meshvpn` sits next to `install.sh` (see `client/packaging/systemd/README.md`).

```sh
sudo ./meshvpn keygen                # prints box_public_key for `meshctl device add`
sudo ./meshvpn enroll invite.json    # or a `meshvpn-invite:...` URI; enrolls before install
sudo ./install.sh --dry-run          # prints every action, changes nothing
sudo ./install.sh                    # installs the binary and the unit, then enables and starts the service
```

`install.sh` installs `/usr/bin/meshvpn`, `/etc/systemd/system/meshvpn.service`, and a drop-in
that runs `meshvpn up`. `meshvpn up` uses the enrolled bundle in `/var/lib/meshvpn` and falls back
to `/etc/meshvpn/paths.json` when there is no enrollment. Useful options (from
`./install.sh --help`):

- `--paths FILE` / `--bundle FILE`: copy a legacy `paths.json` or an offline bundle into
  `/etc/meshvpn` (mode 0600) and pass it to `up`.
- `--lan`, `--dns`, `--no-geo-split`, `--geo-dir`, `--log-level`, `--tun`: passed to `meshvpn up`.
- `--no-enable`, `--no-start`: skip enabling or starting the service. `--start` forces a start even
  when no enrollment or paths file is present yet.
- `--destdir DIR`: stage the files under a fake root. It does not run `systemctl` or touch the
  network. Use it to test the installer.

Reload geo lists with `sudo systemctl reload meshvpn`. Stop cleanly with
`sudo systemctl stop meshvpn`, which runs `meshvpn down` after a successful stop.

To remove the client, run `sudo ./uninstall.sh` from the archive. It stops and disables the
service, runs `meshvpn down`, and removes the binary and unit. It keeps `/etc/meshvpn` and
`/var/lib/meshvpn`. Add `--purge` to delete configuration, keys and enrollment too. If the kill
switch is still active afterwards, run `sudo meshvpn down`.

## 4. Operator: install a server

A network needs at least one **authority** (`meshd` with the authority role) and at least one
**node** (`meshd` with the node role). A single host can run both. The installer also supports
`--role authority` or `--role node`. Use the `meshd` binary from the Linux archive.

The installer targets Linux with systemd. Its firewall step uses nftables (`--firewall auto`
picks the backend). Check the host's existing services and firewall rules before you run it:
the installer opens only the ports you pass with `--port`.

### 4.1 Generate node keys

```sh
./meshd init-keys --dir /var/lib/meshd/keys --authority --json
```

This prints `node_id`, `sign_key`, `box_key`, `issuer_key_id`, `issuer_key`, and the other public
keys. Pass `--authority` only for hosts running the authority role (it generates `issuer.key`).
The owner's CLI needs only the public values. The key files stay in `--dir` on the server.

### 4.2 Install with the installer

`server/deploy/install.sh` installs `meshd`, writes `/etc/meshd/config.json`, creates the
`meshd` system user, installs `meshd.service`, configures the firewall, and starts the service.
It must run as root.

Options (from `install.sh --help`; the most used ones are in bold):

- **`--binary PATH`**: the `meshd` binary (required on a fresh install).
- **`--network-id HEX`**: 64 lowercase hex characters, the network identifier. Obtain it from
  the owner (`meshctl init` prints it) or set it with `--network-id-file`.
- **`--role authority,node`** (default), or `authority` or `node` on its own.
- **`--authority-listen HOST:PORT`**: default `127.0.0.1:8443` on an entry node, otherwise
  `0.0.0.0:8443`.
- **`--port PORT/PROTO`** (repeatable): public port to open in the firewall, for example
  `443/tcp` or `8443/udp`.
- `--entry` / `--no-entry`, `--overlay-addr IP`, `--authority-peer SPEC`,
  `--node-authority SPEC` (`URL|signkey=HEX|nodeid=HEX`), `--firewall auto|nft|ufw|none`,
  `--no-start`, `--dry-run`, `--log-level`.

Example with documentation addresses and a fake network id:

```sh
sudo ./install.sh --binary ./meshd \
  --network-id 0000000000000000000000000000000000000000000000000000000000000000 \
  --role node --no-entry \
  --node-authority 'https://192.0.2.10:8443|signkey=0000000000000000000000000000000000000000000000000000000000000000' \
  --port 443/tcp
```

Run it with `--dry-run` first. It prints every action and does not change the host. Verified
locally in a sandbox root (`MESHD_ROOT=...`): the dry-run completes and lists each step.

Uninstall with:

```sh
sudo ./install.sh uninstall [--dry-run] [--data-dir DIR] [--config-dir DIR] [--bin-dest PATH]
```

Uninstall has not been run end to end. Its options are listed in `install.sh --help`.

Check the service with `sudo systemctl status meshd`. The daemon is run as
`meshd run --config /etc/meshd/config.json` (see `server/deploy/meshd.service`).

### 4.3 Create the network (owner side)

The network is created on the owner's own machine with `meshctl`. The owner key never goes to a
server. Options for `meshctl` and its subcommands are in `meshctl <command> -h`.

```sh
meshctl init --name meshvpn \
  --authority 'https://192.0.2.10:8443|signkey=<64-hex sign_key of the authority>' \
  --passphrase-file ~/.config/meshctl/pass     # or --no-passphrase (testing only)
meshctl user add --name admin
```

`meshctl init` also takes `--offline` (create the network without contacting authorities),
`--recovery N` and `--overlay-prefix`. `--no-passphrase` is accepted consistently across `meshctl`
commands (for testing only; on encrypted key files it still fails and asks for `--passphrase-file`
or `MESHCTL_PASSPHRASE`). `meshctl user add`, `device add`, and `node add` print the created
`user_id`, `device_id`, and `node_id` in both text and `--json` output.

Pinning the authority with `signkey=` is needed for the invite step. Adding an unpinned authority
in `init` or `authority add` prints a warning, and `device invite` refuses it with "has no pinned
sign_key or node_id" unless you pin it or explicitly opt in with `--webpki` (only for CA-trusted
TLS certificates).

Before starting a live authority or registering node endpoints, admit the authority's issuer key
on the trust chain, export the authority secrets file (mode `0600`) that `meshd` references via
`authority.secrets_file`, and define at least one transport profile:

```sh
meshctl key add --authority-issuer --public-key <64-hex issuer_key> --label node-1-issuer
meshctl authority secrets export --out authority-secrets.json
meshctl profile add --id p-vision --protocol vless \
  --param security=reality --param sni=reality.example \
  --param flow=xtls-rprx-vision --param dest=192.0.2.20:443
```

Register a node:

```sh
meshctl node add --help   # the node flags: --box-key, --endpoint ref=...,addr=...,port=...,profile=..., --overlay, ...
```

Use the `sign_key` and `box_key` from `meshd init-keys`. The full set of `node add` flags is
long. Read `meshctl node add -h` for the current list.

### 4.4 Add a device and issue the invite

```sh
meshctl device add --user <user_id> --kind linux --label laptop --box-key <64-hex box_public_key>
meshctl device invite --device <device_id> --out invite.json   # file mode 0600
meshctl bundle export --id <device_id> --out device.bundle     # optional: signed bundle file
```

`device add` needs `--user` (the `user_id` from `user add`). `--kind` is `android`, `windows`,
`linux` or `openwrt`. `device invite --out invite.json` writes the JSON file with mode `0600` and
also prints the `meshvpn-invite:...` URI to stdout. The invite is a secret; send it to the client
over a private channel.

Push the owner's operations to the authorities with `meshctl sync push` (verified against a live
loopback authority by `TestInstallDocEndToEnd` in `lab/e2e`).

To revoke a device (cutting off its subscription link, `bundle update`, and active tunnel once the
node polls the revocation):

```sh
meshctl device revoke --id <device_id>
```

Verified locally (offline mode, scratch state directory): `init`, `user add`, `device add`,
`device invite` (pinned and `--webpki`), `bundle export`, `status`. The client's `keygen` ran,
and `enroll` reached the authority and failed cleanly when it was unreachable.

`server/deploy/bootstrap-admin.sh` automates the owner side for a first node
(`--authority-url`, `--sign-key`, `--box-key`, `--invite-out`, `--bundle-out`, see
`bootstrap-admin.sh --help`). It was not run end to end.

## 5. Windows client

Windows support is **not tested end to end**. The Windows build compiles and `make check-windows`
vets the packages, but no Windows host has run the full flow. Treat the steps below as the
intended path from the code, not as a verified procedure.

1. Unzip `meshvpn-<VERSION>-windows-amd64.zip`. It contains `meshvpn.exe`, `meshctl.exe`,
   `install.ps1`, `uninstall.ps1` and `fetch-wintun.ps1`.
2. Open an elevated (Administrator) PowerShell in that folder.
3. Run the installer. It is safe to re-run:

   ```powershell
   .\install.ps1
   ```

   It copies the program to `%ProgramFiles%\MeshVPN`, restricts the state directory
   `%ProgramData%\MeshVPN` to SYSTEM and Administrators, and registers the `MeshVPN` service
   (automatic start, restart after 5 seconds on failure). Without an enrollment the service is not
   started. Useful parameters (listed in `client/packaging/windows/README.md`): `-NoStart`, `-Start`, `-Tun`, `-Lan`,
   `-Dns`, `-Bundle FILE`, `-Paths FILE`, `-LogLevel`, `-ExplainLog FILE`, `-InstallDir`, `-StateDir`.

4. Create a device key and enroll with the invite. Use the installed binary:

   ```powershell
   & "$env:ProgramFiles\MeshVPN\meshvpn.exe" keygen
   & "$env:ProgramFiles\MeshVPN\meshvpn.exe" enroll invite.json
   & "$env:ProgramFiles\MeshVPN\meshvpn.exe" service start
   ```

   Re-running `.\install.ps1` after enrolling also starts the service.

5. To stop or remove the client, run `meshvpn.exe service stop`, then `.\uninstall.ps1`. It removes
   the service, routes and firewall filters, and deletes the program directory, but keeps the
   enrollment in `%ProgramData%\MeshVPN`. Add `-Purge` to delete that directory too.

   Logs go to `%ProgramData%\MeshVPN\meshvpn.log`. The WFP kill switch is persistent. If the
   service is removed while the kill switch is active, `.\uninstall.ps1` runs `down` to clean up.

Windows limitations stated in `docs/CLIENT.md` §11.5: geo-split is not implemented
(`--geo-split` returns an error) and IPv6 entries are not supported. Bypass routes and DNS
recover automatically on IPv4 default-gateway changes and sleep/resume.

The desktop GUI is a read-only status app. It cannot connect or disconnect. Use the
`meshvpn` CLI or service to connect.

## 6. Not ready yet

- **Windows was never tested end to end.** Enroll, service install, the kill switch and the
  tunnel are untested on a real host.
- **The GUI connect button is disabled.** `client/ui` polls `meshvpn status --json` and shows
  the state. `connect()` and `disconnect()` throw `UnsupportedError`. Connect with the CLI.
- **No Android app.** `android` is only a device kind in `meshctl device add`.
- **Not implemented yet** (per `docs/CLIENT.md`): QR enrollment, per-class path display, live
  `explain` queries.
- **No signed packages.** The archives are not signed and there is no MSI or deb/rpm package.
  The Linux and Windows installers are scripts, not native packages.
- **Server and CLI are pre-alpha.** `install.sh uninstall` was not exercised end to end (the
  loopback owner/authority/node/client flow including `sync push` and device revocation is covered
  by `TestInstallDocEndToEnd` in `lab/e2e`).
- **Wire formats are `v0-draft`.** Versions may break compatibility.

## 7. Verification log

Checked on this repository at the time of writing:

- `meshvpn`, `meshctl`, `meshd` built with the tags from the Makefile and `--help` run for each.
  All flags in this guide were compared with that output.
- `make -n dist` and `tools/dist.py` checked; the archive contents and `sha256sum -c` were
  verified against an existing `dist/`.
- `install.sh --dry-run` run in a sandbox root (`MESHD_ROOT`); it did not touch the host. An
  invalid network id exits with status 1.
- `meshd init-keys --authority --json` run in a scratch directory.
- `meshctl` owner flow run offline in a scratch state directory (see sections 4.3 and 4.4),
  including `--no-passphrase` consistency, missing-flag hints, unpinned-authority warnings,
  text-mode ID output, and both pinned and `--webpki` invites.
- `meshvpn keygen` and `meshvpn enroll` run locally (enroll stops at the unreachable authority).
- `meshvpn up`, `down`, the systemd unit and the Windows service were **not** run (they need
  root or a Windows host).
- `lab/e2e` `TestInstallDocEndToEnd` runs the full loopback flow with real built `meshctl`,
  `meshd`, and `meshvpn` binaries: `meshd init-keys`, `meshvpn keygen`, `meshctl init`,
  `key add --authority-issuer`, `authority secrets export`, `profile add`, `user add`,
  `device add`, `node add`, `sync push`, `status`, `device invite`, `meshvpn enroll`,
  `meshvpn run` (no TUN), SOCKS5/HTTP proxy traffic, `meshvpn status --json`, subscription fetch
  (`?format=links` with ETag/304 and `?format=singbox`), and `device revoke` cut-off (subscription
  404, `bundle update` failure, running and restarted client blocked).
- Client packages: the flags in sections 3.4 and 5 were compared with `install.sh --help`,
  `uninstall.sh --help` and the `param` blocks of `install.ps1` and `uninstall.ps1`. The installers
  were not run on a host.
