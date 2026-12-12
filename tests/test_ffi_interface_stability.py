import json
import subprocess
import sys
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/check-ffi-interface-stability.py"


def run(*args: object) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(SCRIPT), *(str(arg) for arg in args)],
        text=True,
        capture_output=True,
        check=False,
    )


def test_internal_change_keeps_public_snapshot_stable(tmp_path: Path) -> None:
    header = tmp_path / "stable.h"
    implementation = tmp_path / "internal.rs"
    snapshot = tmp_path / "abi.json"
    header.write_text("int cmux_value(void);\n")
    implementation.write_text("fn internal() -> i32 { 1 }\n")

    assert run("--snapshot", snapshot, "--write", header).returncode == 0
    implementation.write_text("fn internal() -> i32 { 2 }\n")
    result = run("--snapshot", snapshot, header)

    assert result.returncode == 0
    assert "stable FFI interface: 1 headers" in result.stdout


def test_public_change_requires_explicit_snapshot_update(tmp_path: Path) -> None:
    header = tmp_path / "stable.h"
    snapshot = tmp_path / "abi.json"
    header.write_text("int cmux_value(void);\n")
    assert run("--snapshot", snapshot, "--write", header).returncode == 0

    header.write_text("long cmux_value(void);\n")
    result = run("--snapshot", snapshot, header)

    assert result.returncode == 1
    assert "FFI interface changed" in result.stdout
    recorded = json.loads(snapshot.read_text())
    assert recorded["header_bytes"] == len("int cmux_value(void);\n")
