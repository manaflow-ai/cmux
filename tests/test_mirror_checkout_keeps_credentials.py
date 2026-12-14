#!/usr/bin/env python3
"""A mirror-served checkout keeps the credential its github.com fallback would have kept.

./.github/actions/mirror-checkout serves a .git with an `origin` remote and no credential. A job whose fallback
actions/checkout sets `persist-credentials: true` pushes or fetches with it later, so its mirror-checkout step must
set `persist-credentials: "true"` and the same `token`. 2026-11-30: app FFI re-pin runs failed from 04:52Z with
"fatal: could not read Username for 'https://github.com'" at publish-app-ffi-repin.sh's first git push once
#68568 served their checkout from the host mirror, and the app FFI pin stopped moving.
"""
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
ACTION = "./.github/actions/mirror-checkout"


def truthy(v):
    return v is True or str(v).strip().lower() == "true"


def problems():
    out = []
    for wf in sorted((ROOT / ".github/workflows").glob("*.y*ml")):
        doc = yaml.safe_load(wf.read_text()) or {}
        for job_name, job in (doc.get("jobs") or {}).items():
            steps = (job or {}).get("steps") or []
            by_id = {s.get("id"): s for s in steps if isinstance(s, dict) and s.get("id")}
            for step in steps:
                if not isinstance(step, dict) or not str(step.get("uses", "")).startswith("actions/checkout@"):
                    continue
                w = step.get("with") or {}
                if not truthy(w.get("persist-credentials")) or w.get("repository"):
                    continue
                cond = str(step.get("if", ""))
                if "outputs.served" not in cond:
                    continue
                mirror_id = cond.split("steps.", 1)[1].split(".outputs", 1)[0]
                m = by_id.get(mirror_id)
                if not m or m.get("uses") != ACTION:
                    continue
                mw = m.get("with") or {}
                where = f"{wf.name}:{job_name}:{mirror_id}"
                if not truthy(mw.get("persist-credentials")):
                    out.append(f"{where}: its fallback checkout persists credentials; set persist-credentials: true")
                elif mw.get("token") != w.get("token"):
                    out.append(f"{where}: token {mw.get('token')!r} differs from its fallback's {w.get('token')!r}")
    return out


def main():
    p = problems()
    for line in p:
        print(line)
    if p:
        return 1
    print("every mirror-served checkout keeps its fallback's credential")
    return 0


if __name__ == "__main__":
    sys.exit(main())
