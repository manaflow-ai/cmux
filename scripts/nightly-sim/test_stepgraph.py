#!/usr/bin/env python3
"""stepgraph.py's invariants on small jobs: each one fails the break it names and passes the fix."""
from __future__ import annotations

import contextlib
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import stepgraph as g  # noqa: E402
import expr  # noqa: E402

BB = "python3 scripts/ci/background_build.py"


def job(*steps: tuple[str, str], env: dict | None = None) -> dict:
    return {"jobs": {"j": {"env": env or {}, "steps": [{"name": n, "run": r} for n, r in steps]}}}


def rules(wf: dict) -> list[str]:
    return sorted({f["rule"] for f in g.check(g.steps_of(wf, "j", HERE))[0]})


SYNC = [("Build", "make"), ("Notarize app ticket through final DMG", "bash scripts/ci/notarize-nightly-dmg.sh"),
        ("Publish the nightly-next download to R2", "python3 scripts/ci/upload-r2-object.py x")]
ASYNC_BAD = [("Build", "make"),
             ("Notarize app ticket through final DMG",
              f'{BB} start --state "$RUNNER_TEMP/n" notarize -- bash scripts/ci/notarize-nightly-dmg.sh'),
             ("Publish the nightly-next download to R2", "python3 scripts/ci/upload-r2-object.py x"),
             ("Wait for notarization", f'{BB} join --state "$RUNNER_TEMP/n" notarize || {BB} stop --state "$RUNNER_TEMP/n"')]
ASYNC_GOOD = ASYNC_BAD[:2] + [("Verify", "true"), ASYNC_BAD[3], ASYNC_BAD[2]]


class Invariants(unittest.TestCase):
    def test_sync_notarize_then_publish_is_clean(self) -> None:
        self.assertEqual(rules(job(*SYNC)), [])

    def test_async_notarize_publishing_before_its_join_fails(self) -> None:
        self.assertIn("publish-before-staple", rules(job(*ASYNC_BAD)))
        self.assertNotIn("publish-before-staple", rules(job(*ASYNC_GOOD)))

    def test_publish_with_no_staple_at_all_fails(self) -> None:
        self.assertIn("publish-before-staple", rules(job(SYNC[0], SYNC[2])))

    def test_background_never_joined_fails(self) -> None:
        wf = job(("a", f'{BB} start --state "$RUNNER_TEMP/s" x -- sleep 1'), ("b", "true"))
        self.assertIn("never-joined", rules(wf))
        wf = job(("a", f'{BB} start --state "$RUNNER_TEMP/s" x -- sleep 1'), ("b", f'{BB} stop --state "$RUNNER_TEMP/s"'))
        self.assertNotIn("never-joined", rules(wf))

    def test_two_cargo_builds_on_one_target_dir_fail(self) -> None:
        bg = f'{BB} start --state "$RUNNER_TEMP/s" tui -- env CARGO_TARGET_DIR=/v/target cargo build -p a'
        wf = job(("start", bg), ("compile", "cargo build -p b"), ("join", f'{BB} join --state "$RUNNER_TEMP/s" tui'),
                 env={"CARGO_TARGET_DIR": "/v/target"})
        self.assertIn("shared-resource", rules(wf))
        wf["jobs"]["j"]["steps"][1]["run"] = "CARGO_TARGET_DIR=/v/target-b cargo build -p b"
        wf["jobs"]["j"]["env"] = {}
        self.assertNotIn("shared-resource", rules(wf))

    def test_inherited_derived_data_only_conflicts_when_both_steps_use_it(self) -> None:
        bg = f'{BB} start --state "$RUNNER_TEMP/s" check -- xcodebuild test'
        stop = f'{BB} stop --state "$RUNNER_TEMP/s" check'
        env = {"CMUX_DERIVED_DATA_SLOT": "/v/derived-data"}
        for command, conflict in (
            ("du -sk final.dmg", False),
            ("xcodebuild build", True),
            ('dd_root="${CMUX_DERIVED_DATA_SLOT:-/tmp/dd}"; build-app "$dd_root"', True),
            ("xcodebuild -derivedDataPath /v/derived-data build", True),
            ("xcodebuild -derivedDataPath /v/other-derived-data build", False),
        ):
            with self.subTest(command=command):
                wf = job(("Start check", bg), ("Other work", command), ("Stop check", stop), env=env)
                self.assertEqual("shared-resource" in rules(wf), conflict)

    def test_strict_join_is_resume_unsafe_a_guarded_one_is_not(self) -> None:
        start = ("a", f'{BB} start --state "$RUNNER_TEMP/s" x -- sleep 1')
        self.assertIn("resume-unsafe", rules(job(start, ("b", "true"), ("c", f'{BB} join --state "$RUNNER_TEMP/s" x'))))
        guarded = ("c", f'if [ -d "$RUNNER_TEMP/s" ] && {BB} join --state "$RUNNER_TEMP/s" x; then echo ok; fi')
        self.assertNotIn("resume-unsafe", rules(job(start, ("b", "true"), guarded)))

    def test_a_join_moved_into_a_step_wrapper_keeps_its_restart_branch(self) -> None:
        # A step body moved into scripts/ci/nightly-steps/X.sh still runs the restart-when-missing join of the
        # wrapper it calls (cmux#81951: Codesign apps -> sign-app-bundle-step.sh -> sign-fetch-published-chromium.sh).
        with tempfile.TemporaryDirectory(prefix="stepgraph-nested-") as tmp:
            root = Path(tmp)
            steps_dir = root / "scripts/ci/nightly-steps"
            steps_dir.mkdir(parents=True)
            (steps_dir / "fetch.sh").write_text(
                'case "$1" in\n'
                'start) python3 scripts/ci/background_build.py start --state "$RUNNER_TEMP/f" fetch -- sleep 1 ;;\n'
                'join) if [ -f "$RUNNER_TEMP/f/fetch.pid" ]; then python3 scripts/ci/background_build.py join '
                '--state "$RUNNER_TEMP/f" fetch; else bash "$0" start; fi ;;\n'
                'esac\n')
            (steps_dir / "outer.sh").write_text(
                's=scripts/ci/nightly-steps/fetch.sh\nif [ -f "$s" ]; then bash "$s" join; fi\nmake sign\n')
            wf = job(("a", "bash scripts/ci/nightly-steps/fetch.sh start"), ("b", "true"),
                     ("c", "bash scripts/ci/nightly-steps/outer.sh"))
            found = sorted({f["rule"] for f in g.check(g.steps_of(wf, "j", root))[0]})
            self.assertNotIn("resume-unsafe", found)
            (steps_dir / "fetch.sh").write_text(
                'case "$1" in\n'
                'start) python3 scripts/ci/background_build.py start --state "$RUNNER_TEMP/f" fetch -- sleep 1 ;;\n'
                'join) python3 scripts/ci/background_build.py join --state "$RUNNER_TEMP/f" fetch ;;\n'
                'esac\n')
            found = sorted({f["rule"] for f in g.check(g.steps_of(wf, "j", root))[0]})
            self.assertIn("resume-unsafe", found)


class OverlayBins(unittest.TestCase):
    def test_each_graph_uses_its_own_overlay_bin(self) -> None:
        with tempfile.TemporaryDirectory(prefix="stepgraph-bin-") as tmp:
            root = Path(tmp)
            head = root / "head"
            base = root / "base"
            head.mkdir()
            base.mkdir()
            (head / "policy.sh").write_text("echo head-policy\n")
            (base / "policy.sh").write_text("echo base-policy\n")
            wf = job(("Policy", "true"))
            overlay = {"step_overrides": {"Policy": "$BIN/policy.sh"}}

            head_step = g.steps_of(wf, "j", HERE, overlay, head)[0]
            base_step = g.steps_of(wf, "j", HERE, overlay, base)[0]

            self.assertIn("head-policy", head_step.text)
            self.assertNotIn("base-policy", head_step.text)
            self.assertIn("base-policy", base_step.text)
            self.assertNotIn("head-policy", base_step.text)

    def test_check_baseline_reads_the_overlay_scripts(self) -> None:
        with tempfile.TemporaryDirectory(prefix="stepgraph-baseline-test-") as tmp:
            root = Path(tmp)
            workflow = root / g.WORKFLOW
            workflow.parent.mkdir(parents=True)
            workflow.write_text(yaml.safe_dump(job(("Start", "true"))))
            subprocess.run(["git", "init", "-q", tmp], check=True)
            subprocess.run(["git", "-C", tmp, "add", str(g.WORKFLOW)], check=True)
            subprocess.run(["git", "-C", tmp, "-c", "user.name=Fixture", "-c", "user.email=test@example.com",
                            "-c", "commit.gpgSign=false", "commit", "-qm", "Baseline"], check=True)

            overlay = root / "overlay.json"
            overlay.write_text(json.dumps({"step_overrides": {"Start": "$BIN/start.sh"}}))
            (root / "start.sh").write_text(f'{BB} start --state "$RUNNER_TEMP/s" x -- sleep 1\n')
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                code = g.main(["check", "--root", tmp, "--job", "j", "--overlay", str(overlay),
                               "--overlay-bin", tmp, "--baseline-rev", "HEAD", "--json"])
            report = json.loads(output.getvalue())
            self.assertEqual([finding["rule"] for finding in report["findings"]], ["never-joined"])
            self.assertEqual(report["new"], [])
            self.assertEqual(code, 0)


class SupersededVariant(unittest.TestCase):
    def test_only_a_newer_feed_retires_the_push_variant(self) -> None:
        jobs = _safe_load_yaml((HERE.parents[1] / ".github/workflows/nightly.yml").read_text())["jobs"]
        job = jobs["nightly-next-one"]
        upload = next(s for s in job["steps"] if s.get("id") == "one-up-variant")
        retry = next(s for s in job["steps"] if s.get("name") == "Upload nightly variant artifacts (retry)")
        for case, changes in {
            "superseded": {},
            "equal": {"verdict": {"already_published": "true"}},
            "no verdict": {"verdict": {}},
            "manual": {"event": "workflow_dispatch"},
            "rerun": {"attempt": "2"},
            "other ref": {"ref": "refs/heads/main"},
            "RC": {"track": "rc"},
            "recovered": {"source": "recovered"},
            "no publish": {"publish": "false"},
            "feed handoff": {"written": "true"},
        }.items():
            with self.subTest(case=case):
                steps = {
                    "source": {"outputs": {"source": changes.get("source", "own")}},
                    "recheck": {"outputs": changes.get("verdict", {"already_published": "true", "superseded": "true"})},
                    "upload_next_appcasts": {"outputs": {"feed_written": changes.get("written", "")}},
                }
                ctx = {
                    "github": {"event_name": changes.get("event", "push"), "run_attempt": changes.get("attempt", "1"),
                               "ref": changes.get("ref", "refs/heads/nightly-next")},
                    "needs": {"decide": {"outputs": {"track": changes.get("track", "nightly-next"),
                                                     "should_publish": changes.get("publish", "true")}}},
                    "steps": steps,
                }
                ev = expr.Evaluator(ctx, {"cancelled": lambda: False})
                run = expr.check_condition(upload["if"], ev)
                self.assertEqual(run, case != "superseded")
                steps["one-up-variant"] = {"outcome": "failure" if run else "skipped"}
                self.assertEqual(expr.check_condition(retry["if"], ev), run)
                if not run:
                    self.assertTrue(expr.render(job["outputs"]["refused"], ev))
                    ctx["needs"]["nightly-next-one"] = {"result": "success", "outputs": {"refused": "true"}}
                    for reader in ("published-build", "nightly-next-variant-from-r2", "nightly-next-deltas-prebuild"):
                        self.assertFalse(expr.check_condition(jobs[reader]["if"], ev), reader)


class RcArtifactDownloadBudget(unittest.TestCase):
    def test_rc_range_budget_fits_step_and_job_deadlines(self) -> None:
        workflow = _safe_load_yaml((HERE.parents[1] / ".github/workflows/nightly.yml").read_text())
        handoffs = (
            ("verify-signed-nightly", "fetch-signed-app", 40),
            ("verify-final-dmg-nightly", "fetch-final-dmg", 30),
        )
        for job_id, step_id, normal_job_minutes in handoffs:
            job = workflow["jobs"][job_id]
            step = next(s for s in job["steps"] if s.get("id") == step_id)
            self.assertIn("args.push('--budget', process.env.FETCH_BUDGET)", step["with"]["script"])
            for track in ("rc", "nightly-next", "classic"):
                for variant in ("arm64", "x86_64", "universal"):
                    with self.subTest(job=job_id, track=track, variant=variant):
                        ctx = {"needs": {"decide": {"outputs": {"track": track}}}, "matrix": {"variant": variant}}
                        ev = expr.Evaluator(ctx, {})
                        job_minutes = int(expr.render(job["timeout-minutes"], ev))
                        step_minutes = int(expr.render(step["timeout-minutes"], ev))
                        budget = expr.render(step["env"]["FETCH_BUDGET"], ev)
                        if track == "rc":
                            self.assertEqual(budget, "900")
                            self.assertGreaterEqual(step_minutes * 60 - int(budget), 180)
                            self.assertGreaterEqual(job_minutes - step_minutes, 25)
                        else:
                            self.assertEqual(budget, "")
                            self.assertEqual((job_minutes, step_minutes), (normal_job_minutes, 5))


class RcPreparationRecovery(unittest.TestCase):
    def test_required_rc_primary_success_skips_noop_fallback_jobs(self) -> None:
        workflow = _safe_load_yaml((HERE.parents[1] / ".github/workflows/nightly.yml").read_text())
        fallback = workflow["jobs"]["prepare-nightly-variant"]
        signer = workflow["jobs"]["build-sign-notarize-nightly"]
        self.assertIn("prepare-nightly-variant-primary", signer["needs"])
        cases = (
            # track, optional variants, primary result, fallback result, dry run, cancelled, fallback runs, signer runs
            ("rc", "", "success", "skipped", False, False, False, True),
            ("rc", "", "failure", "success", False, False, True, True),
            ("rc", "", "failure", "failure", False, False, True, False),
            ("rc", "", "failure", "skipped", False, False, True, False),
            ("rc", "", "cancelled", "skipped", False, True, False, False),
            ("rc", "", "skipped", "skipped", False, False, False, False),
            ("rc", "", "success", "skipped", True, False, False, False),
            ("rc", "", "failure", "success", True, False, True, False),
            ("rc", "x86_64", "success", "skipped", False, False, True, False),
            ("nightly-next", "x86_64", "success", "success", False, False, True, True),
            ("nightly-next", "x86_64", "success", "skipped", False, False, True, False),
            ("classic", "", "success", "success", False, False, True, True),
        )
        for track, optional, primary, retry, dry, cancelled, expected_retry, expected_signer in cases:
            with self.subTest(track=track, primary=primary, retry=retry, dry=dry, optional=optional):
                ctx = {
                    "github": {"event_name": "push", "event": {}},
                    "needs": {
                        "decide": {"result": "success", "outputs": {
                            "track": track, "optional_variants": optional,
                            "should_build": "true", "build_only": "false", "continue_only": "false",
                            "rc_dry_run": "true" if dry else "false",
                        }},
                        "build-nightly-app": {"result": "success"},
                        "resolve-nightly-cmux-tui-client": {"result": "success", "outputs": {
                            "already_published": "false", "superseded": "false",
                        }},
                        "prepare-nightly-variant-primary": {"result": primary},
                        "prepare-nightly-variant": {"result": retry},
                    },
                }
                ev = expr.Evaluator(ctx, {"cancelled": lambda: cancelled})
                self.assertEqual(expr.truthy(ev.eval(fallback["if"])), expected_retry)
                self.assertEqual(expr.truthy(ev.eval(signer["if"])), expected_signer)


class RcInputsLocalSource(unittest.TestCase):
    def test_exact_local_rc_input_source_avoids_pack_transfer(self) -> None:
        workflow = _safe_load_yaml((HERE.parents[1] / ".github/workflows/nightly.yml").read_text())
        steps = workflow["jobs"]["build-nightly-inputs"]["steps"]
        by_id = {s["id"]: s for s in steps if "id" in s}
        names = [s.get("name") for s in steps]
        self.assertLess(names.index("Check out shared inputs from the host's git mirror"),
                        names.index("Confirm the exact shared input source"))
        self.assertLess(names.index("Confirm the exact shared input source"),
                        names.index("Download the build source"))
        self.assertIn("Drop the mirror-borrowing git store", names)
        self.assertEqual(by_id["inputs-source-mirror"]["with"]["ref"],
                         "${{ needs.resolve-nightly-cmux-tui-client.outputs.build_sha }}")
        verify = next(s for s in steps if s.get("name") == "Confirm the exact shared input source")
        self.assertIn("rev-parse --verify HEAD", verify["run"])
        self.assertIn('"$actual" == "$EXPECTED_SHA"', verify["run"])
        self.assertIn('"$MIRROR_SHA" == "$EXPECTED_SHA"', verify["run"])
        self.assertIn('"$GITHUB_ENV"', verify["run"])
        self.assertIn("CMUX_RC_INPUTS_EXACT=1", verify["run"])
        self.assertEqual(workflow["jobs"]["build-nightly-inputs"]["env"]["CMUX_RC_INPUTS_EXACT"], "")
        self.assertEqual([name for name, job in workflow["jobs"].items()
                          if "CMUX_RC_INPUTS_EXACT" in job.get("env", {})],
                         ["build-nightly-inputs"])
        sha = "a" * 40
        for job, local_sha, pack, unpacked, expected_download, expected_checkout in (
            ("build-nightly-inputs", sha, "source-a", "", False, False),
            ("build-nightly-inputs", "", "source-a", "", True, True),
            ("build-nightly-inputs", "b" * 40, "source-a", "", True, True),
            ("build-nightly-inputs", "", "source-a", "true", True, False),
            ("build-nightly-inputs", "", "", "", False, True),
            ("verify-signed-nightly", sha, "source-a", "", True, True),
        ):
            with self.subTest(job=job, local_sha=local_sha, pack=pack, unpacked=unpacked):
                ctx = {
                    "github": {"job": job},
                    "needs": {"resolve-nightly-cmux-tui-client": {"outputs": {
                        "build_sha": sha, "source_artifact": pack,
                    }}},
                    "env": {"CMUX_RC_INPUTS_EXACT": "1" if local_sha == sha else ""},
                    "steps": {"nightly-source": {"outputs": {"ok": unpacked}}},
                }
                ev = expr.Evaluator(ctx, {})
                self.assertEqual(expr.check_condition(by_id["nightly-source-get-first"]["if"], ev),
                                 expected_download)
                self.assertEqual(expr.check_condition(by_id["checkout-build-ref"]["if"], ev),
                                 expected_checkout)


    def test_shared_inputs_mirror_is_trusted_and_requires_both_sha_matches(self) -> None:
        workflow = _safe_load_yaml((HERE.parents[1] / ".github/workflows/nightly.yml").read_text())
        steps = workflow["jobs"]["build-nightly-inputs"]["steps"]
        seed = next(s for s in steps if s.get("id") == "mirror-action")
        verify = next(s for s in steps if s.get("name") == "Confirm the exact shared input source")
        self.assertEqual(verify["env"]["MIRROR_SHA"], "${{ steps.inputs-source-mirror.outputs.sha }}")
        for track, repository, runner, sha, expected in (
            ("rc", "manaflow-ai/cmux", "self-hosted", "a" * 40, True),
            ("nightly-next", "manaflow-ai/cmux", "self-hosted", "a" * 40, True),
            ("rc", "fork/cmux", "self-hosted", "a" * 40, False),
            ("nightly-next", "manaflow-ai/cmux", "github-hosted", "a" * 40, False),
            ("rc", "manaflow-ai/cmux", "self-hosted", "", False),
        ):
            with self.subTest(track=track, repository=repository, runner=runner, sha=sha):
                ctx = {"github": {"repository": repository}, "runner": {"environment": runner},
                       "needs": {"decide": {"outputs": {"track": track}},
                                 "resolve-nightly-cmux-tui-client": {"outputs": {"build_sha": sha}}}}
                self.assertEqual(expr.check_condition(seed["if"], expr.Evaluator(ctx, {})), expected)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            repo = root / "repo"
            repo.mkdir()
            out = root / "env"
            def git(*args: str) -> str:
                return subprocess.check_output(["git", "-C", str(repo), *args], text=True).strip()
            git("init", "-q", "-b", "fixture")
            for msg in ("one", "two"):
                git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                    "commit", "--allow-empty", "-qm", msg)
            actual = git("rev-parse", "HEAD")
            other = git("rev-parse", "HEAD^")
            for expected_sha, reported_sha, hit in (
                (actual, actual, True),
                (actual, other, False),
                (other, other, False),
                (actual, "", False),
                ("", "", False),
            ):
                with self.subTest(expected_sha=expected_sha, reported_sha=reported_sha):
                    out.write_text("", encoding="utf-8")
                    env = {**os.environ, "GITHUB_WORKSPACE": str(repo), "GITHUB_ENV": str(out),
                           "EXPECTED_SHA": expected_sha, "MIRROR_SHA": reported_sha}
                    env.pop("BASH_ENV", None)
                    subprocess.run(["bash", "-c", verify["run"]], check=True, timeout=5,
                                   env=env, capture_output=True, text=True)
                    self.assertEqual(out.read_text(encoding="utf-8"),
                                     "CMUX_RC_INPUTS_EXACT=1\n" if hit else "")


if __name__ == "__main__":
    unittest.main()


class DeferDuplicateDmgVerify(unittest.TestCase):
    def test_notarize_steps_with_verify_final_dmg_defer_mounted_verify(self) -> None:
        jobs = _safe_load_yaml((HERE.parents[1] / ".github/workflows/nightly.yml").read_text(encoding="utf-8"))["jobs"]
        for job_name in ("nightly-next-one", "build-sign-notarize-nightly"):
            with self.subTest(job=job_name):
                step = next(
                    s for s in jobs[job_name]["steps"] if s.get("name") == "Notarize app ticket through final DMG"
                )
                self.assertEqual(step.get("env", {}).get("CMUX_DEFER_LAUNCH_SMOKES"), "true")
                self.assertEqual(step.get("env", {}).get("CMUX_DEFER_DMG_VERIFY"), "true")
