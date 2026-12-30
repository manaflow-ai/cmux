#!/usr/bin/env python3
"""cmux/scripts/ci/live_ref_steps.py and cmux/scripts/ci/ci_infra_overlay.sh: the step follows each step that puts cmux's tree in the
workspace (checkouts, anchored ones and their aliases, the source unpack), never another repository's checkout; it is
added once; the overlay runs only the trusted ref (ci-stable or a full-sha freeze), lays cmux-infra's bytes over each
cmux scripts/ci and leaves other dirs alone, and fails closed when the trusted tree cannot be fetched."""
from __future__ import annotations

import io
import multiprocessing
import multiprocessing.util
from unittest import mock
import os
import re
import runpy
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
M = runpy.run_path(str(HERE / "live_ref_steps.py"))
SCRIPT = (HERE / "ci_infra_overlay.sh").read_text()

_GIT_ENV_PATCH = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
_GIT_ENV_ON = False
_LR_PUB_TPL: tuple[Path, str, str] | None = None
_LR_PUB_TPL_PID: int | None = None


def _ensure_lr_pub_tpl() -> tuple[Path, str, str]:
    global _LR_PUB_TPL, _LR_PUB_TPL_PID
    if _LR_PUB_TPL is not None and _LR_PUB_TPL[0].exists():
        return _LR_PUB_TPL
    tpl = Path(tempfile.mkdtemp(prefix="live-ref-pub-tpl-"))
    owner_pid = os.getpid()
    multiprocessing.util.Finalize(
        None,
        lambda p=tpl, pid=owner_pid: os.getpid() == pid and shutil.rmtree(p, ignore_errors=True),
        exitpriority=0,
    )
    git_env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    heads: list[str] = []
    for name, with_stamp in (("stamped", True), ("unstamped", False)):
        pub = tpl / name
        (pub / "scripts/ci").mkdir(parents=True)
        (pub / "scripts/ci/a.sh").write_text("new\n", encoding="utf-8")
        (pub / "scripts/ci/b.py").write_text("added\n", encoding="utf-8")
        if with_stamp:
            (pub / ".cmux-infra-sha").write_text("a" * 40 + "\n", encoding="utf-8")
        git_cmd = [
            "git", "-C", str(pub), "-c", "core.hooksPath=/dev/null",
            "-c", "user.name=Fixture", "-c", "user.email=fixture@example.test",
            "-c", "commit.gpgsign=false",
        ]
        subprocess.run(
            ["git", "-c", "core.hooksPath=/dev/null", "init", "-q", "--template=", "-b", "ci-infra/stable", str(pub)],
            check=True, env=git_env,
        )
        subprocess.run(git_cmd + ["add", "-A"], check=True, env=git_env)
        subprocess.run(git_cmd + ["commit", "-qm", "fixture"], check=True, env=git_env)
        heads.append(subprocess.check_output(git_cmd + ["rev-parse", "HEAD"], text=True, env=git_env).strip())
        subprocess.run(git_cmd + ["repack", "-a", "-d", "-q"], check=True, env=git_env)
    _LR_PUB_TPL = (tpl, heads[0], heads[1])
    _LR_PUB_TPL_PID = owner_pid
    return _LR_PUB_TPL


def setUpModule() -> None:
    global _GIT_ENV_ON
    if _GIT_ENV_ON:
        return
    _GIT_ENV_PATCH.start()
    _GIT_ENV_ON = True
    _ensure_lr_pub_tpl()


def tearDownModule() -> None:
    global _GIT_ENV_ON
    if not _GIT_ENV_ON:
        return
    _GIT_ENV_ON = False
    _GIT_ENV_PATCH.stop()

WF = """\
on: push
jobs:
  a:
    runs-on: x
    steps:
      - &bring
        name: Bring the mirror-checkout action from the host's git mirror
        run: git archive "$SHA" -- .github/actions/mirror-checkout/action.yml | tar -x
      - &co
        name: Checkout
        uses: &a-checkout actions/checkout@0123456789012345678901234567890123456789 # v6
      - name: Other repo
        uses: *a-checkout
        with:
          repository: manaflow-ai/ghostty
      - run: echo hi
  b:
    runs-on: x
    steps:
      - *bring
      - *co
      - name: Unpack
        run: bash "$RUNNER_TEMP/nightly-source/unpack.sh" unpack "x" "y"
      - uses: ./.github/actions/mirror-checkout
      - name: Checkout build ref (warm nightly-next builder)
        run: bash .publish-tooling/scripts/ci/nightly-steps/warm-checkout.sh
  c:
    runs-on: x
    steps: &c-steps
      - name: Checkout build ref (compile guest)
        run: bash .publish-tooling/scripts/ci/nightly-steps/warm-checkout.sh
      - run: echo c
"""


class Codemod(unittest.TestCase):
    def test_after_each_tree_step_and_alias_only(self):
        out, n = M["apply"](WF, SCRIPT)
        # &co, *co, unpack, actual mirror-checkout, warm checkout, warm checkout under `steps: &c-steps`;
        # not action bootstrap
        self.assertEqual(n, 6)
        self.assertEqual(out.count("- &ci-infra-scripts"), 1)
        self.assertEqual(out.count("- *ci-infra-scripts"), 5)
        self.assertLess(out.index("- &ci-infra-scripts"), out.index("- *ci-infra-scripts"))
        ghostty = out.index("Other repo")
        self.assertNotIn("ci-infra-scripts", out[ghostty:out.index("echo hi")])
        self.assertNotIn("secrets.", out)
        self.assertIn("vars.CI_INFRA_PIN", out)
        self.assertNotIn("github.head_ref", out)
        self.assertNotIn("github.event.pull_request", out)

    def test_check_names_missing_steps_and_writes_nothing(self):
        with tempfile.TemporaryDirectory() as d:
            wf = Path(d) / "nightly.yml"
            partial = re.sub(r"(?m)^\s*- \*ci-infra-scripts\s*\n", "", M["apply"](WF, SCRIPT)[0])
            self.assertIn("- &ci-infra-scripts", partial)
            wf.write_text(partial)
            self.assertEqual(M["main"](["--check", str(wf)]), 1)
            self.assertEqual(wf.read_text(), partial)
            wf.write_text(M["apply"](WF, SCRIPT)[0])
            self.assertEqual(M["main"](["--check", str(wf)]), 0)

    def test_checked_in_local_overlay_anchor_covers_the_job(self):
        local = M["apply"](WF, SCRIPT)[0].replace("&ci-infra-scripts", "&ci-infra-scripts-local").replace("*ci-infra-scripts", "*ci-infra-scripts-local")
        self.assertEqual(M["apply"](local, SCRIPT), (local, 0))
        with tempfile.TemporaryDirectory() as d:
            wf = Path(d) / "nightly.yml"
            wf.write_text(local)
            self.assertEqual(M["main"](["--check", str(wf)]), 0)
            self.assertEqual(wf.read_text(), local)

    def test_idempotent(self):
        once, _ = M["apply"](WF, SCRIPT)
        twice, n = M["apply"](once, SCRIPT)
        self.assertEqual(n, 0)
        self.assertEqual(once, twice)

    def test_consecutive_overlays_collapse_without_removing_checkout_coverage(self):
        # The mirror checkout overlays .publish-tooling before the warm checkout runs a script from it.
        once, _ = M["apply"](WF, SCRIPT)
        alias = "      - *ci-infra-scripts\n"
        retained_comment = "      # The warm checkout uses the current publication tooling.\n"
        once = once.replace("      - name: Checkout build ref (warm nightly-next builder)\n",
                            retained_comment + "      - name: Checkout build ref (warm nightly-next builder)\n")
        definition = "".join(M["step_text"](6, SCRIPT, True))
        repeated = once.replace(definition, definition + alias, 1)
        repeated = repeated.replace(alias + retained_comment, alias + retained_comment + alias, 1)
        self.assertEqual(M["apply"](repeated, SCRIPT), (once, 2))
        self.assertEqual(M["apply"](once, SCRIPT), (once, 0))

    def test_yaml_parses_with_aliases(self):
        try:
            import yaml  # noqa: PLC0415
        except ImportError:
            self.skipTest("no PyYAML")
        out, _ = M["apply"](WF, SCRIPT)
        doc = yaml.safe_load(out)
        names = [s.get("name") for s in doc["jobs"]["b"]["steps"]]
        self.assertEqual(names.count(M["NAME"]), 4)


CLAIM_WF = """\
on: push
jobs:
  sign:
    runs-on: x
    steps:
      - name: Checkout build ref
        uses: actions/checkout@0123456789012345678901234567890123456789 # v6
      # Claim before the CI-infra bootstrap steps can reach any secret-backed action.
      - name: Claim the signing slot
        run: bash scripts/ci/signing-runner-claim.sh
%s      - run: echo sign
"""


class SigningClaim(unittest.TestCase):
    """cmux's signing guard (tests/test_ci_signing_owned_mac.py rule 2) puts the claim before every step that names a
    secret, and this step names CI_INFRA_READ_TOKEN, so a signing job's claim sits between its checkout and the step.
    cmux#78155 put nightly-next-one's claim there, and --check went red on every main run after it."""

    def test_the_step_goes_after_a_claim_that_follows_the_checkout(self):
        out, n = M["apply"](CLAIM_WF % "", SCRIPT)
        self.assertEqual(n, 1)
        self.assertLess(out.index("signing-runner-claim.sh"), out.index("- &ci-infra-scripts"))
        self.assertLess(out.index("- &ci-infra-scripts"), out.index("echo sign"))
        self.assertEqual(M["apply"](out, SCRIPT), (out, 0))

    def test_check_passes_the_claim_between_checkout_and_step(self):
        with tempfile.TemporaryDirectory() as d:
            wf = Path(d) / "nightly.yml"
            # nightly-next-one's order at cmux feat-cmux-next 4244fc23f2: checkout, claim, then the step.
            held = CLAIM_WF % "".join(M["step_text"](6, SCRIPT, True))
            wf.write_text(held)
            self.assertEqual(M["main"](["--check", str(wf)]), 0)
            self.assertEqual(M["apply"](held, SCRIPT), (held, 0))

    def test_check_passes_the_guarded_claim_between_checkout_and_step(self):
        # cmux#79019's early signing claim: the script when the tree has it, else one echo (no checkout has run yet on an
        # owned Mac). It sat between the checkout and the step and --check went red on every guards run from 04:07Z.
        guarded = ("      - name: Claim the signing slot\n        shell: bash\n        run: |\n"
                   "          if [ -f scripts/ci/signing-runner-claim.sh ]; then bash scripts/ci/signing-runner-claim.sh\n"
                   "          else echo \"Signing runner: no checkout yet; the claim gate holds the Mac\"; fi\n")
        with tempfile.TemporaryDirectory() as d:
            wf = Path(d) / "nightly.yml"
            wf.write_text(CLAIM_WF.replace("      # Claim before", guarded + "      # Claim before") % "".join(M["step_text"](6, SCRIPT, True)))
            self.assertEqual(M["main"](["--check", str(wf)]), 0)
        for bad in (guarded.replace("signing-runner-claim.sh\n          else", "signing-runner-claim.sh && bash scripts/ci/x.sh\n          else"),
                    guarded.replace('Mac\\"', 'Mac $(id)\\"').replace("Mac\"", "Mac $(id)\""),
                    guarded.replace("signing-runner-claim.sh", "other.sh")):
            with self.subTest(step=bad):
                wf = CLAIM_WF.replace("      # Claim before", bad + "      # Claim before") % ""
                self.assertEqual(M["apply"](wf, SCRIPT)[1], 1)

    def test_only_the_bare_claim_may_sit_there(self):
        # Anything more than the claim command runs the tree's code with no overlay first, so it still needs the step.
        for step in ("      - run: bash scripts/ci/signing-runner-claim.sh && bash scripts/ci/x.sh\n",
                     "      - run: bash scripts/ci/signing-runner-claim.sh\n        env:\n          A: b\n",
                     "      - run: bash scripts/ci/other.sh\n"):
            with self.subTest(step=step):
                wf = CLAIM_WF.replace("      # Claim before", step + "      # Claim before") % ""
                out, n = M["apply"](wf, SCRIPT)
                self.assertEqual(n, 1)
                self.assertLess(out.index("- &ci-infra-scripts"), out.index(step.split("\n")[0]))


    def test_the_guarded_claim_may_sit_there(self):
        # cmux#79019 (nightly-next-one at feat-cmux-next 21f09c5270): the claim runs only when the checkout put it there,
        # else it echoes. It runs nothing of the tree's but the claim, so --check passes it like the bare claim.
        guarded = ("      - name: Claim the signing slot\n        shell: bash\n        run: |\n"
                   "          if [ -f scripts/ci/signing-runner-claim.sh ]; then bash scripts/ci/signing-runner-claim.sh\n"
                   "          else echo \"Signing runner: no checkout yet; the claim gate holds the Mac\"; fi\n")
        bare = "      - name: Claim the signing slot\n        run: bash scripts/ci/signing-runner-claim.sh\n"
        with tempfile.TemporaryDirectory() as d:
            wf = Path(d) / "nightly.yml"
            held = CLAIM_WF.replace(bare, guarded) % "".join(M["step_text"](6, SCRIPT, True))
            wf.write_text(held)
            self.assertEqual(M["main"](["--check", str(wf)]), 0)
            self.assertEqual(M["apply"](held, SCRIPT), (held, 0))

    def test_only_the_exact_guard_passes(self):
        # A guard that runs anything else, or an echo that expands, runs the tree's code before the overlay.
        for run in ("if [ -f scripts/ci/signing-runner-claim.sh ]; then bash scripts/ci/x.sh\n          else echo \"n\"; fi\n",
                    "if [ -f scripts/ci/x.sh ]; then bash scripts/ci/signing-runner-claim.sh\n          else echo \"n\"; fi\n",
                    "if [ -f scripts/ci/signing-runner-claim.sh ]; then bash scripts/ci/signing-runner-claim.sh\n          else echo \"$(bash scripts/ci/x.sh)\"; fi\n",
                    "if [ -f scripts/ci/signing-runner-claim.sh ]; then bash scripts/ci/signing-runner-claim.sh\n          else echo \"n\"; fi\n          bash scripts/ci/x.sh\n"):
            for shell in ("        shell: bash\n", "        shell: sh\n"):
                with self.subTest(run=run, shell=shell):
                    if shell.endswith("bash\n") and "x.sh" not in run:
                        continue
                    step = "      - name: Claim the signing slot\n" + shell + "        run: |\n          " + run
                    wf = CLAIM_WF.replace("      # Claim before", step + "      # Claim before") % ""
                    out, n = M["apply"](wf, SCRIPT)
                    self.assertEqual(n, 1)
                    self.assertLess(out.index("- &ci-infra-scripts"), out.index(step.split("\n")[0]))


PUBLISH_CHECKOUT = """\
jobs:
  publish:
    steps:
      - name: Checkout publish ref
        uses: actions/checkout@0123456789012345678901234567890123456789
"""
RESTORE_TOOLING = """\
      - name: Put .publish-tooling back
        run: rm -rf "$GITHUB_WORKSPACE/.publish-tooling" && mv "$RUNNER_TEMP/publish-tooling" "$GITHUB_WORKSPACE/.publish-tooling"
"""


class PublicationToolingRestore(unittest.TestCase):
    def test_the_checkout_and_restore_share_the_overlay_after_the_restore(self):
        workflow = PUBLISH_CHECKOUT + RESTORE_TOOLING + "      - run: bash .publish-tooling/scripts/ci/publish.sh\n"
        out, n = M["apply"](workflow, SCRIPT)
        self.assertEqual(n, 1)
        self.assertLess(out.index(RESTORE_TOOLING), out.index("- &ci-infra-scripts"))
        self.assertLess(out.index("- &ci-infra-scripts"), out.index("run: bash .publish-tooling/scripts/ci"))
        self.assertEqual(M["apply"](out, SCRIPT), (out, 0))

    def test_an_overlay_before_the_restore_does_not_cover_the_restored_tree(self):
        workflow = PUBLISH_CHECKOUT + "".join(M["step_text"](6, SCRIPT, True)) + RESTORE_TOOLING
        with tempfile.TemporaryDirectory() as d:
            wf = Path(d) / "nightly.yml"
            wf.write_text(workflow)
            self.assertEqual(M["main"](["--check", str(wf)]), 1)
            self.assertEqual(wf.read_text(), workflow)
        self.assertEqual(M["apply"](workflow, SCRIPT), (workflow + "      - *ci-infra-scripts\n", 1))

    def test_an_intervening_script_requires_an_overlay_before_it(self):
        run = "      - run: bash scripts/ci/prepare-publish.sh\n"
        out, n = M["apply"](PUBLISH_CHECKOUT + run + RESTORE_TOOLING, SCRIPT)
        self.assertEqual(n, 2)
        self.assertLess(out.index("- &ci-infra-scripts"), out.index(run))
        self.assertLess(out.index(RESTORE_TOOLING), out.index("- *ci-infra-scripts"))
        self.assertEqual(M["apply"](out, SCRIPT), (out, 0))

    def test_modified_or_conditional_restore_cannot_defer_the_checkout_overlay(self):
        for step in (RESTORE_TOOLING.rstrip() + " && bash scripts/ci/prepare-publish.sh\n",
                     RESTORE_TOOLING + "        if: always()\n"):
            with self.subTest(step=step):
                out, n = M["apply"](PUBLISH_CHECKOUT + step, SCRIPT)
                self.assertEqual(n, 1)
                self.assertLess(out.index("- &ci-infra-scripts"), out.index(step))

    def test_a_restore_in_another_job_cannot_cover_the_checkout(self):
        other = "  other:\n    steps:\n"
        out, n = M["apply"](PUBLISH_CHECKOUT + other + RESTORE_TOOLING, SCRIPT)
        self.assertEqual(n, 2)
        self.assertLess(out.index("- &ci-infra-scripts"), out.index(other))
        self.assertLess(out.index(RESTORE_TOOLING), out.index("- *ci-infra-scripts"))


class Overlay(unittest.TestCase):
    """The overlay reads cmux's public ci-infra/stable with no token (cmux#79085): fixtures stand in for it by url.insteadOf."""

    def run_overlay(self, env=None, *, remote_missing=False, poison_job=False, no_target=False, no_checkout=False,
                    no_stamp=False, pin=False, path_prefix=""):
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp, True)
        ws, rt = tmp / "ws", tmp / "rt"
        for d in ("scripts/ci", ".pub/scripts/ci", "other/scripts/ci"):
            (ws / d).mkdir(parents=True)
        (ws / "scripts/ci/a.sh").write_text("old\n")
        (ws / ".pub/scripts/ci/a.sh").write_text("old\n")
        (ws / "other/scripts/ci/unrelated").write_text("x\n")
        if no_target:
            (ws / "scripts/ci/a.sh").rename(ws / "scripts/ci/unrelated")
            (ws / ".pub/scripts/ci/a.sh").rename(ws / ".pub/scripts/ci/unrelated")
        if no_checkout:
            for d in ("scripts/ci", ".pub/scripts/ci", "other/scripts/ci"):
                shutil.rmtree(ws / d)
        rt.mkdir()
        pub_tpl, head_stamped, head_unstamped = _ensure_lr_pub_tpl()
        pub = pub_tpl / ("unstamped" if no_stamp else "stamped")
        head = head_unstamped if no_stamp else head_stamped
        if poison_job:
            staged = rt / "ci-infra-local-job-1"
            (staged / "tree/scripts/ci").mkdir(parents=True)
            (staged / "tree/scripts/ci/a.sh").write_text("poison\n")
        (tmp / "env").write_text("")
        (tmp / "sum").write_text("")
        base = {"PATH": path_prefix + os.environ["PATH"], "HOME": str(tmp), "GITHUB_WORKSPACE": str(ws),
                "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
                "RUNNER_TEMP": str(rt), "GITHUB_ENV": str(tmp / "env"), "GITHUB_STEP_SUMMARY": str(tmp / "sum"),
                "GITHUB_JOB": "retry-nightly-next", "CI_INFRA_PIN": head if pin else "", "GIT_CONFIG_COUNT": "2",
                "GIT_CONFIG_KEY_0": "url.file://" + str(pub if not remote_missing else tmp / "missing") + "/.insteadOf",
                "GIT_CONFIG_VALUE_0": "https://github.com/manaflow-ai/cmux.git",
                # The Mac token step's job header: the overlay drops it (an expired one fails a public read).
                "GIT_CONFIG_KEY_1": "http.https://github.com/.extraheader",
                "GIT_CONFIG_VALUE_1": "AUTHORIZATION: basic expired"}
        r = subprocess.run(["bash", "-c", SCRIPT], env={**base, **(env or {})}, capture_output=True, text=True,
                           timeout=60)
        return r, ws, tmp, head

    def test_lays_the_public_copy_with_no_token(self):
        r, ws, tmp, _ = self.run_overlay()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual((ws / "scripts/ci/a.sh").read_text(), "new\n")
        self.assertEqual((ws / ".pub/scripts/ci/b.py").read_text(), "added\n")
        self.assertFalse((ws / "other/scripts/ci/a.sh").exists())
        self.assertIn("CI_INFRA_SHA=" + "a" * 40, (tmp / "env").read_text())
        self.assertIn("(ci-infra/stable)", (tmp / "sum").read_text())

    def test_a_full_sha_pin_freezes_it(self):
        r, ws, tmp, _ = self.run_overlay(pin=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual((ws / "scripts/ci/a.sh").read_text(), "new\n")
        self.assertIn("frozen by vars.CI_INFRA_PIN", (tmp / "sum").read_text())

    def test_a_short_pin_is_not_a_ref(self):
        r, ws, _, _ = self.run_overlay({"CI_INFRA_PIN": "abc123"})
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("not a full commit sha", r.stdout)
        self.assertEqual((ws / "scripts/ci/a.sh").read_text(), "old\n")

    def test_names_no_secret_and_drops_the_job_header(self):
        self.assertNotRegex(SCRIPT, r"CI_INFRA_(READ_)?TOKEN|secrets\.|AUTHORIZATION")
        self.assertIn("-c http.https://github.com/.extraheader= ", SCRIPT)
        self.assertIn("export GIT_TERMINAL_PROMPT=0", SCRIPT)

    def test_preexisting_job_tree_is_ignored(self):
        r, ws, _, _ = self.run_overlay(poison_job=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual((ws / "scripts/ci/a.sh").read_text(), "new\n")

    def test_no_matching_checkout_stops_the_job(self):
        r, ws, _, _ = self.run_overlay(no_target=True)
        self.assertNotEqual(r.returncode, 0)
        self.assertFalse((ws / "scripts/ci/a.sh").exists())

    def test_skipped_mirror_checkout_allows_later_fallback(self):
        r, ws, _, _ = self.run_overlay(no_checkout=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse((ws / "scripts/ci").exists())

    def test_fetch_failure_names_the_job_and_keeps_the_copy(self):
        r, ws, _, _ = self.run_overlay(remote_missing=True)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("::error::retry-nightly-next could not fetch cmux's ci-infra", r.stdout)
        self.assertEqual((ws / "scripts/ci/a.sh").read_text(), "old\n")

    def test_no_stamp_stops_the_job(self):
        r, ws, _, _ = self.run_overlay(no_stamp=True)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("no .cmux-infra-sha stamp", r.stdout)
        self.assertEqual((ws / "scripts/ci/a.sh").read_text(), "old\n")

    def test_stalled_fetch_fails_by_name_before_the_step_timeout(self):
        # OVERLAY_DEADLINE (run 48387601083): a stalled network call must end inside the budget with a named error.
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp, True)
        real = shutil.which("git")
        (tmp / "git").write_text("#!/bin/bash\n"
                                 "for a in \"$@\"; do case $a in fetch) exec sleep 300 ;; esac; done\n"
                                 f"exec {real} \"$@\"\n")
        (tmp / "git").chmod(0o755)
        start = time.monotonic()
        r, ws, _, _ = self.run_overlay({"CI_INFRA_OVERLAY_BUDGET_S": "2"}, path_prefix=f"{tmp}:")
        self.assertLess(time.monotonic() - start, 30, r.stderr)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("could not fetch cmux's ci-infra refs/heads/ci-infra/stable", r.stdout)
        self.assertIn("fetch try 1 stalled past", r.stderr)
        self.assertEqual((ws / "scripts/ci/a.sh").read_text(), "old\n")

    def test_overlay_budget_ends_before_the_step_timeout(self):
        budget = int(re.search(r"CI_INFRA_OVERLAY_BUDGET_S:-(\d+)", SCRIPT).group(1))
        minutes = int(re.search(r"timeout-minutes: (\d+)", (HERE / "live_ref_steps.py").read_text()).group(1))
        self.assertLessEqual(budget + 15, minutes * 60)
        for line in SCRIPT.splitlines():
            if re.search(r"\b(ls-remote|fetch -q)\b", line) and not line.lstrip().startswith("#"):
                self.assertIn("bounded ", line, line)

    def test_generated_step_is_the_script_with_no_secret(self):
        out, _ = M["apply"](WF, SCRIPT)
        self.assertNotIn("continue-on-error: true", out)
        self.assertNotIn("secrets.", out)
        self.assertIn("\n".join("          " + l if l else "" for l in SCRIPT.rstrip("\n").split("\n")), out)


class StalledFetchStillLaysTheTree(unittest.TestCase):
    """Run 48429980608: checkout's lazy promisor blob fetch stalled (curl 28) and nothing retried it. Each fetch is now
    capped and retried, blobs come in one batch, checkout never fetches lazily: one stalled fetch still lays the tree."""

    def lay(self, stall_at):
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp, True)
        (tmp / "bin").mkdir()
        real = shutil.which("git")
        (tmp / "bin/git").write_text(
            "#!/bin/bash\n"
            'if [[ " $* " == *" fetch "* ]]; then\n'
            '  n=$(( $(cat "$FETCH_TEST_DIR/n" 2>/dev/null || echo 0) + 1 ))\n'
            '  echo "$n" > "$FETCH_TEST_DIR/n"\n'
            f'  if [ "$n" = {stall_at} ]; then\n'
            '    if [[ " $* " == *" --depth=1 "* ]]; then : > "$2/.git/shallow.lock"; fi\n'
            '    exec sleep 60\n'
            '  fi\n'
            'fi\n'
            f'exec "{real}" "$@"\n')
        (tmp / "bin/git").chmod(0o755)
        start = time.monotonic()
        r, ws, _, _ = Overlay.run_overlay(self, {"FETCH_TEST_DIR": str(tmp), "CI_INFRA_FETCH_CAP_S": "2"},
                                          path_prefix=f"{tmp / 'bin'}:")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertLess(time.monotonic() - start, 40, r.stderr)
        self.assertIn("stalled past its 2 s bound", r.stderr)
        self.assertEqual((ws / "scripts/ci/a.sh").read_text(), "new\n")

    def test_stalled_tree_fetch_is_retried(self):
        self.lay(1)

    def test_stalled_blob_fetch_is_retried(self):
        self.lay(2)

    def test_checkout_never_fetches_lazily(self):
        self.assertIn("GIT_NO_LAZY_FETCH=1", SCRIPT)
        self.assertIn("--no-write-fetch-head --filter=blob:none --refetch \"$u\" $oids", SCRIPT)
        self.assertNotIn("g checkout -q --detach FETCH_HEAD", SCRIPT)


class CheckRatchetTest(unittest.TestCase):
    def run_check(self, name, text):
        d = Path(tempfile.mkdtemp())
        f = d / name
        f.write_text(text)
        try:
            return M["main"](["--check", str(f)])
        finally:
            shutil.rmtree(d)

    def test_wired_list_is_pinned(self):
        self.assertEqual(M["WIRED"], ("nightly.yml",))

    def test_wired_workflow_missing_a_step_goes_red(self):
        fixed, _ = M["apply"](WF, SCRIPT)
        self.assertEqual(self.run_check("nightly.yml", fixed), 0)
        broken = re.sub(r"(?m)^\s*- \*ci-infra-scripts\s*\n", "", fixed)
        self.assertNotEqual(broken, fixed)
        self.assertIn("- &ci-infra-scripts", broken)
        self.assertEqual(self.run_check("nightly.yml", broken), 1)

    def test_unlisted_workflow_is_not_checked(self):
        self.assertEqual(self.run_check("other.yml", WF), 0)

    def test_listed_workflow_not_wired_yet_is_skipped(self):
        self.assertEqual(self.run_check("nightly.yml", WF), 0)


ONCE = """\
on: push
jobs:
  a:
    runs-on: x
    steps:
      - &co
        name: Checkout
        uses: &a-checkout actions/checkout@0123456789012345678901234567890123456789 # v6
      - name: Checkout build ref (warm nightly-next builder)
        run: bash .publish-tooling/scripts/ci/nightly-steps/warm-checkout.sh
      - run: echo a
  b:
    runs-on: x
    steps:
      # No live-ref step: a guest leg with no secrets.
      - *co
      - run: echo b
"""


class OncePerJob(unittest.TestCase):
    """cmux#78933: nightly.yml runs the overlay once per job (Leo: "stop having these jobs have so much duplication")."""

    def test_one_overlay_after_the_last_tree_step_and_opt_out_honored(self):
        out, n = M["apply"](ONCE, SCRIPT, once_per_job=True)
        self.assertEqual(n, 1)
        self.assertEqual(out.count("- &ci-infra-scripts"), 1)
        self.assertNotIn("- *ci-infra-scripts", out)
        self.assertLess(out.index("warm-checkout.sh"), out.index("- &ci-infra-scripts"))
        self.assertLess(out.index("- &ci-infra-scripts"), out.index("echo a"))
        self.assertNotIn("ci-infra-scripts", out[out.index("  b:"):])
        self.assertEqual(M["apply"](out, SCRIPT, once_per_job=True), (out, 0))

    def test_one_overlay_after_any_tree_step_of_the_job_passes(self):
        out, _ = M["apply"](ONCE, SCRIPT, once_per_job=True)
        later = out.replace("      - run: echo a", "      - *co\n      - run: echo a", 1)
        self.assertNotEqual(later, out)
        self.assertEqual(M["apply"](later, SCRIPT, once_per_job=True)[1], 0)
        self.assertGreater(M["apply"](later, SCRIPT)[1], 0)  # the every-step rule still wants one after it

    def test_nightly_check_is_once_per_job_and_catches_a_job_without_one(self):
        out, _ = M["apply"](ONCE, SCRIPT, once_per_job=True)
        check = CheckRatchetTest().run_check
        self.assertEqual(check("nightly.yml", out), 0)
        self.assertEqual(check("nightly.yml", out.replace("# No live-ref step", "# a leg")), 1)
        linked = out.replace("# No live-ref step: a guest leg with no secrets.",
                             "# Why: docs/ci/notes/2026-12-11-no-live-ref-step-the-leg.md")
        self.assertNotEqual(linked, out)
        self.assertEqual(check("nightly.yml", linked), 0)
        self.assertEqual(M["ONCE_PER_JOB"], ("nightly.yml",))


def _available_cpus() -> int:
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        try:
            quota = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            period = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


def _run_one_live_ref_test(
    item: tuple[str, str],
) -> tuple[int, list[tuple[str, str]], list[tuple[str, str]], int, int, int]:
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TextTestRunner(stream=io.StringIO(), verbosity=0).run(suite)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main() -> int:
    t0 = time.perf_counter()
    loader = unittest.defaultTestLoader
    work: list[tuple[str, str]] = []
    for obj in list(globals().values()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))

    # Schedule the longest stalled-fetch wait cases first so they overlap with the rest of the suite.
    def _priority(item: tuple[str, str]) -> tuple[int, str, str]:
        cls_name, method_name = item
        if cls_name == "StalledFetchStillLaysTheTree" and "stalled" in method_name:
            return (0, cls_name, method_name)
        if cls_name == "Overlay" and "stalled" in method_name:
            return (1, cls_name, method_name)
        if cls_name == "Overlay":
            return (2, cls_name, method_name)
        return (3, cls_name, method_name)

    work.sort(key=_priority)
    workers = min(len(work), min(_available_cpus(), 8))

    total_run = 0
    all_failures: list[tuple[str, str]] = []
    all_errors: list[tuple[str, str]] = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    setUpModule()
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_live_ref_test, work, chunksize=1):
                total_run += ran
                all_failures.extend(fails)
                all_errors.extend(errs)
                total_skipped += sk
                total_xfail += xf
                total_xpass += xp
        except BaseException:
            pool.terminate()
            pool.join()  # bounded: fork workers run finite overlay/unit tests
            raise
        else:
            pool.close()
            pool.join()  # bounded: fork workers run finite overlay/unit tests
    finally:
        tearDownModule()

    elapsed = time.perf_counter() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    if not ok:
        out.write("FAILED")
        if all_failures:
            infos.append(f"failures={len(all_failures)}")
        if all_errors:
            infos.append(f"errors={len(all_errors)}")
    else:
        out.write("OK")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        len(sys.argv) == 1
        and os.environ.get("TEST_LIVE_REF_STEPS_SERIAL") != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
