#!/usr/bin/env python3
"""Guards for the web CI, react-apps, compile-preflight, compile-ts, and changed-tests speedups.

Holds the invariants that keep these jobs fast without dropping any coverage or fail-closed checks:
1. changed-tests.yml skips the full-tree checkout when only non-runnable tests (TS, Rust, Swift, Go, Ruby)
   changed, materializing just those paths for routing, while Python/shell tests, nightly workflows, and
   metacharacter paths still fail closed to the full checkout.
2. ci-web.yml's PR-scoped webview rules skip unrelated webviews/test/*.test.ts(x) unit tests while still
   running on prScope, ui-rules, gallery-coverage, scripts/, dev-server/, and gallery files; Check webviews
   skips rebuilding the 4 web bundles on PRs (already built by react-apps-head-bundles) while running the
   fast non-bundle matrix checks with base-compared fallback; react-apps-base-check gates Bun/Node/Playwright
   setup on replay != '0' (with head-rerun fallback).
3. cmux-next-compile-preflight.yml uses a blobless sparse checkout covering every web-bundle-key.py --inputs
   path plus dynamic expansion and fsr-bun-cache.
4. cmux-next-fast-gates.yml's compile-ts uses a blobless sparse checkout covering every TS_WORKSPACES
   directory and declared extra input plus fsr-bun-cache.
5. test_webviews_no_duplicate_import_names.py fast-path still catches duplicates and ignores fixture strings.
"""
from __future__ import annotations

import fnmatch
import importlib.util
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)


ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"


def _sparse_matches(pats: list[str], rel: str) -> bool:
    """Non-cone git sparse-checkout matching (last matching rule wins)."""
    parts = rel.split("/")
    prefixes = [("/".join(parts[:i]), i < len(parts)) for i in range(1, len(parts) + 1)]
    keep = False
    for raw in pats:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        neg = line.startswith("!")
        core = line[1:] if neg else line
        dir_only = core.endswith("/")
        core = core.rstrip("/")
        hit = False
        for p, is_dir in prefixes:
            if dir_only and not is_dir:
                continue
            if "**/" in core:
                rx = "^" + re.escape(core.lstrip("/")).replace(r"\*\*/", "(?:.*/)?").replace(r"\*", "[^/]*") + "$"
                if re.match(rx, p):
                    hit = True
                    break
            elif core.startswith("/") or "/" in core:
                if fnmatch.fnmatchcase(p, core.lstrip("/")) and p.count("/") == core.lstrip("/").count("/"):
                    hit = True
                    break
            else:
                if fnmatch.fnmatchcase(p.rsplit("/", 1)[-1], core):
                    hit = True
                    break
        if hit:
            keep = not neg
    return keep


def _extract_candidates_python(workflow_text: str) -> str:
    m = re.search(
        r"- name: Look for test paths in the complete diff.*?<<'PY'\n(.*?)\n          PY\n",
        workflow_text,
        re.S,
    )
    assert m is not None, "candidates python block not found in changed-tests.yml"
    lines = m.group(1).splitlines()
    indent = min(len(l) - len(l.lstrip()) for l in lines if l.strip())
    return "\n".join(l[indent:] for l in lines) + "\n"


def _run_candidates(paths: list[str]) -> dict[str, str]:
    script = _extract_candidates_python((WORKFLOWS / "changed-tests.yml").read_text(encoding="utf-8"))
    with tempfile.TemporaryDirectory() as tmp:
        plist = Path(tmp) / "paths"
        plist.write_text("\n".join(paths) + ("\n" if paths else ""), encoding="utf-8")
        proc = subprocess.run(
            [sys.executable, "-I", "-c", script, str(plist)],
            cwd=ROOT,
            check=True,
            capture_output=True,
            text=True,
        )
    out: dict[str, str] = {}
    lines = proc.stdout.splitlines()
    i = 0
    while i < len(lines):
        line = lines[i]
        if "<<" in line:
            key, delim = line.split("<<", 1)
            buf = []
            i += 1
            while i < len(lines) and lines[i] != delim:
                buf.append(lines[i])
                i += 1
            out[key] = "\n".join(buf)
        elif "=" in line:
            k, v = line.split("=", 1)
            out[k] = v
        i += 1
    return out


class ChangedTestsSparseRoutingTests(unittest.TestCase):
    def test_ts_test_only_skips_full_checkout_and_materializes_route_path(self) -> None:
        out = _run_candidates([
            "webviews/src/agent-session/acpmux/Composer.tsx",
            "webviews/test/composer-followup-shortcuts.test.tsx",
        ])
        self.assertEqual(out["full"], "false")
        self.assertEqual(out["nightly"], "false")
        self.assertEqual(out["route_paths"], "/webviews/test/composer-followup-shortcuts.test.tsx")

    def test_rust_and_swift_tests_skip_full_checkout_and_materialize_route_paths(self) -> None:
        out = _run_candidates([
            "cmux-tui/crates/acpmux/tests/queue_order.rs",
            "Packages/macOS/CmuxNext/Tests/CmuxNextTests/QueueTests.swift",
        ])
        self.assertEqual(out["full"], "false")
        self.assertEqual(
            out["route_paths"].splitlines(),
            [
                "/cmux-tui/crates/acpmux/tests/queue_order.rs",
                "/Packages/macOS/CmuxNext/Tests/CmuxNextTests/QueueTests.swift",
            ],
        )

    def test_python_or_shell_test_requires_full_checkout(self) -> None:
        for path in ("tests/test_ci_web_speed_guards.py", "scripts/cmux-next/tests/foo-test.sh"):
            with self.subTest(path=path):
                out = _run_candidates([path])
                self.assertEqual(out["full"], "true")
                self.assertNotIn("route_paths", out)

    def test_nightly_workflow_requires_full_checkout(self) -> None:
        out = _run_candidates([".github/workflows/nightly-next.yml"])
        self.assertEqual(out["full"], "true")
        self.assertEqual(out["nightly"], "true")

    def test_metacharacter_or_whitespace_test_path_fails_closed_to_full_checkout(self) -> None:
        for path in ("webviews/test/has space.test.ts", "webviews/test/[bracket].test.ts"):
            with self.subTest(path=path):
                out = _run_candidates([path])
                self.assertEqual(out["full"], "true")


class CiWebSpeedGuardTests(unittest.TestCase):
    def setUp(self) -> None:
        self.text = (WORKFLOWS / "ci-web.yml").read_text(encoding="utf-8")
        self.doc = _safe_load_yaml(self.text)

    def test_pr_scoped_rules_regex_skips_unrelated_unit_tests_but_keeps_all_real_inputs(self) -> None:
        shard_steps = self.doc["jobs"]["react-apps-check-shard"]["steps"]
        pr_step = next(s for s in shard_steps if s.get("id") == "pr-scoped-start")
        m = re.search(r"grep -qE '([^']+)' \"\$CMUX_PR_CHANGED_FILES\"", pr_step["env"]["PR_SCOPED_RULES"])
        self.assertIsNotNone(m)
        rx = re.compile(m.group(1))
        for must_match in (
            "webviews/test/support/prScope.ts",
            "webviews/test/ui-rules.test.ts",
            "webviews/test/ui-rules.ts",
            "webviews/test/ui-rules.pending.json",
            "webviews/test/gallery-coverage.test.ts",
            "webviews/test/gallery-coverage.allowlist.json",
            "webviews/scripts/gallery/entries.ts",
            "webviews/dev-server/galleryHost.ts",
            "webviews/src/gallery/format.ts",
            "webviews/src/pages/settings/components/ThemeTokens.gallery.tsx",
            "webviews/package.json",
            "scripts/tests/test_pr_scoped_webviews_checks.py",
            ".github/workflows/ci-web.yml",
        ):
            self.assertRegex(must_match, rx, f"{must_match} must trigger pr-scoped-rules")
        for must_skip in (
            "webviews/test/composer-followup-shortcuts.test.tsx",
            "webviews/test/agent-pane-view-race.test.ts",
            "webviews/src/agent-session/acpmux/Composer.tsx",
        ):
            self.assertNotRegex(must_skip, rx, f"{must_skip} must not trigger pr-scoped-rules")

    def test_check_webviews_skips_redundant_bundle_rebuild_on_pr_with_fast_checks_and_fallback(self) -> None:
        shard_steps = self.doc["jobs"]["react-apps-check-shard"]["steps"]
        step = next(s for s in shard_steps if s.get("id") == "webviews-check")
        run = step["run"]
        self.assertIn("--skip typecheck --skip check:bundle-matrix", run)
        self.assertIn(
            "web-bundle-matrix.sh --no-install --skip typecheck "
            "--skip bundle:agent-pane --skip bundle:pages --skip bundle:webviews-app --skip bundle:agent-activity",
            run,
        )
        self.assertIn("--only check:bundle-matrix", run)

    def test_base_check_uses_fsr_bun_cache_without_changing_replay_gating_contract(self) -> None:
        base_steps = self.doc["jobs"]["react-apps-base-check"]["steps"]
        by_name = {s.get("name"): s for s in base_steps}
        self.assertIn("Use the VM runner guest Bun cache", by_name)
        self.assertIn(
            "steps.fsr-bun-cache.outputs.hit != 'true'",
            str(by_name["Cache Bun package cache (restore only off feat-cmux-next)"].get("if", "")),
        )
        # Preserve test_webviews_test_history's exact replay-gated step set.
        gated = {s["name"] for s in base_steps if "steps.history.outputs.replay != '0'" in str(s.get("if", ""))}
        self.assertEqual(
            gated,
            {"Use the base's bun", "Install webview dependencies", "Build base web bundles", "Install headless engines"},
        )


class CompilePreflightAndCompileTsSparseTests(unittest.TestCase):
    def test_compile_preflight_sparse_covers_web_bundle_key_inputs(self) -> None:
        doc = _safe_load_yaml((WORKFLOWS / "cmux-next-compile-preflight.yml").read_text(encoding="utf-8"))
        steps = doc["jobs"]["web"]["steps"]
        checkouts = [s for s in steps if str(s.get("uses", "")).startswith("actions/checkout@")]
        self.assertEqual(len(checkouts), 2)
        for co in checkouts:
            self.assertEqual(co["with"].get("filter"), "blob:none")
            self.assertIs(co["with"].get("sparse-checkout-cone-mode"), False)
            self.assertTrue(co["with"].get("sparse-checkout"))
        pats = str(checkouts[0]["with"]["sparse-checkout"]).splitlines()
        raw_inputs = subprocess.check_output(
            [sys.executable, str(ROOT / "scripts/cmux-next/web-bundle-key.py"), str(ROOT), "--inputs"],
            text=True,
        ).splitlines()
        for entry in raw_inputs:
            path = entry.strip().removeprefix(":(glob)")
            if not path:
                continue
            sample = path.replace("**/*", "CmuxNextPages/Localizable").replace("*", "sample")
            if (ROOT / sample).is_dir():
                sample = sample.rstrip("/") + "/index.ts"
            self.assertTrue(_sparse_matches(pats, sample), f"web-bundle-key input {entry!r} not in &web-bundle-sparse")

    def test_compile_ts_sparse_covers_all_ts_workspaces_and_extra_inputs(self) -> None:
        doc = _safe_load_yaml((WORKFLOWS / "cmux-next-fast-gates.yml").read_text(encoding="utf-8"))
        steps = doc["jobs"]["compile-ts"]["steps"]
        co = next(s for s in steps if s.get("name") == "Checkout")
        pool = next(s for s in steps if s.get("name") == "Pool mirror: checkout")
        self.assertEqual(co["with"].get("filter"), "blob:none")
        self.assertIs(co["with"].get("sparse-checkout-cone-mode"), False)
        sparse = str(co["with"]["sparse-checkout"])
        self.assertEqual(pool["env"]["SPARSE"], sparse)
        pats = sparse.splitlines()

        sys.path.insert(0, str(ROOT / "scripts" / "ci"))
        import cmux_next_fast_gates as fg

        for ws_name, (directory, _, _, extras) in fg.TS_WORKSPACES.items():
            sample = directory.rstrip("/") + "/package.json"
            self.assertTrue(_sparse_matches(pats, sample), f"TS workspace {ws_name} ({sample}) not in &compile-ts-sparse")
            for extra in extras:
                ex_sample = extra.rstrip("/") + "/index.ts" if extra.endswith("/") else extra
                self.assertTrue(
                    _sparse_matches(pats, ex_sample),
                    f"TS workspace {ws_name} extra input {extra!r} not in &compile-ts-sparse",
                )


    def test_compile_preflight_same_tree_receipt_dedupes_validation_runs(self) -> None:
        doc = _safe_load_yaml((WORKFLOWS / "cmux-next-compile-preflight.yml").read_text(encoding="utf-8"))
        steps = doc["jobs"]["web"]["steps"]
        by_id = {step.get("id"): step for step in steps if step.get("id")}
        by_name = {step.get("name"): step for step in steps if step.get("name")}
        consumer_receipt = by_id["web-bundle-receipt"]
        live_receipt = by_id["live-web-receipt"]
        write_receipt = by_id["web-bundle-receipt-write"]
        save_receipt = by_name["Save the web bundle build receipt"]
        build_step = by_name["Build the web bundles (the build NIGHTLY runs)"]
        # Consumer receipt only applies when inputs.publish is false and strict strings are built.
        self.assertIs(consumer_receipt["with"]["lookup-only"], True)
        self.assertIn("!inputs.publish", consumer_receipt["if"])
        self.assertIn("!inputs.strings_best_effort", consumer_receipt["if"])
        self.assertEqual(consumer_receipt["with"]["path"], ".same-tree/web-bundle-receipt")
        # Live-base receipt lookup is lookup-only under the same path and key prefix.
        self.assertIs(live_receipt["with"]["lookup-only"], True)
        self.assertEqual(live_receipt["with"]["path"], ".same-tree/web-bundle-receipt")
        self.assertIn("steps.live-web-receipt.outputs.cache-hit == 'true'", by_id["live-web"]["env"]["HIT"])
        # Receipt save never runs on strings_best_effort builds and uses the exact same .same-tree path.
        self.assertIn("!inputs.strings_best_effort", write_receipt["if"])
        self.assertEqual(save_receipt["with"]["path"], ".same-tree/web-bundle-receipt")
        self.assertIn("steps.web-bundle-receipt.outputs.cache-hit != 'true'", build_step["if"])
        for setup_name in ("Setup Bun", "Setup Node", "Fast fail - no webviews module binds a name twice"):
            self.assertIn("steps.web-bundle-receipt.outputs.cache-hit != 'true'", by_name[setup_name]["if"])


class DuplicateImportFastPathTests(unittest.TestCase):
    def test_fast_path_matches_expected_duplicates_and_ignores_fixtures(self) -> None:
        spec = importlib.util.spec_from_file_location(
            "test_webviews_no_duplicate_import_names",
            ROOT / "tests" / "test_webviews_no_duplicate_import_names.py",
        )
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        self.assertEqual(mod.duplicates("import { a, b } from './m';\n"), [])
        self.assertEqual(mod.duplicates("import { a, b, a } from './m';\n"), ["a"])
        self.assertEqual(mod.duplicates("import { a } from './m';\nimport { a } from './n';\n"), ["a"])
        fixture = "import { a } from './m';\nconst f = `\nimport { a } from './n';\n`;\n"
        self.assertEqual(mod.duplicates(fixture), [])


if __name__ == "__main__":
    unittest.main()
