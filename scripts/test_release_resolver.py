"""Exercise release validation with local bundles on each supported host OS."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch
import zipfile

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "skills/porting-parity/scripts"))
from resolve import MANIFEST, digest, install, latest_version, main, platform_name, verify_bundle


class ResolverFixtures(unittest.TestCase):
    version = "v0.1.0"

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.cache = self.root / "relative cache"
        self.downloads = self.root / "downloads"
        self.downloads.mkdir()

    def fixture(self, target, change=None, extra=None):
        windows = target.startswith("windows-")
        binary = "porting.exe" if windows else "porting"
        self.cache_binary = self.cache / self.version / target / binary
        self.archive = f"porting-{target}" + (".zip" if windows else ".tar.gz")
        members = {binary: b"fake-binary", "grammars/libtree-sitter-go": b"fake-grammar"}
        manifest = {
            "manifest_version": 1,
            "tool": "porting",
            "version": self.version,
            "platform": target,
            "files": {
                name: {"size": len(data), "sha256": hashlib.sha256(data).hexdigest()}
                for name, data in members.items()
            },
        }
        if change:
            change(manifest)
        members[MANIFEST] = json.dumps(manifest).encode()
        if extra:
            members.update(extra)
        name = self.archive
        archive = self.downloads / name
        if windows:
            with zipfile.ZipFile(archive, "w") as bundle:
                for path, data in members.items():
                    bundle.writestr(path, data)
        else:
            with tarfile.open(archive, "w:gz") as bundle:
                for path, data in members.items():
                    entry = tarfile.TarInfo(f"./{path}")
                    entry.size = len(data)
                    bundle.addfile(entry, io.BytesIO(data))
        (self.downloads / f"{name}.sha256").write_text(f"{digest(archive)}  {name}\n", encoding="ascii")

    def download(self, command, **options):
        self.assertEqual(command[:3], ["gh", "release", "download"])
        self.assertEqual(options["stdout"], sys.stderr)
        destination = Path(command[command.index("--dir") + 1])
        for path in self.downloads.iterdir():
            shutil.copyfile(path, destination / path.name)
        return subprocess.CompletedProcess(command, 0)

    def resolve(self, target):
        return install(self.version, "owner/repo", target, self.cache)

    def gh(self, releases):
        """Serve a release list for `gh api` and fixtures for `gh release download`."""

        def run(command, **options):
            if command[:2] == ["gh", "api"]:
                self.assertEqual(command[2], "repos/owner/repo/releases?per_page=100")
                return subprocess.CompletedProcess(command, 0, stdout=json.dumps(releases), stderr="")
            return self.download(command, **options)

        return run

    def release(self, tag, bundle=True, **flags):
        assets = []
        if bundle:
            assets = [{"name": self.archive}, {"name": f"{self.archive}.sha256"}]
        return {"tag_name": tag, "draft": False, "prerelease": False, "assets": assets, **flags}

    def test_selection_skips_releases_without_the_bundle(self):
        target = "linux-x86_64"
        self.fixture(target)
        releases = [
            self.release("skills-v0.9.0", bundle=False),
            self.release("v0.3.0", bundle=False, draft=True),
            self.release("v0.2.0", prerelease=True),
            self.release("v0.1.0"),
        ]
        with patch("resolve.subprocess.run", side_effect=self.gh(releases)):
            self.assertEqual(latest_version("owner/repo", target), "v0.1.0")

        releases[3] = self.release("v0.1.0", bundle=False)
        releases[3]["assets"] = [{"name": self.archive}]
        with patch("resolve.subprocess.run", side_effect=self.gh(releases)):
            with self.assertRaisesRegex(ValueError, "No published release"):
                latest_version("owner/repo", target)

        with patch("resolve.subprocess.run", side_effect=self.gh([])):
            with self.assertRaisesRegex(ValueError, "No published release"):
                latest_version("owner/repo", target)

    def test_main_resolves_through_gh_api(self):
        target = platform_name()
        self.fixture(target)
        releases = [self.release("skills-v0.9.0", bundle=False), self.release(self.version)]
        output = io.StringIO()
        with patch.dict(os.environ, {"PORTING_CACHE_DIR": str(self.cache), "PORTING_REPO": "owner/repo"}):
            os.environ.pop("PORTING_VERSION", None)
            with patch("resolve.subprocess.run", side_effect=self.gh(releases)):
                with redirect_stdout(output):
                    main()
        self.assertEqual(output.getvalue().splitlines(), [str(self.cache_binary.resolve())])

    def test_missing_then_verified_cache_reuse_and_repair(self):
        for target in ("linux-x86_64", "windows-x86_64"):
            with self.subTest(target=target), patch("resolve.subprocess.run", side_effect=self.download) as run:
                self.fixture(target)
                expected = self.cache_binary.resolve()
                self.assertEqual(self.resolve(target), expected)
                self.assertEqual(self.resolve(target), expected)
                self.assertEqual(run.call_count, 1)

                # Same size so the hash check must catch this change.
                expected.write_bytes(b"tame-binary")
                with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
                    verify_bundle(expected.parent, self.version, target)
                self.assertEqual(self.resolve(target).read_bytes(), b"fake-binary")
                unlisted = expected.parent / "unlisted.dll"
                unlisted.touch()
                self.assertEqual(self.resolve(target), expected)
                self.assertFalse(unlisted.exists())
                self.assertEqual(run.call_count, 3)

    def test_fresh_bad_manifest_is_never_published(self):
        for target in ("linux-x86_64", "windows-x86_64"):
            windows = target.startswith("windows-")
            binary = "porting.exe" if windows else "porting"
            for field, value, message in (
                ("manifest_version", True, "identity"),
                ("version", "v0.0.0", "identity"),
                ("platform", "darwin-aarch64", "identity"),
                ("files", {}, "exactly once"),
                ("files", {binary: {}, "grammars/libtree-sitter-go": {}}, "Size mismatch"),
                ("files", {
                    binary: {"size": 11, "sha256": "0" * 64},
                    "grammars/libtree-sitter-go": {
                        "size": 12, "sha256": hashlib.sha256(b"fake-grammar").hexdigest(),
                    },
                }, "SHA-256 mismatch"),
            ):
                with self.subTest(target=target, field=field, message=message):
                    self.fixture(target, lambda manifest: manifest.update({field: value}))
                    with patch("resolve.subprocess.run", side_effect=self.download):
                        with self.assertRaisesRegex(ValueError, message):
                            self.resolve(target)
                    self.assertFalse(self.cache_binary.parent.exists())

    def test_bad_outer_checksum_and_traversal_are_rejected(self):
        target = "linux-x86_64"
        self.fixture(target, extra={"../../escaped": b"bad"})
        with patch("resolve.subprocess.run", side_effect=self.download):
            with self.assertRaisesRegex(ValueError, "Invalid archive path"):
                self.resolve(target)
            self.assertFalse(self.cache_binary.parent.exists())
            self.assertFalse((self.cache_binary.parent.parent / "escaped").exists())

            checksum = next(self.downloads.glob("*.sha256"))
            checksum.write_text(f"{'0' * 64}  {checksum.name.removesuffix('.sha256')}\n")
            with self.assertRaisesRegex(ValueError, "Checksum mismatch"):
                self.resolve(target)

    def test_platform_wrapper_prints_one_absolute_path(self):
        target = platform_name()
        self.fixture(target)
        env = dict(os.environ, PORTING_VERSION=self.version, PORTING_CACHE_DIR=str(self.cache))
        scripts = Path(__file__).resolve().parents[1] / "skills/porting-parity/scripts"
        if sys.platform == "win32":
            with patch("resolve.subprocess.run", side_effect=self.download):
                self.resolve(target)
            command = ["pwsh", "-NoProfile", "-File", scripts / "resolve.ps1"]
        else:
            fake_bin = self.root / "bin"
            fake_bin.mkdir()
            fake_gh = fake_bin / "gh"
            fake_gh.write_text(
                '#!/bin/sh\n'
                'for arg do dest="$arg"; done\n'
                'cp "$FIXTURE_DIR"/* "$dest"\n'
                'echo "fixture downloaded"\n'
            )
            fake_gh.chmod(0o755)
            env["FIXTURE_DIR"] = str(self.downloads)
            env["PATH"] = os.pathsep.join([str(fake_bin), env["PATH"]])
            command = ["sh", scripts / "resolve.sh"]
        completed = subprocess.run(command, env=env, capture_output=True, text=True, check=True)
        self.assertEqual(completed.stdout.splitlines(), [str(self.cache_binary.resolve())])
        if sys.platform != "win32":
            self.assertIn("fixture downloaded", completed.stderr)

    def test_concurrent_installs_publish_one_complete_directory(self):
        target = "windows-x86_64" if sys.platform == "win32" else "linux-x86_64"
        self.fixture(target)
        with patch("resolve.subprocess.run", side_effect=self.download):
            with ThreadPoolExecutor(max_workers=4) as executor:
                binaries = list(executor.map(self.resolve, [target] * 4))
        self.assertEqual(binaries, [self.cache_binary.resolve()] * 4)
        self.assertEqual(verify_bundle(binaries[0].parent, self.version, target), binaries[0])


if __name__ == "__main__":
    unittest.main()
