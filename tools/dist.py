#!/usr/bin/env python3
"""Package ./bin into reproducible per-platform archives and SHA256SUMS.

Uses only the Python standard library so archive creation is deterministic
across hosts and timezones (sorted entries, fixed timestamps, normalized modes,
no gzip header timestamp/filename, no zip extra fields).
"""

from __future__ import annotations

import argparse
import gzip
import hashlib
import io
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tarfile
import time
import zipfile

PLATFORMS = (
    ("linux-amd64", "tar.gz"),
    ("windows-amd64", "zip"),
)

# ZIP DOS timestamps cannot represent dates before 1980-01-01 00:00:00 UTC.
ZIP_MIN_EPOCH = 315532800


def resolve_source_date_epoch() -> int:
    raw = os.environ.get("SOURCE_DATE_EPOCH")
    if raw is not None and raw.strip() != "":
        epoch = int(raw.strip())
        if epoch < 0:
            raise ValueError(f"SOURCE_DATE_EPOCH must be non-negative, got {epoch}")
        return epoch

    try:
        out = subprocess.check_output(
            ["git", "log", "-1", "--format=%ct"],
            stderr=subprocess.DEVNULL,
            text=True,
        ).strip()
        if out:
            return int(out)
    except (OSError, subprocess.CalledProcessError, ValueError):
        pass
    return 0


def validate_version(version: str) -> str:
    if (
        not version
        or version.startswith("-")
        or "/" in version
        or "\\" in version
        or ".." in version
        or any(ch.isspace() for ch in version)
    ):
        raise ValueError(f"invalid version for archive name: {version!r}")
    return version


DEFAULT_LINUX_EXTRAS_DIR = Path(__file__).resolve().parent.parent / "client" / "packaging" / "systemd"
DEFAULT_WINDOWS_EXTRAS_DIR = Path(__file__).resolve().parent.parent / "client" / "packaging" / "windows"


def list_files(platform_dir: Path, extras_dir: Path | None = None) -> list[Path]:
    if not platform_dir.is_dir():
        raise FileNotFoundError(f"missing build output directory: {platform_dir}")
    files = sorted((p for p in platform_dir.iterdir() if p.is_file()), key=lambda p: p.name)
    if not files:
        raise FileNotFoundError(f"no binaries found in {platform_dir}")
    if extras_dir is not None:
        if not extras_dir.is_dir():
            raise FileNotFoundError(f"missing extras directory: {extras_dir}")
        seen = {p.name for p in files}
        for p in sorted((p for p in extras_dir.iterdir() if p.is_file()), key=lambda p: p.name):
            if p.name in seen:
                raise ValueError(f"duplicate archive entry {p.name!r} in {extras_dir}")
            seen.add(p.name)
            files.append(p)
        files.sort(key=lambda p: p.name)
    return files


def normalized_mode(path: Path) -> int:
    st = path.stat()
    return 0o755 if (st.st_mode & stat.S_IXUSR) else 0o644


def write_tar_gz(archive_path: Path, prefix: str, files: list[Path], epoch: int) -> None:
    with archive_path.open("wb") as raw:
        with gzip.GzipFile(
            filename="",
            mode="wb",
            fileobj=raw,
            mtime=0,
            compresslevel=6,
        ) as gz:
            with tarfile.open(fileobj=gz, mode="w", format=tarfile.GNU_FORMAT) as tf:
                root = tarfile.TarInfo(name=prefix)
                root.type = tarfile.DIRTYPE
                root.mode = 0o755
                root.uid = 0
                root.gid = 0
                root.uname = ""
                root.gname = ""
                root.mtime = epoch
                tf.addfile(root)

                for path in files:
                    data = path.read_bytes()
                    info = tarfile.TarInfo(name=f"{prefix}/{path.name}")
                    info.type = tarfile.REGTYPE
                    info.size = len(data)
                    info.mode = normalized_mode(path)
                    info.uid = 0
                    info.gid = 0
                    info.uname = ""
                    info.gname = ""
                    info.mtime = epoch
                    tf.addfile(info, fileobj=io.BytesIO(data))


def write_zip(archive_path: Path, prefix: str, files: list[Path], epoch: int) -> None:
    zip_epoch = max(epoch, ZIP_MIN_EPOCH)
    date_time = time.gmtime(zip_epoch)[:6]
    with zipfile.ZipFile(archive_path, mode="w") as zf:
        dir_info = zipfile.ZipInfo(filename=f"{prefix}/", date_time=date_time)
        dir_info.create_system = 3
        dir_info.create_version = 20
        dir_info.extract_version = 20
        dir_info.flag_bits = 0
        dir_info.external_attr = ((stat.S_IFDIR | 0o755) << 16) | 0x10
        dir_info.extra = b""
        zf.writestr(dir_info, b"", compress_type=zipfile.ZIP_STORED)

        for path in files:
            data = path.read_bytes()
            mode = normalized_mode(path)
            info = zipfile.ZipInfo(filename=f"{prefix}/{path.name}", date_time=date_time)
            info.create_system = 3
            info.create_version = 20
            info.extract_version = 20
            info.flag_bits = 0
            info.external_attr = (stat.S_IFREG | mode) << 16
            info.extra = b""
            zf.writestr(
                info,
                data,
                compress_type=zipfile.ZIP_DEFLATED,
                compresslevel=6,
            )


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version", required=True, help="Version label for archive names")
    parser.add_argument("--bin-dir", required=True, type=Path, help="Input directory from make build")
    parser.add_argument("--dist-dir", required=True, type=Path, help="Output directory for archives")
    parser.add_argument(
        "--linux-extras-dir",
        type=Path,
        default=None,
        help="Optional directory of extra files to bundle in the linux-amd64 tar.gz (defaults to client/packaging/systemd when present)",
    )
    parser.add_argument(
        "--windows-extras-dir",
        type=Path,
        default=None,
        help="Optional directory of extra files to bundle in the windows-amd64 zip (defaults to client/packaging/windows when present)",
    )
    parser.add_argument(
        "--platform",
        action="append",
        choices=[p for p, _ in PLATFORMS],
        default=None,
        help="Limit packaging to the given platform (repeatable; defaults to all platforms)",
    )
    args = parser.parse_args()

    version = validate_version(args.version)
    epoch = resolve_source_date_epoch()

    bin_dir = args.bin_dir.resolve()
    dist_dir = args.dist_dir.resolve()
    selected = set(args.platform) if args.platform else {p for p, _ in PLATFORMS}
    if args.linux_extras_dir is not None:
        linux_extras: Path | None = args.linux_extras_dir.resolve()
        if not linux_extras.is_dir():
            raise FileNotFoundError(f"missing linux extras directory: {linux_extras}")
    elif DEFAULT_LINUX_EXTRAS_DIR.is_dir():
        linux_extras = DEFAULT_LINUX_EXTRAS_DIR
    else:
        linux_extras = None
    if args.windows_extras_dir is not None:
        win_extras: Path | None = args.windows_extras_dir.resolve()
        if not win_extras.is_dir():
            raise FileNotFoundError(f"missing windows extras directory: {win_extras}")
    elif DEFAULT_WINDOWS_EXTRAS_DIR.is_dir():
        win_extras = DEFAULT_WINDOWS_EXTRAS_DIR
    else:
        win_extras = None

    if dist_dir.exists():
        shutil.rmtree(dist_dir)
    dist_dir.mkdir(parents=True)

    archives: list[Path] = []
    for platform, ext in PLATFORMS:
        if platform not in selected:
            continue
        if platform == "linux-amd64":
            extras = linux_extras
        elif platform == "windows-amd64":
            extras = win_extras
        else:
            extras = None
        files = list_files(bin_dir / platform, extras_dir=extras)
        prefix = f"meshvpn-{version}-{platform}"
        archive_path = dist_dir / f"{prefix}.{ext}"
        if ext == "tar.gz":
            write_tar_gz(archive_path, prefix, files, epoch)
        elif ext == "zip":
            write_zip(archive_path, prefix, files, epoch)
        else:
            raise ValueError(f"unsupported archive format: {ext}")
        archives.append(archive_path)

    archives.sort(key=lambda p: p.name)
    sums_lines = [f"{sha256_file(p)}  {p.name}\n" for p in archives]
    sums_path = dist_dir / "SHA256SUMS"
    sums_path.write_text("".join(sums_lines), encoding="utf-8")

    for p in archives:
        print(f"dist: {p.relative_to(dist_dir.parent) if dist_dir.parent in p.parents else p}")
    print(f"dist: {sums_path.relative_to(dist_dir.parent) if dist_dir.parent in sums_path.parents else sums_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
