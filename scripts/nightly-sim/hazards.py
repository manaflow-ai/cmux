#!/usr/bin/env python3
"""nightly-sim hazards: host-environment breaks the job graph cannot show, found in the text NIGHTLY runs.

Each rule is a class that failed a real NIGHTLY (docs/handbook pages in cmuxterm-hq name these as their detector).
The text read is every `run:` block of the workflow and every repo script a step starts (one level deep).

- cms-default-keychain: `security cms -D` with no `-k KEYCHAIN` and no keychain-free fallback. It fails with "A
  default keychain could not be found" for a signer user that has none (a LaunchDaemon or a fresh service user):
  a signer Mac NIGHTLY on 2026-12-10 07:42Z stopped at [105] "Embed channel provisioning profile".
- git-net-unbounded: a `git fetch`, `git clone`, `git ls-remote` or `git pull` with no time bound of its own (timeout,
  bounded, alarm, http.lowSpeedLimit, scripts/ci/timeout.sh) in a step with no `timeout-minutes`. A stalled read then
  holds the job to its whole job timeout (2026-12-10: an ls-remote hang on a signer Mac; nightly-next 48429980608: a promisor
  fetch stall). net-retry.sh and git_fetch_retry.py count as bounds (each try has a time limit).
"""
from __future__ import annotations

import re
from pathlib import Path

import sim

CMS = re.compile(r"\bsecurity\s+cms\s+-D\b[^\n]*")
GIT_NET = re.compile(r"\bgit\b(?:\s+-[Cc]\s+\S+)*(?:\s+-c\s+\S+)*\s+(fetch|clone|ls-remote|pull)\b[^\n]*")
BOUND = re.compile(r"\b(timeout|gtimeout|bounded|alarm|lowSpeedLimit|timeout\.sh|deadline|run_bounded|with_deadline|net-retry|git_fetch_retry)\b")


def _texts(wf: dict, root: Path):
    """(job, step name, timeout-minutes or None, origin, text) for every run block and the scripts it starts."""
    seen_scripts: dict[str, str] = {}
    for job_name, job in (wf.get("jobs") or {}).items():
        if not isinstance(job, dict):
            continue
        for i, step in enumerate(job.get("steps") or []):
            if not isinstance(step, dict) or not isinstance(step.get("run"), str):
                continue
            run = step["run"]
            name = step.get("name") or str(i)
            tmo = step.get("timeout-minutes")
            yield job_name, name, tmo, "run", run
            for path, _code, _guarded in sim.scripts_invoked(run):
                rel = sim.repo_path(path)
                if not rel or not (root / rel).is_file():
                    continue
                if rel not in seen_scripts:
                    try:
                        seen_scripts[rel] = (root / rel).read_text(errors="replace")
                    except OSError:
                        continue
                yield job_name, name, tmo, rel, seen_scripts[rel]
    # Signing scripts the steps reach through a variable or another script: the cms rule reads them all.
    for pattern in ("scripts/ci/nightly-steps/*.sh", "scripts/ci/nightly-next-*.sh", "scripts/ci/release-signer/*.sh"):
        for f in sorted(root.glob(pattern)):
            rel = str(f.relative_to(root))
            if rel not in seen_scripts:
                seen_scripts[rel] = f.read_text(errors="replace")
                yield "(scripts)", rel, 0, rel, seen_scripts[rel]


def _in_comment(text: str, start: int) -> bool:
    line_start = text.rfind("\n", 0, start) + 1
    return "#" in text[line_start:start]


def _line_bounded(text: str, start: int) -> bool:
    line_start = text.rfind("\n", 0, start) + 1
    line_end = text.find("\n", start)
    line = text[line_start: line_end if line_end >= 0 else len(text)]
    prev = text[max(0, line_start - 200): line_start]
    return bool(BOUND.search(line)) or prev.rstrip().endswith("\\") and bool(BOUND.search(prev))


def hazards(wf: dict, root: Path) -> list[dict]:
    out: list[dict] = []
    keyed: set[tuple] = set()
    for job, step, tmo, origin, text in _texts(wf, root):
        for m in CMS.finditer(text):
            if _in_comment(text, m.start()):
                continue
            line = m.group(0)
            if re.search(r"\s-k\s", line):
                continue
            tail = text[m.end(): m.end() + 300]
            if re.search(r"openssl\s+(smime|cms)\b", line + tail):
                continue
            key = ("cms-default-keychain", origin, line.strip())
            if key in keyed:
                continue
            keyed.add(key)
            out.append({"rule": "cms-default-keychain", "job": job,
                        "message": f"{origin}: `{line.strip()[:90]}` (step {step!r}) needs a default keychain; pass "
                                   "-k KEYCHAIN or fall back to `openssl smime -verify -noverify -inform der`"})
        if tmo is None:
            for m in GIT_NET.finditer(text):
                if _in_comment(text, m.start()) or _line_bounded(text, m.start()):
                    continue
                key = ("git-net-unbounded", origin, m.group(0).strip())
                if key in keyed:
                    continue
                keyed.add(key)
                out.append({"rule": "git-net-unbounded", "job": job,
                            "message": f"{origin}: `{m.group(0).strip()[:90]}` (step {step!r}, no timeout-minutes) "
                                       "has no time bound: a stalled read holds the job to its job timeout"})
    return out


if __name__ == "__main__":
    import json, sys
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else sim.DEFAULT_WORKFLOW.parents[2]
    wf = sim.load_yaml(root / ".github/workflows/nightly.yml")
    print(json.dumps(hazards(wf, root), indent=1))
