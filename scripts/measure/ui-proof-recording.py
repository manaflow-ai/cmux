#!/usr/bin/env python3
"""A gesture's frames in a cmux/ui-proof look (scripts/measure/ui-proof-look.sh record=SCRIPT).

A look's before/after shots are still screens, so a change that only shows while a gesture runs (cmux#78469: a tab
drag that is torn off and brought back plays a wrong animation) looked "the same" and got no record. With record=,
ui-proof-look.sh builds the NIGHTLY's commit and the head with CMUX_BENCH_HOOKS (the debug.* control surface, never
shipped) and runs the PR's own recording script against each copy through `debug.mouse`. The script writes
DIR/<case>/frame-NNN.png (from its last held leg through the release and the landing) and DIR/<case>/report.json.

  inert BEFORE_DIR AFTER_DIR          the largest pixel difference between same-named PNGs: the bench build of the
                                      NIGHTLY's commit against the NIGHTLY itself, at the same screen. Prints JSON
                                      {pairs, max_ratio, inert}; exit 0 inert, 1 not, 2 nothing to compare.
  merge --look DIR --before REC --after REC --pr N --head SHA --repo OWNER/NAME [--inert JSON]
                                      per case both recordings have: three frames into the look's before/ and after/
                                      (drag-CASE-hold: the first recorded frame, the pointer still held;
                                      drag-CASE-landing: the frame after the release that differs most from the last;
                                      drag-CASE-rest: the last), one receipt step per case (and one for the inert
                                      check), then proof-record.md again from the look's folder.

A case's after-step passes when it has frames, no recorder error and the tab order it started with. The before side
is not judged: it is the base the change moves from.
"""
from __future__ import annotations

import argparse
import json
import re
import shutil
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
CI = HERE.parent / "ci"
CASE = re.compile(r"[a-z0-9][a-z0-9_]{0,31}")
# Two copies of one build at one screen differ by a caret or a clock: up to this share of pixels is "the same".
INERT_RATIO = 0.002
FRAMES = ("hold", "landing", "rest")


def ci_module(name: str):
    if str(CI) not in sys.path:
        sys.path.insert(0, str(CI))
    return __import__(name)


def ratio(a: Path, b: Path) -> float | None:
    return ci_module("ui_proof_verdict").diff_ratio(a.read_bytes(), b.read_bytes())


def inert(before: Path, after: Path) -> dict:
    pairs = {}
    for shot in sorted(after.glob("*.png")):
        twin = before / shot.name
        if twin.is_file():
            pairs[shot.name] = ratio(twin, shot)
    known = [r for r in pairs.values() if r is not None]
    worst = max(known) if known else None
    return {"pairs": pairs, "max_ratio": worst,
            "inert": bool(pairs) and len(known) == len(pairs) and worst <= INERT_RATIO}


def frames(case_dir: Path) -> list[Path]:
    return sorted(p for p in case_dir.glob("frame-*.png") if p.is_file() and not p.is_symlink())


def release_index(case_dir: Path, count: int) -> int:
    """The first frame after the release, from report.json's path: the recording starts at the entry marked
    "recording" and the release is the "up" (or the Escape) entry; frames are spread evenly over the recording."""
    try:
        path = json.loads((case_dir / "report.json").read_text()).get("path") or []
    except (OSError, ValueError):
        return 0
    start = next((p.get("at_s") for p in path if isinstance(p, dict) and p.get("recording")), None)
    up = next((p for p in path if isinstance(p, dict) and "up" in p), None)
    if start is None or up is None or not up.get("recording_ms"):
        return 0
    escape = next((p.get("at_s") for p in path if isinstance(p, dict) and p.get("key") == "escape"), None)
    released = (escape if escape is not None else up["at_s"]) - start
    share = max(0.0, min(1.0, released * 1000 / float(up["recording_ms"])))
    return min(count - 1, int(share * count))


def pick(case_dir: Path) -> dict[str, Path]:
    """hold, landing and rest frames of one recorded case (an empty dict with no frames)."""
    shots = frames(case_dir)
    if not shots:
        return {}
    rest = shots[-1]
    after = shots[release_index(case_dir, len(shots)):-1] or [rest]
    scored = [(r if (r := ratio(s, rest)) is not None else -1.0, -i, s) for i, s in enumerate(after)]
    landing = max(scored)[2]
    return {"hold": shots[0], "landing": landing, "rest": rest}


def judged(case_dir: Path) -> tuple[bool, str]:
    """Whether the after copy's case ran clean: frames, no recorder error, the tab order kept."""
    if not frames(case_dir):
        return False, "no frames recorded"
    try:
        report = json.loads((case_dir / "report.json").read_text())
    except (OSError, ValueError) as error:
        return False, f"no report.json: {error}"
    inner = report.get("report") or {}
    if isinstance(inner, dict) and inner.get("error"):
        return False, f"recorder: {str(inner['error'])[:160]}"
    if report.get("order_before") != report.get("order_after"):
        return False, f"tab order changed: {report.get('order_before')} -> {report.get('order_after')}"
    return True, ""


def merge(look: Path, before: Path, after: Path, *, pr: int, head: str, repo: str, inert_result: dict | None = None,
          pushed_at: float | None = None) -> dict:
    receipt_path = look / "receipt.json"
    receipt = json.loads(receipt_path.read_text()) if receipt_path.is_file() else {"errors": []}
    steps = [s for s in (receipt.get("steps") or []) if not str((s or {}).get("name", "")).startswith("drag ")]
    cases = sorted(d.name for d in after.iterdir() if d.is_dir() and CASE.fullmatch(d.name)) if after.is_dir() else []
    if not cases:
        steps.append({"name": "drag recording", "ok": False,
                      "error": "the recording script left no case folder in the head's copy"})
    for case in cases:
        ok, why = judged(after / case)
        steps.append({"name": f"drag {case}", "ok": ok, **({"error": why} if why else {})})
        for side, rec in (("before", before / case), ("after", after / case)):
            for kind, src in pick(rec).items():
                (look / side).mkdir(parents=True, exist_ok=True)
                shutil.copyfile(src, look / side / f"drag-{case}-{kind}.png")
    if inert_result is not None and inert_result.get("pairs") == {} and "error" not in inert_result:
        # NIGHTLY's own copy took no shot to compare (its settings writer never connected, as in cmux#78469's look):
        # the check did not run, which the receipt says, and is no verdict on the bench build.
        receipt["recording_note"] = "bench hooks inert: not checked, NIGHTLY's copy gave no shot to compare"
    elif inert_result is not None:
        ok = bool(inert_result.get("inert"))
        steps.append({"name": "drag bench hooks inert", "ok": ok,
                      **({} if ok else {"error": f"NIGHTLY and its commit's bench build differ by up to "
                                                 f"{inert_result.get('max_ratio')} of pixels at the same screen"})})
    receipt["steps"] = steps
    receipt["recording"] = {"cases": cases, "inert": inert_result}
    receipt_path.write_text(json.dumps(receipt, indent=1) + "\n")
    verdict = ci_module("ui_proof_verdict")
    record = verdict.build_record(look, repo=repo, pr=pr, head=head, pushed_at=pushed_at)
    render = ci_module("proof_record").render
    (look / "proof-record.md").write_text(render(record, verdict.summary(record)))
    return record


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="command", required=True)
    i = sub.add_parser("inert")
    i.add_argument("before", type=Path)
    i.add_argument("after", type=Path)
    m = sub.add_parser("merge")
    m.add_argument("--look", type=Path, required=True)
    m.add_argument("--before", type=Path, required=True)
    m.add_argument("--after", type=Path, required=True)
    m.add_argument("--pr", type=int, required=True)
    m.add_argument("--head", required=True)
    m.add_argument("--repo", default="manaflow-ai/cmux")
    m.add_argument("--inert", type=Path, help="the inert command's JSON")
    m.add_argument("--pushed-at", type=float)
    a = p.parse_args(argv)
    if a.command == "inert":
        result = inert(a.before, a.after)
        print(json.dumps(result))
        return 2 if not result["pairs"] else 0 if result["inert"] else 1
    inert_result = None
    if a.inert is not None:
        try:
            inert_result = json.loads(a.inert.read_text())
        except (OSError, ValueError) as error:
            inert_result = {"inert": False, "max_ratio": None, "error": str(error)[:200]}
    record = merge(a.look, a.before, a.after, pr=a.pr, head=a.head, repo=a.repo, inert_result=inert_result,
                   pushed_at=a.pushed_at)
    v = record.get("visual") or {}
    print(f"recording: proof record {record['verdict']}: {v.get('screens')} screens, {v.get('changed')} changed")
    return 0 if record["verdict"] == "pass" else 1


if __name__ == "__main__":
    sys.exit(main())
