"""Check an extracted release from outside its checkout."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "skills/porting-parity/scripts"))
from resolve import extract_archive, verify_bundle


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def smoke(archive, version, platform):
    archive = archive.resolve()
    with tempfile.TemporaryDirectory() as temporary:
        root = Path(temporary)
        extracted = root / "bundle"
        extracted.mkdir()
        extract_archive(archive, extracted)
        binary = verify_bundle(extracted, version, platform)
        binary.chmod(0o755)
        env = os.environ.copy()
        env.pop("PORTING_GRAMMAR_DIR", None)
        env.pop("CHIASMUS_GRAMMAR_DIR", None)

        def run(command, *args):
            response = json.loads(subprocess.check_output([binary, command, *args], cwd=root, env=env))
            require(response.get("version") == 1 and response.get("command") == command, response)
            return response["result"]

        expected = {
            "capability": "porting.cli-v1",
            "protocol_version": 1,
            "native_discovery": True,
            "typed_extraction": True,
            "sqlite": True,
            "typed_reconcile": True,
            "process_backend": True,
            "process_verification": not platform.startswith("windows-"),
        }
        capabilities = run("capabilities")
        for key, value in expected.items():
            require(capabilities.get(key) == value, f"Unexpected {key}: {capabilities}")
        require({"baseline", "audit", "export", "reconcile"} <= set(capabilities["commands"]), capabilities)

        (root / "source").mkdir()
        (root / "source" / "main.go").write_text("package smoke\nfunc Add(a, b int) int { return a + b }\n")
        (root / "target").mkdir()
        (root / "target" / "other.cr").write_text("def other : Int32\n  0\nend\n")
        (root / "porting.json").write_text(json.dumps({
            "version": 1,
            "source_root": "source",
            "target_root": "target",
            "inventory": {"format": "sqlite", "path": "state/project"},
        }))
        baseline = root / "baseline.json"
        result = run("baseline", "--config", "porting.json", "--language", "go", "--out", str(baseline))
        require(result.get("rows") == 1 and baseline.is_file(), result)

        (root / "state").mkdir()
        (root / "init.json").write_text(json.dumps({"version": 1, "store": "project", "seed": baseline.name}))
        run("initialize", "--config", "porting.json", "--request", "init.json")
        audit = run("audit", "--config", "porting.json", "--language", "go")
        require(audit.get("ok") is True and audit.get("discovered") == 1, audit)
        (root / "rules.yml").write_text("version: 1\n")
        run("reconcile", "--typed", "--config", "porting.json", "--source-language", "go", "--rules", "rules.yml")
        worklist = run("worklist", "--config", "porting.json")
        require([unit["id"] for unit in worklist["units"]] == ["main.go::function::Add"], worklist)


if __name__ == "__main__":
    archive, version, platform = sys.argv[1:]
    smoke(Path(archive), version, platform)
