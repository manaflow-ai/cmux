#!/usr/bin/env python3
"""Fail on any runner label a cmux job can be sent to that no registered runner advertises.

A job queued on a label no runner carries waits up to 24 h and GitHub never says why. 2026-12-03/04: the GCP labels
(cmux-gcp-*-jit-x64) lost every runner when GCP CI went to zero (the machine channel's x86_64 build sat from 07:08Z),
and nightly trees went unpublished from 06:48Z because cmux#72659 routed the build legs to
cmux-owned-build-x64-64vcpu, which no runner carried. The checked-in live set (.github/live-runner-labels.txt) is a
promise; this reads what is registered.

Labels: every label a job can reach (tests/test_ci_label_has_provider.py every_label: runs-on, .github/runners.json,
runner constants of workflows and scripts/ci). Vendor labels (blacksmith-*, ubuntu-*, macos-*, windows-*, warp-*)
are served by their vendor and skipped. Runners: the org's and this repository's registered runners (any status),
read once with `gh api` and cached for CACHE_S in $XDG_CACHE_HOME/cmux-ci/runner-labels.json, or `--runners FILE`
(a JSON list of label lists, or the API's {"runners": [...]}).

  python3 scripts/ci/check_runs_on_served.py            # exit 1 naming each unserved label and where it is used
  python3 scripts/ci/check_runs_on_served.py --advisory # exit 0 when the runner list cannot be read (no token)
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
VENDOR = ("blacksmith-", "ubuntu-", "macos-", "windows-", "warp-")
CACHE_S = 600
CACHE = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "cmux-ci" / "runner-labels.json"
SOURCES = ("orgs/manaflow-ai/actions/runners", "repos/manaflow-ai/cmux/actions/runners")
# Labels used on purpose with no registered runner, each with why. Keep empty; a new entry needs its owner's word.
UNSERVED_OK: dict[str, str] = {}


def runner_label_sets(doc) -> list[set[str]]:
    runners = doc.get("runners", []) if isinstance(doc, dict) else doc
    out = []
    for r in runners or []:
        labels = r.get("labels", []) if isinstance(r, dict) else r
        out.append({(l.get("name") if isinstance(l, dict) else l) for l in labels or []})
    return out


def read_registered(clock=time.time) -> set[str] | None:
    """Every label a registered runner advertises (cached CACHE_S), or None when no read succeeds."""
    try:
        doc = json.loads(CACHE.read_text())
        if 0 <= clock() - float(doc["at"]) < CACHE_S:
            return set(doc["labels"])
    except (OSError, ValueError, KeyError, TypeError):
        pass
    labels: set[str] = set()
    read = 0
    for src in SOURCES:
        # The org list (2,000+ runners) takes about a minute; a source this token cannot read (the repository list
        # without admin) is skipped, and only no readable source at all means "not checked".
        try:
            done = subprocess.run(["gh", "api", "--paginate", f"{src}?per_page=100", "--jq", ".runners[].labels[].name"],
                                  capture_output=True, text=True, timeout=600)
        except (OSError, subprocess.TimeoutExpired):
            continue
        if done.returncode != 0:
            continue
        read += 1
        labels |= {l.strip() for l in done.stdout.splitlines() if l.strip()}
    if not read:
        return None
    try:
        CACHE.parent.mkdir(parents=True, exist_ok=True)
        CACHE.write_text(json.dumps({"at": clock(), "labels": sorted(labels)}))
    except OSError:
        pass
    return labels


def used_labels() -> dict[str, set[str]]:
    sys.path.insert(0, str(ROOT / "tests"))
    import test_ci_label_has_provider as providers  # noqa: E402
    return providers.every_label()


def unserved(used: dict[str, set[str]], registered: set[str]) -> dict[str, list[str]]:
    return {label: sorted(where) for label, where in sorted(used.items())
            if not label.startswith(VENDOR) and "${{" not in label and label not in registered
            and label not in UNSERVED_OK}


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--runners", help="a JSON file of runners instead of the API")
    ap.add_argument("--advisory", action="store_true", help="exit 0 when the runner list cannot be read")
    args = ap.parse_args(argv)
    if args.runners:
        registered = set().union(*runner_label_sets(json.loads(Path(args.runners).read_text())))
    else:
        registered = read_registered()
    if registered is None:
        print("check_runs_on_served: cannot read the registered runners (gh api); not checked", file=sys.stderr)
        return 0 if args.advisory else 2
    bad = unserved(used_labels(), registered)
    for label, where in bad.items():
        print(f"{label}: no registered runner advertises it; used by {', '.join(where[:4])}"
              + (f" and {len(where) - 4} more" if len(where) > 4 else ""))
    if bad:
        print("next: route the job to a label a runner carries (.github/live-runner-labels.txt), or register a runner "
              "with the label first", file=sys.stderr)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
