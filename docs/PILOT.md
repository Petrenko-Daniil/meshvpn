# Pilot Tester Checklist (Linux)

Short checklist for verifying the Linux client (`meshvpn`) and server (`meshd`)
from `make dist` archives. See [INSTALL.md](INSTALL.md) for full setup flags.
All addresses below are documentation placeholders (`192.0.2.0/24`).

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
- [ ] Send `sudo kill -HUP "$(systemctl show -p MainPID --value meshd)"`; confirm `meshd`
      stays running (logs `SIGHUP received; ignoring`) and does not restart.
- [ ] Run `sudo systemctl stop meshd && sudo systemctl start meshd`; confirm clean stop
      and restart with no errors in `journalctl -u meshd -n 50`.

## 3. Client enroll and connect (`meshvpn`)

- [ ] Run `sudo ./meshvpn keygen` (from the archive directory, before installing) and send only
      `box_public_key` to the operator.
- [ ] Run `sudo ./meshvpn enroll invite.json` (or `meshvpn-invite:...` URI).
- [ ] Run `sudo ./install.sh --dry-run` from the extracted archive, review the actions, then run
      `sudo ./install.sh`. It installs the unit and starts `meshvpn` (use `--no-start` to skip the
      start). Alternatively, run `sudo meshvpn up` by hand.
- [ ] Confirm `sudo meshvpn status --json` shows `"state": "connected"` and contains no
      IPs, keys, SNIs, or credentials.
- [ ] Verify normal traffic works and DNS resolves inside the tunnel.

## 4. `SIGHUP` geo-split reload

- [ ] Write a valid override file in `/etc/meshvpn/geo/ru-cidr.txt` and run
      `sudo systemctl reload meshvpn`.
- [ ] Confirm the tunnel stays up and `journalctl -u meshvpn -n 20` logs `reload` and
      the updated `geo-split lists` count.
- [ ] Put an invalid line in `/etc/meshvpn/geo/ru-cidr.txt` and reload again; confirm
      the tunnel keeps working and `meshvpn status` shows `last_error: geo-split reload: ...`.
- [ ] Restore the valid file and reload again; confirm `last_error` clears.

## 5. `SIGKILL` fail-closed recovery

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

## 6. Bundle soft-expiry warning

- [ ] If the device stays offline past the bundle's soft expiry (`NotAfter` or
      `Created + Tactics.SoftExpiryMs`), confirm:
  - `meshvpn status` prints `warning: active bundle is past soft expiry; run 'meshvpn bundle update' when online`.
  - `meshvpn status --json` has `"bundle_soft_expired": true` and `"bundle_soft_expiry_at"`.
  - The client logs the warning when starting or when expiry passes while running.
- [ ] Reconnect and run `sudo meshvpn bundle update`; confirm the warning clears.

## 7. Reporting an issue

Attach only secret-free output:

- `meshd version` / `meshctl version`
- `sudo meshvpn status --json`
- `sudo meshvpn timeline --since 1h` (or `--json`)
- Relevant lines from `journalctl -u meshvpn -n 100` / `journalctl -u meshd -n 100`

Never share `state.json`, `device.key`, `paths.json`, `invite.json`, or `*.key` files.
