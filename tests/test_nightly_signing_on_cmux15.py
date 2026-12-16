#!/usr/bin/env python3
"""nightly-next's signing and publishing jobs sign on cmux15 first.

Lawrence, 2026-11-04: "reserve cmux15". A signing job takes the whole mini (glaeda's exclusive
class). On a shared PR mini's nightly slot it had to drain every running PR and DEV job first, for
up to an hour, and was then refused. cmux15 is already nightly-only and runs no PR or DEV build, and
glaeda's runner.trustedNextSigning gives its trusted main runners the label
glaeda-trusted-next-signing and admits exactly nightly.yml's signing jobs on the nightly-next push
there (teamleaderleo/glaeda scripts/glaeda-cmux-runner-hook TRUSTED_NEXT_SIGNING).

1. On a nightly-next push, every nightly.yml signing job (signing_runner.SIGNING_JOBS) takes its pick's pin on
   the pick's attempt, which names only the signer's runners, and otherwise the signer's label,
   glaeda-trusted-next-signing. The label is a literal: no repository variable chooses where signing secrets go,
   so a stale or drifted CI_NIGHTLY_SIGN_RUNNER cannot move them.
2. Any other event or ref (a dispatch, main's schedule) takes the same route: glaeda admits only the exact
   nightly-next push on the signer, so such a job is refused and fails closed rather than reaching a shared mini.
   republish-nightly-deltas is the exception: on every ref and attempt it takes the nightly's reserved Linux
   label cmux-need-xl, which no pull request job may name,
   so its rate-limit waits never hold the signer. #75070 folded its signer arm (vars.NIGHTLY_NEXT_REPUBLISH_ON_SIGNER,
   set nowhere) out, and #75351 moved the JIT label it took (offline under the cost ceiling) to the reserved one.
3. One-mini mode (vars.CI_NIGHTLY_MINI set, tests/test_nightly_one_mini.py) overrides 2: Lawrence,
   2026-11-04, the whole nightly builds on one Mac mini, so every event signs on the signer's label. The delta
   republisher still takes reserved Linux.
4. No signing job ever resolves to a shared label (a nightly slot, side, root or std pool, the nightly-only pool)
   on any event or attempt: those run on minis whose other runners take pull request jobs as the same user.
   promote-nightly-next keeps its earlier route: it runs only on a dispatch of main, which the signer's hook
   refuses, and main's own nightly.yml routes it there.
5. The GitHub-release upload (publish-nightly-next-github) is no signing job: it holds the release App key and
   signs nothing, and on the signer it held cmux15 whole while the next signs waited (run 41900945757; 289-406 s a
   build in runs 42547726872-42563930397). Leo, 2026-11-08: "no. if this is still a good idea, we can still do
   it." It runs on an ephemeral one-job JIT VM (cmux-need-secret-nightly, every attempt; GitHub-hosted Ubuntu until
   2026-11-21) in release-next, as publish-release-notes does with the same key, and never on a mini, shared or not.
"""

from __future__ import annotations

import json
import random
import re
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
try:  # the readers' new home once the cmux-infra pin carries it; the retired guard's file until then
    from fork_runner_routing import parse_expression  # noqa: E402
except ModuleNotFoundError:
    from test_ci_fork_runner_routing import parse_expression  # noqa: E402
from test_nightly_trusted_routing import JIT_ARM, RESERVED_LINUX, evaluate  # noqa: E402
import test_nightly_never_blacksmith as never_blacksmith  # noqa: E402
from test_nightly_never_blacksmith import manaflow_route  # noqa: E402

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/ci"))
from signing_runner import SIGNING_JOBS  # noqa: E402

DRIFTED = ("glaeda-nightly-std-xcode-26.6", "glaeda-side-std-xcode-26.6")
LABELS = ("glaeda-trusted-next-signing", "mac-trusted-signing")
LABEL = ("mac-trusted-signing" if "'mac-trusted-signing'" in manaflow_route("build-sign-notarize-nightly")
         else "glaeda-trusted-next-signing")
# Upload-only publisher: it holds the release App key and signs nothing, so it runs on the nightly's reserved Linux
# label, off the signer (5; #75351 moved it there from the JIT label).
UPLOADS = ("publish-nightly-next-github",)
# The delta republisher uploads to R2 and the feed. Its route stays on reserved Linux across test categories.
REPUBLISH = "republish-nightly-deltas"
# signing_runner.SIGNING_JOBS names the keychain jobs; promote-nightly-next keeps its earlier route
# (test_promote_keeps_its_earlier_route)
JOBS = tuple(SIGNING_JOBS["nightly.yml"])
# The push branch these routes had: it came before the pick, so a push never used the pick's pin.
PREFIX = "github.event_name == 'push' && github.ref == 'refs/heads/nightly-next' && "
PIN = f'["{LABEL}","glaeda-runner-test-host-1-glaeda-2"]'


def route(name: str, context: dict) -> object:
    source = manaflow_route(name).strip()
    return evaluate(parse_expression(source.removeprefix("${{").removesuffix("}}").strip()), context)


class SigningOnCmux15Test(unittest.TestCase):
    def test_a_nightly_next_push_takes_the_pick_then_the_signer(self) -> None:
        # Ten since #57000 moved post-feed deltas into their own signing job; nine since #62030 moved
        # keep-published-dsyms off the signer to the one-job JIT VM;
        # ten again since #63757 added nightly-next-hedge; seven since #78425 moved generate-nightly-deltas,
        # republish-nightly-deltas and nightly-next-deltas off the signers to the shared Mac nightly pool;
        # seven (eight less the hedge) since #78479, when the hedge left the signers (signing_runner.SIGNING_JOBS from the cmux-infra pin).
        # Eight: #79999 returned generate-nightly-deltas and nightly-next-deltas to the signer; #78479 moved nightly-next-hedge off it.
        # Seven since cmux#80769: publish-nightly publishes from the one-job secret Linux VM, off the signer.
        self.assertEqual(len(JOBS), 7)
        self.assertNotIn("publish-nightly", JOBS)
        self.assertNotIn(REPUBLISH, JOBS)
        self.assertNotIn("nightly-next-hedge", JOBS)
        rng = random.Random(15)
        for name in JOBS:
            source = manaflow_route(name)
            self.assertNotIn(PREFIX, source, name)
            for _ in range(200):
                context = never_blacksmith.sample(source, rng)
                context.update({"github.event_name": "push", "github.ref": "refs/heads/nightly-next",
                                "github.ref_name": "nightly-next", "vars.CI_NIGHTLY_MINI": "",
                                "vars.CI_NIGHTLY_SIGN_RUNNER": rng.choice((LABEL, "", *DRIFTED)), "github.run_attempt": 1,
                                # The folded switch (#75070) must not bring republish back to the signer.
                                "vars.NIGHTLY_NEXT_REPUBLISH_ON_SIGNER": "on"})
                if name == REPUBLISH:
                    with self.subTest(job=name, off_signer=True):
                        self.assertEqual(route(name, context), RESERVED_LINUX)
                    continue
                outputs = [ref for ref in context if ref.endswith((".outputs.sign_owned", ".outputs.sign_owned_pool",
                                                                   ".outputs.pin"))]
                for ref in context:
                    if ref.endswith(".outputs.attempt"):
                        context[ref] = 1
                # The pick's pin wins: it names only the signer's runners.
                # nightly-next-one's signer pick (note-33) prints the same shape of pin.
                for ref in outputs:
                    context[ref] = PIN if ref.endswith((".outputs.sign_owned", ".outputs.pin")) else LABEL
                expected = (json.loads(PIN) if any(ref.endswith((".outputs.sign_owned", ".outputs.pin")) for ref in outputs)
                            else LABEL)
                with self.subTest(job=name, picked=True):
                    self.assertEqual(route(name, context), expected)
                # No pick: the signer's label.
                for ref in outputs:
                    context[ref] = ""
                with self.subTest(job=name, picked=False):
                    self.assertEqual(route(name, context), LABEL)

    def test_other_events_keep_their_earlier_route(self) -> None:
        rng = random.Random(16)
        for name in JOBS:
            source = manaflow_route(name)
            earlier = source.replace(PREFIX, "")
            for event, ref in (("workflow_dispatch", "refs/heads/nightly-next"), ("schedule", "refs/heads/main"),
                               ("push", "refs/heads/main")):
                for _ in range(50):
                    context = never_blacksmith.sample(source, rng)
                    context.update({"github.event_name": event, "github.ref": ref,
                                    "github.ref_name": ref.removeprefix("refs/heads/"),
                                    "vars.CI_NIGHTLY_SIGN_RUNNER": rng.choice(("", LABEL, *DRIFTED)),
                                    "vars.CI_NIGHTLY_MINI": ""})
                    expected = evaluate(parse_expression(
                        earlier.strip().removeprefix("${{").removesuffix("}}").strip()), context)
                    with self.subTest(job=name, event=event, ref=ref):
                        self.assertEqual(route(name, context), expected)
                    # One-mini mode: every event signs on the one nightly mini.
                    context.update({"vars.CI_NIGHTLY_SIGN_RUNNER": rng.choice((LABEL, "", *DRIFTED)),
                                    "vars.CI_NIGHTLY_MINI": "glaeda-nightly-mini"})
                    with self.subTest(job=name, event=event, ref=ref, mode="one-mini"):
                        expected = RESERVED_LINUX if name == REPUBLISH else LABEL
                        self.assertEqual(route(name, context), expected)

    def test_the_release_uploads_leave_the_signer(self) -> None:
        for name in UPLOADS:
            source = manaflow_route(name)
            with self.subTest(job=name):
                self.assertNotIn(name, SIGNING_JOBS["nightly.yml"])
                # Every attempt takes the nightly's reserved Linux label: never hosted, never Blacksmith, never a mini.
                self.assertEqual(source.strip(), "${{  '" + RESERVED_LINUX + "' }}")
                self.assertNotIn(JIT_ARM.strip(), source)
                self.assertNotRegex(source, r"ubuntu-|blacksmith")
                self.assertNotIn(LABEL, source)
                self.assertNotIn("CI_NIGHTLY_MINI", source)

    def test_no_signing_job_ever_resolves_to_a_shared_label(self) -> None:
        # The pickers offer only the signer's label (test_ci_signing_owned_mac), so their outputs are a signer pin or
        # empty; every shared variable holds a shared label, and CI_NIGHTLY_SIGN_RUNNER and CI_NIGHTLY_SIGNING_POOL may
        # have drifted to one. Every event, ref and attempt still ends on the signer.
        shared = re.compile(r"glaeda-(?:aws-)?(?:nightly|side|root|gui|session|fast|dev)-|glaeda-(?:xl|std|light)-xcode-")
        rng = random.Random(20261104)
        for name in SIGNING_JOBS["nightly.yml"]:
            with self.subTest(job=name):
                self.assertNotRegex(manaflow_route(name), r"vars\.CI_NIGHTLY_SIGN(?:ING_POOL|_RUNNER)\b")
        # promote-nightly-next is left out: it runs only on a workflow_dispatch of main, which the signer's hook
        # refuses (trusted_refusal admits push and schedule), and main's own nightly.yml routes it; this file keeps
        # its earlier route (test_promote_keeps_its_earlier_route).
        for name in SIGNING_JOBS["nightly.yml"]:
            source = manaflow_route(name)
            for _ in range(400):
                context = never_blacksmith.sample(source, rng)
                for ref in context:
                    if ref.endswith((".outputs.sign_owned", ".outputs.pin")):
                        context[ref] = rng.choice((PIN, PIN.replace("test-host-1", "test-host-2"), f'["{LABEL}"]', ""))
                    elif ref.endswith(".outputs.sign_owned_pool"):
                        context[ref] = rng.choice((LABEL, ""))
                # A stale or drifted variable must not choose the label: both may hold a shared one.
                context.update({"vars.CI_NIGHTLY_SIGN_RUNNER": rng.choice((LABEL, "", *DRIFTED)),
                                "vars.CI_NIGHTLY_MINI": rng.choice(("glaeda-nightly-mini", "")),
                                "vars.CI_NIGHTLY_SIGNING_POOL": rng.choice((LABEL, "", *DRIFTED)),
                                "vars.CI_NIGHTLY_NEXT_BUILD_RUNNER": "glaeda-nightly-std-xcode-26.6",
                                "vars.CI_SIDE_LANE_RUNNER": "glaeda-side-std-xcode-26.6",
                                "vars.CI_NIGHTLY_ONLY_RUNNER": "glaeda-nightly-only-m4pro"})
                value = route(name, context)
                if name == REPUBLISH:
                    # The nightly's reserved Linux label, which no pull request job may name, never a shared mini,
                    # so its rate-limit waits stay off the signer.
                    with self.subTest(job=name, context=context):
                        self.assertEqual(value, RESERVED_LINUX)
                    continue
                labels = value if isinstance(value, list) else [value]
                with self.subTest(job=name, context=context):
                    self.assertTrue(labels)
                    self.assertEqual(labels[0], LABEL, "a pin always starts with the literal signer label")
                    for label in labels:
                        self.assertFalse(shared.match(str(label)), label)
                        # A signer runner: cmux15's, or ultra1's (nightly-next-one's second signer, note-33).
                        self.assertTrue(label == LABEL or str(label).startswith(("glaeda-runner-test-host-1-",
                                                                                  "glaeda-runner-test-host-2-")), label)

    def test_nightly_next_and_deltas_use_only_the_current_trusted_signer_pick(self) -> None:
        pick = "needs.pick-nightly-next-signer.outputs"
        secondary = f'["{LABEL}","glaeda-runner-test-host-2-glaeda"]'
        cases = (
            ("current trusted pick", secondary, 2, json.loads(secondary)),
            ("stale trusted pick", secondary, 1, LABEL),
            ("missing pick", "", 2, LABEL),
            ("signer label alone", f'["{LABEL}"]', 2, LABEL),
            ("foreign label", '["glaeda-side-std-xcode-26.6"]', 2, LABEL),
        )
        for case, pin, attempt, expected in cases:
            context = {"github.repository_owner": "manaflow-ai", "github.run_attempt": 2,
                       f"{pick}.pin": pin, f"{pick}.attempt": attempt}
            for job in ("nightly-next-one", "nightly-next-deltas"):
                with self.subTest(case=case, job=job):
                    self.assertEqual(route(job, context), expected)

    def test_promote_keeps_its_earlier_route(self) -> None:
        # #75070 folded the one-mini arm (vars.CI_NIGHTLY_MINI, set nowhere) out; the rest is the earlier route.
        # #80049 added the leading rc-dry arm: an rc-dry/** run signs and publishes nothing, so it takes the general
        # mac-std pool, never the signer (tests/test_nightly_rc_dry_publishes_nothing.py guards that). #80173: an
        # rc_dry=intel dispatch is the same dry run on any branch, so the arm reads that input too. The signer
        # arm (CI_NIGHTLY_SIGN_RUNNER on nightly-next pushes) and the mac-nightly fallback are unchanged.
        self.assertEqual(manaflow_route("promote-nightly-next").strip(),
                         "${{ (startsWith(github.ref, 'refs/heads/rc-dry/') || inputs.rc_dry == 'intel') && github.repository_owner == 'manaflow-ai' && "
                         "'mac-std' ||  github.event_name == 'push' && github.ref == 'refs/heads/nightly-next' && "
                         "vars.CI_NIGHTLY_SIGN_RUNNER || "
                         "'mac-nightly' }}")


if __name__ == "__main__":
    unittest.main()
