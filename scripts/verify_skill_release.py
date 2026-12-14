"""Verify a published skill ref against the archives GitHub serves for it.

The skill is installed from a GitHub ref, and its resolver installs the
`porting` binary from GitHub release assets. This gate checks both archives:

  1. the source tarball and zipball at the ref contain exactly the committed
     `skills/<skill>/` files, byte for byte;
  2. the archived resolver tests pass from inside the extracted archive;
  3. the archived resolver installs the host release from GitHub and the
     installed binary reports the expected capabilities, when a release ships
     the host bundle.

Usage: python3 scripts/verify_skill_release.py [<ref>]

`<ref>` defaults to the latest release tag. Set `PORTING_REPO` to check another
repository and `PORTING_SKILL` to check another skill directory.
"""

from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import zipfile

ARCHIVES = (("tarball", ".tar.gz"), ("zipball", ".zip"))


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def gh_json(arguments):
    completed = subprocess.run(["gh", *arguments], check=True, capture_output=True, text=True)
    return json.loads(completed.stdout)


def latest_tag(repo):
    completed = subprocess.run(
        ["gh", "release", "view", "--repo", repo, "--json", "tagName", "--jq", ".tagName"],
        check=True, capture_output=True, text=True,
    )
    tag = completed.stdout.strip()
    require(tag, f"{repo} has no published release to verify.")
    return tag


def tree_blobs(repo, ref, prefix):
    tree = gh_json(["api", f"repos/{repo}/git/trees/{ref}?recursive=1"])
    require(not tree.get("truncated"), f"Git tree for {ref} is truncated; verify a narrower ref.")
    blobs = {
        entry["path"]: entry["sha"]
        for entry in tree.get("tree") or []
        if entry.get("type") == "blob" and entry["path"].startswith(prefix)
    }
    require(blobs, f"{ref} has no files under {prefix}.")
    return blobs


def blob_sha(path):
    data = path.read_bytes()
    header = f"blob {len(data)}\0".encode()
    return hashlib.sha1(header + data).hexdigest()


@contextmanager
def downloaded(repo, ref, kind, suffix):
    with tempfile.TemporaryDirectory(prefix=f"verify-{kind}-") as temporary:
        archive = Path(temporary) / f"archive{suffix}"
        with archive.open("wb") as stream:
            subprocess.run(["gh", "api", f"repos/{repo}/{kind}/{ref}"], check=True, stdout=stream)
        yield archive


def archive_root(extracted):
    roots = [path for path in extracted.iterdir() if path.is_dir()]
    require(len(roots) == 1, f"Archive has unexpected roots: {sorted(path.name for path in extracted.iterdir())}")
    return roots[0]


def safe_path(root, name):
    parts = [part for part in name.split("/") if part not in ("", ".")]
    require(parts and ".." not in parts and not name.startswith("/"), f"Unsafe archive path: {name}")
    return root.joinpath(*parts)


def extract_tree(archive, root):
    """Extract regular files and directories, skipping repository symlinks."""
    skipped = 0
    if archive.suffix == ".zip":
        with zipfile.ZipFile(archive) as bundle:
            for entry in bundle.infolist():
                path = safe_path(root, entry.filename)
                mode = stat.S_IFMT(entry.external_attr >> 16)
                if entry.is_dir():
                    path.mkdir(parents=True, exist_ok=True)
                elif mode == stat.S_IFLNK:
                    skipped += 1
                elif mode in (0, stat.S_IFREG):
                    path.parent.mkdir(parents=True, exist_ok=True)
                    with bundle.open(entry) as source, path.open("wb") as destination:
                        shutil.copyfileobj(source, destination)
                else:
                    require(False, f"Unsupported archive entry: {entry.filename}")
    else:
        with tarfile.open(archive, "r:gz") as bundle:
            for entry in bundle:
                path = safe_path(root, entry.name)
                if entry.isdir():
                    path.mkdir(parents=True, exist_ok=True)
                elif entry.issym() or entry.islnk():
                    skipped += 1
                elif entry.isreg():
                    path.parent.mkdir(parents=True, exist_ok=True)
                    with bundle.extractfile(entry) as source, path.open("wb") as destination:
                        shutil.copyfileobj(source, destination)
                else:
                    require(False, f"Unsupported archive entry: {entry.name}")
    return skipped


def verify_archive(repo, ref, kind, suffix, prefix, expected, destination):
    with downloaded(repo, ref, kind, suffix) as archive:
        destination.mkdir(parents=True)
        skipped = extract_tree(archive, destination)
        root = archive_root(destination)
        found = {path.relative_to(root).as_posix(): blob_sha(path) for path in root.rglob("*") if path.is_file()}
        found = {path: sha for path, sha in found.items() if path.startswith(prefix)}
        differences = sorted(
            path for path in set(expected) | set(found) if expected.get(path) != found.get(path)
        )
        require(not differences, f"{kind} contents differ from {ref}: {differences[:10]}")
        note = f" ({skipped} symlink(s) skipped)" if skipped else ""
        print(f"{kind}: {len(found)} files match {prefix}{note}")
        return root


def verify_resolver_tests(root):
    completed = subprocess.run(
        [sys.executable, root / "scripts/test_release_resolver.py"],
        cwd=root, capture_output=True, text=True, env=dict(os.environ, PYTHONDONTWRITEBYTECODE="1"),
    )
    require(
        completed.returncode == 0,
        f"Archived resolver tests failed:\n{completed.stdout}{completed.stderr}",
    )
    print("resolver: archived fixtures pass")


def verify_installed_binary(root, repo, skill):
    resolver = root / "skills" / skill / "scripts" / "resolve.py"
    with tempfile.TemporaryDirectory(prefix="verify-cache-") as cache:
        env = dict(os.environ, PORTING_CACHE_DIR=cache, PORTING_REPO=repo)
        env.pop("PORTING_VERSION", None)
        installed = subprocess.run([sys.executable, resolver], capture_output=True, text=True, env=env)
        if installed.returncode != 0:
            require(
                "No published release" in installed.stderr,
                f"Archived resolver failed:\n{installed.stderr}",
            )
            print(f"binary: skipped, {installed.stderr.strip()}")
            return
        binary = Path(installed.stdout.strip())
        require(binary.is_file(), f"Resolver did not install a binary: {installed.stdout!r}")
        reported = json.loads(subprocess.check_output([binary, "capabilities"]))
        result = reported.get("result") or {}
        expected = {
            "capability": "porting.cli-v1",
            "protocol_version": 1,
            "native_discovery": True,
            "typed_extraction": True,
            "sqlite": True,
        }
        for key, value in expected.items():
            require(result.get(key) == value, f"Unexpected {key} from {binary}: {result}")
        print(f"binary: {binary.name} from GitHub release assets reports {expected['capability']}")


def main():
    repo = os.environ.get("PORTING_REPO") or "dsisnero/porting"
    skill = os.environ.get("PORTING_SKILL") or "porting-parity"
    ref = sys.argv[1] if len(sys.argv) > 1 else latest_tag(repo)
    prefix = f"skills/{skill}/"
    expected = tree_blobs(repo, ref, prefix)
    require(f"{prefix}SKILL.md" in expected, f"{prefix}SKILL.md is missing from {ref}.")
    with tempfile.TemporaryDirectory(prefix="verify-skill-") as temporary:
        roots = [
            verify_archive(repo, ref, kind, suffix, prefix, expected, Path(temporary) / kind)
            for kind, suffix in ARCHIVES
        ]
        verify_resolver_tests(roots[0])
        verify_installed_binary(roots[-1], repo, skill)
    print(f"{ref}: skill archive verified for {repo}")


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        print(f"skill release check: {error}", file=sys.stderr)
        sys.exit(1)
