"""Install and verify a bundled Porting release using the Python standard library."""

import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import zipfile
from contextlib import contextmanager

MANIFEST = "porting-manifest.json"
PLATFORMS = {"darwin-aarch64", "darwin-x86_64", "linux-x86_64", "windows-x86_64"}
SHA256 = re.compile(r"[0-9a-fA-F]{64}")
WINDOWS_DEVICE = re.compile(r"(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\..*)?", re.IGNORECASE)


def platform_name():
    system = platform.system()
    machine = platform.machine().lower()
    if system == "Darwin" and machine == "arm64":
        return "darwin-aarch64"
    if machine in ("x86_64", "amd64"):
        candidate = f"{system.lower()}-x86_64"
        if candidate in PLATFORMS:
            return candidate
    raise ValueError(f"Unsupported platform: {system} {machine}")


def digest(path):
    checksum = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            checksum.update(chunk)
    return checksum.hexdigest()


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"Duplicate manifest key: {key}")
        result[key] = value
    return result


def regular_files(root):
    files = {}

    def visit(path):
        info = path.lstat()
        reparse = getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT
        if reparse or (path == root and not stat.S_ISDIR(info.st_mode)):
            raise ValueError(f"Unexpected bundle entry: {path}")
        if stat.S_ISREG(info.st_mode):
            files[path.relative_to(root).as_posix()] = path
        elif stat.S_ISDIR(info.st_mode):
            for child in path.iterdir():
                visit(child)
        else:
            raise ValueError(f"Unexpected bundle entry: {path}")

    visit(root)
    return files


def verify_bundle(root, version, target):
    files = regular_files(root)
    manifest = files.pop(MANIFEST, None)
    if manifest is None:
        raise ValueError(f"Bundle is missing {MANIFEST}.")
    records = json.loads(manifest.read_text(encoding="utf-8"), object_pairs_hook=unique_object)
    if (
        not isinstance(records, dict)
        or type(records.get("manifest_version")) is not int
        or records["manifest_version"] != 1
        or records.get("tool") != "porting"
        or records.get("version") != version
        or records.get("platform") != target
    ):
        raise ValueError(f"Invalid manifest identity for {version} on {target}.")
    entries = records.get("files")
    binary_name = "porting.exe" if target.startswith("windows-") else "porting"
    if not isinstance(entries, dict) or binary_name not in files or entries.keys() != files.keys():
        raise ValueError("Manifest must list the executable and every bundled file exactly once.")
    for name, path in files.items():
        entry = entries[name]
        if not isinstance(entry, dict):
            raise ValueError(f"Invalid manifest entry for {name}.")
        size = entry.get("size")
        checksum = entry.get("sha256")
        if type(size) is not int or size != path.stat().st_size:
            raise ValueError(f"Size mismatch for {name}.")
        if not isinstance(checksum, str) or not SHA256.fullmatch(checksum) or digest(path) != checksum.lower():
            raise ValueError(f"SHA-256 mismatch for {name}.")
    return files[binary_name]


def extract_archive(archive, root):
    seen = set()

    def place(name, is_dir, open_file):
        if name.startswith("./"):
            name = name[2:]
        if is_dir and name in ("", "."):
            return
        parts = name.rstrip("/").split("/")
        if any(not re.fullmatch(r"[A-Za-z0-9_.-]+", part) or part.endswith(".") for part in parts):
            raise ValueError(f"Invalid archive path: {name}")
        if any(WINDOWS_DEVICE.fullmatch(part) for part in parts):
            raise ValueError(f"Invalid archive path: {name}")
        path = root.joinpath(*parts)
        key = name.rstrip("/").lower()
        if key in seen:
            raise ValueError(f"Duplicate archive entry: {name}")
        seen.add(key)
        if is_dir:
            path.mkdir(parents=True, exist_ok=True)
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            with open_file() as source, path.open("xb") as destination:
                shutil.copyfileobj(source, destination)

    if archive.suffix == ".zip":
        with zipfile.ZipFile(archive) as bundle:
            for entry in bundle.infolist():
                mode = stat.S_IFMT(entry.external_attr >> 16)
                if mode not in (0, stat.S_IFREG, stat.S_IFDIR):
                    raise ValueError(f"Unsupported archive entry: {entry.filename}")
                place(entry.filename, entry.is_dir(), lambda: bundle.open(entry))
    else:
        with tarfile.open(archive, "r:gz") as bundle:
            for entry in bundle:
                if not (entry.isdir() or entry.isreg()):
                    raise ValueError(f"Unsupported archive entry: {entry.name}")
                place(entry.name, entry.isdir(), lambda: bundle.extractfile(entry))


@contextmanager
def cache_lock(path):
    with path.open("a+b") as lock:
        if os.name == "nt":
            import msvcrt

            # Windows permits locking beyond EOF. LK_LOCK retries for up to ten seconds.
            lock.seek(0)
            msvcrt.locking(lock.fileno(), msvcrt.LK_LOCK, 1)
        else:
            import fcntl

            fcntl.flock(lock, fcntl.LOCK_EX)
        yield


def release_assets(repo):
    """Yield (tag, asset names) for published releases, newest first."""
    completed = subprocess.run(
        ["gh", "api", f"repos/{repo}/releases?per_page=100"],
        check=True, stdout=subprocess.PIPE, text=True,
    )
    releases = json.loads(completed.stdout)
    if not isinstance(releases, list):
        raise ValueError(f"Unexpected release list for {repo}.")
    for release in releases:
        if not isinstance(release, dict) or release.get("draft") or release.get("prerelease"):
            continue
        yield release.get("tag_name"), {asset.get("name") for asset in release.get("assets") or []}


def latest_version(repo, target):
    """Return the newest release that ships this platform's verified bundle.

    A repository can publish other releases (for example the skill archive)
    between binary releases, so the newest release is not necessarily the one
    that carries porting. Pick the newest release that has both the archive and
    its checksum.
    """
    suffix = ".zip" if target.startswith("windows-") else ".tar.gz"
    archive = f"porting-{target}{suffix}"
    checked = []
    for tag, assets in release_assets(repo):
        if not isinstance(tag, str) or not tag:
            continue
        if archive in assets and f"{archive}.sha256" in assets:
            return tag
        checked.append(tag)
    detail = f" Checked: {', '.join(checked)}." if checked else ""
    raise ValueError(f"No published release of {repo} ships {archive} and {archive}.sha256.{detail}")


def install(version, repo, target, cache_root):
    if (
        not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.+-]*", version)
        or version.endswith(".")
        or (os.name == "nt" and WINDOWS_DEVICE.fullmatch(version))
    ):
        raise ValueError(f"Invalid release version: {version!r}")
    parent = cache_root.resolve() / version
    parent.mkdir(parents=True, exist_ok=True)
    dest = parent / target
    # Verify outside the lock so an empty cache can be populated without holding
    # a platform lock during downloads. Recheck once the publish lock is held.
    try:
        binary = verify_bundle(dest, version, target)
        if os.name == "nt" or os.access(binary, os.X_OK):
            return binary
    except (OSError, ValueError):
        pass

    suffix = ".zip" if target.startswith("windows-") else ".tar.gz"
    archive_name = f"porting-{target}{suffix}"
    with tempfile.TemporaryDirectory(prefix=f".{target}-", dir=parent) as temporary:
        staging = Path(temporary)
        archive = staging / archive_name
        subprocess.run(
            ["gh", "release", "download", version, "--repo", repo, "--pattern", archive_name,
             "--pattern", f"{archive_name}.sha256", "--dir", temporary],
            check=True, stdout=sys.stderr,
        )
        checksum = (staging / f"{archive_name}.sha256").read_text(encoding="ascii").split()
        if (
            len(checksum) != 2
            or not SHA256.fullmatch(checksum[0])
            or checksum[1].lstrip("*") != archive_name
            or digest(archive) != checksum[0].lower()
        ):
            raise ValueError(f"Checksum mismatch for {archive_name}.")
        extracted = staging / "bundle"
        extracted.mkdir()
        extract_archive(archive, extracted)
        binary = verify_bundle(extracted, version, target)
        binary.chmod(0o755)
        with cache_lock(parent / f".{target}.lock"):
            try:
                cached = verify_bundle(dest, version, target)
                if os.name == "nt" or os.access(cached, os.X_OK):
                    return cached
            except (OSError, ValueError):
                pass

            if os.path.lexists(dest):
                dest.rename(staging / "invalid-cache")
            extracted.rename(dest)
        return dest / binary.name


def main():
    repo = os.environ.get("PORTING_REPO") or "dsisnero/porting"
    target = platform_name()
    version = os.environ.get("PORTING_VERSION") or latest_version(repo, target)
    cache_base = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache")
    cache_root = Path(os.environ.get("PORTING_CACHE_DIR") or cache_base / "porting")
    print(install(version, repo, target, cache_root))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, EOFError, tarfile.TarError, zipfile.BadZipFile, subprocess.CalledProcessError) as error:
        print(f"porting resolver: {error}", file=sys.stderr)
        sys.exit(1)
