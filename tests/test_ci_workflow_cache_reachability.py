#!/usr/bin/env python3
"""Tests & CI guard for the Symbolic Workflow Path & Cache-Reachability Oracle.

Verifies without running any build (< 1s total):
  1. Three-valued symbolic GitHub Actions expression evaluation (TRUE/FALSE/MAYBE)
     and workflow trigger/reusable-call path tracing.
  2. Deterministic RED -> GREEN detection on synthetic workflows reproducing both
     rc/* cold-build classes:
       - GitHub-scoped rust-cache with save-if: false (or feat-cmux-next-only) -> 0 reachable writers on rc/*.
       - Reachable DerivedData/target cold-wipe step on a warm/RC path.
  3. Exact cache-key forecast (`hashFiles`) and offline mocked parallel `--check-r2` HEAD probes.
  4. Real repository workflow audit with a shrink-only baseline allowlist for known live rc/* bugs
     currently being fixed by sibling PRs, so any new cache-reachability or cold-wipe regression fails CI.
"""
from __future__ import annotations

import io
import json
from contextlib import redirect_stdout
from pathlib import Path
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS_DIR = ROOT / "scripts" / "cmux-next"
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import workflow_cache_oracle as oracle  # noqa: E402


# Explicit, shrink-only allowlist for known live rc/* cache bugs in-tree while sibling PRs land fixes.
# Each entry is (kind, workflow, job_path, step_name, scenario).
# Any NEW finding outside this set immediately fails CI. Once a sibling PR fixes an entry below,
# delete it from this set to permanently lock in the fix.
KNOWN_LIVE_FINDINGS: set[tuple[str, str, str, str, str]] = {
    # Bug 1: cmux-tui-build-package.yml Swatinem/rust-cache uses default GitHub cache provider with
    # save-if gated to feat-cmux-next only (evaluates FALSE on rc/*; GitHub cache scoping blocks
    # rc/* from reading feat-cmux-next caches). Remove once rc/* saves or reads from R2/main.
    (
        "UNREACHABLE_CACHE_WRITER",
        ".github/workflows/cmux-tui-build-package.yml",
        "build/build",
        "Restore the macOS-on-Linux cargo cache",
        "push-rc",
    ),
    (
        "UNREACHABLE_CACHE_WRITER",
        ".github/workflows/cmux-tui-build-package.yml",
        "build-intel/build",
        "Restore the macOS-on-Linux cargo cache",
        "push-rc",
    ),
    (
        "UNREACHABLE_CACHE_WRITER",
        ".github/workflows/cmux-tui-build-package.yml",
        "build-darwin-fallback/build",
        "Restore the macOS-on-Linux cargo cache",
        "push-rc",
    ),
    (
        "UNREACHABLE_CACHE_WRITER",
        ".github/workflows/cmux-tui-build-package.yml",
        "build-darwin-fallback-intel/build",
        "Restore the macOS-on-Linux cargo cache",
        "push-rc",
    ),
    # Known live rc/* gap: build-nightly-app's OptChat Chief cache restore uses GitHub cache whose save step
    # is gated exclusively to refs/heads/nightly-next (unreachable on rc/*). nightly.yml calls the job from
    # nightly-build-app.yml (cmux#82665), so the oracle reports it there as caller job / callee job.
    (
        "UNREACHABLE_CACHE_WRITER",
        ".github/workflows/nightly-build-app.yml",
        "build-nightly-app/build-nightly-app",
        "Restore the OptChat Chief cache",
        "push-rc",
    ),
    # Bug 2: build-nightly-app runs "Start Release DerivedData empty" on rc/* pushes,
    # guaranteeing a cold Swift compile. Remove once rc/* keeps warm DerivedData or skips the wipe.
    (
        "COLD_WIPE_ON_WARM_PATH",
        ".github/workflows/nightly-build-app.yml",
        "build-nightly-app/build-nightly-app",
        "Start Release DerivedData empty",
        "push-rc",
    ),
}


def _write(base: Path, rel: str, content: str) -> Path:
    target = base / rel
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(content, encoding="utf-8")
    return target


class SymbolicEvaluatorTests(unittest.TestCase):
    def test_three_valued_logic_and_short_circuit(self) -> None:
        ctx = {
            "github": {
                "event_name": "push",
                "ref": "refs/heads/rc/v2.0.0",
                "repository": "manaflow-ai/cmux",
            },
            "needs": {
                "decide": {
                    "result": "success",
                    "outputs": oracle.SymbolicDict("needs.decide.outputs"),
                }
            },
            "runner": oracle.SymbolicDict("runner"),
            "__success__": True,
            "__failure__": False,
            "__cancelled__": False,
        }
        # Short-circuit FALSE && UNKNOWN -> FALSE
        self.assertEqual(
            oracle.eval_bool("github.ref == 'refs/heads/feat-cmux-next' && needs.decide.outputs.go == 'true'", ctx),
            oracle.Tri.FALSE,
        )
        # Short-circuit UNKNOWN && FALSE -> FALSE
        self.assertEqual(
            oracle.eval_bool("needs.decide.outputs.go == 'true' && github.ref == 'refs/heads/main'", ctx),
            oracle.Tri.FALSE,
        )
        # Short-circuit TRUE || UNKNOWN -> TRUE
        self.assertEqual(
            oracle.eval_bool("startsWith(github.ref, 'refs/heads/rc/') || needs.decide.outputs.go == 'true'", ctx),
            oracle.Tri.TRUE,
        )
        # Short-circuit UNKNOWN || TRUE -> TRUE
        self.assertEqual(
            oracle.eval_bool("needs.decide.outputs.go == 'true' || startsWith(github.ref, 'refs/heads/rc/')", ctx),
            oracle.Tri.TRUE,
        )
        # TRUE && UNKNOWN -> MAYBE
        self.assertEqual(
            oracle.eval_bool("startsWith(github.ref, 'refs/heads/rc/') && needs.decide.outputs.go == 'true'", ctx),
            oracle.Tri.MAYBE,
        )
        # Negation of UNKNOWN -> MAYBE
        self.assertEqual(
            oracle.eval_bool("!needs.decide.outputs.skip", ctx),
            oracle.Tri.MAYBE,
        )
        # Value-preserving fallback on UNKNOWN || 'literal'
        val = oracle.eval_expr(
            "${{ runner.os == 'macOS' && 'cmux-tui-macos' || 'cmux-tui-linux' }}",
            ctx,
        )
        self.assertEqual(val, "cmux-tui-linux")

    def test_from_json_contains_and_format(self) -> None:
        ctx = {
            "github": {
                "event_name": "push",
                "ref": "refs/heads/rc/v2.0.0",
            }
        }
        self.assertEqual(
            oracle.eval_bool(
                "contains(fromJSON('[\"refs/heads/main\",\"refs/heads/feat-cmux-next\"]'), github.ref)",
                ctx,
            ),
            oracle.Tri.FALSE,
        )
        self.assertEqual(
            oracle.eval_expr("format('rc-{0}', github.event_name)", ctx),
            "rc-push",
        )

    def test_compute_hash_files_supports_globs_and_exclusions(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root, "Cargo.lock", "lock-v1\n")
            _write(root, "sub/Cargo.lock", "lock-v2\n")
            _write(root, "sub/ignore.lock", "ignored\n")
            h1 = oracle.compute_hash_files(["**/Cargo.lock"], root)
            h2 = oracle.compute_hash_files(["**/*.lock", "!**/ignore.lock"], root)
            self.assertEqual(len(h1), 64)
            self.assertEqual(h1, h2)


class SymbolicPathTracerTests(unittest.TestCase):
    def test_job_dag_implicit_success_and_reusable_expansion(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(
                root,
                ".github/workflows/callee.yml",
                """
name: Callee
on:
  workflow_call:
    inputs:
      mode:
        type: string
        default: fast
jobs:
  inner:
    runs-on: ubuntu-latest
    steps:
      - name: Fast step
        if: inputs.mode == 'fast'
        run: echo fast
      - name: Slow step
        if: inputs.mode == 'slow'
        run: echo slow
""",
            )
            caller = _write(
                root,
                ".github/workflows/caller.yml",
                """
name: Caller
on:
  push:
    branches: ["rc/**", "feat-cmux-next"]
jobs:
  only-feat:
    if: github.ref == 'refs/heads/feat-cmux-next'
    runs-on: ubuntu-latest
    steps:
      - run: echo feat
  blocked-by-default:
    needs: only-feat
    runs-on: ubuntu-latest
    steps:
      - run: echo never-on-rc
  runs-past-skip:
    needs: only-feat
    if: "!cancelled() && needs.only-feat.result == 'skipped'"
    uses: ./.github/workflows/callee.yml
    with:
      mode: fast
""",
            )
            scen = oracle.Scenario(name="push-rc", event_name="push", ref="refs/heads/rc/v2.0.0")
            sim = oracle.simulate_workflow(caller, scen, repo_root=root)
            self.assertTrue(sim.triggered)
            by_id = {j.job_id: j for j in sim.jobs}
            self.assertEqual(by_id["only-feat"].status, oracle.ExecStatus.SKIPPED)
            self.assertEqual(by_id["blocked-by-default"].status, oracle.ExecStatus.SKIPPED)
            self.assertEqual(by_id["runs-past-skip"].status, oracle.ExecStatus.RUNS)
            self.assertEqual(len(by_id["runs-past-skip"].called_jobs), 1)
            inner = by_id["runs-past-skip"].called_jobs[0]
            self.assertEqual(inner.status, oracle.ExecStatus.RUNS)
            step_statuses = {s.name: s.status for s in inner.steps}
            self.assertEqual(step_statuses["Fast step"], oracle.ExecStatus.RUNS)
            self.assertEqual(step_statuses["Slow step"], oracle.ExecStatus.SKIPPED)

    def test_simulate_real_release_prepare_on_rc(self) -> None:
        scen = oracle.Scenario(
            name="workflow-dispatch-release-prepare",
            event_name="workflow_dispatch",
            ref="refs/heads/rc/v2.0.0",
            inputs={"prepare_tag": "v2.0.0", "prepare_sha": "a" * 40, "variants": "all"},
        )
        sim = oracle.simulate_workflow(ROOT / ".github/workflows/release.yml", scen, repo_root=ROOT)
        self.assertTrue(sim.triggered)
        by_id = {j.job_id: j.status for j in sim.jobs}
        self.assertEqual(by_id["refuse-release-ref"], oracle.ExecStatus.SKIPPED)
        self.assertEqual(by_id["publish-release"], oracle.ExecStatus.SKIPPED)
        self.assertEqual(by_id["pick-sign-runner"], oracle.ExecStatus.RUNS)
        self.assertIn(by_id["build-sign-notarize"], (oracle.ExecStatus.RUNS, oracle.ExecStatus.CONDITIONAL))


class SyntheticRedGreenRegressionTests(unittest.TestCase):
    """Proves RED -> GREEN on synthetic workflows reproducing both rc/v2.0.0 bug classes."""

    def test_bug1_rust_cache_github_save_if_false_on_rc_red_then_green(self) -> None:
        scenarios = [
            oracle.Scenario(name="push-feat-cmux-next", event_name="push", ref="refs/heads/feat-cmux-next"),
            oracle.Scenario(name="push-rc", event_name="push", ref="refs/heads/rc/v2.0.0", is_warm_path=True),
            oracle.Scenario(
                name="pull-request-feat-cmux-next",
                event_name="pull_request",
                ref="refs/pull/42/merge",
                base_ref="feat-cmux-next",
                head_ref="lane/test",
            ),
        ]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # RED: GitHub cache provider with save-if limited to feat-cmux-next -> 0 writers visible to rc/*
            # (PR to feat-cmux-next CAN read feat-cmux-next; rc/* CANNOT because default branch is main!)
            red_wf = _write(
                root,
                ".github/workflows/tui-red.yml",
                """
name: TUI Red
on:
  push:
    branches: ["feat-cmux-next", "rc/**"]
  pull_request:
    branches: ["feat-cmux-next"]
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - name: Restore the macOS-on-Linux cargo cache
        uses: Swatinem/rust-cache@v2
        with:
          cache-provider: github
          shared-key: cmux-tui-darwin-on-linux-arm64
          save-if: ${{ github.ref == 'refs/heads/feat-cmux-next' && github.event_name != 'pull_request' }}
""",
            )
            red_report = oracle.audit_caches([red_wf], scenarios=scenarios, repo_root=root)
            rc_findings = [f for f in red_report.findings if f.scenario == "push-rc"]
            pr_findings = [f for f in red_report.findings if f.scenario == "pull-request-feat-cmux-next"]
            self.assertEqual(len(rc_findings), 1)
            self.assertEqual(rc_findings[0].kind, "UNREACHABLE_CACHE_WRITER")
            self.assertEqual(rc_findings[0].backend, "github")
            self.assertTrue(
                any("refs/heads/feat-cmux-next" in b for b in rc_findings[0].writers_blocked_by_branch_scope),
                rc_findings[0],
            )
            # PR targeting feat-cmux-next CAN read feat-cmux-next's GitHub cache
            self.assertEqual(pr_findings, [])

            # RED variant 2: explicit save-if: false everywhere
            red_wf2 = _write(
                root,
                ".github/workflows/tui-red-false.yml",
                """
name: TUI Red Save-If False
on:
  push:
    branches: ["rc/**"]
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - name: Restore the macOS-on-Linux cargo cache
        uses: Swatinem/rust-cache@v2
        with:
          cache-provider: github
          shared-key: cmux-tui-darwin-on-linux-arm64
          save-if: false
""",
            )
            red_report2 = oracle.audit_caches([red_wf2], scenarios=scenarios, repo_root=root)
            self.assertEqual(len(red_report2.findings), 1)
            self.assertEqual(red_report2.findings[0].kind, "UNREACHABLE_CACHE_WRITER")

            # GREEN fix A: allow rc/** (or main) to save in GitHub cache
            green_wf_a = _write(
                root,
                ".github/workflows/tui-green-gh.yml",
                """
name: TUI Green GitHub
on:
  push:
    branches: ["feat-cmux-next", "rc/**"]
  pull_request:
    branches: ["feat-cmux-next"]
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - name: Restore the macOS-on-Linux cargo cache
        uses: Swatinem/rust-cache@v2
        with:
          cache-provider: github
          shared-key: cmux-tui-darwin-on-linux-arm64
          save-if: ${{ (github.ref == 'refs/heads/feat-cmux-next' || startsWith(github.ref, 'refs/heads/rc/')) && github.event_name != 'pull_request' }}
""",
            )
            green_report_a = oracle.audit_caches([green_wf_a], scenarios=scenarios, repo_root=root)
            self.assertEqual(green_report_a.findings, [])

            # GREEN fix B: switch to branch-agnostic R2 cache written on feat-cmux-next
            green_wf_b = _write(
                root,
                ".github/workflows/tui-green-r2.yml",
                """
name: TUI Green R2
on:
  push:
    branches: ["feat-cmux-next", "rc/**"]
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - name: Restore cargo build from R2
        uses: ./.github/actions/cache-restore
        with:
          backend: r2
          path: cmux-tui/target
          key: cmux-tui-darwin-on-linux-arm64-${{ hashFiles('Cargo.lock') }}
          restore-keys: cmux-tui-darwin-on-linux-arm64-
      - name: Save cargo build to R2
        if: github.ref == 'refs/heads/feat-cmux-next'
        uses: ./.github/actions/cache-save
        with:
          backend: r2
          path: cmux-tui/target
          key: cmux-tui-darwin-on-linux-arm64-${{ hashFiles('Cargo.lock') }}
""",
            )
            green_report_b = oracle.audit_caches([green_wf_b], scenarios=scenarios, repo_root=root)
            self.assertEqual(green_report_b.findings, [])

    def test_bug2_derived_data_cold_wipe_on_rc_red_then_green(self) -> None:
        scenarios = [
            oracle.Scenario(name="push-rc", event_name="push", ref="refs/heads/rc/v2.0.0", is_warm_path=True),
        ]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # RED: Start Release DerivedData empty is reachable on rc/v2.0.0
            red_wf = _write(
                root,
                ".github/workflows/nightly-red.yml",
                """
name: Nightly Red
on:
  push:
    branches: ["main", "rc/**"]
jobs:
  build-nightly-app:
    runs-on: macos-15
    steps:
      - name: Start Release DerivedData empty
        run: scripts/ci/clear-dirs.sh build-universal
""",
            )
            red_report = oracle.audit_caches([red_wf], scenarios=scenarios, repo_root=root)
            self.assertEqual(len(red_report.findings), 1)
            self.assertEqual(red_report.findings[0].kind, "COLD_WIPE_ON_WARM_PATH")
            self.assertEqual(red_report.findings[0].step_name, "Start Release DerivedData empty")

            # GREEN: Gate the cold wipe out on rc/** warm paths
            green_wf = _write(
                root,
                ".github/workflows/nightly-green.yml",
                """
name: Nightly Green
on:
  push:
    branches: ["main", "rc/**"]
jobs:
  build-nightly-app:
    runs-on: macos-15
    steps:
      - name: Start Release DerivedData empty
        if: ${{ !startsWith(github.ref, 'refs/heads/rc/') }}
        run: scripts/ci/clear-dirs.sh build-universal
""",
            )
            green_report = oracle.audit_caches([green_wf], scenarios=scenarios, repo_root=root)
            self.assertEqual(green_report.findings, [])


class ForecastAndR2ProbeTests(unittest.TestCase):
    def test_forecast_resolves_hash_files_and_mocked_r2_head_probes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write(root, "Cargo.lock", "deterministic-lock-content\n")
            wf = _write(
                root,
                ".github/workflows/sample.yml",
                """
name: Sample
on:
  push:
    branches: ["feat-cmux-next", "rc/**"]
jobs:
  build:
    runs-on: macos-15
    steps:
      - name: Restore warm R2 cache
        uses: ./.github/actions/cache-restore
        with:
          backend: r2
          path: target
          key: sample-warm-${{ hashFiles('Cargo.lock') }}
          restore-keys: sample-warm-
      - name: Restore missing R2 cache
        uses: ./.github/actions/cache-restore
        with:
          backend: r2
          path: other
          key: sample-cold-${{ hashFiles('Cargo.lock') }}
      - name: Save warm R2 cache
        if: github.ref == 'refs/heads/feat-cmux-next'
        uses: ./.github/actions/cache-save
        with:
          backend: r2
          path: target
          key: sample-warm-${{ hashFiles('Cargo.lock') }}
""",
            )
            expected_hash = oracle.compute_hash_files(["Cargo.lock"], root)
            probed: list[str] = []

            def fake_head(url: str) -> tuple[str, int]:
                probed.append(url)
                if "sample-warm-" in url:
                    return (url, 200)
                return (url, 404)

            scen = oracle.Scenario(name="push-rc", event_name="push", ref="refs/heads/rc/v2.0.0")
            fc = oracle.forecast_workflow(
                wf,
                scen,
                repo_root=root,
                check_r2=True,
                r2_public_url="https://example.invalid/cache",
                platform="macOS-ARM64",
                head_prober=fake_head,
            )
            self.assertEqual(len(fc.entries), 2)
            by_name = {e.step_name: e for e in fc.entries}
            self.assertEqual(by_name["Restore warm R2 cache"].key, f"sample-warm-{expected_hash}")
            self.assertEqual(by_name["Restore warm R2 cache"].predicted_status, "LIVE_HIT")
            self.assertEqual(by_name["Restore missing R2 cache"].predicted_status, "LIVE_MISS")
            self.assertTrue(any(f"sample-warm-{expected_hash}.tar.zst" in u for u in probed))


class RealRepoWorkflowOracleTests(unittest.TestCase):
    def test_real_workflows_audit_under_budget_and_no_new_regressions(self) -> None:
        wfs = [ROOT / p for p in oracle.CORE_WORKFLOWS]
        producers = [ROOT / p for p in oracle.DEFAULT_PRODUCER_WORKFLOWS]
        cpu_t0 = time.process_time()
        report = oracle.audit_caches(
            wfs,
            extra_producer_workflows=producers,
            repo_root=ROOT,
        )
        cpu_ms = (time.process_time() - cpu_t0) * 1000.0

        # Performance budget: strictly < 1s CPU time with CSafeLoader (immune to shared-runner CPU contention).
        cpu_budget_ms = 1000.0 if oracle._YAML_LOADER.__name__ == "CSafeLoader" else 5000.0
        self.assertLess(
            cpu_ms,
            cpu_budget_ms,
            f"Oracle used {cpu_ms:.1f}ms CPU ({report.elapsed_ms:.1f}ms wall, "
            f"loader={oracle._YAML_LOADER.__name__}, budget={cpu_budget_ms}ms)",
        )

        # Shrink-only baseline check: ANY new cache-reachability or cold-wipe finding fails CI immediately.
        # Resolved entries in KNOWN_LIVE_FINDINGS do NOT break sibling PRs fixing those bugs.
        actual = {f.fingerprint() for f in report.findings}
        unexpected = sorted(actual - KNOWN_LIVE_FINDINGS)
        self.assertEqual(
            unexpected,
            [],
            "New cache-reachability or cold-wipe regression(s) detected without running any build:\n  "
            + "\n  ".join(str(x) for x in unexpected),
        )

    def test_cli_json_subcommands(self) -> None:
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = oracle.main([
                "simulate",
                str(ROOT / ".github/workflows/release.yml"),
                "--event", "workflow_dispatch",
                "--ref", "refs/heads/rc/v2.0.0",
                "--input", "prepare_tag=v2.0.0",
                "--input", "prepare_sha=" + ("a" * 40),
                "--json",
            ])
        self.assertEqual(rc, 0)
        payload = json.loads(buf.getvalue())
        self.assertTrue(payload["triggered"])
        budget_ms = 1000.0 if oracle._YAML_LOADER.__name__ == "CSafeLoader" else 5000.0
        self.assertLess(payload["elapsed_ms"], budget_ms)


if __name__ == "__main__":
    unittest.main()
