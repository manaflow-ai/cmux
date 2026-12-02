#!/usr/bin/env python3
"""Measure full web-lint tree creation on the same commit with serial and CI checkout workers.

Run: cmux-ci run --class light --measurement --label measure --script scripts/measure/web-lint-tree.py --ref SHA
Requires all commit objects locally, so results measure materialization without downloading blobs.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
from statistics import median
import sys
import tempfile
import time
from unittest.mock import patch

REPO = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO / "scripts"))
import web_lint_prepush as lint


def main() -> None:
    sha = lint.git(REPO, "rev-parse", "HEAD").strip()
    missing = lint.missing_objects(REPO, sha)
    if missing:
        raise SystemExit(f"{sha} lacks {missing} Git objects. Use a checkout with all blobs available.")

    # The full tree needs creation even when the current checkout happens to match this commit. Use the
    # repository's common Git directory so tree_of() takes its normal detached checkout path.
    git_dir = Path(lint.git(REPO, "rev-parse", "--path-format=absolute", "--git-common-dir").strip())
    timings: dict[str, list[float]] = {"serial": [], "ci": []}
    config = {"GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "checkout.workers",
              "GIT_CONFIG_VALUE_0": "1", "GITHUB_ACTIONS": "false"}
    with tempfile.TemporaryDirectory(prefix="web-lint-tree-measure-") as scratch:
        with patch.object(tempfile, "tempdir", scratch), patch.dict(os.environ, config):
            for mode in ("serial", "ci", "ci", "serial"):
                os.environ["CI"] = "true" if mode == "ci" else "false"
                started = time.monotonic()
                with lint.tree_of(git_dir, sha, []) as tree:
                    elapsed = round(time.monotonic() - started, 3)
                    timings[mode].append(elapsed)
                    if lint.git(tree, "rev-parse", "HEAD").strip() != sha:
                        raise SystemExit(f"{mode}: lint tree did not check out {sha}")
                    print(f"{mode}: {elapsed:.3f} s", file=sys.stderr, flush=True)
    print(json.dumps({"sha": sha, "cores": lint.usable_cores(), "seconds": timings,
                      "medians": {mode: median(samples) for mode, samples in timings.items()}}, indent=2))


if __name__ == "__main__":
    main()
