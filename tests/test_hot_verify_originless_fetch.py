#!/usr/bin/env python3
"""hot-verify fetches from the public repository when the checkout has no origin (a fleet step's source).

Step 1ffb1b8f (2026-11-29) died in `hot-verify plan` with "'origin' does not appear to be a git repository".
"""
import importlib.util
import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
# tests/script_module.py, loaded by path: one module object per script file across test files.
_script_module_spec = importlib.util.spec_from_file_location(
    "_script_module", __import__("pathlib").Path(__file__).resolve().parents[1] / "tests" / "script_module.py")
_script_module = importlib.util.module_from_spec(_script_module_spec)
_script_module_spec.loader.exec_module(_script_module)
git_fixture_env = _script_module.load(ROOT / "tests" / "git_fixture_env.py", "git_fixture_env")


def run(*args: str, cwd: Path) -> str:
    return subprocess.run(args, cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


def main() -> int:
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        run("git", "init", "-q", "-b", "feat-cmux-next", "up", cwd=t)
        run("git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "a",
            cwd=t / "up")
        git_fixture_env.clone_repo("up", "up.git", "--bare", cwd=t)
        run("git", "clone", "-q", "up.git", "src", cwd=t)
        run("git", "remote", "remove", "origin", cwd=t / "src")
        os.environ["CMUX_MEASURE_FETCH_URL"] = str(t / "up.git")
        hv = sys.modules.get('hot_verify')  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)
        if hv is None:
            spec = importlib.util.spec_from_file_location('hot_verify', ROOT / "scripts/cmux-next/hot-verify.py")
            hv = importlib.util.module_from_spec(spec)
            sys.modules['hot_verify'] = hv
            spec.loader.exec_module(hv)
        src = t / "src"
        assert hv.upstream(src) == str(t / "up.git"), hv.upstream(src)
        assert hv.base_tip(src) == run("git", "rev-parse", "HEAD", cwd=t / "up")
        run("git", "remote", "add", "origin", str(t / "up.git"), cwd=src)
        assert hv.upstream(src) == "origin"
    print("ok")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
