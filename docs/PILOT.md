# Pilot Tester Checklist (Linux)

Short checklist for verifying the Linux client (`meshvpn`) and server (`meshd`)
from `make dist` archives. See [INSTALL.md](INSTALL.md) for full setup flags.
All addresses below are documentation placeholders (`192.0.2.0/24`).

> **Verification status:** Automated checks so far run only in CI or on loopback /
> single-host network namespaces (`linux-smoke.yml`, `lab/e2e`, `lab/compat`,
> `lab/load`, `lab/loss`, and `lab/relay`), not on real hardware or WAN links.
> `meshvpn up --rules` has never been tried with a real TUN (covered only by
> unit/config tests, `meshvpn rules check`, and `meshvpn doctor --rules`).
> Windows tests and smoke workflows run on CI `windows-latest` runners,
> `androidvpn` is only compiled/bound for `android/arm64` in CI, and the desktop
> UI (`client/ui`) is tested only with a fake CLI runner and CI builds
> (read-only; connect/disconnect awaits proposed ADR-0039). `lab/loss` uses
> ~0.1 ms loopback RTT, separates non-comparable Hysteria2 per-datagram UDP
> drops from VLESS-REALITY new-connection TCP resets (userspace loopback cannot
> model per-segment TCP loss), and omits XHTTP. `lab/relay` is a loopback-only
> transparent SNI relay prototype (TCP TLS only, not anti-DPI, direct-vs-relay
> only).

## 0. Before you start

Settle these four points first; each one leaves the client without a working network.

- **Probe sink.** Clients probe every path through the exit's probe sink. Without one, all
  paths stay `suspect`. Install each exit with
  `install.sh --probe-sink-listen 127.0.0.1:18490` (same port everywhere).
  - The config needs `"addrs": ["127.0.0.1"]` next to `listen_addr` unless the node is in an
    `overlay` chain. Older versions of `install.sh` did not write it: add it by hand to
    `node.probe_sink` and restart `meshd`.
  - The authority takes the sink it issues from `authority.probe_sink`, else from
    `node.probe_sink` of the same `meshd`. An authority without the node role needs
    `"probe_sink": {"enabled": true, "port": 18490, "addrs": ["127.0.0.1"]}` added under
    `authority` by hand (`install.sh` has no flag for it).
  - Configure it before enrolling devices. An enrolled client may keep its old bundle until a
    new operation reaches the log.
  - AWG paths reach a loopback sink only through the exit's overlay address, so they need an
    `overlay` section.
- **Authority reachability.** `enroll` and `bundle update` connect to the authority. On a host
  with the `entry` role the authority listens only on loopback or the overlay address
  (ADR-0031), so a device cannot enroll there from outside. Run the authority on a host without
  the `entry` role. An SSH tunnel for the time of the enrollment is an untested workaround and
  does not provide background updates.
- **No other VPN.** Stop any other TUN VPN (sing-box, AmneziaWG, WireGuard, ...) before `up`,
  and disable its autostart before enabling `meshvpn` at boot. This is by design: the other
  tunnel's routing rules take traffic first, and the kill switch drops everything that does
  not leave through `mvtun0`. `up` and `doctor` do not detect this.
- **DNS.** `meshvpn` never writes `/etc/resolv.conf`. Without `systemd-resolved` it redirects
  port 53 into the tunnel, but not queries to loopback. Check `cat /etc/resolv.conf`: an
  empty file (the system then asks `127.0.0.1`) or only loopback servers means names will not
  resolve. Fix the host's resolver first (a non-loopback `nameserver`, or a working
  `systemd-resolved`).

### Rollback: get the network back

Keep this on the machine itself, and have local (not only SSH) access for the first `up`.

```sh
sudo systemctl stop meshvpn          # first: `down` under a running client opens the network
sudo pkill -x meshvpn                # a client started by hand
sudo meshvpn down                    # before install: sudo ./meshvpn down
sudo systemctl disable meshvpn meshvpn-boot   # do not lock the network again at boot
sudo systemctl start sing-box        # or whichever VPN you stopped
```

Without the binary: `sudo nft delete table inet meshvpn_client`, then
`sudo rm -f /var/lib/meshvpn/killswitch.nft`, disable both units and reboot.

For the first `up`, arm a timer that rolls back on its own (run from the archive directory):

```sh
sudo systemd-run --unit=mv-deadman --on-active=10min /bin/sh -c \
  "pkill -x meshvpn; sleep 5; pkill -9 -x meshvpn; $PWD/meshvpn down; systemctl start sing-box"
sudo ./meshvpn up --geo-split=false  # in a second terminal: status --json, curl, DNS
# when done: Ctrl-C, sudo ./meshvpn down, then
sudo systemctl stop mv-deadman.timer
```

## 1. Archive and checksums

- [ ] Download `meshvpn-<VERSION>-linux-amd64.tar.gz` and `SHA256SUMS`.
- [ ] Run `sha256sum -c SHA256SUMS` and confirm `OK`.
- [ ] Extract and confirm `meshctl`, `meshd`, and `meshvpn` are executable. The archive also
      contains `install.sh` and `uninstall.sh` (client package, see INSTALL.md section 3.4).
- [ ] Run `./meshd version` and `./meshctl version`; note the version and commit.

## 2. Server (`meshd`)

- [ ] Generate keys (`meshd init-keys --dir /var/lib/meshd/keys --json`) and run
      `server/deploy/install.sh --dry-run` before installing.
- [ ] Install with `install.sh` and confirm `sudo systemctl is-active meshd` is `active`.
- [ ] Confirm every exit and the authority have the probe sink configured (section 0).
- [ ] Confirm startup checks succeed without SQLite integrity or read-error messages in
      `journalctl -u meshd -n 50`. (Legacy `dirStorage` imports write `.legacy-dir-imported`
      only after a successful non-empty import.)
- [ ] Send `sudo kill -HUP "$(systemctl show -p MainPID --value meshd)"`; confirm `meshd`
      stays running (logs `SIGHUP received; ignoring (config reload requires restart; TLS certs auto-reload)`)
      and does not restart.
- [ ] Run `sudo systemctl stop meshd && sudo systemctl start meshd`; confirm clean stop
      and restart with no errors in `journalctl -u meshd -n 50`.

## 3. Client enroll and connect (`meshvpn`)

- [ ] Run `sudo ./meshvpn keygen` (from the archive directory, before installing) and send only
      `box_public_key` to the operator.
- [ ] Run `sudo ./meshvpn enroll invite.json` (or `meshvpn-invite:...` URI).
- [ ] First prove the path without system changes: `sudo ./meshvpn run --listen 127.0.0.1:1080`
      and `curl --socks5-hostname 127.0.0.1:1080 https://example.com`; `meshvpn status --json`
      must not show every path `suspect`. Then try `up` by hand with the timer from section 0.
- [ ] Run `sudo ./install.sh --dry-run` from the extracted archive, review the actions, then run
      `sudo ./install.sh`. It installs the hardened unit (`CAP_NET_ADMIN` + `CAP_NET_RAW` for
      default geo-split ICMP, `ProtectSystem=strict` with `ReadWritePaths=` for custom
      `--state-dir` / `--explain-log`) and starts `meshvpn` (the first time use
      `--no-enable --no-start` and start it by hand with the timer from section 0).
      Alternatively, run `sudo meshvpn up` by hand.
- [ ] Confirm `sudo meshvpn doctor` reports no unexpected failures (read-only; redacts secrets,
      keys, tokens, URLs, and server addresses; supports `--state-dir`, `--rules`, `--timeout`,
      and `--json`). With `--rules FILE`, the `local_rules` check validates rules against the
      default `up` TUN config and omits rule IDs, domains, CIDRs, and file paths.
- [ ] Confirm `sudo meshvpn status --json` shows `"state": "connected"` and contains no
      IPs, keys, SNIs, or credentials.
- [ ] Verify normal traffic works and DNS resolves inside the tunnel.
- [ ] If upgrading an active installation with unchanged `--tun`/`--mark`, re-running
      `sudo ./install.sh` sends `SIGKILL` to the main process so the nftables kill switch stays
      armed through restart. Note that an explicit `sudo systemctl restart meshvpn` sends
      `SIGTERM` and briefly removes the kill switch.

## 4. `SIGHUP` geo-split reload

- [ ] Write a valid override file in `/etc/meshvpn/geo/ru-cidr.txt` and run
      `sudo systemctl reload meshvpn`.
- [ ] Confirm the tunnel stays up and `journalctl -u meshvpn -n 20` logs `reload` and
      the updated `geo-split lists` count.
- [ ] Put an invalid line in `/etc/meshvpn/geo/ru-cidr.txt` and reload again; confirm
      the tunnel keeps working and `meshvpn status` shows `last_error: geo-split reload: ...`.
- [ ] Restore the valid file and reload again; confirm `last_error` clears.

## 5. Local override rules (`--rules`, optional)

`meshvpn up --rules` has **never been tried with a real TUN**; verify carefully on a test host.
`direct` rules reject `/0`, IPv4 prefixes broader than `/8`, IPv6 prefixes broader than `/16`,
single-label domain suffixes, and combined direct IPv4 sets covering more than half of IPv4 space
(`tunnel` rules are unrestricted). Under `meshvpn up`, `direct` rules are rejected before the kill
switch is installed if geo-split direct marking is unavailable or if an IPv6 CIDR is used while
`IPv4Only` is active. Direct domain names are resolved by `--geo-dns` over plaintext UDP/53
outside the tunnel.

- [ ] Validate the file offline with `meshvpn rules check rules.json` (no client start or OS
      networking), and test sample targets with `--domain example.test` or `--ip 192.0.2.1`
      (optional `--json`).
- [ ] Run `sudo meshvpn doctor --rules rules.json` and confirm `local_rules` passes with no
      unexpected kill-switch compatibility warnings (output omits rule IDs, domains, CIDRs, and
      file paths).
- [ ] Start with `sudo meshvpn up --rules rules.json` on a real TUN, confirm a `direct` rule
      exits directly via the geo-split mark and a `tunnel` rule stays inside the tunnel, verify
      DNS resolution matches rule actions, and confirm `sudo meshvpn down` cleans up normally.
- [ ] On Windows, confirm `meshvpn service install --rules ...` stores an absolute path
      (services run from `System32`).

## 6. `SIGKILL` fail-closed recovery and uninstall

- [ ] While connected, kill the client process:
      `sudo kill -9 "$(systemctl show -p MainPID --value meshvpn)"`.
- [ ] Confirm traffic is blocked (table `inet meshvpn_client` still exists:
      `sudo nft list table inet meshvpn_client`).
- [ ] Run `sudo meshvpn down` (or stop/restart the service).
- [ ] Confirm no leftovers remain:
  - `sudo nft list table inet meshvpn_client` reports table not found.
  - `ip -4 rule show` and `ip -6 rule show` have no priorities `19795`–`19798` (`0x4d53`–`0x4d56`).
  - `ip -4 route show table 19798` is empty.
  - `ip link show mvtun0` reports device does not exist.
- [ ] Confirm normal network access returns.
- [ ] When uninstalling, `sudo ./uninstall.sh` (or `--purge`) must abort before deleting the
      binary, unit, or state if service or kill-switch cleanup fails; `--purge` requires target
      directory basename `meshvpn` without symlinks or `.`/`..` segments.

## 7. Bundle soft-expiry warning

- [ ] If the device stays offline past the bundle's soft expiry (`NotAfter` or
      `Created + Tactics.SoftExpiryMs`), confirm:
  - `meshvpn status` prints `warning: active bundle is past soft expiry; run 'meshvpn bundle update' when online`.
  - `meshvpn status --json` has `"bundle_soft_expired": true` and `"bundle_soft_expiry_at"`.
  - The client logs the warning when starting or when expiry passes while running.
- [ ] Reconnect and run `sudo meshvpn bundle update`; confirm the warning clears.

## 8. Reporting an issue

Attach only secret-free output:

- `meshd version` / `meshctl version`
- `sudo meshvpn doctor --json`
- `sudo meshvpn status --json`
- `sudo meshvpn timeline --since 1h` (or `--json`)
- Relevant lines from `journalctl -u meshvpn -n 100` / `journalctl -u meshd -n 100`

Never share `state.json`, `device.key`, `paths.json`, `invite.json`, or `*.key` files.

## 9. Backup and restore of authority state

`meshd backup` and `meshd restore` save and reload an authority's local state
(the SQLite state database under `data_dir/authority/`, every file in
`key_dir` and the file named by `authority.secrets_file`). They are the
pilot-level recovery path until the admin replica restore in
`docs/CONTROL_PLANE.md` is available.

Proven end to end against a real authority and a real already-enrolled
device (not just the tar round trip below) by
`lab/e2e/authority_backup_restore_doc_test.go` (`TestAuthorityBackupRestoreDocEndToEnd`):
enroll a device, `meshd backup`, delete `key_dir`, `data_dir`, and the
secrets file entirely (simulating total loss of the host), `meshd restore`
into the same, now-empty locations, start a fresh `meshd` process, and
confirm the same device still fetches a bundle with no re-enrollment.

```sh
meshd backup  --config /etc/meshd/meshd.json /root/meshd-backup-YYYYMMDD.tar
meshd restore --config /etc/meshd/meshd.json /root/meshd-backup-YYYYMMDD.tar
```

- `backup` takes a transaction-consistent snapshot of the state database
  (`VACUUM INTO`) and copies the key files into a tar archive. The archive is
  created with mode 0600 and an existing file is never overwritten. It
  contains private keys: store it like a key, off the server.
- `backup` fails instead of leaving something out. If `authority.secrets` is
  set inline in the config, backup refuses: move the secrets into an
  `authority.secrets_file` first, because the config file is not archived.
  A symlink, subdirectory or other non-regular entry in `key_dir`, or a
  `secrets_file` that is not a regular file, is also an error. Dot-prefixed
  regular files in `key_dir` (leftovers of atomic writes) are skipped.
- `restore` unpacks into a staging area first, checks that the state database
  opens and is non-empty, and then moves files into place. It refuses to run
  if the existing state database holds data, a key file already exists in
  `key_dir`, or the archive holds authority secrets while the config has no
  `secrets_file`. Restore into a stopped daemon on a fresh host or after moving
  the broken files aside.
- Ownership: when `restore` runs as root, restored files take the owner and
  group of the existing target directory (`key_dir`, `data_dir/authority`,
  or the parent of `secrets_file`), so the daemon user can read them. Missing
  directories take their parent's owner. A symlinked target directory is
  refused, and files are re-owned with `lchown`, never through a link. Run
  `restore` as root only if the target directory is already owned by the
  daemon user (`User=` in `meshd.service`); otherwise run it as that user.
- Archives made before this change contain no authority secrets. Restoring
  one into a config with `secrets_file` prints a warning; the secrets file
  must then be copied back by hand from the original host.
- Neither command prints secret values; they report only counts and paths.
- Removing users or nodes is not covered by this section; it needs new
  operation kinds in `spec/` and is tracked separately.
