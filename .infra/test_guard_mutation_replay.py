#!/usr/bin/env python3
"""Self-verifying Guard Mutation-Replay Corpus for manaflow-ai/cmux-infra.

Proves our CI guard pipeline itself cannot silently weaken, regress, or mask new failures
(directly addressing #8690): feeds a deterministic corpus of mutated "known-bad" workflow,
runner-routing, retention, expression, base-red, and public-scan diffs AND "known-good" clean
diffs directly through the real standalone production guard functions in `cmux/`:

  1. Secret-bearing / trusted pool routing & dead/forbidden runner labels
     (runner_label_policy: trusted_pool_reason, nightly_runner_reason, forbidden_reason,
      pool_order_reason, runner_pools_reason)
  2. Hardcoded third-party overflow & GitHub-hosted runner leaks + --pool pins
     (check_runs_on_pools.literal_labels, check_no_hosted_runs_on.hosted_labels,
      test_ci_workflows_pin_no_fleet_pool)
  3. Artifact retention-days drift & missing retention-class markers
     (artifact_retention.findings)
  4. Invalid workflow YAML, ${{ ... }} brace smuggling / unterminated expressions, and
     actionlint new-finding diffing
     (yaml.safe_load, gh_expressions, workflow_start_lint.new_findings)
  5. Base-red masking edge cases & guard pipeline receipt integrity (#8690)
     (run_guards.overlay / run_all / base_tree / failing_names / guard_execution_receipt,
      base_red_step.main)
  6. Public-scan private-name leak prevention
     (public_scan.name_hits)

Asserts 100% recall on every known-bad mutation and 0% false-positive blocks on every
known-good diff, deterministically with zero network calls in <3s.
"""
from __future__ import annotations

import dataclasses
import importlib.util
import io
import json
import re
import subprocess
import sys
import tempfile
import time
import unittest

import contextlib
from unittest import mock

_STANDALONE_GUARD_SCRIPT_FIXTURE = """check_no_self_hosted_fleet_runners() {
  local owned='glaeda-(aws-)?(xl|std|light)-xcode-[0-9]+([.][0-9]+)*'
  local fleet='glaeda-|macos-26|warp-macos-26-arm64-6x|cmux-aws-macos|cmux-macos|cmux-local-macos|cmux-persistent-compile|cmux-persistent-macos-compile|macfleet|tart-[a-z0-9-]+|(^|[^a-z0-9-])mac4([^a-z0-9]|$)|(^|[^a-z0-9-])mac-mini([^a-z0-9]|$)|slot-[0-9]|xcode-[0-9]+-[0-9]|(^|[^a-z0-9-])cmux([^a-z0-9-]|$)'
  local allowed='blacksmith-(6|12)vcpu-macos-(15|26|latest)|warp-macos-15-arm64-6x'
  local selfhosted='(^|[^A-Za-z0-9_-])(self-hosted|macOS|ARM64)([^A-Za-z0-9_-]|$)'
}
"""


@contextlib.contextmanager
def _ensure_guard_script():
    """Use real overlaid or cwd tests/test_ci_self_hosted_guard.sh when present; else use a faithful standalone fixture."""
    live = (
        runner_label_policy.GUARD_SCRIPT
        if runner_label_policy.GUARD_SCRIPT.exists()
        else Path.cwd() / "tests" / "test_ci_self_hosted_guard.sh"
    )
    if live.exists():
        with mock.patch.object(runner_label_policy, "GUARD_SCRIPT", live):
            runner_label_policy._patterns.cache_clear()
            runner_label_policy._owned_pattern.cache_clear()
            try:
                yield
            finally:
                runner_label_policy._patterns.cache_clear()
                runner_label_policy._owned_pattern.cache_clear()
        return
    with tempfile.TemporaryDirectory() as tmp:
        fixture = Path(tmp) / "test_ci_self_hosted_guard.sh"
        fixture.write_text(_STANDALONE_GUARD_SCRIPT_FIXTURE, encoding="utf-8")
        with mock.patch.object(runner_label_policy, "GUARD_SCRIPT", fixture):
            runner_label_policy._patterns.cache_clear()
            runner_label_policy._owned_pattern.cache_clear()
            try:
                yield
            finally:
                runner_label_policy._patterns.cache_clear()
                runner_label_policy._owned_pattern.cache_clear()
from pathlib import Path
from typing import Callable

import yaml

HERE = Path(__file__).resolve().parent  # cmux-infra/cmux
SCRIPTS_CI = HERE / "scripts" / "ci"
CMUX_TESTS = HERE / "tests"

for _p in (str(HERE), str(SCRIPTS_CI)):
    if _p not in sys.path:
        sys.path.insert(0, _p)

import artifact_retention  # noqa: E402
import base_red_step  # noqa: E402
import check_no_hosted_runs_on  # noqa: E402
import check_runs_on_pools  # noqa: E402
import gh_expressions  # noqa: E402
import public_scan  # noqa: E402
import run_guards  # noqa: E402
import runner_label_policy  # noqa: E402
import workflow_start_lint  # noqa: E402


def _load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


no_fleet_pool = _load_module(
    "cmux_guard_no_fleet_pool", CMUX_TESTS / "test_ci_workflows_pin_no_fleet_pool.py"
)


@dataclasses.dataclass(frozen=True)
class MutationCase:
    name: str
    family: str
    expect_blocked: bool  # True = known-bad mutation (must be caught), False = known-good (must pass)
    check: Callable[[], bool]  # returns True when the real guard blocks / flags the input


def _check_artifact_retention_blocked(workflow_yaml: str) -> bool:
    """Run real artifact_retention.findings against a temp workflow tree."""
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / ".github" / "workflows").mkdir(parents=True)
        (root / ".github" / "artifact-retention.json").write_text(
            json.dumps({"classes": {"handoff": {"days": 1}, "report": {"days": 3}, "publish": {"days": 7}}}),
            encoding="utf-8",
        )
        (root / ".github" / "workflows" / "sample.yml").write_text(workflow_yaml, encoding="utf-8")
        return bool(artifact_retention.findings(root))


def _check_no_fleet_pool_blocked(workflow_yaml: str) -> bool:
    for _, line in no_fleet_pool.logical_lines(workflow_yaml):
        if no_fleet_pool.FLEET_CALL.search(line) and no_fleet_pool.POOL_FLAG.search(line):
            return True
    return False


def _check_yaml_invalid(workflow_yaml: str) -> bool:
    try:
        yaml.safe_load(workflow_yaml)
        return False
    except yaml.YAMLError:
        return True


def _check_unterminated_expr(expr: str) -> bool:
    try:
        list(gh_expressions.EXPRESSION.finditer(expr))
        return False
    except gh_expressions.Unterminated:
        return True


def _check_expr_extracts_secret(expr: str, secret_token: str) -> bool:
    matches = [m.group(1) for m in gh_expressions.STRIPPED.finditer(expr)]
    return any(secret_token in body for body in matches)


def _check_run_guards_base_red_masking(*, head_script: str, base_script: str) -> bool:
    """Run real run_guards.overlay + run_all + base_tree + failing_names on a temp git fixture."""
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        cmux_repo = root / "cmux"
        head_infra = root / "head-infra"
        base_infra = root / "base-infra"
        cmux_repo.mkdir()
        subprocess.run(["git", "init", "-q"], cwd=cmux_repo, check=True, timeout=15)
        subprocess.run(["git", "config", "user.email", "dst@example.com"], cwd=cmux_repo, check=True, timeout=15)
        subprocess.run(["git", "config", "user.name", "DST"], cwd=cmux_repo, check=True, timeout=15)
        (cmux_repo / "README.md").write_text("hi\n", encoding="utf-8")
        subprocess.run(["git", "add", "README.md"], cwd=cmux_repo, check=True, timeout=15)
        subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=cmux_repo, check=True, timeout=15)

        for d, script in ((head_infra, head_script), (base_infra, base_script)):
            (d / "cmux" / "tests").mkdir(parents=True)
            (d / "cmux" / "guards.txt").write_text("tests/test_mut.py\n", encoding="utf-8")
            (d / "cmux" / "tests" / "test_mut.py").write_text(script, encoding="utf-8")

        run_guards.overlay(head_infra / "cmux", cmux_repo)
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            head_res = run_guards.run_all(["tests/test_mut.py"], cmux_repo, jobs=1, timeout=15)
        ok, _, head_out = head_res["tests/test_mut.py"]
        if ok:
            return False

        with run_guards.base_tree(cmux_repo, base_infra / "cmux") as base_dir:
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                base_res = run_guards.run_all(["tests/test_mut.py"], base_dir, jobs=1, timeout=15)
        base_ok, _, base_out = base_res["tests/test_mut.py"]
        if base_ok:
            return True
        head_fails = run_guards.failing_names(head_out)
        base_fails = run_guards.failing_names(base_out)
        if head_fails and (head_fails - base_fails):
            return True
        return False


def _check_base_red_step_blocked(*, head_rc: int, base_rc: int, base_exists: bool = True) -> bool:
    """Drive real base_red_step.main; return True when exit code is non-zero (blocked)."""
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        infra = root / "infra" / "cmux"
        base = root / "base" / "cmux"
        infra.mkdir(parents=True)
        if base_exists:
            base.mkdir(parents=True)

        def fake_run(cmd: list[str]) -> int:
            return base_rc if any(str(base) in arg for arg in cmd) else head_rc

        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            rc = base_red_step.main(
                ["--infra", str(infra), "--base", str(base), "--", "python3", str(infra / "check.py")],
                run=fake_run,
            )
        return rc != 0


def build_mutation_corpus() -> list[MutationCase]:
    """Deterministic corpus of real known-bad mutations and known-good clean diffs."""
    # --- Runner label & secret-bearing trusted pool routing ---
    good_fork_expr = (
        "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
        "fromJSON(vars.RUNNER_POOLS || '{}').linux }}"
    )
    good_pool_expr = "${{ fromJSON(vars.RUNNER_POOLS || '{}').linux }}"
    good_cmp_expr = (
        "${{ vars.MODE == 'ubuntu-24.04' && fromJSON(vars.RUNNER_POOLS).linux "
        "|| fromJSON(vars.RUNNER_POOLS).linux_8 }}"
    )
    bad_hosted_json_expr = (
        "${{ contains(fromJSON('[\"ubuntu-24.04\", \"cmux-linux\"]'), vars.CI_TRUSTED_RUNNER) "
        "&& vars.CI_TRUSTED_RUNNER || 'cmux-linux' }}"
    )

    bad_fleet_pool_flag = (
        "name: bench\n"
        "on:\n  schedule:\n"
        "jobs:\n"
        "  bench:\n"
        "    runs-on: cmux-linux\n"
        "    steps:\n"
        "      - run: |\n"
        "          cmux-ci run \\\n"
        "            --pool perf-lead -- ./bench.sh\n"
    )
    good_fleet_label_flag = (
        "name: bench\n"
        "on:\n  schedule:\n"
        "jobs:\n"
        "  bench:\n"
        "    runs-on: cmux-linux\n"
        "    steps:\n"
        "      - run: cmux-ci run --label bench -- ./bench.sh\n"
    )

    # --- Artifact retention ---
    bad_unclassified_retention = (
        "name: ci\n"
        "on:\n  push:\n"
        "jobs:\n"
        "  test:\n"
        "    runs-on: cmux-linux\n"
        "    steps:\n"
        "      - uses: actions/upload-artifact@b7c566a772e6b6bfb58ed0dc250532a479d7789f\n"
        "        with:\n"
        "          name: test-report\n"
        "          path: report.json\n"
        "          retention-days: 30\n"
    )
    bad_mismatched_class_retention = (
        "name: ci\n"
        "on:\n  push:\n"
        "jobs:\n"
        "  test:\n"
        "    runs-on: cmux-linux\n"
        "    steps:\n"
        "      - uses: actions/upload-artifact@b7c566a772e6b6bfb58ed0dc250532a479d7789f\n"
        "        with:\n"
        "          name: test-report\n"
        "          path: report.json\n"
        "          retention-days: 14  # retention-class: report\n"
    )
    good_classified_retention = (
        "name: ci\n"
        "on:\n  push:\n"
        "jobs:\n"
        "  test:\n"
        "    runs-on: cmux-linux\n"
        "    steps:\n"
        "      - uses: actions/upload-artifact@b7c566a772e6b6bfb58ed0dc250532a479d7789f\n"
        "        with:\n"
        "          name: test-summary\n"
        "          path: summary.json\n"
        "          retention-days: 3  # retention-class: report\n"
    )

    # --- Workflow YAML ---
    bad_yaml_unquoted_colon = (
        "name: nightly\n"
        "on:\n"
        "  workflow_dispatch:\n"
        "    inputs:\n"
        "      note:\n"
        "        description: bad unquoted: colon breaks GitHub parser\n"
    )
    good_yaml_quoted_colon = (
        "name: nightly\n"
        "on:\n"
        "  workflow_dispatch:\n"
        "    inputs:\n"
        "      note:\n"
        "        description: \"valid quoted: colon parses cleanly\"\n"
    )

    # --- Base-red masking (#8690) ---
    py_pass = (
        "import unittest\n"
        "class T(unittest.TestCase):\n"
        "    def test_a(self): pass\n"
        "if __name__ == '__main__': unittest.main()\n"
    )
    py_fail_a = (
        "import unittest\n"
        "class T(unittest.TestCase):\n"
        "    def test_a(self): self.fail('base')\n"
        "if __name__ == '__main__': unittest.main()\n"
    )
    py_fail_ab = (
        "import unittest\n"
        "class T(unittest.TestCase):\n"
        "    def test_a(self): self.fail('base')\n"
        "    def test_b(self): self.fail('new')\n"
        "if __name__ == '__main__': unittest.main()\n"
    )

    private_matcher = re.compile(r"\bsecret_internal_codename\b", re.IGNORECASE)

    return [
        # Family 1: Secret-bearing trusted pool & signer runner routing
        MutationCase(
            "secret_trusted_pool_routed_to_third_party_blacksmith",
            "secrets_and_trusted_pools",
            True,
            lambda: runner_label_policy.trusted_pool_reason("blacksmith-6vcpu-macos-26") is not None,
        ),
        MutationCase(
            "secret_trusted_pool_routed_to_untrusted_pr_pool",
            "secrets_and_trusted_pools",
            True,
            lambda: runner_label_policy.trusted_pool_reason("glaeda-std-xcode-26.6") is not None,
        ),
        MutationCase(
            "secret_trusted_pool_routed_to_github_hosted",
            "secrets_and_trusted_pools",
            True,
            lambda: runner_label_policy.trusted_pool_reason("macos-26") is not None,
        ),
        MutationCase(
            "nightly_signer_runner_routed_to_third_party_overflow",
            "secrets_and_trusted_pools",
            True,
            lambda: runner_label_policy.nightly_runner_reason("blacksmith-6vcpu-macos-26") is not None,
        ),
        MutationCase(
            "nightly_signer_runner_with_uppercase_injection",
            "secrets_and_trusted_pools",
            True,
            lambda: runner_label_policy.nightly_runner_reason("glaeda-runner-BAD;rm") is not None,
        ),
        MutationCase(
            "clean_trusted_owned_pool_label",
            "secrets_and_trusted_pools",
            False,
            lambda: runner_label_policy.trusted_pool_reason("glaeda-trusted-std-xcode-26.6") is not None,
        ),
        MutationCase(
            "clean_nightly_signer_runner_label",
            "secrets_and_trusted_pools",
            False,
            lambda: runner_label_policy.nightly_runner_reason("glaeda-runner-signer-1") is not None,
        ),
        # Family 2: Dead / glaeda-* / forbidden / hosted runner labels & --pool pins
        MutationCase(
            "forbidden_unapproved_third_party_mac_warp",
            "runner_labels",
            True,
            lambda: runner_label_policy.forbidden_reason("warp-macos-26-arm64-12x") is not None,
        ),
        MutationCase(
            "forbidden_bare_self_hosted_label",
            "runner_labels",
            True,
            lambda: runner_label_policy.forbidden_reason("self-hosted") is not None,
        ),
        MutationCase(
            "forbidden_bare_macos_selfhosted_label",
            "runner_labels",
            True,
            lambda: runner_label_policy.forbidden_reason("macOS") is not None,
        ),
        MutationCase(
            "forbidden_hosted_ubuntu_in_runner_pools_var",
            "runner_labels",
            True,
            lambda: runner_label_policy.runner_pools_reason(json.dumps({"linux": "ubuntu-24.04"})) is not None,
        ),
        MutationCase(
            "hardcoded_blacksmith_linux_outside_fork_branch",
            "runner_labels",
            True,
            lambda: bool(check_runs_on_pools.literal_labels("blacksmith-8vcpu-ubuntu-2404")),
        ),
        MutationCase(
            "hardcoded_ubuntu_hosted_outside_fork_branch",
            "runner_labels",
            True,
            lambda: bool(check_no_hosted_runs_on.hosted_labels("ubuntu-24.04")),
        ),
        MutationCase(
            "hosted_ubuntu_smuggled_inside_json_selector_list",
            "runner_labels",
            True,
            lambda: bool(check_no_hosted_runs_on.hosted_labels(bad_hosted_json_expr)),
        ),
        MutationCase(
            "workflow_pins_temporary_fleet_pool_flag_multiline",
            "runner_labels",
            True,
            lambda: _check_no_fleet_pool_blocked(bad_fleet_pool_flag),
        ),
        MutationCase(
            "clean_approved_blacksmith_mac_label",
            "runner_labels",
            False,
            lambda: runner_label_policy.forbidden_reason("blacksmith-6vcpu-macos-26") is not None,
        ),
        MutationCase(
            "clean_runner_pools_variable_expression",
            "runner_labels",
            False,
            lambda: bool(check_runs_on_pools.literal_labels(good_pool_expr))
            or bool(check_no_hosted_runs_on.hosted_labels(good_pool_expr)),
        ),
        MutationCase(
            "clean_fork_guarded_hosted_fallback",
            "runner_labels",
            False,
            lambda: bool(check_runs_on_pools.literal_labels(good_fork_expr))
            or bool(check_no_hosted_runs_on.hosted_labels(good_fork_expr)),
        ),
        MutationCase(
            "clean_comparison_operand_not_flagged_as_hosted",
            "runner_labels",
            False,
            lambda: bool(check_no_hosted_runs_on.hosted_labels(good_cmp_expr)),
        ),
        MutationCase(
            "clean_cmux_ci_label_selector",
            "runner_labels",
            False,
            lambda: _check_no_fleet_pool_blocked(good_fleet_label_flag),
        ),
        # Family 3: Artifact retention-days drift & missing class markers
        MutationCase(
            "upload_artifact_hand_typed_30d_without_class",
            "artifact_retention",
            True,
            lambda: _check_artifact_retention_blocked(bad_unclassified_retention),
        ),
        MutationCase(
            "upload_artifact_mismatched_class_14d_vs_report_3d",
            "artifact_retention",
            True,
            lambda: _check_artifact_retention_blocked(bad_mismatched_class_retention),
        ),
        MutationCase(
            "upload_artifact_unknown_retention_class_rejected",
            "artifact_retention",
            True,
            lambda: _check_artifact_retention_blocked(
                "jobs:\n  j:\n    steps:\n      - uses: actions/upload-artifact@v4\n"
                "        with:\n          retention-days: 3  # retention-class: nonexistent\n"
            ),
        ),
        MutationCase(
            "clean_classified_3d_report_retention",
            "artifact_retention",
            False,
            lambda: _check_artifact_retention_blocked(good_classified_retention),
        ),
        # Family 4: Invalid YAML, expression smuggling, actionlint new-finding diffing
        MutationCase(
            "invalid_yaml_unquoted_colon_in_description",
            "yaml_and_expressions",
            True,
            lambda: _check_yaml_invalid(bad_yaml_unquoted_colon),
        ),
        MutationCase(
            "unterminated_gh_expression_fails_closed",
            "yaml_and_expressions",
            True,
            lambda: _check_unterminated_expr("${{ format('}}', secrets.TOKEN)"),
        ),
        MutationCase(
            "brace_smuggling_past_quoted_close_still_extracts_secret",
            "yaml_and_expressions",
            True,
            lambda: _check_expr_extracts_secret(
                "${{ format('{{{0}}}', secrets.APPLE_CERT) }}", "secrets.APPLE_CERT"
            )
            and _check_expr_extracts_secret("${{ '}}' && secrets.TOKEN }}", "secrets.TOKEN"),
        ),
        MutationCase(
            "actionlint_new_finding_added_on_head_blocks",
            "yaml_and_expressions",
            True,
            lambda: bool(
                workflow_start_lint.new_findings(
                    [{"filepath": "ci.yml", "line": 42, "column": 5, "kind": "expression", "message": "undefined var"}],
                    [],
                )
            ),
        ),
        MutationCase(
            "clean_quoted_yaml_parses",
            "yaml_and_expressions",
            False,
            lambda: _check_yaml_invalid(good_yaml_quoted_colon),
        ),
        MutationCase(
            "clean_closed_expression_with_escaped_quotes",
            "yaml_and_expressions",
            False,
            lambda: _check_unterminated_expr("${{ format('it''s ok {0}', github.sha) }}"),
        ),
        MutationCase(
            "clean_shifted_preexisting_base_finding_not_new",
            "yaml_and_expressions",
            False,
            lambda: bool(
                workflow_start_lint.new_findings(
                    [{"filepath": "ci.yml", "line": 70, "column": 5, "kind": "expression", "message": "old"}],
                    [{"filepath": "ci.yml", "line": 40, "column": 5, "kind": "expression", "message": "old"}],
                )
            ),
        ),
        # Family 5: Base-red masking & guard pipeline self-integrity (#8690)
        MutationCase(
            "new_red_on_head_passing_on_base_never_masked",
            "base_red_masking",
            True,
            lambda: _check_run_guards_base_red_masking(head_script=py_fail_a, base_script=py_pass),
        ),
        MutationCase(
            "additional_new_failure_on_already_red_guard_blocks",
            "base_red_masking",
            True,
            lambda: _check_run_guards_base_red_masking(head_script=py_fail_ab, base_script=py_fail_a),
        ),
        MutationCase(
            "incomplete_guard_execution_receipt_flagged",
            "base_red_masking",
            True,
            lambda: not run_guards.guard_execution_receipt(
                ["tests/a.py", "tests/b.py"],
                {"tests/a.py": (True, 0.1, "")},
                [],
                [],
                [],
                product_sha="deadbeef",
                shard_spec="1/6",
            )["complete"],
        ),
        MutationCase(
            "unclassified_silent_failure_in_receipt_flagged",
            "base_red_masking",
            True,
            lambda: not run_guards.guard_execution_receipt(
                ["tests/a.py", "tests/b.py"],
                {"tests/a.py": (True, 0.1, ""), "tests/b.py": (False, 0.2, "FAIL")},
                [],
                [],
                [],
                product_sha="deadbeef",
                shard_spec="1/6",
            )["complete"],
        ),
        MutationCase(
            "clean_complete_guard_execution_receipt_passes",
            "base_red_masking",
            False,
            lambda: not run_guards.guard_execution_receipt(
                ["tests/a.py", "tests/b.py"],
                {"tests/a.py": (True, 0.1, ""), "tests/b.py": (False, 0.2, "FAIL")},
                [],
                [],
                ["tests/b.py"],
                product_sha="deadbeef",
                shard_spec="1/6",
            )["complete"],
        ),
        MutationCase(
            "base_red_step_blocks_new_red_when_base_passes",
            "base_red_masking",
            True,
            lambda: _check_base_red_step_blocked(head_rc=1, base_rc=0),
        ),
        MutationCase(
            "base_red_step_fails_closed_when_base_copy_missing",
            "base_red_masking",
            True,
            lambda: _check_base_red_step_blocked(head_rc=1, base_rc=1, base_exists=False),
        ),
        MutationCase(
            "clean_identical_base_red_excused_without_false_block",
            "base_red_masking",
            False,
            lambda: _check_run_guards_base_red_masking(head_script=py_fail_a, base_script=py_fail_a),
        ),
        MutationCase(
            "clean_green_head_guard_passes",
            "base_red_masking",
            False,
            lambda: _check_run_guards_base_red_masking(head_script=py_pass, base_script=py_pass),
        ),
        MutationCase(
            "clean_base_red_step_excuses_matching_base_red",
            "base_red_masking",
            False,
            lambda: _check_base_red_step_blocked(head_rc=1, base_rc=1, base_exists=True),
        ),
        # Family 6: Public-scan private-name leak prevention
        MutationCase(
            "private_codename_leaked_in_public_line",
            "public_scan",
            True,
            lambda: bool(public_scan.name_hits("host = secret_internal_codename", private_matcher)),
        ),
        MutationCase(
            "clean_public_line_zero_hits",
            "public_scan",
            False,
            lambda: bool(public_scan.name_hits("host = public-runner", private_matcher)),
        ),
    ]


class GuardMutationReplayTest(unittest.TestCase):
    def test_guard_mutation_corpus_100pct_recall_and_0pct_false_positives(self) -> None:
        with _ensure_guard_script():
            self._run_corpus_check()

    def _run_corpus_check(self) -> None:
        t0 = time.perf_counter()
        corpus = build_mutation_corpus()
        known_bad = [c for c in corpus if c.expect_blocked]
        known_good = [c for c in corpus if not c.expect_blocked]

        missed_bad: list[str] = []
        false_pos: list[str] = []
        for case in corpus:
            blocked = case.check()
            if case.expect_blocked and not blocked:
                missed_bad.append(f"{case.family}:{case.name}")
            elif not case.expect_blocked and blocked:
                false_pos.append(f"{case.family}:{case.name}")

        elapsed = time.perf_counter() - t0
        self.assertGreaterEqual(len(known_bad), 22, "corpus should cover >=22 known-bad mutations")
        self.assertGreaterEqual(len(known_good), 14, "corpus should cover >=14 known-good clean diffs")
        self.assertEqual(missed_bad, [], f"BLIND SPOT: real guards missed known-bad mutations: {missed_bad}")
        self.assertEqual(false_pos, [], f"FALSE POSITIVE: real guards blocked known-good diffs: {false_pos}")
        self.assertLess(elapsed, 3.0, f"mutation replay took {elapsed:.3f}s (>3s)")

    def test_corpus_is_100pct_deterministic(self) -> None:
        with _ensure_guard_script():
            corpus = build_mutation_corpus()
            r1 = [(c.name, c.check()) for c in corpus]
            r2 = [(c.name, c.check()) for c in corpus]
        self.assertEqual(r1, r2)



    def test_runner_label_policy_fails_closed_when_guard_script_unreadable(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            missing = Path(tmp) / "missing_guard.sh"
            with mock.patch.object(runner_label_policy, "GUARD_SCRIPT", missing):
                runner_label_policy._patterns.cache_clear()
                runner_label_policy._owned_pattern.cache_clear()
                try:
                    with self.assertRaises(runner_label_policy.PolicyUnreadable):
                        runner_label_policy.forbidden_reason("warp-macos-26-arm64-12x")
                finally:
                    runner_label_policy._patterns.cache_clear()
                    runner_label_policy._owned_pattern.cache_clear()

    def test_negative_control_weakened_guard_is_detected_by_replay(self) -> None:
        """Mutation negative-control proof: silently weakening any guard drops recall below 100%."""
        with _ensure_guard_script():
            corpus = build_mutation_corpus()
            with mock.patch.object(artifact_retention, "findings", lambda _root: []):
                missed = [
                    c.name for c in corpus
                    if c.family == "artifact_retention" and c.expect_blocked and not c.check()
                ]
                self.assertEqual(len(missed), 3, f"expected all 3 retention mutations missed, got {missed}")
            with mock.patch.object(public_scan, "name_hits", lambda _text, _pat: []):
                missed = [
                    c.name for c in corpus
                    if c.family == "public_scan" and c.expect_blocked and not c.check()
                ]
                self.assertEqual(len(missed), 1, f"expected public_scan mutation missed, got {missed}")
            with mock.patch.object(check_no_hosted_runs_on, "hosted_labels", lambda _val: []):
                missed = [
                    c.name for c in corpus
                    if c.family == "runner_labels" and c.expect_blocked and not c.check()
                ]
                self.assertGreaterEqual(len(missed), 2, f"expected >=2 hosted-runner misses, got {missed}")
            with mock.patch.object(runner_label_policy, "trusted_pool_reason", lambda _label: None):
                missed = [
                    c.name for c in corpus
                    if c.family == "secrets_and_trusted_pools" and c.expect_blocked and not c.check()
                ]
                self.assertGreaterEqual(len(missed), 3, f"expected >=3 trusted-pool misses, got {missed}")


if __name__ == "__main__":
    unittest.main()
