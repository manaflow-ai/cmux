#!/usr/bin/env python3
"""Into feat-cmux-next, a label a workflow does not read never re-runs its CI.

`pull_request` with `labeled`/`unlabeled` in its types starts a run for every
label added or removed. For ci.yml that meant a `risk:*` swap queued a second
full CI run at the same head (cmux#29618: run 41241282080 waited over an hour
behind the first and held the webview gate). A workflow that does real work and
reacts to labels lists the labels it reads in GUARDED; every job a label event
could start then skips any other label event, and its concurrency group puts that event in
a group of its own, so it neither waits behind, replaces nor cancels a real run.

A workflow that is cheap and reads labels on purpose (a policy check, the risk
tier, a tour that is labeled-only) goes in REACTS with the reason. Every
label-triggered workflow must be in exactly one; a stale entry fails.

Run: python3 tests/test_ci_label_events_skip_full_ci.py
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"

# Workflows that run CI, with the labels they react to.
GUARDED: dict[str, tuple[str, ...]] = {
    # ready-to-land: a ready head into feat-cmux-next runs the cheap tier until it is handed off to land
    # (scripts/ci/head_tier.py land rule), so adding the label runs the full tier at the same head.
    "ci.yml": ("full-ci", "dev-build", "ready-to-land"),
    "cmux-vm.yml": ("cmux-vm-breaking-change-ok", "full-ci", "ready-to-land"),
    # Cheap one-step checks, but each label event still queued a runner on a saturated pool: bots set
    # and clear risk, hold and landing labels on hundreds of open pull requests.
    "merge-freeze.yml": ("freeze-ok",),
    # Its capture step reads the media-tour labels and its perf section step the perf labels
    # (tests/test_pr_body_checks.py pins which step runs on which label).
    "pr-body-checks.yml": ("media-tour", "media-tour-mac", "perf", "performance"),
    # Calls ci.yml for a docs-only pull request that gets one of ci.yml's labels (its `paths:` filters label events
    # too); its gate takes no runner for any other label (scripts/ci/docs_only_paths.py FALLBACK).
    "docs-only-fallback.yml": ("full-ci", "dev-build"),
    # Adding full-ci re-runs the tiers a feat-cmux-next pull request skips without it (scripts/ci/affected_jobs.py PR_SKIP_IF).
    "cmux-next.yml": ("full-ci", "ready-to-land"),
    # Applies on backend:apply-migrations; full-ci lifts its draft skip. Every other label took a Blacksmith VM
    # and, in the PR's shared group, replaced the push's pending run (a new PR gets three labels at once).
    # Routes only the land handoff (scripts/ci/head_tier.py land rule): a ready-to-land head runs the full tier.
    # Adding full-ci routes too (the router hands the full tier its head).
    "pr-router.yml": ("full-ci", "ready-to-land"),
    "backend-migrations.yml": ("backend:apply-migrations", "full-ci", "ready-to-land"),
    # The land tier (tests/test_head_tier.py LAND_GATED): each runs its jobs only at the head handed to land, so
    # adding ready-to-land (or full-ci) re-runs it there; no other label starts a run.
    **{name: ("full-ci", "ready-to-land") for name in (
        "auth-refresh-tests.yml", "backend.yml", "billing.yml", "chat-open-perf-report.yml",
        "cloud-chief-machine.yml", "cloud-journey-pr.yml", "cloud-vm-guest-install.yml",
        "cloudflare-relay.yml", "cmux-cloud-cli.yml", "cmux-next-car-guards.yml",
        "cmux-next-hot-verify.yml",
        "cmux-next-pr-autofix.yml", "cmux-next-shell-integration.yml",
        "cmux-vm-clients.yml", "cmux-vm-cloud.yml", "cmux-vnc.yml", "ios-e2e.yml",
        "iroh-v2.yml", "measure-swift-typecheck.yml", "relay-tls.yml", "release-rails.yml",
        "signing-keychain-macos.yml", "terminal-hang-diagnostics.yml", "test-ios.yml",
        "rust-workspaces.yml", "cmux-tui-spec.yml", "session-move-tests.yml", "migrate-journey-pr.yml",
        "cmux-next-ios-gestures.yml", "ios-sim-screenshot-loop.yml")},
    # Heavy-at-land: its request job runs only on the labeled event that adds ready-to-land or full-ci
    # (tests/test_ci_ios_verify_auto_at_land.py).
    "cmux-next-ios-verify-auto.yml": ("full-ci", "ready-to-land"),
    # Compiles a pull request's test targets on the land tier only: adding ready-to-land runs it; another label's
    # event took the pull request's group and cancelled the compile in flight.
    "fleet-test-compile.yml": ("ready-to-land",),
}

# GUARDED workflows whose label events arrive as pull_request_target.
TARGET_EVENT: set[str] = {"merge-freeze.yml", "backend-migrations.yml"}

# Jobs of a GUARDED workflow that run on every label event, and why.
UNGUARDED_JOBS: dict[tuple[str, str], str] = {
    ("ci.yml", "ci-status"): "a skipped ci-status newer than a red or pending one would read as passing to a "
    "newest-by-name merge gate (gh-merge-green); pull requests into feat-cmux-next skip it, label events too",
    ("merge-freeze.yml", "expire"): "runs only on its schedule and on dispatch, never on a pull request event",
}

# Label-triggered workflows that may run on any label, and why.
REACTS: dict[str, str] = {
    "language-boundaries.yml": "one cheap Linux step; a skipped run newer than a failing one would read as "
    "passing, and only the leo-approved-port label it judges may let a port through",
    "cmux-next-batch.yml": "debounce only; hold and landing labels change batch eligibility",
    "cmux-next-media.yml": "labeled-only; its jobs already run only for media-tour / no-media-tour",
    "cmux-next-motion-golden.yml": "its job already runs only when motion-golden is the label added",
    "ios-launch-tti-hosted.yml": "labeled only; its measure job runs on a label event only when launch-tti is the "
    "label added, and any other label's run takes a concurrency group of its own",
}


# Labels that only add coverage: removing one asks for less than the run already at the head did, so its
# `unlabeled` event starts nothing (a label sweep of 309 idle pull requests would have bought 309 runs of every
# land-tier workflow). Removing any other label a workflow reads (an override such as freeze-ok) still re-runs it.
COVERAGE: tuple[str, ...] = ("full-ci", "dev-build", "ready-to-land")


def _other(labels: tuple[str, ...]) -> str:
    if len(labels) == 1:
        return f"github.event.label.name != '{labels[0]}'"
    return f"!contains(fromJSON('{json.dumps(list(labels), separators=(',', ':'))}'), github.event.label.name)"


def guard(labels: tuple[str, ...], event: str = "pull_request") -> str:
    """The job-level condition: false for a label event of a label not in `labels`, and for removing a COVERAGE
    label."""
    kept = tuple(label for label in labels if label not in COVERAGE)
    if kept == labels:  # no coverage label: removing one it reads re-runs, as adding does
        return (f"!(github.event_name == '{event}' && github.event.pull_request.base.ref == 'feat-cmux-next' && "
                "(github.event.action == 'labeled' || "
                f"github.event.action == 'unlabeled') && {_other(labels)})")
    unlabeled = "github.event.action == 'unlabeled'" + (f" && {_other(kept)}" if kept else "")
    return (f"!(github.event_name == '{event}' && github.event.pull_request.base.ref == 'feat-cmux-next' && "
            f"(github.event.action == 'labeled' && {_other(labels)} || {unlabeled}))")


def evaluate(expr: str, event: dict) -> bool:
    """A small evaluator for the guard's subset of the GitHub expression language."""
    py = expr
    py = re.sub(r"fromJSON\('([^']*)'\)", lambda m: repr(json.loads(m.group(1))), py)
    py = re.sub(r"contains\((\[[^\]]*\]), ([^)]+)\)", r"(\2 in \1)", py)
    py = py.replace("github.event.pull_request.base.ref", repr(event.get("base", "feat-cmux-next")))
    py = py.replace("github.event_name", repr(event.get("event_name")))
    py = py.replace("github.event.action", repr(event.get("action")))
    py = py.replace("github.event.label.name", repr(event.get("label")))
    py = py.replace("&&", " and ").replace("||", " or ").replace("!=", " __NE__ ")
    py = py.replace("!", " not ").replace(" __NE__ ", " != ")
    return bool(eval(py, {"__builtins__": {}}, {}))  # noqa: S307 - the input is our own constant


NOT_ON_PULL_REQUEST = re.compile(r"^(!cancelled\(\) && )?github\.event_name == '(workflow_dispatch|push)' &&")
# On a pull_request event github.ref is refs/pull/N/merge, never a branch, so a job gated first on a branch ref
# never runs there. Not so for pull_request_target, whose github.ref is the base branch.
ON_BRANCH_REF = re.compile(r"^(!cancelled\(\) && )?github\.ref == 'refs/heads/[^']+' &&")
STATUS_FUNCTION = re.compile(r"\b(always|cancelled|failure)\(\)")


def top_level_or(condition: str) -> bool:
    """Whether CONDITION has an || outside parentheses (then its first && term does not gate all of it)."""
    depth = 0
    for index, char in enumerate(condition):
        depth += char == "("
        depth -= char == ")"
        if depth == 0 and condition.startswith("||", index):
            return True
    return False


def _unwrap(term: str) -> str:
    """TERM without parentheses that wrap all of it."""
    while term.startswith("(") and term.endswith(")"):
        depth = 0
        for index, char in enumerate(term):
            depth += char == "("
            depth -= char == ")"
            if depth == 0 and index < len(term) - 1:
                return term
        term = term[1:-1].strip()
    return term


def top_level_and_terms(condition: str) -> list[str]:
    """CONDITION's && terms outside parentheses, unwrapped (none when it has a top-level ||). A term that is
    itself a parenthesized && chain gates all of CONDITION too, so its terms are listed as well: #58306 appended
    `&& (github.event_name != 'pull_request' || needs.R.result == 'success' || ...)` after the label guard and
    wrapped what came before, `(A && <guard>) && (<router>)`; the guard still gates every label event."""
    if top_level_or(condition):
        return []
    terms, depth, start = [], 0, 0
    for index, char in enumerate(condition):
        depth += char == "("
        depth -= char == ")"
        if depth == 0 and condition.startswith("&&", index):
            terms.append(condition[start:index])
            start = index + 2
    terms.append(condition[start:])
    if len(terms) == 1 and _unwrap(condition.strip()) == condition.strip():
        return [condition.strip()]
    found = []
    for term in terms:
        term = _unwrap(term.strip())
        found.append(term)
        # A negated group `!(A && B)` is one term. `!cancelled() && ...` is an && chain like any other: #67787 wrapped
        # pr-router.yml size-budget's `!cancelled() && !failure() && needs.compile-preflight.result == 'success' && ...`
        # after a people gate, `(gate) && (chain)`.
        if not (term.startswith("!(") and _unwrap(term[1:]) != term[1:]):
            found.extend(inner for inner in top_level_and_terms(term) if inner != term)
    return found


PUSH_OR_DISPATCH_ONLY = re.compile(r"github\.event_name == 'push' \|\| github\.event_name == 'workflow_dispatch'")
# A top-level `github.event_name == 'push'` (or dispatch, schedule, check_run, check_suite, workflow_run) term: never
# true on a pull request (cmux-next-ios-verify-auto.yml resume runs on check_run only).
NON_PR_EVENT = re.compile(r"github\.event_name == '(push|workflow_dispatch|schedule|check_run|check_suite|workflow_run)'")
# `needs.X.result == 'failure'` or `needs.X.outputs.Y == 'value'`: false while X skipped.
NEEDS_RESULT = re.compile(r"^needs\.([A-Za-z0-9_-]+)\.(result == '(failure|success)'|outputs\.[A-Za-z0-9_-]+ == '[^']+')$")


def reachable_by_label_event(body: dict, condition: str, event: str = "pull_request") -> bool:
    """Whether a label event could start this job without the guard: a job that needs others and calls no
    status function skips with them, one gated on push or dispatch never runs on a pull request, and nor
    does one gated on a branch ref (pull_request only)."""
    if NOT_ON_PULL_REQUEST.match(condition):
        return False
    # `github.event_name != 'pull_request' && ...` with no top-level || never runs on a pull_request event.
    if event == "pull_request" and condition.startswith("github.event_name != 'pull_request' &&") \
            and not top_level_or(condition):
        return False
    if event == "pull_request" and ON_BRANCH_REF.match(" ".join(condition.split())) and not top_level_or(condition):
        return False
    terms = top_level_and_terms(" ".join(condition.split()))
    # The same term anywhere among the top-level ones, not only first: #67655's cmux-next.yml daemon-test-fleet opens
    # with `inputs.same_tree_origin != 'push' && !cancelled() && github.event_name != 'pull_request' && ...`.
    if event == "pull_request" and "github.event_name != 'pull_request'" in terms:
        return False
    # A term that holds only on push or dispatch (`... && (github.event_name == 'push' || ... 'workflow_dispatch')`).
    if any(PUSH_OR_DISPATCH_ONLY.fullmatch(term) or any(PUSH_OR_DISPATCH_ONLY.fullmatch(inner)
                                                       for inner in top_level_and_terms(term)) for term in terms):
        return False
    if any(NON_PR_EVENT.fullmatch(term) for term in terms):
        return False
    # A job that runs only when a needed job ended failure or success (a fail-fast reporter) runs only when that
    # job ran, and that job carries the guard itself.
    needs = body.get("needs") or []
    needs = [needs] if isinstance(needs, str) else list(needs)
    if any((m := NEEDS_RESULT.match(term)) and m.group(1) in needs for term in terms):
        return False
    return not body.get("needs") or bool(STATUS_FUNCTION.search(condition))


def label_triggered(doc: dict) -> bool:
    on = doc.get(True, doc.get("on"))
    if not isinstance(on, dict):
        return False
    for event in ("pull_request", "pull_request_target"):
        config = on.get(event)
        types = config.get("types") if isinstance(config, dict) else None
        if types and ({"labeled", "unlabeled"} & set(types)):
            return True
    return False


# A label event never cancels a run (cmux#78727, 2026-12-09 21:58Z: the land queue removed ready-to-land and re-added it
# 2 s later; the `labeled` run took cmux-next-78727 with cancel-in-progress and cancelled the 13-minute-old run
# 48412715122 at the same head, posting ~20 cancelled checks). Only a push moves the head, so only a push or another
# non-label event may cancel: a label event's run joins the group and waits (its pending slot is still replaced by
# the next event). ci.yml had this since its own cancel; every label-triggered workflow now ends each non-false
# cancel-in-progress with this term (docs/handbook pattern: label-event-cancels-ci).
NO_LABEL_CANCEL = "github.event.action != 'labeled' && github.event.action != 'unlabeled'"


# Label-triggered workflows that keep a label event's cancel, and why; every other one is ratcheted.
LABEL_CANCEL_EXEMPT: dict[str, str] = {
    "language-boundaries.yml": "changing the boundary check needs Leo",
}


def concurrency_blocks(doc: dict) -> list[tuple[str, object]]:
    """(job or '<workflow>', cancel-in-progress) for every concurrency block of DOC."""
    blocks = []
    for where, body in [("<workflow>", doc)] + list((doc.get("jobs") or {}).items()):
        config = (body or {}).get("concurrency") if isinstance(body, dict) else None
        if isinstance(config, dict):
            blocks.append((where, config.get("cancel-in-progress", False)))
    return blocks


def label_cancel_failures(name: str, doc: dict) -> list[str]:
    sys.path.insert(0, str(ROOT / "tests"))
    import cmux_next_expr  # noqa: PLC0415

    failures = []
    for where, cancel in concurrency_blocks(doc):
        if cancel is False:
            continue
        text = str(cancel).strip()
        inner = text[3:-2].strip() if text.startswith("${{") and text.endswith("}}") else text
        terms = top_level_and_terms(" ".join(inner.split()))
        if not all(term.strip() in terms for term in NO_LABEL_CANCEL.split("&&")):
            failures.append(f"{name} {where}: a label event may cancel a run at the same head; end its "
                            f"cancel-in-progress with `&& {NO_LABEL_CANCEL}`")
            continue
        for event in ("pull_request", "pull_request_target"):
            for action in ("labeled", "unlabeled"):
                for label in ("ready-to-land", "full-ci", "risk:high"):
                    context = {"github.event_name": event, "github.event.action": action,
                               "github.event.label.name": label, "github.event.pull_request.number": 78727,
                               "github.event.pull_request.base.ref": "feat-cmux-next", "github.run_id": "1"}
                    if cmux_next_expr.evaluate(text if text.startswith("${{") else "${{ " + text + " }}", context):
                        failures.append(f"{name} {where}: cancel-in-progress is true for {action} {label} ({event})")
    return failures


def main() -> int:
    failures: list[str] = []
    # A top-level push-only term never runs on a pull request (cmux-next.yml postmerge-batch); one nested in an || can.
    if reachable_by_label_event({}, "vars.X == 'on' && github.event_name == 'push' && inputs.y == ''"):
        failures.append("reachable_by_label_event: a top-level github.event_name == 'push' term reads as reachable")
    if not reachable_by_label_event({}, "(github.event_name == 'push' && a) || github.event_name == 'pull_request'"):
        failures.append("reachable_by_label_event: a push term inside an || reads as unreachable")
    found: set[str] = set()
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        doc = yaml.safe_load(path.read_text(encoding="utf-8"))
        if isinstance(doc, dict) and label_triggered(doc):
            found.add(path.name)
    for name in sorted(found - set(GUARDED) - set(REACTS)):
        failures.append(f"{name} re-runs on every label: add its labels to GUARDED (and guard its jobs) "
                        "or say why in REACTS")
    for name in sorted((set(GUARDED) | set(REACTS)) - found):
        failures.append(f"{name} is listed here but no longer triggers on labels: drop the entry")
    for name in sorted(set(GUARDED) & set(REACTS)):
        failures.append(f"{name} is in both GUARDED and REACTS")

    for name, labels in sorted(GUARDED.items()):
        path = WORKFLOWS / name
        if not path.exists():
            continue
        doc = yaml.safe_load(path.read_text(encoding="utf-8"))
        event_name = "pull_request_target" if name in TARGET_EVENT else "pull_request"
        expected = guard(labels, event_name)
        isolated = f"{expected[2:-1]} && format('-label-{{0}}', github.run_id)"
        for job, body in (doc.get("jobs") or {}).items():
            condition = str((body or {}).get("if") or "")
            text = condition.strip()
            if text.startswith("${{") and text.endswith("}}"):
                text = text[3:-2].strip()
            if (name, job) in UNGUARDED_JOBS:
                if expected in text:
                    failures.append(f"{name} job {job} must run on every label event: "
                                    f"{UNGUARDED_JOBS[(name, job)]}")
                continue
            if not reachable_by_label_event(body or {}, text, event_name):
                continue
            if not (text == expected or text.endswith(f") && {expected}")
                    or expected in top_level_and_terms(" ".join(text.split()))):
                failures.append(f"{name} job {job}: its if does not end with the label guard {expected}")
            job_group = str(((body or {}).get("concurrency") or {}).get("group") or "")
            if job_group and isolated not in job_group:
                failures.append(f"{name} job {job}: its concurrency group does not isolate other label events")
        group = str((doc.get("concurrency") or {}).get("group") or "")
        if doc.get("concurrency") and isolated not in group:
            failures.append(f"{name}: its concurrency group does not isolate other label events ({isolated})")

        cases = [
            ({"event_name": event_name, "action": "synchronize"}, True),
            ({"event_name": event_name, "action": "opened"}, True),
            ({"event_name": "push"}, True),
            ({"event_name": event_name, "action": "labeled", "label": "risk:high"}, False),
            ({"event_name": event_name, "action": "unlabeled", "label": "risk:normal"}, False),
            # Unless the workflow reads it (the land tier: ci.yml, cmux-next.yml), the land handoff re-runs nothing.
            ({"event_name": event_name, "action": "labeled", "label": "ready-to-land"}, "ready-to-land" in labels),
            # Other bases keep re-running: main's required checks must not be superseded by a skip.
            ({"event_name": event_name, "action": "labeled", "label": "risk:high", "base": "main"}, True),
        ] + [({"event_name": event_name, "action": "labeled", "label": label}, True) for label in labels] + [
            # Removing a coverage label (full-ci after a full run, land stop clearing ready-to-land) runs nothing.
            ({"event_name": event_name, "action": "unlabeled", "label": label}, label not in COVERAGE)
            for label in labels]
        if "full-ci" in labels:
            cases.append(({"event_name": event_name, "action": "unlabeled", "label": "full-ci", "base": "main"}, True))
        for event, want in cases:
            if evaluate(expected, event) is not want:
                failures.append(f"{name}: guard gives {not want} for {event}, want {want}")

    # cmux#78727's own run: the ready-to-land re-add waits behind the run at its head; a push still cancels it.
    next_doc = yaml.safe_load((WORKFLOWS / "cmux-next.yml").read_text(encoding="utf-8"))
    sys.path.insert(0, str(ROOT / "tests"))
    import cmux_next_expr  # noqa: PLC0415
    cancel = next_doc["concurrency"]["cancel-in-progress"]
    pr = {"github.event_name": "pull_request", "github.event.pull_request.number": 78727,
          "github.event.pull_request.base.ref": "feat-cmux-next", "github.run_id": "48415072111"}
    if cmux_next_expr.evaluate(cancel, {**pr, "github.event.action": "labeled", "github.event.label.name": "ready-to-land"}):
        failures.append("cmux-next.yml: adding ready-to-land cancels the run at the same head (cmux#78727)")
    if not cmux_next_expr.evaluate(cancel, {**pr, "github.event.action": "synchronize"}):
        failures.append("cmux-next.yml: a push no longer cancels the older head's run")
    if not label_cancel_failures("selftest.yml", {"concurrency": {"group": "g", "cancel-in-progress": True}}):
        failures.append("label_cancel_failures: a bare cancel-in-progress: true reads as safe")
    for name in sorted(found - set(LABEL_CANCEL_EXEMPT)):
        doc = yaml.safe_load((WORKFLOWS / name).read_text(encoding="utf-8"))
        failures.extend(label_cancel_failures(name, doc))

    for failure in failures:
        print(f"FAIL: {failure}", file=sys.stderr)
    if failures:
        return 1
    print(f"{len(found)} label-triggered workflows: {len(GUARDED)} skip foreign labels, {len(REACTS)} react on purpose")
    return 0


if __name__ == "__main__":
    sys.exit(main())
