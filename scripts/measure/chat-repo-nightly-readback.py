#!/usr/bin/env python3
"""Run `cmux chat --on cloud --name NAME --repo REPO --prompt 'pwd; git log -1' -w --json` on a NIGHTLY side copy.

Leo, 2026-11-29 (ask-f40b8e6da3): "autocloud needs to be able to be at least as good if not better than lane
start. i think we prev had cloud cli commands, but now we need to have stuff better for autocloud."

chat-repo-nightly-readback.sh makes the copy, signs it in and launches it; this waits for the copy's access token,
reads back `--dry-run` (the route), then runs the real command once with the copy's own bundled `cmux` (its
environment from chat-move-nightly-readback.py's cli_of) and checks:
  name   the answer names the chat NAME (cmux#67401)
  clone  the turn's text holds a path ending in the repo's name and a `commit <sha>` line (cmux#67301)

Prints CRR PASS/FAIL lines and `CHAT_REPO_READBACK {json}` (the raw answer is in raw.json); exit 0 both passed,
1 a product failure, 3 rig.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import plistlib
import re
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("chat_move_readback", HERE / "chat-move-nightly-readback.py")
cmr = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cmr)

RUN_TIMEOUT_S = 1200


def run(cli: str, env: dict, words: list, timeout: float) -> tuple[int, str, str]:
    try:
        done = subprocess.run([cli, *words], env=env, capture_output=True, text=True, timeout=timeout)
        return done.returncode, done.stdout, done.stderr
    except subprocess.TimeoutExpired as exc:
        return 124, exc.stdout or "", f"timed out after {timeout} s"


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", required=True)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--name", required=True)
    parser.add_argument("--dmg", default="")
    parser.add_argument("--out", required=True)
    parser.add_argument("--control-socket", default="")
    args = parser.parse_args()
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    app = Path(args.app)
    receipt: dict = {"dmg": args.dmg, "repo": args.repo, "name": args.name}
    try:
        with open(app / "Contents" / "Info.plist", "rb") as handle:
            info = plistlib.load(handle)
        receipt.update(build=info.get("CFBundleVersion"), commit=info.get("CMUXCommit"))
        print(f"CRR app build {receipt['build']} commit {receipt['commit']}")
        cli, env = cmr.cli_of(app, args.control_socket)
        signed, note = cmr.wait_signed_in(out)
        receipt["signed_in"] = {"ok": signed, "note": note}
        if not signed:
            print(f"CRR FAIL sign-in: {note}")
            return finish(receipt, out, 3 if note.startswith("no token-store-path") else 1)
        print(f"CRR sign-in: {note}")
        repo_name = args.repo.split("@", 1)[0].rsplit("/", 1)[-1]
        words = ["chat", "--on", "cloud", "--name", args.name, "--repo", args.repo,
                 "--prompt", "pwd; git log -1", "-w", "--json"]
        code, dry, dry_err = run(cli, env, [*words, "--dry-run"], 60)
        receipt["dry_run"] = {"exit": code, "stdout": dry[-4000:], "stderr": dry_err[-2000:]}
        print(f"CRR dry-run exit {code}: {(dry or dry_err).strip()[:600]}")
        t0 = time.monotonic()
        code, text, err = run(cli, env, words, RUN_TIMEOUT_S)
        receipt["run"] = {"exit": code, "ms": round((time.monotonic() - t0) * 1000), "stderr": err[-4000:]}
        (out / "raw.json").write_text(text)
        print(f"CRR run exit {code} in {receipt['run']['ms']} ms")
        print("CRR raw answer:")
        print(text[-20000:])
        if err.strip():
            print(f"CRR stderr: {err.strip()[-2000:]}")
        named = args.name in text
        clone = bool(re.search(r"/" + re.escape(repo_name) + r"\b", text)) and bool(re.search(r"commit [0-9a-f]{7,40}", text))
        receipt["checks"] = {"name": named, "clone": clone}
        print(f"CRR {'PASS' if named else 'FAIL'} name: {args.name} {'in' if named else 'not in'} the answer")
        print(f"CRR {'PASS' if clone else 'FAIL'} clone: pwd under {repo_name} and a git log commit line "
              f"{'in' if clone else 'not in'} the answer")
        return finish(receipt, out, 0 if (code == 0 and named and clone) else 1)
    except cmr.Rig as rig:
        print(f"CRR FAIL rig: {rig}")
        return finish(receipt, out, 3)


def finish(receipt: dict, out: Path, code: int) -> int:
    receipt["exit"] = code
    (out / "result.json").write_text(json.dumps(receipt, indent=2))
    print("CHAT_REPO_READBACK " + json.dumps(receipt))
    return code


if __name__ == "__main__":
    sys.exit(main())
