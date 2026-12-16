#!/usr/bin/env python3
"""Run one cmux-guards check step; a red that is red on the base too is base red: named, not this commit's.

2026-12-11: cmux feat-cmux-next's nightly.yml went without one live-ref step at 03:11Z (cmux 8f81bf70d) until cmux#80097
(04:05Z). The step `live_ref_steps.py --check cmux/.github/workflows/*.yml` judges cmux's tree, not this repository's,
so it was red on every main commit alike, the guard shards failed, and advance-ci-stable never ran: ci-stable sat at
bae0bde0 (03:08Z) while cmux-infra#4945's allowlist bump (cd689ba8d, 03:24Z) waited and every cmux PR's linux job failed
owned-mac-no-sudo. run_guards.py already excuses a guard file red on the base; a step outside it had no such rule.

  base_red_step.py --infra infra/cmux --base base/cmux -- CMD ARG...

Runs CMD. Green: exit 0. Red: runs CMD again with every argument that starts with --infra rewritten to start with
--base (the base's copy of this repository's cmux/: HEAD^1 on a push, the pull request's base on a pull request). Red
there too: a ::warning:: naming it base red, exit 0. Green there, or no base copy: exit 1, this commit broke it.
"""
from __future__ import annotations

import argparse
import subprocess
import sys
from pathlib import Path


def rewrite(cmd: list[str], infra: str, base: str) -> list[str]:
    return [base + a[len(infra):] if a.startswith(infra) else a for a in cmd]


def main(argv: list[str] | None = None, run=subprocess.call) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--infra", required=True, help="this commit's cmux/ as CMD names it")
    ap.add_argument("--base", required=True, help="the base's cmux/ folder")
    ap.add_argument("cmd", nargs=argparse.REMAINDER)
    a = ap.parse_args(argv)
    cmd = a.cmd[1:] if a.cmd[:1] == ["--"] else a.cmd
    if not cmd:
        ap.error("no command")
    if run(cmd) == 0:
        return 0
    if not Path(a.base).is_dir():
        print(f"::error::{' '.join(cmd)} failed and there is no base copy at {a.base} to judge it against")
        return 1
    on_base = rewrite(cmd, a.infra, a.base)
    print(f"base rerun: {' '.join(on_base)}", flush=True)
    if run(on_base) == 0:
        print(f"::error::{' '.join(cmd)} is red here and green on the base: this commit broke it")
        return 1
    print(f"::warning::base red (red on the base too, so not this commit's; it holds nothing): {' '.join(cmd)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
