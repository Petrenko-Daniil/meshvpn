# Packaging Distributions (`make dist`)

`make dist` runs `make build` and packages the compiled binaries from `./bin/` into per-platform archives under `./dist/` (git-ignored), alongside a `SHA256SUMS` manifest.

## Outputs

- `dist/meshvpn-<VERSION>-linux-amd64.tar.gz` — contains `meshvpn-<VERSION>-linux-amd64/{README.md,install.sh,meshctl,meshd,meshvpn,meshvpn.service,uninstall.sh}` (extras bundled from `client/packaging/systemd/`, overridable via `tools/dist.py --linux-extras-dir`)
- `dist/meshvpn-<VERSION>-windows-amd64.zip` — contains `meshvpn-<VERSION>-windows-amd64/{README.md,fetch-wintun.ps1,install.ps1,meshctl.exe,meshvpn.exe,uninstall.ps1}` (extras bundled from `client/packaging/windows/`, overridable via `tools/dist.py --windows-extras-dir`; no `wintun.dll` binary is committed because `sing-tun` embeds Wintun 0.14.1)
- `dist/SHA256SUMS` — SHA-256 digests sorted by archive filename

Verify locally with:

```sh
make dist
cd dist && sha256sum -c SHA256SUMS
```

## Reproducibility

`tools/dist.py` (Python 3 standard library only) creates archives with:

- Sorted file entries
- Fixed modification time from `SOURCE_DATE_EPOCH` (defaults to the `HEAD` commit timestamp; clamped to `1980-01-01T00:00:00Z` for ZIP entries)
- Normalized permissions (`0755` for executables, `0644` for non-executable files), zeroed tar uid/gid/owner names, zeroed gzip header filename and mtime, and no ZIP extra fields

Override `VERSION` or `SOURCE_DATE_EPOCH` when invoking `make dist` as needed. `make clean` removes both `./bin/` and `./dist/`.

This target performs packaging and checksums only: no signing, no publishing, and no external packaging dependencies.
