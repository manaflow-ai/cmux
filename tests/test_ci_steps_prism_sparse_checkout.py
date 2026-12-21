"""Unit tests for the sound, fail-closed PRISM_CHECKOUT_INCLUDE sparse checkout prefix planner in ci_steps.py."""
from __future__ import annotations

import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[1] / "scripts" / "ci"
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

import ci_steps  # noqa: E402


def _make_table(steps: dict[str, ci_steps.Step], tools: dict[str, str] | None = None) -> ci_steps.Table:
    return ci_steps.Table(
        jobs={"linux": "linux", "mac": "mac", "ios": "ios", "advisory": "advisory", "verdict": "verdict"},
        steps=steps,
        setup={"linux": "true"},
        tools=tools or {"bun": "true", "rust": "true"},
    )


class PrismCheckoutIncludeValidationTest(unittest.TestCase):
    def test_validate_and_sanitize_match_fast_checkout_contract(self) -> None:
        self.assertEqual(ci_steps.validate_checkout_include_prefix("scripts/ci/"), "scripts/ci")
        self.assertEqual(ci_steps.validate_checkout_include_prefix(".github/CODEOWNERS"), ".github/CODEOWNERS")
        for bad in (
            "",
            "/",
            "/abs/path",
            "a/../b",
            "a/./b",
            ".",
            "..",
            "a//b",
            "a\\b",
            "a:b",
            "a b/c",
            "a\tb",
            "a\nb",
            "a\x00b",
            "a\x1fb",
            "a\x7fb",
            "scripts/*.py",
            "scripts/?",
            "scripts/[a-z]",
        ):
            with self.subTest(bad=bad):
                self.assertIsNone(ci_steps.validate_checkout_include_prefix(bad))
                if ":" not in bad:
                    self.assertEqual(ci_steps.sanitize_prism_checkout_include(bad), (0, ""))

        self.assertEqual(
            ci_steps.sanitize_prism_checkout_include("ci/:scripts/ci:ci:tests/a.py"),
            (3, "ci:scripts/ci:tests/a.py"),
        )
        # Any malformed element invalidates the entire string (fail-closed).
        self.assertEqual(ci_steps.sanitize_prism_checkout_include("ci:../escape"), (0, ""))
        self.assertEqual(ci_steps.sanitize_prism_checkout_include(""), (0, ""))

    def test_glob_to_checkout_prefix(self) -> None:
        self.assertEqual(ci_steps._glob_to_checkout_prefix("scripts/ci/risk_tier.py"), "scripts/ci/risk_tier.py")
        self.assertEqual(ci_steps._glob_to_checkout_prefix("release-notes/next/highlights/**"), "release-notes/next/highlights")
        self.assertEqual(ci_steps._glob_to_checkout_prefix("cmux-next-ios/FlowSuite/*"), "cmux-next-ios/FlowSuite")
        self.assertEqual(ci_steps._glob_to_checkout_prefix("scripts/bench/test_*.py"), "scripts/bench")
        self.assertEqual(ci_steps._glob_to_checkout_prefix("a/b/*/*.swift"), "a/b")
        for unbounded in ("", "**", "**/*.sh", "**.swift", "*.md", "foo*.txt", "/abs/a", "!negated/a", "../up/a"):
            with self.subTest(glob=unbounded):
                self.assertIsNone(ci_steps._glob_to_checkout_prefix(unbounded))

    def test_minimize_checkout_prefixes_handles_hyphen_before_slash(self) -> None:
        # '-' (ASCII 45) sorts before '/' (ASCII 47): "ci-tools" sits between "ci" and "ci/steps.toml".
        # Ancestor deduplication must still collapse "ci/steps.toml" into "ci" while preserving "ci-tools".
        got = ci_steps.minimize_checkout_prefixes([
            "ci/steps.toml",
            "ci-tools/helper.sh",
            "ci-tools",
            "ci",
            "scripts/ci/a.py",
            "scripts/ci",
            "scripts-extra/x.py",
        ])
        self.assertEqual(got, ("ci", "ci-tools", "scripts-extra/x.py", "scripts/ci"))
        self.assertIsNone(ci_steps.minimize_checkout_prefixes(["ci", "../bad"]))


class PrismCheckoutIncludePlannerTest(unittest.TestCase):
    def _narrow_table(self) -> ci_steps.Table:
        return _make_table(
            {
                "group-menus": ci_steps.Step(
                    name="group-menus",
                    job="linux",
                    run="python3 scripts/cmux-next/check-group-menus.py",
                    inputs=("plans/cmux-next/action-surfaces.json", "scripts/cmux-next/check-group-menus.py"),
                ),
                "whats-new": ci_steps.Step(
                    name="whats-new",
                    job="linux",
                    run=(
                        "python3 scripts/whats-new/test_digest.py\n"
                        "python3 scripts/whats-new/test_validate.py\n"
                    ),
                    inputs=("ci/steps.d/whats-new.toml", "release-notes/next/highlights/**", "scripts/whats-new/**"),
                ),
                "broad-guard": ci_steps.Step(
                    name="broad-guard",
                    job="linux",
                    run="python3 scripts/ci/check_all.py",
                    inputs=("**/*.py", "scripts/ci/check_all.py"),
                ),
                "tool-step": ci_steps.Step(
                    name="tool-step",
                    job="linux",
                    run="python3 scripts/ci/check_web.py",
                    inputs=("webviews/**", "scripts/ci/check_web.py"),
                    needs=("bun",),
                ),
                "diff-step": ci_steps.Step(
                    name="diff-step",
                    job="linux",
                    run="scripts/ci/new_red_only.sh diff-step -- python3 tests/test_foo.py",
                    inputs=("tests/test_foo.py", "scripts/ci/new_red_only.sh"),
                ),
                "uncovered-run": ci_steps.Step(
                    name="uncovered-run",
                    job="linux",
                    run="python3 scripts/secret/extra.py",
                    inputs=("plans/cmux-next/a.json",),
                ),
                "advisory-lint": ci_steps.Step(
                    name="advisory-lint",
                    job="advisory",
                    blocks=False,
                    klass="idle",
                    run="python3 scripts/ci/body_lint.py",
                    inputs=("scripts/ci/body_lint.py",),
                    labels=("needs-lint",),
                ),
                "mac-compile": ci_steps.Step(
                    name="mac-compile",
                    job="mac",
                    run="python3 scripts/cmux-next/check.py",
                    inputs=("Packages/macOS/CmuxNext/**",),
                ),
            }
        )

    def test_rule_0_yield_if_set_honors_nonempty_and_empty(self) -> None:
        table = self._narrow_table()
        p1 = ci_steps.plan_prism_checkout_include(
            table,
            "linux",
            ["plans/cmux-next/action-surfaces.json"],
            env={ci_steps.PRISM_CHECKOUT_INCLUDE_ENV: "custom/only"},
        )
        self.assertTrue(p1.yielded)
        self.assertEqual(p1.include, "custom/only")

        # Empty PRISM_CHECKOUT_INCLUDE in env still yields (explicit full checkout request).
        p2 = ci_steps.plan_prism_checkout_include(
            table,
            "linux",
            ["plans/cmux-next/action-surfaces.json"],
            env={ci_steps.PRISM_CHECKOUT_INCLUDE_ENV: ""},
        )
        self.assertTrue(p2.yielded)
        self.assertEqual(p2.include, "")

    def test_explicit_opt_out_returns_full_checkout(self) -> None:
        table = self._narrow_table()
        for val in ("0", "false", "FALSE", "off", "no"):
            with self.subTest(val=val):
                plan = ci_steps.plan_prism_checkout_include(
                    table,
                    "linux",
                    ["plans/cmux-next/action-surfaces.json"],
                    env={ci_steps.SPARSE_CHECKOUT_OPT_OUT_ENV: val},
                )
                self.assertFalse(plan.yielded)
                self.assertEqual(plan.include, "")
                self.assertEqual(plan.prefixes, ())
                self.assertIn("opt-out", plan.reason)

    def test_narrow_self_contained_steps_emit_minimal_exact_closure(self) -> None:
        table = self._narrow_table()
        plan = ci_steps.plan_prism_checkout_include(
            table,
            "linux",
            ["plans/cmux-next/action-surfaces.json"],
            env={},
        )
        self.assertEqual(plan.reason, "ok")
        self.assertFalse(plan.yielded)
        self.assertEqual(
            plan.prefixes,
            ("ci", "plans/cmux-next/action-surfaces.json", "scripts/ci", "scripts/cmux-next/check-group-menus.py"),
        )
        self.assertEqual(
            plan.include,
            "ci:plans/cmux-next/action-surfaces.json:scripts/ci:scripts/cmux-next/check-group-menus.py",
        )

        # Two narrow steps together collapse ci/steps.d/whats-new.toml into ci.
        plan2 = ci_steps.plan_prism_checkout_include(
            table,
            "linux",
            ["release-notes/next/highlights/a.md"],
            env={},
        )
        self.assertEqual(plan2.reason, "ok")
        self.assertEqual(plan2.prefixes, ("ci", "release-notes/next/highlights", "scripts/ci", "scripts/whats-new"))

    def test_fail_closed_on_broad_tool_diff_uncovered_and_unsupported_jobs(self) -> None:
        table = self._narrow_table()
        cases = [
            ("unknown diff", "linux", None, None, "unknown diff"),
            ("broad glob", "linux", ["foo/bar.py"], None, "unbounded"),
            ("needs external tool", "linux", ["webviews/a.ts"], None, "needs external tools"),
            ("new_red_only / diff", "linux", ["tests/test_foo.py"], ["diff-step"], "unsafe/repo-wide"),
            ("run outside inputs", "linux", ["plans/cmux-next/a.json"], None, "outside declared inputs"),
            ("unsupported mac job", "mac", ["Packages/macOS/CmuxNext/A.swift"], None, "unsupported job"),
        ]
        for label, job, paths, only, expected_reason in cases:
            with self.subTest(label=label):
                plan = ci_steps.plan_prism_checkout_include(table, job, paths, only=only, env={})
                self.assertEqual(plan.include, "", plan)
                self.assertEqual(plan.prefixes, ())
                self.assertIn(expected_reason, plan.reason)

    def test_fail_closed_on_unsafe_shell_constructs_and_static_imports(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "scripts/narrow").mkdir(parents=True)
            (root / "scripts/hidden").mkdir(parents=True)
            (root / "scripts/hidden/secret_dep.py").write_text("X = 1\n", encoding="utf-8")
            (root / "scripts/narrow/ok.py").write_text("import json\n", encoding="utf-8")
            (root / "scripts/narrow/sneaky.py").write_text(
                "import scripts.hidden.secret_dep\n",
                encoding="utf-8",
            )
            table = _make_table(
                {
                    "ok-py": ci_steps.Step(
                        name="ok-py",
                        job="linux",
                        run="python3 scripts/narrow/ok.py",
                        inputs=("scripts/narrow/ok.py",),
                    ),
                    "sneaky-py": ci_steps.Step(
                        name="sneaky-py",
                        job="linux",
                        run="python3 scripts/narrow/sneaky.py",
                        inputs=("scripts/narrow/sneaky.py",),
                    ),
                    "heredoc-step": ci_steps.Step(
                        name="heredoc-step",
                        job="linux",
                        run="python3 - <<'EOF'\nprint(1)\nEOF",
                        inputs=("scripts/narrow/ok.py",),
                    ),
                    "subshell-step": ci_steps.Step(
                        name="subshell-step",
                        job="linux",
                        run="echo $(cat scripts/narrow/ok.py)",
                        inputs=("scripts/narrow/ok.py",),
                    ),
                    "dotdot-step": ci_steps.Step(
                        name="dotdot-step",
                        job="linux",
                        run="python3 scripts/narrow/../hidden/secret_dep.py",
                        inputs=("scripts/narrow/ok.py",),
                    ),
                }
            )
            p_ok = ci_steps.plan_prism_checkout_include(table, "linux", ["scripts/narrow/ok.py"], only=["ok-py"], env={}, root=root)
            self.assertEqual(p_ok.reason, "ok")
            self.assertEqual(p_ok.include, "ci:scripts/ci:scripts/narrow/ok.py")

            p_sneaky = ci_steps.plan_prism_checkout_include(
                table, "linux", ["scripts/narrow/sneaky.py"], only=["sneaky-py"], env={}, root=root
            )
            self.assertEqual(p_sneaky.include, "")
            self.assertIn("import verification failed", p_sneaky.reason)

            for bad_name in ("heredoc-step", "subshell-step", "dotdot-step"):
                p_bad = ci_steps.plan_prism_checkout_include(
                    table, "linux", ["scripts/narrow/ok.py"], only=[bad_name], env={}, root=root
                )
                self.assertEqual(p_bad.include, "", f"{bad_name} must fail closed")

    def test_table_load_closure_includes_static_and_built_inputs(self) -> None:
        table = _make_table(
            {
                "narrow": ci_steps.Step(
                    name="narrow",
                    job="linux",
                    run="python3 scripts/x/check.py",
                    inputs=("scripts/x/check.py",),
                ),
                "other-built": ci_steps.Step(
                    name="other-built",
                    job="linux",
                    run="python3 scripts/ci/python_tests_reading_changes.py",
                    inputs=("scripts/ci/python_tests_reading_changes.py",),
                    inputs_from="ci/test-reads.txt",
                ),
                "other-static": ci_steps.Step(
                    name="other-static",
                    job="linux",
                    run="python3 scripts/y/check.py",
                    inputs=("scripts/y/check.py",),
                    inputs_from="plans/custom-reads.txt",
                ),
            }
        )
        # Routing only `narrow` still includes table-load prefixes needed by `ci_steps.load()`!
        plan = ci_steps.plan_prism_checkout_include(table, "linux", ["scripts/x/check.py"], only=["narrow"], env={})
        self.assertEqual(plan.reason, "ok")
        self.assertIn("plans/custom-reads.txt", plan.prefixes)
        self.assertIn("scripts", plan.prefixes)
        self.assertIn("tests", plan.prefixes)
        self.assertTrue(
            any(p.startswith(".github/") and p.endswith("/ci-guards.yml") for p in plan.prefixes),
            plan.prefixes,
        )

    def test_prefix_cap_fails_closed(self) -> None:
        many_inputs = tuple(f"pkg{i:03d}/file.py" for i in range(ci_steps.SPARSE_CHECKOUT_MAX_PREFIXES + 5))
        table = _make_table(
            {
                "many": ci_steps.Step(
                    name="many",
                    job="linux",
                    run="python3 pkg000/file.py",
                    inputs=many_inputs,
                )
            }
        )
        plan = ci_steps.plan_prism_checkout_include(table, "linux", ["pkg000/file.py"], env={})
        self.assertEqual(plan.include, "")
        self.assertIn("exceeds cap", plan.reason)

    def test_cli_checkout_include_plain_json_yield_and_opt_out(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "ci").mkdir()
            table_path = root / "ci/steps.toml"
            table_path.write_text(
                '[jobs]\nlinux = "linux"\n\n'
                '[step.narrow]\njob = "linux"\n'
                'inputs = ["plans/a.json", "scripts/a/check.py"]\n'
                'run = "python3 scripts/a/check.py"\n',
                encoding="utf-8",
            )
            paths_file = root / "changed.txt"
            paths_file.write_text("plans/a.json\n", encoding="utf-8")

            clean_env = {k: v for k, v in os.environ.items() if k not in (ci_steps.PRISM_CHECKOUT_INCLUDE_ENV, ci_steps.SPARSE_CHECKOUT_OPT_OUT_ENV)}
            with mock.patch.dict(os.environ, clean_env, clear=True):
                buf = io.StringIO()
                with redirect_stdout(buf):
                    rc = ci_steps.main(["--table", str(table_path), "checkout-include", "--job", "linux", "--paths-file", str(paths_file)])
                self.assertEqual(rc, 0)
                self.assertEqual(buf.getvalue().strip(), "ci:plans/a.json:scripts/a/check.py:scripts/ci")

                buf_json = io.StringIO()
                with redirect_stdout(buf_json):
                    rc = ci_steps.main(["--table", str(table_path), "checkout-include", "--job", "linux", "--paths-file", str(paths_file), "--json"])
                self.assertEqual(rc, 0)
                payload = json.loads(buf_json.getvalue())
                self.assertEqual(payload["reason"], "ok")
                self.assertFalse(payload["yielded"])
                self.assertEqual(payload["include"], "ci:plans/a.json:scripts/a/check.py:scripts/ci")

            # Rule #0 yield via env
            with mock.patch.dict(os.environ, {**clean_env, ci_steps.PRISM_CHECKOUT_INCLUDE_ENV: "override/dir"}, clear=True):
                buf_y = io.StringIO()
                with redirect_stdout(buf_y):
                    rc = ci_steps.main(["--table", str(table_path), "checkout-include", "--job", "linux", "--paths-file", str(paths_file), "--json"])
                self.assertEqual(rc, 0)
                payload = json.loads(buf_y.getvalue())
                self.assertTrue(payload["yielded"])
                self.assertEqual(payload["include"], "override/dir")

            # Explicit opt-out via env
            with mock.patch.dict(os.environ, {**clean_env, ci_steps.SPARSE_CHECKOUT_OPT_OUT_ENV: "0"}, clear=True):
                buf_o = io.StringIO()
                with redirect_stdout(buf_o):
                    rc = ci_steps.main(["--table", str(table_path), "checkout-include", "--job", "linux", "--paths-file", str(paths_file)])
                self.assertEqual(rc, 0)
                self.assertEqual(buf_o.getvalue().strip(), "")


if __name__ == "__main__":
    unittest.main()
