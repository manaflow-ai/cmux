#!/usr/bin/env python3
"""Deterministic virtual-clock tests for .github/scripts/nightly/nightly_state_machine.py.

Verifies the RFD 0026 typed state machine (Phase/Event/Effect enums, explicit transition table,
named refusals, zero wildcard arms), deterministic VirtualClock timers (push throttle, hedge stall
detection, rate-limit wait deadlines, loop retry budget), RFD 0283 monotonic pointer promotion over
write-once builds/app/<digest>/manifest.json, RFD 0272 direct controller execution with zero YAML,
and every CLI subcommand extracted from nightly.yml.
"""
from __future__ import annotations

import functools
import itertools
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / ".github" / "scripts" / "nightly" / "nightly_state_machine.py"
sys.path.insert(0, str(ROOT / ".github" / "scripts" / "nightly"))

import nightly_state_machine as nsm  # noqa: E402


SHA_A = "a" * 40
SHA_B = "b" * 40
SHA_C = "c" * 40
SHA_D = "d" * 40
DIG_1 = "1" * 64
DIG_2 = "2" * 64
DIG_3 = "3" * 64


class WorkflowGateParityTests(unittest.TestCase):
    def test_derived_outputs_match_nightly_sim(self) -> None:
        # Use the simulator's expression semantics against the checked-in workflow.
        sys.path.insert(0, str(ROOT / "scripts" / "nightly-sim"))
        try:
            import sim
        finally:
            sys.path.pop(0)
        outputs = sim.load_yaml(sim.DEFAULT_WORKFLOW)["jobs"]["decide"]["outputs"]
        names = ("should_build", "decision_reason", "should_publish", "no_publish",
                 "manual_source_admission", "push_like", "optional_variants")
        github = {"repository": "manaflow-ai/cmux", "ref": "refs/heads/nightly-next",
                  "event_name": "workflow_dispatch"}
        defaults = {"track": "nightly-next", "should_build": "true", "should_publish": "true",
                    "decision_reason": "build ✓", "optional_variants": '["arm64","x86_64"]'}

        def check(context=github, inputs=None, decide=defaults, skip="", outcome="", pin=""):
            inputs = inputs or {}
            steps = {"decide": {"outputs": decide}, "saved-data": {"outcome": outcome},
                     "app-input-digest": {"outputs": {"skip_unchanged": skip}},
                     "prepare": {"outputs": {"pin": pin}}}
            ev = sim.expr.Evaluator({"github": context, "inputs": inputs, "steps": steps})
            expected = {key: sim.expr.to_string(sim.expr.render(outputs[key], ev)) for key in names}
            actual = nsm.decide_output_strings(
                github=context, inputs=inputs, decide=decide, skip_unchanged=skip,
                saved_data_outcome=outcome, rc_prepare_pin=pin)
            self.assertEqual(actual, expected, (context, inputs, steps))

        check(decide={})
        for key in github:
            check(context={**github, key: "other"})
        check(context={**github, "event_name": "push"})
        check(context={**github, "repository": "Manaflow-AI/cmux"})
        for key in ("nightly_next_loop_retry", "nightly_next_unsigned_run"):
            check(inputs={key: "123"})
        for key in ("one_job", "fast_build", "build_only", "continue_only", "republish_run", "track"):
            check(decide={**defaults, key: "true"})
        for build, publish, no_publish in itertools.product(("", "true", "false", "TRUE"), repeat=3):
            for skip, failed, dry, rc, pin in itertools.product((False, True), repeat=5):
                check(inputs={"rc_dry": "prepare" if dry else ""},
                      decide={**defaults, "should_build": build, "should_publish": publish,
                              "no_publish": no_publish, "rc_dry_run": str(rc).lower()},
                      skip=str(skip).lower(), outcome="failure" if failed else "success",
                      pin=SHA_A if pin else "")


class TransitionTableTests(unittest.TestCase):
    def test_table_has_no_terminal_outgoing_transitions_and_exports_deterministically(self) -> None:
        for (src, event), dst in nsm.TRANSITIONS.items():
            self.assertIsInstance(src, nsm.Phase)
            self.assertIsInstance(event, nsm.EventKind)
            self.assertIsInstance(dst, nsm.Phase)
            self.assertNotIn(src, nsm.TERMINAL_PHASES, f"terminal phase {src} must not transition on {event}")

        exported_a = nsm.export_transition_table()
        exported_b = nsm.export_transition_table()
        self.assertEqual(exported_a, exported_b)
        self.assertEqual(exported_a["schema_version"], 1)
        self.assertEqual(len(exported_a["transitions"]), len(nsm.TRANSITIONS))
        self.assertIn("pointer_moving", exported_a["phases"])

    def test_illegal_transition_raises_named_refusal(self) -> None:
        state = nsm.NightlyState(phase=nsm.Phase.IDLE, track=nsm.Track.NIGHTLY_NEXT, head_sha=SHA_A)
        with self.assertRaises(nsm.TransitionRefusal) as ctx:
            nsm.step(state, nsm.NightlyEvent(nsm.EventKind.PUBLISH_SUCCEEDED), now_s=100.0)
        self.assertEqual(ctx.exception.phase, nsm.Phase.IDLE)
        self.assertEqual(ctx.exception.event, nsm.EventKind.PUBLISH_SUCCEEDED)
        self.assertIn("idle", ctx.exception.reason)

    def test_terminal_phase_refuses_every_event(self) -> None:
        for terminal in nsm.TERMINAL_PHASES:
            state = nsm.NightlyState(phase=terminal, track=nsm.Track.NIGHTLY_NEXT, head_sha=SHA_A)
            with self.assertRaises(nsm.TransitionRefusal) as ctx:
                nsm.step(state, nsm.NightlyEvent(nsm.EventKind.RUN_STARTED), now_s=500.0)
            self.assertIn("terminal", ctx.exception.reason)


class VirtualClockLifecycleTests(unittest.TestCase):
    def test_one_job_happy_path_push_to_published(self) -> None:
        clock = nsm.VirtualClock(1_000.0)
        ctrl = nsm.NightlyController(
            nsm.NightlyState(
                track=nsm.Track.NIGHTLY_NEXT,
                mode=nsm.RunMode.PUSH,
                head_sha=SHA_A,
                job_end_epoch_s=4_000.0,
            ),
            clock=clock,
        )
        ctrl.dispatch(nsm.EventKind.RUN_STARTED)
        clock.advance(5.0)
        ctrl.dispatch(nsm.EventKind.PREFLIGHT_PASSED)
        clock.advance(12.0)
        ctrl.dispatch(nsm.EventKind.DECIDE_ONE_JOB, build_sha=SHA_A)
        clock.advance(10.0)
        ctrl.dispatch(nsm.EventKind.SOURCE_ADMITTED, build_sha=SHA_A)
        clock.advance(15.0)
        ctrl.dispatch(nsm.EventKind.BUILD_RESOLVED, build_sha=SHA_A)
        clock.advance(600.0)
        ctrl.dispatch(nsm.EventKind.BUILD_SUCCEEDED)
        clock.advance(300.0)
        ctrl.dispatch(nsm.EventKind.SIGN_NOTARIZE_SUCCEEDED)
        clock.advance(20.0)
        effects = ctrl.dispatch(nsm.EventKind.PUBLISH_SUCCEEDED, published_sha=SHA_A)
        self.assertEqual(ctrl.state.phase, nsm.Phase.POST_PUBLISH)
        self.assertTrue(any(e.kind == nsm.EffectKind.WRITE_PUBLISHED_RECORD for e in effects))
        clock.advance(40.0)
        tail_effects = ctrl.dispatch(nsm.EventKind.POST_PUBLISH_SUCCEEDED)
        self.assertEqual(ctrl.state.phase, nsm.Phase.PUBLISHED)
        self.assertTrue(any(e.kind == nsm.EffectKind.CLOSE_FAILURE_ISSUE for e in tail_effects))
        self.assertEqual(ctrl.state.published_sha, SHA_A)
        self.assertEqual(ctrl.state.last_published_at_s, 1_962.0)

    def test_notary_paused_halts_before_notarization(self) -> None:
        clock = nsm.VirtualClock(2_000.0)
        ctrl = nsm.NightlyController(
            nsm.NightlyState(
                track=nsm.Track.NIGHTLY_NEXT,
                mode=nsm.RunMode.DISPATCH,
                head_sha=SHA_A,
                notary_paused=True,
            ),
            clock=clock,
        )
        ctrl.dispatch(nsm.EventKind.RUN_STARTED)
        ctrl.dispatch(nsm.EventKind.PREFLIGHT_PASSED)
        ctrl.dispatch(nsm.EventKind.DECIDE_BUILD, build_sha=SHA_A)
        ctrl.dispatch(nsm.EventKind.BUILD_RESOLVED, build_sha=SHA_A)
        ctrl.dispatch(nsm.EventKind.BUILD_SUCCEEDED)
        effects = ctrl.dispatch(nsm.EventKind.SIGN_NOTARIZE_PAUSED)
        self.assertEqual(ctrl.state.phase, nsm.Phase.SKIPPED)
        self.assertTrue(any(e.kind == nsm.EffectKind.HALT_NOTARY_PAUSED for e in effects))

    def test_hedge_stall_timer_and_hedge_win_transition(self) -> None:
        self.assertEqual(
            nsm.should_trigger_hedge(primary_started_at_s=100.0, now_s=399.0, in_setup=True),
            (False, "primary within setup window"),
        )
        self.assertTrue(nsm.should_trigger_hedge(primary_started_at_s=100.0, now_s=400.0, in_setup=True)[0])
        self.assertFalse(nsm.should_trigger_hedge(primary_started_at_s=100.0, now_s=1899.0, in_setup=False)[0])
        self.assertTrue(nsm.should_trigger_hedge(primary_started_at_s=100.0, now_s=1900.0, in_setup=False)[0])

        clock = nsm.VirtualClock(100.0)
        ctrl = nsm.NightlyController(
            nsm.NightlyState(phase=nsm.Phase.BUILDING, track=nsm.Track.NIGHTLY_NEXT, head_sha=SHA_A, build_sha=SHA_A),
            clock=clock,
        )
        clock.advance(310.0)
        effects = ctrl.dispatch(nsm.EventKind.HEDGE_PLACED, hedge_host="signer-b")
        self.assertEqual(ctrl.state.phase, nsm.Phase.HEDGING)
        self.assertTrue(ctrl.state.hedge_placed)
        self.assertEqual(ctrl.state.hedge_host, "signer-b")
        self.assertTrue(any(e.kind == nsm.EffectKind.PLACE_HEDGE for e in effects))
        clock.advance(500.0)
        ctrl.dispatch(nsm.EventKind.HEDGE_WON)
        self.assertEqual(ctrl.state.phase, nsm.Phase.SIGNING_NOTARIZING)

    def test_push_throttle_and_rate_limit_deadlines_on_virtual_clock(self) -> None:
        throttled, rem = nsm.is_push_throttled(1000.0, 4600.0, min_interval_hours=2.0)
        self.assertTrue(throttled)
        self.assertEqual(rem, 3600.0)

        throttled, rem = nsm.is_push_throttled(1000.0, 8200.0, min_interval_hours=2.0)
        self.assertFalse(throttled)
        self.assertEqual(rem, 0.0)

        throttled, _ = nsm.is_push_throttled(1000.0, 1005.0, min_interval_hours=2.0, force=True)
        self.assertFalse(throttled)

        wait_ok = nsm.compute_rate_limit_wait(now_s=1000.0, job_end_epoch_s=2000.0, retry_after_s=120.0)
        self.assertTrue(wait_ok.should_wait)
        self.assertEqual(wait_ok.wait_s, 120.0)

        wait_too_long = nsm.compute_rate_limit_wait(now_s=1000.0, job_end_epoch_s=1200.0, reset_epoch_s=1500.0)
        self.assertFalse(wait_too_long.should_wait)
        self.assertIn("JOB_END_EPOCH", wait_too_long.reason)

    def test_retry_budget_and_webview_red_refusal(self) -> None:
        v_ok = nsm.should_retry_nightly_next(
            preflight_ok=True,
            ref="refs/heads/nightly-next",
            push_like=True,
            superseded=False,
            already_published=False,
            admitted_published=False,
            track=nsm.Track.NIGHTLY_NEXT,
            should_build=True,
            should_publish=True,
            no_publish=False,
            publish_succeeded=False,
            one_job_succeeded=False,
            presign_webview_red=False,
            early_webview_red_sha="",
            build_sha=SHA_A,
            current_loop_retry=0,
        )
        self.assertTrue(v_ok.should_retry)
        self.assertEqual(v_ok.next_retry, 1)

        v_webview = nsm.should_retry_nightly_next(
            preflight_ok=True,
            ref="refs/heads/nightly-next",
            push_like=True,
            superseded=False,
            already_published=False,
            admitted_published=False,
            track=nsm.Track.NIGHTLY_NEXT,
            should_build=True,
            should_publish=True,
            no_publish=False,
            publish_succeeded=False,
            one_job_succeeded=False,
            presign_webview_red=False,
            early_webview_red_sha=SHA_A,
            build_sha=SHA_A,
            current_loop_retry=0,
        )
        self.assertFalse(v_webview.should_retry)
        self.assertIn("webview", v_webview.reason)

        v_exhausted = nsm.should_retry_nightly_next(
            preflight_ok=True,
            ref="refs/heads/nightly-next",
            push_like=True,
            superseded=False,
            already_published=False,
            admitted_published=False,
            track=nsm.Track.NIGHTLY_NEXT,
            should_build=True,
            should_publish=True,
            no_publish=False,
            publish_succeeded=False,
            one_job_succeeded=False,
            presign_webview_red=False,
            early_webview_red_sha="",
            build_sha=SHA_A,
            current_loop_retry=2,
        )
        self.assertFalse(v_exhausted.should_retry)
        self.assertIn("budget", v_exhausted.reason)

    def test_recovery_and_republish_and_cancellation_paths(self) -> None:
        clock = nsm.VirtualClock(500.0)
        ctrl = nsm.NightlyController(nsm.NightlyState(track=nsm.Track.NIGHTLY_NEXT, head_sha=SHA_A), clock=clock)
        ctrl.dispatch(nsm.EventKind.RUN_STARTED)
        ctrl.dispatch(nsm.EventKind.PREFLIGHT_PASSED)
        ctrl.dispatch(nsm.EventKind.DECIDE_RECOVERY)
        ctrl.dispatch(nsm.EventKind.RECOVERY_FOUND, build_sha=SHA_B)
        ctrl.dispatch(nsm.EventKind.RECOVERY_SUCCEEDED)
        self.assertEqual(ctrl.state.phase, nsm.Phase.PUBLISHING)
        ctrl.dispatch(nsm.EventKind.PUBLISH_REFUSED, reason="older than feed")
        self.assertEqual(ctrl.state.phase, nsm.Phase.REFUSED)

        ctrl2 = nsm.NightlyController(nsm.NightlyState(track=nsm.Track.NIGHTLY_NEXT, head_sha=SHA_A), clock=clock)
        ctrl2.dispatch(nsm.EventKind.RUN_STARTED)
        ctrl2.dispatch(nsm.EventKind.PREFLIGHT_PASSED)
        ctrl2.dispatch(nsm.EventKind.DECIDE_REPUBLISH)
        ctrl2.dispatch(nsm.EventKind.REPUBLISH_SUCCEEDED, published_sha=SHA_A)
        ctrl2.dispatch(nsm.EventKind.POST_PUBLISH_SUCCEEDED)
        self.assertEqual(ctrl2.state.phase, nsm.Phase.PUBLISHED)

        ctrl3 = nsm.NightlyController(nsm.NightlyState(track=nsm.Track.NIGHTLY_NEXT, head_sha=SHA_A), clock=clock)
        ctrl3.dispatch(nsm.EventKind.RUN_STARTED)
        ctrl3.dispatch(nsm.EventKind.RUN_CANCELLED)
        self.assertEqual(ctrl3.state.phase, nsm.Phase.FAILED)


class PointerNightlyRfd0283Tests(unittest.TestCase):
    def _manifest(self, digest: str, commit_sha: str, notarized: bool = True) -> nsm.BuildManifest:
        return nsm.BuildManifest(
            digest=digest,
            commit_sha=commit_sha,
            bundle_sha256="f" * 64,
            bundle_name=f"cmux-nightly-{commit_sha[:7]}.dmg",
            notarized=notarized,
            store="nightly",
            url=f"https://files-next.cmux.com/nightly-next/builds/app/{digest}/manifest.json",
        )

    def test_pointer_skips_broken_commit_reuses_unchanged_digest_and_never_moves_backwards(self) -> None:
        commits = [
            nsm.CommitInput(sha=SHA_C, app_input_digest=DIG_1),
            nsm.CommitInput(sha=SHA_B, app_input_digest=DIG_2),
            nsm.CommitInput(sha=SHA_A, app_input_digest=DIG_1),
        ]
        manifests = {DIG_1: self._manifest(DIG_1, SHA_A)}

        dec1 = nsm.decide_pointer_move(commits[1:], manifests, current_pointer_sha="")
        self.assertEqual(dec1.event_kind, nsm.EventKind.POINTER_MOVED)
        self.assertEqual(dec1.target_sha, SHA_A)
        self.assertEqual(dec1.skipped_commits, (SHA_B,))
        self.assertFalse(dec1.reused_parent_digest)

        dec2 = nsm.decide_pointer_move(commits, manifests, current_pointer_sha=SHA_A)
        self.assertEqual(dec2.event_kind, nsm.EventKind.POINTER_MOVED)
        self.assertEqual(dec2.target_sha, SHA_C)
        self.assertTrue(dec2.reused_parent_digest)

        dec3 = nsm.decide_pointer_move(commits, manifests, current_pointer_sha=SHA_C)
        self.assertEqual(dec3.event_kind, nsm.EventKind.POINTER_HELD_MONOTONIC)

        dec4 = nsm.decide_pointer_move(
            [nsm.CommitInput(sha=SHA_B, app_input_digest=DIG_2), nsm.CommitInput(sha=SHA_A, app_input_digest=DIG_1)],
            manifests,
            current_pointer_sha=SHA_B,
        )
        self.assertEqual(dec4.event_kind, nsm.EventKind.POINTER_HELD_MONOTONIC)
        self.assertIn("monotonic", dec4.reason)

        dec5 = nsm.decide_pointer_move(commits, {DIG_1: self._manifest(DIG_1, SHA_A, notarized=False)})
        self.assertEqual(dec5.event_kind, nsm.EventKind.POINTER_NO_MANIFEST)

    def test_pointer_reuse_lifecycle_through_controller(self) -> None:
        clock = nsm.VirtualClock(10_000.0)
        ctrl = nsm.NightlyController(
            nsm.NightlyState(track=nsm.Track.NIGHTLY_NEXT, mode=nsm.RunMode.PUSH, head_sha=SHA_C),
            clock=clock,
        )
        ctrl.dispatch(nsm.EventKind.RUN_STARTED)
        ctrl.dispatch(nsm.EventKind.PREFLIGHT_PASSED)
        ctrl.dispatch(nsm.EventKind.DECIDE_POINTER_REUSE, target_digest=DIG_1)
        self.assertEqual(ctrl.state.phase, nsm.Phase.POINTER_MOVING)
        effects = ctrl.dispatch(nsm.EventKind.POINTER_MOVED, target_sha=SHA_C, target_digest=DIG_1)
        self.assertEqual(ctrl.state.phase, nsm.Phase.POST_PUBLISH)
        self.assertEqual(ctrl.state.pointer_sha, SHA_C)
        self.assertTrue(any(e.kind == nsm.EffectKind.MOVE_POINTER for e in effects))
        ctrl.dispatch(nsm.EventKind.POST_PUBLISH_SUCCEEDED)
        self.assertEqual(ctrl.state.phase, nsm.Phase.PUBLISHED)


class GateEvaluatorsAndCliTests(unittest.TestCase):
    def test_decide_gates_and_tail_verdict(self) -> None:
        gates = nsm.evaluate_decide_gates(
            repository="manaflow-ai/cmux",
            ref="refs/heads/nightly-next",
            event_name="workflow_dispatch",
            loop_retry="",
            unsigned_run="",
            rc_dry="",
            rc_prepare_pin="",
            skip_unchanged=False,
            saved_data_failed=False,
            decide_should_build=True,
            decide_should_publish=True,
            decide_decision_reason="new commit",
            decide_rc_dry_run=False,
            decide_no_publish=False,
            decide_fast_build=False,
            decide_build_only=False,
            decide_continue_only=False,
            decide_republish_run="",
            decide_track="nightly-next",
            decide_one_job=False,
            decide_optional_variants='["x86_64"]',
        )
        self.assertTrue(gates.should_build)
        self.assertTrue(gates.should_publish)
        self.assertTrue(gates.manual_source_admission)
        self.assertFalse(gates.push_like)

        skipped = nsm.evaluate_decide_gates(
            repository="manaflow-ai/cmux",
            ref="refs/heads/nightly-next",
            event_name="push",
            loop_retry="",
            unsigned_run="",
            rc_dry="",
            rc_prepare_pin="",
            skip_unchanged=True,
            saved_data_failed=False,
            decide_should_build=True,
            decide_should_publish=True,
            decide_decision_reason="new commit",
            decide_rc_dry_run=False,
            decide_no_publish=False,
            decide_fast_build=False,
            decide_build_only=False,
            decide_continue_only=False,
            decide_republish_run="",
            decide_track="nightly-next",
            decide_one_job=True,
            decide_optional_variants='["x86_64"]',
        )
        self.assertFalse(skipped.should_build)
        self.assertFalse(skipped.should_publish)
        self.assertIn("app input digest", skipped.decision_reason)
        self.assertTrue(skipped.push_like)

        tail = nsm.evaluate_tail_verdict(
            preflight_failed=False,
            should_publish=True,
            cross_run=False,
            post_publish_input="",
            published_build_result="success",
            notary_test=False,
            any_need_failed_or_cancelled=False,
            feed_check_failed=False,
            tag_status="updated",
            refusal_reason="",
            run_tail=True,
            track="nightly-next",
            publish_result="success",
            publish_already_published=False,
            publish_refused=False,
            publish_source="built",
            push_clean=True,
            deltas_ok=True,
            notes_ok=True,
        )
        self.assertFalse(tail.should_report_failure)
        self.assertTrue(tail.should_close_failure_issue)

        tail_notes_fail = nsm.evaluate_tail_verdict(
            preflight_failed=False,
            should_publish=True,
            cross_run=False,
            post_publish_input="",
            published_build_result="success",
            notary_test=False,
            any_need_failed_or_cancelled=False,
            feed_check_failed=False,
            tag_status="updated",
            refusal_reason="",
            run_tail=True,
            track="nightly-next",
            publish_result="success",
            publish_already_published=False,
            publish_refused=False,
            publish_source="built",
            push_clean=True,
            deltas_ok=True,
            notes_ok=False,
        )
        self.assertTrue(tail_notes_fail.should_report_failure)
        self.assertFalse(tail_notes_fail.should_close_failure_issue)

    def test_cli_validate_xcode_and_validate_rc_prepare(self) -> None:
        base_env = {k: v for k, v in os.environ.items() if k != "GITHUB_OUTPUT"}
        ok = subprocess.run(
            [sys.executable, "-I", str(SCRIPT), "validate-xcode"],
            env={
                **base_env,
                "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                "GITHUB_REF": "refs/heads/nightly-next",
                "GITHUB_RUN_ATTEMPT": "1",
                "PROBE_INPUTS": json.dumps({"verify_xcode_27_2": True, "build_only": True, "probe_mode": "off"}),
            },
            capture_output=True,
            text=True,
        )
        self.assertEqual(ok.returncode, 0, ok.stderr)

        bad = subprocess.run(
            [sys.executable, "-I", str(SCRIPT), "validate-xcode"],
            env={
                **base_env,
                "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                "GITHUB_REF": "refs/heads/nightly-next",
                "GITHUB_RUN_ATTEMPT": "1",
                "PROBE_INPUTS": json.dumps({"verify_xcode_27_2": True, "build_only": True, "force": True}),
            },
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn("cannot be combined with force", bad.stderr)

        with tempfile.TemporaryDirectory() as tmp:
            gh_out = Path(tmp) / "out"
            gh_out.write_text("")
            rc_ok = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), "validate-rc-prepare"],
                env={
                    **base_env,
                    "GITHUB_EVENT_NAME": "workflow_dispatch",
                    "GITHUB_REF": "refs/heads/rc/v2.1.0-rc.1",
                    "GITHUB_SHA": SHA_A,
                    "GITHUB_OUTPUT": str(gh_out),
                    "DISPATCH": json.dumps({"rc_dry": f"prepare:{SHA_A}", "variants": "all", "force": True}),
                },
                capture_output=True,
                text=True,
            )
            self.assertEqual(rc_ok.returncode, 0, rc_ok.stderr)
            self.assertEqual(gh_out.read_text().strip(), f"pin={SHA_A}")

    def test_cli_resolve_ci_infra_ref_and_export_table(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            mirror_root = Path(tmp) / "mirror"
            bare = mirror_root / "cmux.git"
            git_env = {
                **os.environ,
                "GIT_AUTHOR_NAME": "t",
                "GIT_AUTHOR_EMAIL": "t@t",
                "GIT_COMMITTER_NAME": "t",
                "GIT_COMMITTER_EMAIL": "t@t",
                "GIT_CONFIG_GLOBAL": os.devnull,
                "GIT_CONFIG_NOSYSTEM": "1",
            }
            subprocess.run(["git", "init", "-q", "--bare", str(bare)], env=git_env, check=True)
            tree = subprocess.run(["git", f"--git-dir={bare}", "mktree"], env=git_env, capture_output=True, text=True, check=True).stdout.strip()
            commit = subprocess.run(["git", f"--git-dir={bare}", "commit-tree", tree, "-m", "stable"], env=git_env, input="", capture_output=True, text=True, check=True).stdout.strip()
            subprocess.run(["git", f"--git-dir={bare}", "update-ref", "refs/heads/ci-infra/stable", commit], env=git_env, check=True)

            gh_out = Path(tmp) / "gh_out"
            gh_out.write_text("")
            clean_env = {k: v for k, v in os.environ.items() if k not in ("CI_INFRA_PIN", "CI_INFRA_REF_SHA")}
            res = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), "resolve-ci-infra-ref", "--mirror-dir", str(mirror_root)],
                env={**clean_env, "GITHUB_OUTPUT": str(gh_out)},
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertEqual(gh_out.read_text().strip(), f"sha={commit}")
            self.assertIn(commit[:12], res.stdout)

        table_proc = subprocess.run(
            [sys.executable, "-I", str(SCRIPT), "export-table"],
            capture_output=True,
            text=True,
            check=True,
        )
        parsed = json.loads(table_proc.stdout)
        self.assertEqual(parsed["schema_version"], 1)
        self.assertGreaterEqual(len(parsed["transitions"]), 35)

    def test_cli_notarize_dmg_captures_apple_submission_id(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            scripts_ci = root / "scripts" / "ci"
            scripts_ci.mkdir(parents=True)
            fake = scripts_ci / "notarize-nightly-dmg.sh"
            uuid = "12345678-90ab-cdef-1234-567890abcdef"
            fake.write_text(f"#!/usr/bin/env bash\necho \"Apple accepted the DMG around the stapled app (submission {uuid})\"\n")
            fake.chmod(0o755)
            rtemp = root / "temp"
            rtemp.mkdir()
            proc = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), "notarize-dmg"],
                cwd=str(root),
                env={
                    **os.environ,
                    "RUNNER_TEMP": str(rtemp),
                    "CHANNEL_APP_PATH": "cmux.app",
                    "NIGHTLY_DMG_RELEASE": "release.dmg",
                    "NIGHTLY_DMG_IMMUTABLE": "immutable.dmg",
                    "NIGHTLY_BUILD": "999",
                },
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertIn(uuid, proc.stdout)
            self.assertEqual((rtemp / "accepted-dmg-999").read_text().strip(), uuid)

    def test_cli_validate_rc_build_commit_rejects_mismatch(self) -> None:
        with self.assertRaises(ValueError):
            nsm.validate_rc_build_commit(SHA_A, SHA_B, SHA_B, "arm64", '["arm64"]')
        with self.assertRaises(ValueError):
            nsm.validate_rc_build_commit(SHA_A, SHA_A, SHA_A, "all", '["arm64"]')
        nsm.validate_rc_build_commit(SHA_A, SHA_A, SHA_A, "all", '["x86_64", "arm64", "universal"]')


def export_gate_matrix(directory: Path) -> None:
    """Write two exact byte streams for prism-reuse.py compare, outside ordinary CI.

    python3 tests/test_nightly_state_machine.py --export-gates /tmp/nightly-gates
    python3 ../prism/scripts/prism-reuse.py compare /tmp/nightly-gates/{workflow,controller}.bin

    Each record is seven UTF-8 strings separated by NUL, terminated by LF.
    The fixed input alphabet below contains neither delimiter.
    """
    sys.path.insert(0, str(ROOT / "scripts" / "nightly-sim"))
    import sim

    outputs = sim.load_yaml(sim.DEFAULT_WORKFLOW)["jobs"]["decide"]["outputs"]
    names = ("should_build", "decision_reason", "should_publish", "no_publish",
             "manual_source_admission", "push_like", "optional_variants")
    flag = ("false", "true")
    optional = ("", "1")
    axes = {
        "github.repository": ("manaflow-ai/cmux", "other"),
        "github.ref": ("refs/heads/nightly-next", "other"),
        "github.event_name": ("workflow_dispatch", "push", "schedule"),
        "inputs.nightly_next_loop_retry": optional,
        "inputs.nightly_next_unsigned_run": optional,
        "inputs.rc_dry": optional,
        "steps.prepare.outputs.pin": optional,
        "steps.app-input-digest.outputs.skip_unchanged": flag,
        "steps.saved-data.outcome": ("success", "failure"),
        **{"steps.decide.outputs." + key: flag for key in (
            "should_build", "should_publish", "rc_dry_run", "no_publish", "fast_build",
            "build_only", "continue_only")},
        "steps.decide.outputs.republish_run": optional,
        "steps.decide.outputs.track": ("nightly-next", "other"),
        "steps.decide.outputs.one_job": flag,
    }
    constants = {"steps.decide.outputs.decision_reason": "build",
                 "steps.decide.outputs.optional_variants": "a,b"}

    def leaves(node):
        # Cache only expressions with static reads. Refuse new syntax until
        # its dependencies are understood, including dynamically indexed keys.
        kind = node[0]
        if kind == "prop":
            path = []
            while node[0] == "prop":
                path.append(node[2])
                node = node[1]
            if node[0] != "ctx":
                raise ValueError(f"unsupported property root {node}")
            yield ".".join([node[1], *reversed(path)])
        elif kind in ("cmp", "and", "or", "not"):
            for child in node[2:] if kind == "cmp" else node[1:]:
                yield from leaves(child)
        elif kind != "lit":
            raise ValueError(f"unsupported gate expression {kind}")

    def context(items):
        result = {}
        for key, value in items:
            *parts, field = key.split(".")
            target = result
            for part in parts:
                target = target.setdefault(part, {})
            target[field] = value
        return result

    dependencies = {}
    for name in names:
        tree = sim.expr.parse(sim.expr.condition_text(outputs[name]))
        fields = set(leaves(tree))
        unknown = fields - axes.keys() - constants.keys()
        if unknown:
            raise ValueError(f"missing input axes for {name}: {sorted(unknown)}")
        dependencies[name] = tuple(sorted(fields))

    @functools.lru_cache(maxsize=32768)
    def render(name, values):
        ev = sim.expr.Evaluator(context(zip(dependencies[name], values)))
        return sim.expr.to_string(sim.expr.render(outputs[name], ev))

    def encode(values):
        return ("\0".join(values) + "\n").encode("utf-8")

    directory.mkdir(parents=True, exist_ok=False)
    with (directory / "workflow.bin").open("xb") as before, (directory / "controller.bin").open("xb") as after:
        for index, values in enumerate(itertools.product(*axes.values())):
            case = dict(zip(axes, values), **constants)
            ctx = context(case.items())
            steps = ctx["steps"]
            gates = nsm.decide_output_strings(
                github=ctx["github"], inputs=ctx["inputs"], decide=steps["decide"]["outputs"],
                skip_unchanged=steps["app-input-digest"]["outputs"]["skip_unchanged"],
                saved_data_outcome=steps["saved-data"]["outcome"], rc_prepare_pin=steps["prepare"]["outputs"]["pin"])
            expected = encode(render(name, tuple(case[k] for k in dependencies[name])) for name in names)
            actual = encode(gates[name] for name in names)
            before.write(expected)
            after.write(actual)
            if expected != actual:
                raise AssertionError(f"gate mismatch at case {index}: {case!r}: {expected!r} != {actual!r}")
    print(f"{index + 1} cases matched, {render.cache_info().misses} expression evaluations")


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--export-gates":
        export_gate_matrix(Path(sys.argv[2]))
    else:
        unittest.main()
