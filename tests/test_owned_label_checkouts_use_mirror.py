#!/usr/bin/env python3
"""Leo's checkout-429 order: a nightly makes 0 github.com git fetches.

A job on an owned runner label (the cmux-need-xl and cmux-need-secret-nightly Linux runners and the glaeda Macs) has the host's cmux mirror.
Each actions/checkout of this repo in such a job must come after a ./.github/actions/mirror-checkout step and be
gated on that step's `served` output, so the checkout from github.com runs only as the fallback. The job must also
bring the action from the mirror first and drop any borrowed .git at its end.

Jobs not converted yet are listed in PENDING with the reason, so each one is a named, known github.com fetch.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
LABEL = re.compile(r"cmux-need-(?:secret-nightly|xl)|glaeda-")
# Not converted yet: name each with its reason. An entry here is a known github.com fetch on an owned label.
PENDING = {
    "cmux-next-ios-kit.yml": "iOS workflow, held by the iOS merge pause",
    "first-user-journey-ios.yml": "iOS workflow, held by the iOS merge pause",
    "ios-app-review-readiness.yml": "iOS workflow, held by the iOS merge pause",
    "ios-asc-ops.yml": "iOS workflow, held by the iOS merge pause",
    "ios-reliability-matrix.yml": "iOS workflow, held by the iOS merge pause",
    "auto-resume-nightly-notarization.yml": "its own mirror pack and serve steps land in #67733",
    "nightly-next-tick.yml": "its own mirror steps land in #68012; convert to the action after",
    "nightly-sign.yml:admit": "a shadow job: its test allows only a pinned actions/checkout and main's admit tool",
    "cmux-tui-artifacts.yml:publish": "its steps are the &publish-steps anchor that publish-windows reuses",
    "cmux-tui-artifacts.yml:publish-tree": "its steps come from the &publish-steps anchor",
    "ios-asc-subscription-records.yml": "iOS workflow, held by the iOS merge pause",
    "ios-internal-nightly.yml": "iOS workflow, held by the iOS merge pause",
    "ios-internal-submit.yml": "iOS workflow, held by the iOS merge pause",
    "ios-review-gate.yml": "iOS workflow, held by the iOS merge pause",
    "nightly.yml:attest-nightly-remote-daemon": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:build-live-code-variant": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:build-nightly-app": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:build-nightly-deltas": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:build-nightly-ghostty-cli-helper": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:build-nightly-inputs": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:build-nightly-remote-daemon": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:build-sign-notarize-nightly": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:decide": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:find-nightly-next-recovery": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:generate-nightly-deltas": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:nightly-next-deltas": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:nightly-next-deltas-prebuild": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:nightly-next-hedge": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:nightly-next-pkg": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:nightly-next-prebuild": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:nightly-next-variant-from-r2": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:pick-nightly-build-runner": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:pick-nightly-next-signer": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:prepare-nightly-variant": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:prepare-nightly-variant-primary": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:publish-nightly": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:publish-nightly-next-github": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:recover-nightly-next-notarization": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:report-nightly-failure": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:report-nightly-fix-forward": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:republish-nightly-deltas": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:republish-nightly-next": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:resolve-nightly-ghostty-cli-helper": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:restore-historical-notes": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:retry-nightly-next": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:route-visual-gate-nightly": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:runner-preflight": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:prepare-live-code-variant": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:sign-live-code-variant": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:visual-gate-nightly-verdict": "not converted yet: a github.com fetch on an owned label",
    "nightly.yml:wake-nightly-next-tick": "not converted yet: a github.com fetch on an owned label",
}
ACTION = "./.github/actions/mirror-checkout"


_BASE_LOADER = getattr(yaml, "CBaseLoader", yaml.BaseLoader)


def main() -> int:
    action = ROOT / ".github/actions/mirror-checkout/action.yml"
    text = action.read_text(encoding="utf-8")
    for needle in ("cmux-ready", "glaeda-verified", "glaeda-repair-pending", "objects/info/alternates", "served=true", "extraheader"):
        assert needle in text, f"mirror-checkout action lost {needle!r}"
    failures = []
    for wf in sorted((ROOT / ".github/workflows").glob("*.yml")):
        if wf.name in PENDING:
            continue
        raw = wf.read_text(encoding="utf-8")
        if "\\" not in raw and (not LABEL.search(raw) or "actions/checkout@" not in raw):
            continue
        doc = yaml.load(raw, Loader=_BASE_LOADER)
        for name, job in (doc.get("jobs") or {}).items():
            if not isinstance(job, dict) or not LABEL.search(str(job.get("runs-on", ""))):
                continue
            steps = job.get("steps") or []
            # A checkout gated on a GitHub-hosted runner (a top-level `runner.environment != 'self-hosted'`) never runs on an owned label.
            hosted_only = lambda s: re.search(r"(^|&& )runner\.environment != 'self-hosted'( &&|$)", str(s.get("if", "")).strip())
            checkouts = [k for k, s in enumerate(steps) if str(s.get("uses", "")).startswith("actions/checkout@")
                         and not (s.get("with") or {}).get("repository") and not hosted_only(s)]
            if not checkouts:
                continue
            where = f"{wf.name}:{name}"
            if where in PENDING:
                continue
            inline = {s.get("id"): k for k, s in enumerate(steps) if s.get("id") and "cmux-git" in str(s.get("run", ""))}
            if all(any(re.search(rf"steps\.{re.escape(i)}\.outputs\.", str(steps[k].get("if", ""))) and j < k
                       for i, j in inline.items()) for k in checkouts):
                continue  # served by the job's own inline mirror steps, as in nightly.yml
            ids = {s.get("id"): k for k, s in enumerate(steps) if s.get("uses") == ACTION}
            boot = next((k for k, s in enumerate(steps) if s.get("id") == "mirror-action"), None)
            if boot is None:
                failures.append(f"{where}: no 'mirror-action' step brings the mirror-checkout action"); continue
            gated = set()
            for k in checkouts:
                gate = str(steps[k].get("if", ""))
                # A retry of an earlier gated checkout runs only when that checkout ran and failed, so never after a serve.
                if any(re.search(rf"steps\.{re.escape(str(steps[j].get('id')))}\.(outcome|conclusion) == 'failure'", gate)
                       for j in gated if steps[j].get("id")):
                    continue
                m = re.search(r"steps\.([A-Za-z0-9_-]+)\.outputs\.served != 'true'", gate)
                if not m or m.group(1) not in ids or not (boot < ids[m.group(1)] < k):
                    failures.append(f"{where}: step {k} ({steps[k].get('name', 'checkout')}) is not gated on an earlier mirror-checkout step")
                    continue
                # The mirror serves what the fallback would have checked out: same commit, path and sparse list.
                got, want = steps[ids[m.group(1)]].get("with") or {}, steps[k].get("with") or {}
                norm = lambda v: [x.strip().strip("/") for x in str(v or "").splitlines() if x.strip()]
                if (str(got.get("ref", "")) != str(want.get("ref", "")) or norm(got.get("path") or ".") != norm(want.get("path") or ".")
                        or norm(got.get("sparse")) != norm(want.get("sparse-checkout"))):
                    failures.append(f"{where}: step {k}'s mirror step serves other ref, path or sparse paths than the checkout")
                # A fallback that fetches history (fetch-depth 0) means later steps run git; a sparse serve without
                # keep-git leaves no .git (cmux-tui-tree-request.yml, job 142050009756: every request refused).
                # Non-cone patterns (a glob or a "!" exclude) cannot take keep-git's cone sparse-checkout; skip them.
                if (got.get("sparse") and str(want.get("fetch-depth", "1")) == "0"
                        and not any(c in str(got.get("sparse")) for c in "*?[!")
                        and str(got.get("keep-git", "")).lower() != "true"):
                    failures.append(f"{where}: step {k} keeps git history but its sparse mirror step has no keep-git: true")
                gated.add(k)
            if not any(s.get("name") == "Drop the mirror-borrowing git store" and "always()" in str(s.get("if", ""))
                       for s in steps) and (any(not (steps[k].get("with") or {}).get("sparse-checkout") for k in checkouts)
                                            or any(str((s.get("with") or {}).get("keep-git", "")).lower() == "true"
                                                   for s in steps if s.get("uses") == ACTION)):
                failures.append(f"{where}: no always() step drops the mirror-borrowing .git")
    for f in failures:
        print("FAIL:", f)
    if failures:
        return 1
    print("PASS: every checkout on an owned runner label is served from the host's git mirror first")
    return 0


if __name__ == "__main__":
    sys.exit(main())
