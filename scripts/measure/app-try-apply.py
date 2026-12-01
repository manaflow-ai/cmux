#!/usr/bin/env python3
"""app-try-apply: what `cmux app try dir:CHECKOUT` spends on its web layer in the apply phase of a repeat try of an
unchanged tree.

Leo: "Ok well we can't be letting important rfds like that take breaks unless I put in fleet wide pauses, esp when
this is stuff that materially improves the app". team-dev-build-swap's 22:01Z 2026-11-28 row (cmux8s, run
46182881121) was 19.3 s over its 5 s bound, 9.1 s of it the second try's apply of the published web bundles the
first try had just put into the same copy.

Times, in this process, ROUNDS times per arm, the arms alternated:
  before  what apply_web did on every run of a dir: source: tree_web_key(REPO) (web-bundle-key.py hashes every
          bundle input, then the manifest is asked for) and the bundles copied into a fresh overlay generation
          (web-overlay.sh install's cp -R), when the key is published; else the key alone (`installed: false`)
  after   hot-verify.py kept_web: the head's tree id against the reused copy's recorded apply (this change)
Nothing in REPO changes; the bundles land in a scratch cache. Prints one JSON document; with OUT, writes it too.

  python3 scripts/measure/app-try-apply.py [--repo DIR] [--rounds 5] [--out FILE]
  Anywhere: cmux-ci test -- python3 scripts/measure/app-try-apply.py
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import os
import platform
import shutil
import statistics
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ENGINE = HERE.parent / "cmux-next" / "hot-verify.py"


def load():
    spec = importlib.util.spec_from_file_location("hot_verify", ENGINE)
    module = importlib.util.module_from_spec(spec)
    sys.modules["hot_verify"] = module
    spec.loader.exec_module(module)
    return module


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--repo", default=str(HERE.parents[1]))
    parser.add_argument("--rounds", type=int, default=5)
    parser.add_argument("--out")
    args = parser.parse_args()
    repo = Path(args.repo).resolve()
    hv = load()
    head = hv.git(repo, "rev-parse", "HEAD")
    with tempfile.TemporaryDirectory(prefix="app-try-apply-") as scratch:
        os.environ["CMUX_HOT_VERIFY_CACHE"] = str(Path(scratch) / "cache")
        key = hv.tree_web_key(repo)
        bundles = None
        if key:
            try:
                bundles = hv.fetch_bundles(key)  # once, as the first try did: both arms are the repeat try
            except hv.LookError as error:
                print(f"no bundles: {error}", file=sys.stderr)
        tree = hv.git(repo, "rev-parse", "HEAD^{tree}")
        kept = {"how": "published bundles", "key": key or "", "tree": tree}

        def before() -> float:
            began = time.monotonic()
            hv.tree_web_key(repo)
            if bundles is not None:
                gen = Path(tempfile.mkdtemp(dir=scratch, prefix="gen-"))
                shutil.copytree(bundles, gen / "bundles", symlinks=True)
            took = (time.monotonic() - began) * 1000
            return round(took, 1)

        def after() -> float:
            began = time.monotonic()
            _, same = hv.kept_web(repo, {"head": head}, kept)
            assert same is kept
            return round((time.monotonic() - began) * 1000, 1)

        samples: dict[str, list[float]] = {"before": [], "after": []}
        for _ in range(args.rounds):
            samples["before"].append(before())
            samples["after"].append(after())
    report = {"schema": 1, "repo": str(repo), "host": platform.node(), "os": platform.platform(),
              "rounds": args.rounds, "key": key, "installed": bundles is not None, "samples_ms": samples,
              "p50_ms": {arm: statistics.median(v) for arm, v in samples.items()}}
    text = json.dumps(report)
    out = args.out or (os.environ.get("FAST_CHECKS_OUT") and str(Path(os.environ["FAST_CHECKS_OUT"]) / "report.json"))
    if out:
        Path(out).parent.mkdir(parents=True, exist_ok=True)
        Path(out).write_text(text + "\n")
    print(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
