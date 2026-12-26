#!/usr/bin/env python3
"""Write chatmux-relay's manifest for one commit, from the files its prefix publishes.

cmux-tui-artifacts.yml's publish job runs it as `machine_manifest.py assets/chatmux-relay`. Every name, size and
SHA-256 is read from that one directory, cmux-tui's included: the directory is what goes up under
chatmux-relay/<commit>/, and cmux-tui/<commit>/ can hold another build of the same commit.

Environment: GITHUB_SHA, GITHUB_SERVER_URL, GITHUB_REPOSITORY, GITHUB_RUN_ID; MANIFEST_FILENAME (manifest.json);
CMUX_TUI_DARWIN_X86_64 adds the Intel Mac target; CMUX_TUI_DARWIN_ONLY, when set, leaves Linux out.
"""
from __future__ import annotations

import hashlib
import json
import os
import sys
from collections.abc import Mapping
from pathlib import Path
from typing import Any


def targets(env: Mapping[str, str]) -> list[str]:
    names = ["aarch64-apple-darwin"]
    if env.get("CMUX_TUI_DARWIN_X86_64"):
        names.append("x86_64-apple-darwin")
    if "CMUX_TUI_DARWIN_ONLY" not in env:
        names += ["x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl"]
    return names


def build(directory: Path, env: Mapping[str, str]) -> dict[str, Any]:
    commit, run_id = env.get("GITHUB_SHA", ""), env.get("GITHUB_RUN_ID", "")
    if not commit or not run_id:
        raise SystemExit("source commit and workflow run are required")
    repository = f"{env['GITHUB_SERVER_URL'].rstrip('/')}/{env['GITHUB_REPOSITORY']}"
    if not repository.startswith("https://github.com/"):
        raise SystemExit("machine manifest requires a GitHub source repository")

    def record(name: str) -> dict[str, Any]:
        path = directory / name
        if not path.is_file():
            raise SystemExit(f"missing machine artifact: {path}")
        return {
            "name": name,
            "url": f"https://files.cmux.com/chatmux-relay/{commit}/{name}",
            "sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
            "size": path.stat().st_size,
        }

    return {
        "schemaVersion": 1,
        "sourceRepository": repository,
        "sourceCommit": commit,
        "version": f"0.0.0-r2.sha-{commit}",
        "workflowRunUrl": f"{repository}/actions/runs/{run_id}",
        "releaseUrl": f"{repository}/releases/tag/chatmux-relay-r2-{commit}",
        "artifacts": {
            target: {kind: record(f"{kind}-{target}") for kind in ("chatmux-relay", "cmux-tui")} for target in targets(env)
        },
    }


def main(argv: list[str]) -> int:
    if len(argv) != 1:
        print("usage: machine_manifest.py DIRECTORY", file=sys.stderr)
        return 2
    directory = Path(argv[0])
    text = json.dumps(build(directory, os.environ), indent=2)
    (directory / (os.environ.get("MANIFEST_FILENAME") or "manifest.json")).write_text(text + "\n", encoding="utf-8")
    print(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
