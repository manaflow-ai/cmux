#!/usr/bin/env python3
"""Every scheduled workflow on cmux main reads cmux-infra's scripts/ci at ci-stable (RFD 0284 step 2, main twin).

interim-coord-2, 2026-12-09: "Also add a check that fails when any scheduled workflow lacks the ci-stable read, so the
20th one can't be missed. That's RFD 0284's class." GitHub runs a schedule only from main's copy of a workflow, so a
scheduled workflow whose jobs read scripts/ci but never lay the ci-stable overlay runs a stale copy: "Human gate
detector / live" was red on main for 53 h (2026-12-07..09) on a human_gate_detector.py that cmux-infra#2374 had
already fixed, because main's job read feat-cmux-next's unsynced copy.

A scheduled workflow (an `on: schedule` trigger) whose jobs name scripts/ci (outside the top-level BASH_ENV
api_call_log line every workflow carries) must call .github/workflows/ci-infra-overlay.yml as its ci-infra-overlay job
and have at least one "Lay ci-stable scripts/ci (RFD 0284)" step, or sit in EXCLUDED with a reason. An entry that is
wired, unscheduled, reads no scripts/ci or is gone fails too, so the list only shrinks. The writer is cmux-infra
cmux/artifact_overlay_steps.py (`artifact_overlay_steps.py CMUX_ROOT NAME.yml`). Design: RFD 0284, cmuxterm-hq
docs/design/cmux-ci-live-infra-ref.md.
"""
from __future__ import annotations

import re
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OVERLAY_CALL = re.compile(r"^\s+uses:\s*\./\.github/workflows/ci-infra-overlay\.yml\s*$", re.M)
LAY = "Lay ci-stable scripts/ci (RFD 0284)"
ON_KEY = re.compile(r"^(?:on|\"on\"|'on'|true):\s*$")
SCHEDULE_KEY = re.compile(r"^[ \t]+schedule:")
JOBS = re.compile(r"^jobs:\s*$", re.M)

NOT_YET = ("main twin pass 2 (RFD 0284 step 2): scheduled on main and reads scripts/ci, not yet wired; "
           "cmux-infra cmux/artifact_overlay_steps.py writes it")
NIGHTLY = ("RFD 0284 step 2 exempt (artifact_overlay_steps.py EXEMPT: release signing reads the in-tree copy "
           "it ships with)")

MAIN_AHEAD = ("main's scripts/ci for this workflow is ahead of ci-stable, so the overlay breaks it "
              "(unwired after #78539)")

# name -> reason. Only shrinks: a wired, unscheduled, non-reading or deleted entry fails.
EXCLUDED: dict[str, str] = {
    "nightly.yml": NIGHTLY,
    # main's own copies of these scripts are ahead of ci-stable (feat-cmux-next's): the overlay mixed the two and
    # broke both on their first scheduled run after #78539 (2026-12-10: queue_janitor.py "cannot import name
    # LANE_LABEL from pr_runner_pool", run 48456492241; nightly_next_feed_watch.py "unrecognized arguments: --train",
    # run 48455939213). Wire them again once ci-stable carries main's versions.
    "ci-queue-janitor.yml": MAIN_AHEAD,
    "nightly-next-feed-watch.yml": MAIN_AHEAD,
}
PENDING = """
base-red-fix-approve billing-nightly ci-cla-quota-rerun ci-cloud-overflow-probe ci-hosted-backlog-rescue ci-hosted-light-rescue
ci-main-full-suite ci-queue-janitor-watchdog ci-repo-variables ci-stale-run-janitor ci-token-budget-sampler
cloud-chat-proof-nightly-dispatch cloud-journey-prod cloud-vm-image-full-bake
cloud-vm-image-roll-tick-dispatch cmux-next-chromium-currency
cmux-next-chromium-staleness cmux-next-dev-daily-dispatch cmux-next-ios-kit
cmux-next-ios-verify-auto cmux-next-pair-e2e-reconnect-nightly cmux-next-perf-cron-dispatch
cmux-next-post-merge-dispatch cmux-next-resource-budget-dispatch cmux-next-tip-swift-suite-dispatch
cu-driver-eval-dispatch debug-labs-keys-dispatch executor-journey-nightly-dispatch
first-user-journey-ios first-user-journey-web-dispatch indexnow ios-appstore-upload ios-reliability-matrix
iroh-v2-production-drift machine-join-e2e main-regression-bisect merge-freeze nightly-next-canary
nightly-next-health nightly-next-rollback-drill nightly-next-tick pr-labels pr-media-privacy screen-stream-eval-dispatch
stable-next storage-maintenance 
"""
for _n in PENDING.split():
    EXCLUDED.setdefault(_n + ".yml", NOT_YET)


def scheduled(text: str) -> bool:
    # Line scan, not one regex: a nested lazy pattern backtracked without bound on a workflow with no schedule
    # (the fast-guards job hit its 10 min cap on it).
    in_on = False
    for line in text.splitlines():
        if ON_KEY.match(line):
            in_on = True
        elif in_on and line.strip() and not line[0].isspace() and not line.startswith("#"):
            in_on = False
        elif in_on and SCHEDULE_KEY.match(line):
            return True
    return False


def reads_scripts_ci(text: str) -> bool:
    m = JOBS.search(text)
    body = text[m.end():] if m else ""
    return any("scripts/ci" in line for line in body.splitlines() if not line.lstrip().startswith("#"))


def wired(text: str) -> bool:
    return bool(OVERLAY_CALL.search(text)) and f"name: {LAY}" in text


def findings(wf_dir: Path, excluded: dict[str, str]) -> list[str]:
    out = []
    names = set()
    for p in sorted(wf_dir.glob("*.y*ml")):
        names.add(p.name)
        t = p.read_text()
        sched, reads, ok = scheduled(t), reads_scripts_ci(t), wired(t)
        if p.name in excluded:
            if not excluded[p.name].strip():
                out.append(f"{p.name}: EXCLUDED entry has no reason")
            if ok:
                out.append(f"{p.name}: now reads ci-stable; drop it from EXCLUDED")
            elif not sched or not reads:
                out.append(f"{p.name}: no longer a scheduled scripts/ci reader; drop it from EXCLUDED")
            continue
        if sched and reads and not ok:
            out.append(f"{p.name}: scheduled and reads scripts/ci but has no ci-stable read (no ci-infra-overlay job "
                       f"calling ./.github/workflows/ci-infra-overlay.yml, or no '{LAY}' step). Run cmux-infra "
                       f"`cmux/artifact_overlay_steps.py CMUX_ROOT {p.name}`, or add it to EXCLUDED with a reason")
    for n in sorted(set(excluded) - names):
        out.append(f"{n}: in EXCLUDED but not in .github/workflows; drop it")
    return out


WIRED_WF = """on:
  schedule:
    - cron: "1 1 * * *"
jobs:
  ci-infra-overlay:
    uses: ./.github/workflows/ci-infra-overlay.yml
  a:
    needs: ci-infra-overlay
    steps:
      - uses: actions/checkout@x
      - name: Lay ci-stable scripts/ci (RFD 0284)
        uses: actions/download-artifact@y
      - run: python3 scripts/ci/x.py
"""
BARE_WF = """name: x
env:
  BASH_ENV: 'scripts/ci/api_call_log/env.sh'
on:
  workflow_dispatch:
  # nightly
  schedule:
    - cron: "1 1 * * *"
jobs:
  a:
    steps:
      - uses: actions/checkout@x
      - run: python3 scripts/ci/x.py
"""
QUIET_WF = BARE_WF.replace("python3 scripts/ci/x.py", "echo hi")
DISPATCH_WF = BARE_WF.replace("  schedule:\n    - cron: \"1 1 * * *\"\n", "")


def self_test() -> None:
    with tempfile.TemporaryDirectory() as d:
        wf = Path(d)
        (wf / "wired.yml").write_text(WIRED_WF)
        (wf / "quiet.yml").write_text(QUIET_WF)
        (wf / "dispatch.yml").write_text(DISPATCH_WF)
        assert findings(wf, {}) == [], findings(wf, {})
        (wf / "bare.yml").write_text(BARE_WF)
        f = findings(wf, {})
        assert len(f) == 1 and f[0].startswith("bare.yml: scheduled and reads scripts/ci"), f
        assert findings(wf, {"bare.yml": "reason"}) == []
        assert findings(wf, {"bare.yml": " "}) == ["bare.yml: EXCLUDED entry has no reason"]
        assert findings(wf, {"bare.yml": "r", "wired.yml": "r"}) == ["wired.yml: now reads ci-stable; drop it from EXCLUDED"]
        assert findings(wf, {"bare.yml": "r", "quiet.yml": "r"})[0].startswith("quiet.yml: no longer")
        assert findings(wf, {"bare.yml": "r", "gone.yml": "r"}) == ["gone.yml: in EXCLUDED but not in .github/workflows; drop it"]


def main() -> int:
    self_test()
    wf = ROOT / ".github" / "workflows"
    f = findings(wf, EXCLUDED)
    hg = (wf / "human-gate-detector.yml").read_text()
    if not wired(hg):
        f.append("human-gate-detector.yml: must lay ci-stable over detector/scripts/ci (53 h red, 2026-12-07..09)")
    elif "path: detector/scripts/ci" not in hg:
        f.append("human-gate-detector.yml: the lay step must cover detector/scripts/ci, the copy the detector runs")
    # The detector imports its scripts/ci neighbours (pr_author, job_deadline since #78511, ...). A file-by-file sparse
    # list missed job_deadline and run 48489353836 died on ModuleNotFoundError, so the checkout takes the whole folder.
    det = re.search(r"path: detector\n(?:\s+#.*\n)*\s+sparse-checkout: \|\n((?:\s{12}\S.*\n)+)", hg)
    if not det or [x.strip() for x in det.group(1).splitlines()] != ["scripts/ci/"]:
        f.append("human-gate-detector.yml: the detector checkout must sparse-check out all of scripts/ci/ (its imports "
                 "live there; a per-file list missed job_deadline.py, run 48489353836)")
    if f:
        print("\n".join(f))
        return 1
    n = sum(1 for p in wf.glob("*.y*ml") if scheduled(p.read_text()))
    print(f"ok: {n} scheduled workflows; {n - len(EXCLUDED)} read ci-stable or read no scripts/ci, {len(EXCLUDED)} excluded")
    return 0


if __name__ == "__main__":
    sys.exit(main())
