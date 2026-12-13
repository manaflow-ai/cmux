#!/usr/bin/env python3
"""Every job that reads scripts/ci after a cmux checkout lays cmux-infra's scripts/ci at ci-stable over it first
(RFD 0284 step 2, artifact form).

Leo, 2026-12-09: "78234 is just too big. it conflicts. we need to just not need to do this", and earlier "man ok i
want us to not need ot rely on this tho" (the pin bump). Each workflow's one ci-infra-overlay job calls
ci-infra-overlay.yml, the only place that holds CI_INFRA_DEPLOY_KEY (a read-only deploy key: no expiry): it fetches cmux-infra's cmux/scripts/ci at
ci-stable (or the full sha vars.CI_INFRA_PIN) and uploads it as a one-day artifact; each reading job downloads it with
the run's own runtime token ("Lay ci-stable scripts/ci"), so an infra fix reaches cmux CI with no cmux PR. Design:
cmuxterm-hq docs/design/cmux-ci-live-infra-ref.md.

This guard refuses:
- a job that reads scripts/ci (or a CI guard test cmux-infra owns) after a cmux checkout with no lay step before it
  (a new job, or one the codemod missed): run cmux-infra `cmux/artifact_overlay_steps.py CMUX_ROOT`;
- a lay step in a job that does not need ci-infra-overlay, directly or through its needs (outside a workflow only
  ever called): it could run before the upload;
- an overlay outside the nested checkout where a step runs scripts/ci;
- an overlay job that is not a bare call of ci-infra-overlay.yml, or a fetch there whose ref a pull request could
  pick: only ci-stable or vars.CI_INFRA_PIN;
- CI_INFRA_DEPLOY_KEY (or the retired CI_INFRA_READ_TOKEN) in any job but ci-infra-overlay;
- an overlay job whose `if` is not overlay_if() of its workflow (fix: `python3 tests/test_ci_infra_overlay_steps.py
  --write`).

The overlay job runs only when a job that needs it can run. Every caller's overlay was a one-job runner whatever the
event, and most pull request events (labeled, edited, a second synchronize) skip every other job of the run: on
2026-12-10 one PR head (#79197) ran 33 overlay jobs in 31 runs, 23 of those runs skipped every other job, and the
overlay took about 2,000 one-job runner starts an hour (about 80 s each on an owned slot for a 10 s fetch), so
cmux-need-gate queued 1,150 jobs, oldest 34 min, behind the routers and land checks. overlay_if() is the OR of the
`if` of every job that needs the overlay directly, when each has one that reads only the event, inputs and vars
(no needs, steps or status function); otherwise the overlay stays unconditional. A skipped overlay skips only jobs
whose own `if` is false the same event, so no job loses its run; a job that runs anyway (a status function further
down) lays nothing and runs cmux's own scripts/ci, the fork path.
"""
from __future__ import annotations

import json
import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci" / "_vendor"))
import yaml  # noqa: E402

WORKFLOWS = ROOT / ".github" / "workflows"
GUARD = "[deterministic guard]"
JOB = "ci-infra-overlay"
LAY = "Lay ci-stable scripts/ci (RFD 0284)"
REUSABLE = "ci-infra-overlay.yml"
TREE_RE = re.compile(r"actions/checkout@|\*a-checkout|mirror-checkout|unpack\.sh unpack|git checkout FETCH_HEAD --|/var/lib/cmux-git/cmux\.git|steps\.checkout\.outcome == 'failure'")
# The language-boundaries check runs the base's own copy by design, and a change to its workflow is Leo's call
# (.github/language-boundaries.toml). update-homebrew checks out only manaflow-ai/homebrew-cmux. nightly.yml runs
# its own per-job ci-stable step (cmux#78289, fail-closed since cmux#78503), whose jobs already hold release secrets.
# nightly-sign.yml's shadow jobs name no secret in any form (tests/test_nightly_sign_shadow_workflow.py), and every
# secret-reading step of app-ffi-release.yml runs only on the release ref (tests/test_ci_release_publish_tag_gate.py):
# both run cmux's own copy until RFD 0284 Pass B gives them a route that holds no token there. The NIGHTLY workflow
# family deliberately runs its checked-in scripts, and changed-tests.yml intentionally runs the PR checkout's scripts
# and tests, so an overlay artifact must never replace them.
# app-pointer-shadow.yml has no overlay job, and adding one would hand the overlay token to one more workflow: its
# pointer job runs cmux's own copy, as it did before this guard saw it.
CHECKED_IN_WORKFLOWS = {
    "auto-resume-nightly-notarization.yml", "bench-baselines-nightly.yml", "billing-nightly.yml",
    "ios-internal-nightly-trigger.yml", "ios-internal-nightly.yml", "nightly-compilation-cache.yml",
    "nightly-golden-compile.yml", "nightly-interaction-latency.yml", "nightly-next-canary.yml",
    "nightly-next-feed-watch.yml", "nightly-next-health.yml", "nightly-next-launch-smoke.yml",
    "nightly-next-rollback-drill.yml", "nightly-next-rollback.yml", "nightly-next-supersede.yml",
    "nightly-next-tick.yml", "nightly-next-train.yml", "nightly-next-update-e2e.yml", "nightly-next-verdict.yml",
    "nightly-pr-build.yml", "nightly-speed.yml", "nightly-tag-permission-probe.yml",
    "repair-nightly-appcast-content-types.yml", "resume-nightly-notarization.yml",
    "cmux-tui-tree-loop.yml", "nightly-sim.yml",
}
EXEMPT = {"language-boundaries.yml", "update-homebrew.yml", "nightly.yml", "nightly-sign.yml", "app-ffi-release.yml",
          "changed-tests.yml", "app-pointer-shadow.yml"} | CHECKED_IN_WORKFLOWS
# cmux-tui-artifacts.yml keep-feat-channel must start before the publisher ends, with no needs
# (tests/test_cmux_tui_dispatch_points_channel.py, a file cmux-infra owns): it runs cmux's own copy until that test,
# changed in cmux-infra, reaches cmux.
EXEMPT_JOBS = {("cmux-tui-artifacts.yml", "keep-feat-channel")}
# The pool-token helper is checked out from the base into a separate directory. It must not reset the overlay state
# for the workflow's source checkout, and its own pinned scripts/ci copy does not take the source checkout's overlay.
# .fleet-client is the sparse checkout of only the fleet-client action a packed-slot job fetches cmux-ci with: the
# job's `--script scripts/ci/...` names a script the fleet host runs from its own tree, not this checkout.
AUXILIARY_CHECKOUTS = {".ci-pool-mint", ".fleet-client"}


def readers() -> set[str]:
    return {"scripts/ci"}


def scheduled(doc: dict) -> bool:
    on = doc.get("on", doc.get(True)) or {}
    return isinstance(on, dict) and "schedule" in on


def only_called(doc: dict) -> bool:
    on = doc.get("on", doc.get(True)) or {}
    if not isinstance(on, dict) or "workflow_call" not in on:
        return False
    call = on.get("workflow_call") or {}
    return len(on) == 1 or bool(isinstance(call, dict) and call.get("secrets"))


def own_copy(step: dict) -> bool:
    """A sparse checkout of a few files into its own nested path (the CI pool mint, #80357, which runs the base's copy
    on purpose): it leaves the job's tree, and the scripts/ci laid over it, as they were."""
    w = step.get("with") if isinstance(step.get("with"), dict) else {}
    return (str(w.get("path", ".")).rstrip("/") not in ("", ".") and bool(w.get("sparse-checkout"))
            and "github.event.pull_request.base.sha" in str(w.get("ref", "")))


def cmux_tree(step: dict) -> bool:
    text = str(step)
    repo = str((step.get("with") or {}).get("repository", "")) if isinstance(step.get("with"), dict) else ""
    return bool(TREE_RE.search(text)) and repo in ("", "manaflow-ai/cmux", "${{ github.repository }}")


def findings(name: str, text: str, reads: set[str]) -> list[str]:
    doc = yaml.safe_load(text)
    called = only_called(doc)
    out = []
    jobs = {k: j for k, j in (doc.get("jobs") or {}).items() if isinstance(j, dict)}

    def upstream(job_name: str) -> set[str]:
        seen, todo = set(), [job_name]
        while todo:
            needs = jobs.get(todo.pop(), {}).get("needs") or []
            for n in [needs] if isinstance(needs, str) else needs:
                if n not in seen:
                    seen.add(n)
                    todo.append(n)
        return seen

    for job_name, job in jobs.items():
        dumped = str(job)
        for secret in ("CI_INFRA_DEPLOY_KEY", "CI_INFRA_READ_TOKEN"):
            if secret in dumped and job_name != JOB:
                out.append(f"{name}:{job_name} holds {secret} (only {JOB} may)")
        if (name, job_name) in EXEMPT_JOBS:
            continue
        if job_name == JOB:
            if job.get("uses") != f"./.github/workflows/{REUSABLE}" or set(job) - {"uses", "with", "secrets", "if"}:
                out.append(f"{name}:{JOB} is not a bare call of {REUSABLE}")
            elif overlay_if(doc, name) is not None and job.get("if") != overlay_if(doc, name) and not scheduled(doc) and not stand_in(doc) and not hand_written(name):
                out.append(f"{name}:{JOB} if is not overlay_if(): run python3 tests/test_ci_infra_overlay_steps.py --write")
            continue
        tree, laid = False, False
        checkout_paths, destinations, own_paths = set(), set(), set()
        for step in job.get("steps") or []:
            if not isinstance(step, dict):
                continue
            # The token-free composite (.github/actions/ci-infra-stable) lays public ci-infra/stable the same way.
            public = str(step.get("uses", "")).startswith("./.github/actions/ci-infra-stable")
            uses = str(step.get("uses", ""))
            if uses.split("@", 1)[0].endswith("/.github/actions/ci-infra-lay"):
                inputs = step.get("with") or {}
                if inputs.get("what", "scripts") == "scripts":
                    laid = True
                    destinations.add(str(inputs.get("path", "")).rstrip("/"))
                continue
            if step.get("name") != LAY and staged_overlay(step):
                laid = True
                continue
            if step.get("name") == LAY or public:
                laid = True
                w = step.get("with") or {}
                destinations.add((str(w.get("path", "")).rstrip("/") + "/scripts/ci").lstrip("/") if public
                                 else str(w.get("path", "")).rstrip("/"))
                if not public and not called and JOB not in upstream(job_name):
                    out.append(f"{name}:{job_name} lays scripts/ci but does not need {JOB}")
                continue
            # A checkout of ci-infra/stable is the overlay's own source (RFD 0284 step 3): it lays ci-stable's
            # scripts/ci at its path, as a lay step does (the CI pool mint checks it out into .ci-pool-mint).
            w = step.get("with") if isinstance(step.get("with"), dict) else {}
            if str(w.get("ref", "")).removeprefix("refs/heads/") == "ci-infra/stable":
                laid = True
                destinations.add((str(w.get("path", "")).rstrip("/") + "/scripts/ci").lstrip("/"))
            if own_copy(step):
                own_paths.add(str(step["with"]["path"]).rstrip("/") + "/")
                continue
            # The live-base compile preflight stages the overlay outside the checkout while it detaches the root.
            # It uses the same artifact shape as the ordinary lay step, but its name documents why it cannot write
            # scripts/ci yet. Treat the download as a lay for ordering purposes instead of mistaking its path for a
            # script invocation.
            download = step.get("uses", "")
            with_args = step.get("with") or {}
            if (isinstance(download, str) and download.startswith("actions/download-artifact@") and
                    with_args.get("pattern") == "ci-infra-overlay-*"):
                laid = True
                destinations.add(str(with_args.get("path", "")).rstrip("/"))
                if not called and JOB not in upstream(job_name):
                    out.append(f"{name}:{job_name} lays scripts/ci but does not need {JOB}")
                continue
            if cmux_tree(step):
                checkout = str((step.get("with") or {}).get("path", ".")).rstrip("/")
                if checkout in AUXILIARY_CHECKOUTS:
                    checkout_paths.add(checkout)
                    continue
                tree, laid = True, False
                if checkout not in ("", "."):
                    checkout_paths.add(checkout)
                destinations.discard(checkout + "/scripts/ci")
                continue
            cwd = (step.get("working-directory") or
                   ((job.get("defaults") or {}).get("run") or {}).get("working-directory") or
                   ((doc.get("defaults") or {}).get("run") or {}).get("working-directory") or ".")
            # A shell comment that names scripts/ci reads nothing (#81447's compile-check names job_deadline.sh in one).
            run = step.get("run")
            step_text = str({**step, "run": "\n".join(line for line in run.splitlines()
                                                     if not line.lstrip().startswith("#"))}
                            if isinstance(run, str) else step)
            reads_from_auxiliary_checkout = any(
                path in AUXILIARY_CHECKOUTS and
                (f"{path}/scripts/ci" in step_text or f"{path}/scripts/ci" in str(cwd))
                for path in checkout_paths
            )
            if (tree and laid and any(p in cwd for p in checkout_paths) and
                    re.search(r"(?<![\w./$])scripts/ci/", str(step.get("run", ""))) and
                    cwd.rstrip("/") + "/scripts/ci" not in destinations):
                out.append(f"{name}:{job_name} reads scripts/ci at step {step.get('name')!r} in {cwd!r}, "
                           f"but lays it at {sorted(destinations)!r}")
                break
            text = step_text
            for own in own_paths:  # a read of the base's own copy (own_copy) is not a read of the tree
                text = re.sub(re.escape(own) + r"[^\s'\"]*", "", text)
            overlay_only = (str(step.get("uses", "")).startswith("actions/download-artifact@") and
                            (step.get("with") or {}).get("pattern") == "ci-infra-overlay-*")
            if (tree and not laid and not overlay_only and not reads_from_auxiliary_checkout
                    and any(r in text for r in reads)):
                out.append(f"{name}:{job_name} reads scripts/ci at step {step.get('name')!r} with no lay step since "
                           "its last checkout")
                break
    return out


# An `if` naming these needs a job's result or output, or a context the overlay job does not have.
NOT_EVENT_ONLY = re.compile(r"\b(always|cancelled|failure|success)\s*\(|\b(needs|steps|matrix|env|job|strategy|runner|secrets)\.")


# Overlay jobs whose `if` is written by hand, and why (the generator and the check leave them alone).
HAND_IF: dict[str, str] = {
    # An issue or pull_request_target event an outsider starts takes no overlay fetch: the fetch job holds a deploy
    # key and an owned label (#79944, tests/test_ci_fork_runner_routing.py).
    "auto-triage.yml": "outsider gate",
    # Its dependents read needs (always()), so overlay_if() would drop the job's repository gate a fork run needs
    # (#81306).
    "nightly-interaction-latency.yml": "repository gate",
}


def hand_written(name: str) -> bool:
    """HAND_IF, and every workflow tests/test_ci_infra_overlay_skips_idle_runs.py pins by hand (#81343: its land-tier
    overlay `if`s run wider than the OR of their dependents, and that test asserts the wider events)."""
    if name in HAND_IF:
        return True
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import test_ci_infra_overlay_skips_idle_runs as idle  # noqa: PLC0415 (a sibling test owns the list)
    return any(isinstance(v, tuple) and name in v for k, v in vars(idle).items() if k.isupper())


def _needs(job: dict) -> list[str]:
    needs = job.get("needs") or []
    return [needs] if isinstance(needs, str) else list(needs)


def staged_overlay(step: dict) -> bool:
    """A step that downloads the ci-infra-overlay-* artifact somewhere other than scripts/ci (a later step copies
    it in, as compile preflight's live-base reset does, #80221): it lays the overlay, it does not read scripts/ci."""
    return ("download-artifact" in str(step.get("uses", ""))
            and str((step.get("with") or {}).get("pattern", "")).startswith("ci-infra-overlay-"))


def stand_in(doc: dict) -> bool:
    """Another job of the workflow uploads the ci-infra-overlay-* artifact itself (cmux-next.yml's path_route on a
    feat-cmux-next pull request, #80028), so the overlay job's own `if` is that design's, not overlay_if()."""
    for name, job in (doc.get("jobs") or {}).items():
        if name == JOB or not isinstance(job, dict):
            continue
        for step in job.get("steps") or []:
            if (isinstance(step, dict) and "upload-artifact" in str(step.get("uses", ""))
                    and str((step.get("with") or {}).get("name", "")).startswith("ci-infra-overlay-")):
                return True
    return False


def label_guard(name: str | None) -> str | None:
    """The label-event guard tests/test_ci_label_events_skip_full_ci.py requires on every job of a GUARDED workflow
    (#81182): without it every unrelated label event on a feat-cmux-next pull request starts the overlay fetch."""
    if name is None:
        return None
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import test_ci_label_events_skip_full_ci as labels  # noqa: PLC0415 (a sibling test owns the guard text)
    if name not in labels.GUARDED:
        return None
    return labels.guard(labels.GUARDED[name], "pull_request_target" if name in labels.TARGET_EVENT else "pull_request")


def overlay_if(doc: dict, name: str | None = None) -> str | None:
    """The overlay job's `if`: the OR of its direct dependents' event-only `if`s, and the workflow's label guard
    when it has one (label_guard). None: a dependent's `if` is not event-only, so nothing is derived and the job's
    own `if` (none, or one written by hand such as #81343's land-tier condition) is left as it is."""
    derived = _dependents_if(doc)
    want = label_guard(name)
    if want is None or derived is None:  # None: no derivation; a hand-written `if` (#81343's land tier) stays
        return derived
    inner = derived[3:-2].strip()
    if inner == want or inner.endswith(f") && {want}") or inner.endswith(f" && {want}") and inner.count("||") == want.count("||"):
        return derived
    return "${{ (" + inner + ") && " + want + " }}"


def _dependents_if(doc: dict) -> str | None:
    jobs = {k: j for k, j in (doc.get("jobs") or {}).items() if isinstance(j, dict)}
    direct = [j for n, j in jobs.items() if n != JOB and JOB in _needs(j)]
    if JOB not in jobs or not direct:
        return None
    conds: list[str] = []
    for job in direct:
        cond = job.get("if")
        if not isinstance(cond, str):
            return None
        expr = cond.strip()
        if expr.startswith("${{") and expr.endswith("}}"):
            expr = expr[3:-2].strip()
        if not expr or "${{" in expr or NOT_EVENT_ONLY.search(expr):
            return None
        if expr not in conds:
            conds.append(expr)
    if len(conds) == 1:  # one dependent: its own expression as written (release.yml's ref guard reads it verbatim)
        return "${{ " + conds[0] + " }}"
    return "${{ " + " || ".join(f"({c})" for c in conds) + " }}"


def write_overlay_ifs() -> list[str]:
    """Set (or drop) each caller's overlay `if` to overlay_if(); returns the files changed."""
    changed = []
    head = re.compile(rf"^  {re.escape(JOB)}:[ \t]*\n", re.M)
    for p in sorted(WORKFLOWS.glob("*.y*ml")):
        if p.name == REUSABLE:
            continue
        text = p.read_text()
        doc = yaml.safe_load(text)
        job = (doc.get("jobs") or {}).get(JOB) if isinstance(doc, dict) else None
        m = head.search(text)
        if not isinstance(job, dict) or not m or overlay_if(doc, p.name) is None or job.get("if") == overlay_if(doc, p.name) or scheduled(doc) or stand_in(doc) or hand_written(p.name):
            continue
        want = overlay_if(doc, p.name)
        # comment lines above the job's `if` (a Why: line) stay above the written one
        lead = re.match(r"(?:    #.*\n)*", text[m.end():]).group(0)
        body = re.sub(r"\A    if: .*\n", "", text[m.end() + len(lead):])
        if want is not None:
            try:  # quote only when YAML needs it
                plain = yaml.safe_load(f"if: {want}") == {"if": want}
            except yaml.YAMLError:
                plain = False
            body = f"    if: {want if plain else json.dumps(want)}\n" + body
        body = lead + body
        new = text[:m.end()] + body
        if (yaml.safe_load(new).get("jobs") or {}).get(JOB, {}).get("if") != want:
            raise SystemExit(f"{p.name}: the written if does not read back")
        p.write_text(new)
        changed.append(p.name)
    return changed


def fetch_findings(text: str) -> list[str]:
    doc = yaml.safe_load(text)
    steps = str([step for job in (doc.get("jobs") or {}).values() for step in job.get("steps") or []
                 if isinstance(step, dict) and step.get("id") == "fetch"])
    if "ref=ci-stable" in steps and "${{ vars.CI_INFRA_PIN }}" in steps and not re.search(
            r"github\.(head_ref|event\.pull_request)|inputs\.", steps):
        return []
    return [f"{REUSABLE} fetches a ref other than ci-stable or vars.CI_INFRA_PIN (a pull request could pick it)"]


class OverlaySteps(unittest.TestCase):
    def test_every_job_reading_scripts_ci_lays_ci_stable_first(self) -> None:
        reads, bad = readers(), fetch_findings((WORKFLOWS / REUSABLE).read_text())
        for p in sorted(WORKFLOWS.glob("*.y*ml")):
            if p.name not in EXEMPT | {REUSABLE}:
                bad += findings(p.name, p.read_text(), reads)
        # One subTest per finding, so each offender prints its own "FAIL: ... (finding=...)" line. One list assert
        # printed a single FAIL line whatever it named, and new_red_only.sh compares those lines: with the base
        # already red here (cmux-tui-tree-loop.yml), #80221 (8618d0afaec3) added the compile preflight job and the
        # check read "red on the base too" and passed; #80357 (ff9421929799) then added 10 more jobs.
        for finding in bad:
            with self.subTest(finding=finding):
                self.fail(f"{GUARD} RFD 0284 overlay: run cmux-infra cmux/artifact_overlay_steps.py on this "
                          f"checkout: {finding}")

    def test_the_guard_sees_a_missing_lay_step_and_a_stray_token(self) -> None:
        wf = """on: push
jobs:
  build:
    runs-on: x
    env:
      T: ${{ secrets.CI_INFRA_DEPLOY_KEY }}
    steps:
      - uses: actions/checkout@abc
      - run: scripts/ci/check.sh
"""
        got = findings("w.yml", wf, {"scripts/ci"})
        self.assertEqual(len(got), 2, got)
        self.assertIn("no lay step since", got[1])
        laid = wf.replace("    env:\n      T: ${{ secrets.CI_INFRA_DEPLOY_KEY }}\n", "    needs: ci-infra-overlay\n") \
            .replace("      - run: scripts", f"      - name: \"{LAY}\"\n        uses: actions/download-artifact@x\n"
                     "      - run: scripts")
        self.assertEqual(findings("w.yml", laid, {"scripts/ci"}), [])

    def test_the_guard_sees_an_overlay_outside_the_readers_checkout(self) -> None:
        for cwd in ("nested", "${{ startsWith(runner.name, 'pool-') && '.' || 'nested' }}"):
            with self.subTest(cwd=cwd):
                wf = f"""on:
  workflow_call:
jobs:
  build:
    steps:
      - uses: actions/checkout@abc
        with:
          path: nested
      - name: "{LAY}"
        uses: actions/download-artifact@x
        with:
          path: scripts/ci
      - working-directory: {cwd}
        run: python3 scripts/ci/check.py
"""
                self.assertIn("but lays it at", findings("w.yml", wf, {"scripts/ci"})[0])
                corrected = wf.replace("path: scripts/ci", f"path: {cwd}/scripts/ci")
                self.assertEqual(findings("w.yml", corrected, {"scripts/ci"}), [])

    def test_the_guard_allows_scripts_ci_from_a_second_checkout(self) -> None:
        wf = """on: push
jobs:
  build:
    steps:
      - uses: actions/checkout@abc
        with:
          path: .ci-pool-mint
      - name: Run the checked-in helper from the pinned checkout
        run: python3 .ci-pool-mint/scripts/ci/check.py
"""
        self.assertEqual(findings("w.yml", wf, {"scripts/ci"}), [])

    def test_the_pool_token_checkout_does_not_reset_the_source_overlay(self) -> None:
        wf = """on:
  workflow_call:
jobs:
  build:
    steps:
      - uses: actions/checkout@abc
      - name: Lay ci-stable scripts/ci (RFD 0284)
        uses: actions/download-artifact@x
        with:
          path: scripts/ci
      - uses: actions/checkout@abc
        with:
          path: .ci-pool-mint
      - name: Run the source checkout helper
        run: python3 scripts/ci/check.py
"""
        self.assertEqual(findings("w.yml", wf, {"scripts/ci"}), [])

    def test_the_guard_counts_the_lay_action_and_ignores_shell_comments(self) -> None:
        wf = """on: pull_request
jobs:
  smoke:
    steps:
      - uses: actions/checkout@abc
      - name: Lay scripts/ci
        uses: ./.github/actions/ci-infra-lay
        with:
          path: scripts/ci
      - run: find scripts/ci -type f
  compile:
    steps:
      - uses: actions/checkout@abc
      - run: |
          # no scripts/ci/job_deadline.sh here
          echo ok
"""
        self.assertEqual(findings("w.yml", wf, {"scripts/ci"}), [])
        by_sha = wf.replace("./.github/actions/ci-infra-lay", "manaflow-ai/cmux/.github/actions/ci-infra-lay@abc")
        self.assertEqual(findings("w.yml", by_sha, {"scripts/ci"}), [])
        canonical_name = by_sha.replace("name: Lay scripts/ci", f"name: {LAY}")
        self.assertEqual(findings("w.yml", canonical_name, {"scripts/ci"}), [])
        other_action = wf.replace("./.github/actions/ci-infra-lay", "./.github/actions/other")
        self.assertEqual(len(findings("w.yml", other_action, {"scripts/ci"})), 1)
        real_read = wf.replace("# no scripts/ci", "cat scripts/ci")
        self.assertEqual(len(findings("w.yml", real_read, {"scripts/ci"})), 1)


    def test_a_scheduled_file_keeps_its_unconditional_overlay_but_still_needs_the_lay(self) -> None:
        # A schedule runs main's copy of the file, so an overlay `if` written here never gates a scheduled run
        # (cmux#79799 took the overlay out of main's copy). The overlay job stays unconditional; the lay rule holds.
        reader = """
  j:
    needs: ci-infra-overlay
    if: github.event_name == 'schedule'
    steps:
      - uses: actions/checkout@v6
%s      - run: python3 scripts/ci/x.py
"""
        lay = "      - name: Lay ci-stable scripts/ci (RFD 0284)\n        uses: actions/download-artifact@v7\n"
        head = "on:\n  schedule:\n    - cron: '0 * * * *'\njobs:\n  ci-infra-overlay:\n    uses: ./.github/workflows/ci-infra-overlay.yml\n"
        self.assertEqual(findings("w.yml", head + reader % lay, {"scripts/ci"}), [])
        self.assertTrue(any("no lay step" in f for f in findings("w.yml", head + reader % "", {"scripts/ci"})))
        # the same overlay job in an unscheduled file must still carry overlay_if()
        unscheduled = head.replace("schedule:\n    - cron: '0 * * * *'", "push:")
        self.assertTrue(any("overlay_if" in f for f in findings("w.yml", unscheduled + reader % lay, {"scripts/ci"})))

    def test_a_sparse_mint_checkout_keeps_the_lay_but_a_full_one_does_not(self) -> None:
        # The CI pool mint (#80357) checks out the base's ci_pool_tokens.py alone into .ci-pool-mint and runs it there:
        # the job's own tree and its laid scripts/ci are unchanged, so no second lay is due. A full checkout is.
        wf = """on: push
jobs:
  ci-infra-overlay:
    uses: ./.github/workflows/ci-infra-overlay.yml
  j:
    needs: ci-infra-overlay
    steps:
      - uses: actions/checkout@v6
      - uses: actions/checkout@v6
        with:
          path: .ci-pool-mint
          ref: ${{ github.event.pull_request.base.sha || github.sha }}
          sparse-checkout: |
            /scripts/ci/ci_pool_tokens.py
      - run: python3 .ci-pool-mint/scripts/ci/ci_pool_tokens.py
      - name: Lay ci-stable scripts/ci (RFD 0284)
        uses: actions/download-artifact@v7
      - run: python3 scripts/ci/x.py
"""
        self.assertEqual(findings("w.yml", wf, {"scripts/ci"}), [])
        other = wf.replace(".ci-pool-mint", ".other-mint")  # .ci-pool-mint itself is an AUXILIARY_CHECKOUT
        full = other.replace("          sparse-checkout: |\n            /scripts/ci/ci_pool_tokens.py\n", "")
        self.assertTrue(any("no lay step" in f for f in findings("w.yml", full, {"scripts/ci"})))
        unlaid = wf.replace("      - name: Lay ci-stable scripts/ci (RFD 0284)\n        uses: actions/download-artifact@v7\n", "")
        self.assertTrue(any("no lay step" in f for f in findings("w.yml", unlaid, {"scripts/ci"})))
        here = wf.replace("          path: .ci-pool-mint\n", "")
        self.assertTrue(any("no lay step" in f for f in findings("w.yml", here, {"scripts/ci"})))
        head = other.replace("          ref: ${{ github.event.pull_request.base.sha || github.sha }}\n", "")
        self.assertEqual(findings("w.yml", other, {"scripts/ci"}), [])
        self.assertTrue(any("no lay step" in f for f in findings("w.yml", head, {"scripts/ci"})))

    def test_the_overlay_runs_only_when_a_dependent_can(self) -> None:
        wf = """on: pull_request
jobs:
  ci-infra-overlay:
    uses: ./.github/workflows/ci-infra-overlay.yml
  a:
    needs: ci-infra-overlay
    if: ${{ github.event.action != 'edited' }}
  b:
    needs: [ci-infra-overlay]
    if: github.event_name == 'push'
"""
        doc = yaml.safe_load(wf)
        self.assertEqual(overlay_if(doc), "${{ (github.event.action != 'edited') || (github.event_name == 'push') }}")
        self.assertEqual(findings("w.yml", wf, {"scripts/ci"}), ["w.yml:ci-infra-overlay if is not overlay_if(): run "
                                                                  "python3 tests/test_ci_infra_overlay_steps.py --write"])
        for odd in ("    if: ${{ !cancelled() }}", "    if: needs.x.outputs.y == '1'", ""):
            text = wf.replace("    if: github.event_name == 'push'", odd)
            self.assertIsNone(overlay_if(yaml.safe_load(text)), odd)

    def test_a_job_that_uploads_the_overlay_itself_keeps_the_overlay_if(self) -> None:
        wf = """on: pull_request
jobs:
  ci-infra-overlay:
    if: github.event_name != 'pull_request'
    uses: ./.github/workflows/ci-infra-overlay.yml
  route:
    steps:
      - uses: actions/upload-artifact@v7
        with:
          name: ci-infra-overlay-w
  a:
    needs: ci-infra-overlay
    if: github.event_name == 'push'
"""
        self.assertTrue(stand_in(yaml.safe_load(wf)))
        self.assertEqual(findings("w.yml", wf, {"scripts/ci"}), [])
        self.assertFalse(stand_in(yaml.safe_load(wf.replace("ci-infra-overlay-w", "other"))))


if __name__ == "__main__":
    if sys.argv[1:] == ["--write"]:
        print("\n".join(write_overlay_ifs()))
        raise SystemExit(0)
    unittest.main()
