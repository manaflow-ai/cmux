#!/usr/bin/env python3
"""hot-verify fetches the app's commit into a stale clone instead of dying "shares no history".

2026-12-02: the NIGHTLY auto-updated to a commit the checkout had not fetched yet, and `cmux app try` failed in a
second with "shares no history" until a hand-run `git fetch`. plan() now fetches it (bounded), shallow clones
included, and says the exact command when the fetch cannot reach it.
"""
import importlib.util
import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def run(*args: str, cwd: Path) -> str:
    return subprocess.run(args, cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


def commit(repo: Path, msg: str) -> str:
    run("git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", msg, cwd=repo)
    return run("git", "rev-parse", "HEAD", cwd=repo)


def main() -> int:
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        # No network: the public-repository fallback points at a path that does not exist.
        os.environ["CMUX_PUBLIC_REPO_URL"] = str(t / "nowhere.git")
        run("git", "init", "-q", "-b", "feat-cmux-next", "up", cwd=t)
        for i in range(5):
            commit(t / "up", f"a{i}")
        run("git", "clone", "-q", "--bare", "up", "up.git", cwd=t)
        run("git", "clone", "-q", "up.git", "src", cwd=t)
        run("git", "clone", "-q", "--depth=1", f"file://{t / 'up.git'}", "shallow", cwd=t)
        head = commit(t / "src", "the change")
        # The NIGHTLY moves on: a commit the clones never fetched.
        app = commit(t / "up", "nightly")
        run("git", "push", "-q", str(t / "up.git"), "feat-cmux-next", cwd=t / "up")

        spec = importlib.util.spec_from_file_location("hot_verify", ROOT / "scripts/cmux-next/hot-verify.py")
        hv = importlib.util.module_from_spec(spec)
        sys.modules["hot_verify"] = hv
        spec.loader.exec_module(hv)

        src = t / "src"
        assert not hv.has_commit(src, app)
        assert hv.fetch_history(src, app)
        assert hv.has_commit(src, app)
        assert hv.SHA.fullmatch(run("git", "merge-base", app, head, cwd=src))

        shallow = t / "shallow"
        sh_head = commit(shallow, "the change")
        assert hv.fetch_history(shallow, app)
        assert hv.SHA.fullmatch(run("git", "merge-base", app, sh_head, cwd=shallow))

        # A commit no remote has: False, so plan() raises with the command to run.
        assert not hv.fetch_history(src, "f" * 40)
    print("ok")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
