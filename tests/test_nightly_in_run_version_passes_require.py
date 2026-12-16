#!/usr/bin/env python3
"""A client set built in the run, named by the build commit's own tree key, passes "Require the cmux-tui client
build-nightly-app bundled" (prepare-require-cmux-tui-client.sh, nightly step [85]).

Leo, 2026-12-10: "ok in these cases i hope you're just building off the latest", and on the in-run build: "this
should just incrementally rebuild and be able to have a warm thing". The in-run client (app-bundle-cmux-tui-client.sh
in_run_client, or the one-Mac nightly's local build) is keyed by the tree hash of its inputs
(scripts/ci/cmux_tui_tree_key.py --version v2), and its cmux-tui.version must carry that key and the resolver's
client commit. On 2026-12-10 a one-Mac run built the client, wrote no version file and failed [85] with "the unsigned
app has no bundled cmux-tui client"; this pins the file [85] accepts.

Runs the real prepare-require-cmux-tui-client.sh and require-app-cmux-tui-tree.sh against this checkout's HEAD.
Run: python3 tests/test_nightly_in_run_version_passes_require.py (a few seconds; needs bash, git, python3).
"""

from __future__ import annotations

import os
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
STEPS = ROOT / "scripts/ci/nightly-steps"
PREPARE = STEPS / "prepare-require-cmux-tui-client.sh"
REQUIRE = STEPS / "require-app-cmux-tui-tree.sh"
BUNDLE = STEPS / "app-bundle-cmux-tui-client.sh"
OTHER_KEY = "c" * 40
OTHER_COMMIT = "d" * 40


def head() -> str:
    return subprocess.check_output(["git", "-C", str(ROOT), "rev-parse", "HEAD"], text=True).strip()


def tree_key(rev: str) -> str:
    return subprocess.check_output(
        ["python3", str(ROOT / "scripts/ci/cmux_tui_tree_key.py"), "--version", "v2", rev], text=True, cwd=ROOT, stdin=subprocess.DEVNULL
    ).strip()


def run_step(version: str | None, client_commit: str) -> subprocess.CompletedProcess[str]:
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        bin_dir = work / "build-universal/Build/Products/Release/cmux.app/Contents/Resources/bin"
        bin_dir.mkdir(parents=True)
        if version is not None:
            (bin_dir / "cmux-tui.version").write_text(version)
        # The step calls the check by a path relative to the checkout; point it at this checkout's real one with
        # the app's absolute path, so its git reads and tree keys are this checkout's.
        stub = work / "scripts/ci/nightly-steps/require-app-cmux-tui-tree.sh"
        stub.parent.mkdir(parents=True)
        stub.write_text('#!/usr/bin/env bash\nexec bash %s "$PWD/$1" "${2:-HEAD}"\n' % REQUIRE)
        env = {**os.environ, "CMUX_TUI_CLIENT_COMMIT": client_commit, "NIGHTLY_TREE_MATCH": "on"}
        return subprocess.run(["bash", str(PREPARE)], cwd=work, env=env, text=True, capture_output=True, timeout=120)


def test_own_tree_key_passes() -> None:
    commit, key = head(), tree_key("HEAD")
    r = run_step(f"commit={commit}\nkey={key}\nsource=local-build\n", commit)
    assert r.returncode == 0, r.stdout + r.stderr
    assert "own (v2)" in r.stdout, r.stdout


def test_missing_version_fails() -> None:
    r = run_step(None, head())
    assert r.returncode != 0
    assert "has no bundled cmux-tui client" in r.stderr, r.stderr


def test_other_tree_key_fails() -> None:
    commit = head()
    r = run_step(f"commit={commit}\nkey={OTHER_KEY}\n", commit)
    assert r.returncode != 0
    assert "is not app" in r.stderr, r.stderr


def test_other_client_commit_fails() -> None:
    commit, key = head(), tree_key("HEAD")
    r = run_step(f"commit={OTHER_COMMIT}\nkey={key}\n", commit)
    assert r.returncode != 0
    assert "bundled cmux-tui is not" in r.stderr, r.stderr


def test_in_run_writes_the_tip_and_its_key() -> None:
    text = BUNDLE.read_text()
    assert 'write-cmux-tui-version.sh "$app" "$cmux_tui_commit" "$client_key"' in text
    assert "in_run_client()" in text


if __name__ == "__main__":
    for name, fn in list(globals().items()):
        if name.startswith("test_") and callable(fn):
            fn()
            print("ok", name)
