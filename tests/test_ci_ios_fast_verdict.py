#!/usr/bin/env python3
"""The fast iOS verdict (scripts/ci/ios_fast_verdict.py and pr-pipeline.yml's ios-fast-runner and ios-fast jobs):
the diff maps to the changed kit test target or a build, and the check is additive (its own job, not required, the
full matrix untouched).

    python3 tests/test_ci_ios_fast_verdict.py
"""

from __future__ import annotations

import contextlib
import io
import functools
import json
import multiprocessing
import os
import re
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)


@functools.lru_cache(maxsize=32)
def _workflow_doc(name: str) -> dict:
    return _safe_load_yaml((ROOT / ".github/workflows" / name).read_text(encoding="utf-8"))

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ios_fast_verdict as fv  # noqa: E402
sys.path.insert(0, str(ROOT / "tests"))
import test_ci_edit_events_start_no_runner as gh_expr  # noqa: E402  (its GitHub expression evaluator)
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

KIT = "cmux-next-ios/CmuxMobileKit/"


class PlanTest(unittest.TestCase):
    def plan(self, *paths: str) -> dict:
        return fv.plan(list(paths))

    def test_a_kit_source_runs_its_test_target_and_builds_the_app(self) -> None:
        # The app and its UI tests link the kit: a kit API change that broke only them landed (cmux#55664).
        p = self.plan(KIT + "Sources/CmuxMobileShell/Foo.swift", KIT + "Sources/CmuxMobileChief/Bar.swift")
        self.assertTrue(p["run"])
        self.assertEqual(p["tests"], ["CmuxMobileChiefTests", "CmuxMobileShellTests"])
        self.assertFalse(p["build"])
        self.assertTrue(p["app"])

    def test_a_kit_test_file_runs_its_target_only(self) -> None:
        p = self.plan(KIT + "Tests/CmuxMobileVoiceTests/VoiceTests.swift")
        self.assertEqual(p["tests"], ["CmuxMobileVoiceTests"])
        self.assertFalse(p["app"])

    def test_a_shared_package_builds_the_kit_and_the_app(self) -> None:
        p = self.plan("Packages/Shared/CmuxTheme/Sources/CmuxTheme/Theme.swift")
        self.assertTrue(p["build"])
        self.assertTrue(p["app"])

    def rust_root(self, files: dict[str, str]) -> Path:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        for rel, text in files.items():
            (root / rel).parent.mkdir(parents=True, exist_ok=True)
            (root / rel).write_text(text)
        return root

    def test_rust_the_swift_surface_sees_builds_the_kit_and_the_app(self) -> None:
        # cmux#55399: a cmux-tui crate change can break the iOS build; one that names the bindings, a C export or an
        # Apple target, a build.rs, or a file the planner cannot read (deleted) still takes the Mac.
        files = {
            "cmux-next-ios/rust/crates/cmux-mobile-link-ffi/src/api.rs": "#[uniffi::export]\npub fn ping() {}\n",
            "cmux-tui/crates/cmux-rd-ffi/src/lib.rs": '#[no_mangle]\npub extern "C" fn rd() {}\n',
            "cmux-tui/crates/cmux-wg/src/tun.rs": '#[cfg(target_os = "ios")]\nfn tun() {}\n',
            "cmux-tui/crates/cmux-wg/Cargo.toml": "[target.'cfg(target_vendor = \"apple\")'.dependencies]\n",
            "cmux-next-ios/rust/crates/cmux-mobile-link-ffi/Cargo.toml": "[dependencies]\nuniffi = \"0.29\"\n",
            "cmux-tui/crates/cmux-wg/build.rs": "fn main() {}\n",
        }
        root = self.rust_root(files)
        for path in [*files, "cmux-tui/crates/cmux-wg/src/gone.rs", "cmux-tui/rust-toolchain.toml"]:
            with self.subTest(path=path):
                p = fv.plan([path], root=root)
                self.assertTrue(p["build"])
                self.assertTrue(p["app"])
                self.assertTrue(p["proof"])
                self.assertTrue(fv.affects([path], root=root))

    def test_rust_the_swift_surface_cannot_see_plans_nothing(self) -> None:
        # 11-27 22:00-23:30Z: 7 of 10 sampled Mac runs (about 14 min each) were these: a lock bump, a crate's
        # internals, its tests. The Linux Rust steps compile and test them; the bindings are the same.
        files = {
            "cmux-tui/Cargo.lock": "[[package]]\nname = \"uniffi\"\n",
            "cmux-tui/Cargo.toml": "[workspace]\nmembers = [\"crates/*\"]\n",
            "cmux-tui/crates/cmux-cloud-wire/src/lib.rs": "pub fn wire() -> u8 { 1 }\n",
            "cmux-tui/crates/cmux-cloud-wire/src/tests.rs": "#[test]\nfn t() {}\n",
            "cmux-next-ios/rust/crates/cmux-mobile-host/tests/relay.rs": "#[test]\nfn relay() {}\n",
            "cmux-tui/vendor/smoltcp/src/lib.rs": "pub mod iface;\n",
        }
        root = self.rust_root(files)
        p = fv.plan(list(files), root=root)
        self.assertFalse(p["run"], p)
        self.assertFalse(p["proof"])
        self.assertFalse(fv.affects(list(files), root=root))
        # With a Swift change beside them, only the Swift plans.
        p = fv.plan([*files, KIT + "Tests/CmuxMobileVoiceTests/VoiceTests.swift"], root=root)
        self.assertEqual(p["tests"], ["CmuxMobileVoiceTests"])
        self.assertFalse(p["app"])

    def test_a_rust_crate_test_fixture_plans_nothing(self) -> None:
        # 2026-11-29: cmux#67773 (Cargo.lock files plus cmux-rd-proto/tests/vectors/control.json) ran the Swift
        # build and was held hours on Swift errors in files it never touched. Leo: "why does it wait on ios checks?"
        files = {
            "cmux-next-ios/rust/Cargo.lock": "[[package]]\nname = \"uniffi\"\n",
            "cmux-tui/crates/cmux-rd-proto/tests/vectors/control.json": "{\"uniffi\": \"no_mangle\"}\n",
        }
        root = self.rust_root(files)
        p = fv.plan(list(files), root=root)
        self.assertFalse(p["run"], p)
        self.assertFalse(p["proof"])
        self.assertFalse(fv.affects(list(files), root=root))
        self.assertTrue(fv.rust_test_data("cmux-tui/crates/cmux-rd-proto/tests/vectors/control.json"))
        self.assertFalse(fv.rust_test_data("cmux-tui/crates/cmux-rd-proto/tests/control.rs"))

    def test_a_sparse_checkout_reads_rust_from_the_commit(self) -> None:
        # Both CI callers check out sparsely, with cmux-tui/ left off disk. Before: every Rust path read as
        # unreadable and took the Mac, so cmux#61886 (a cloud server change whose only routed files were
        # generated cmux-cloud-wire .rs) ran the ios fast verdict on 5 heads (2026-11-28 01:58-07:35Z).
        # After: the commit's text decides; a path the commit lacks (a deletion) still builds.
        # cmux-cloud-wire left the kit's inputs with cmux#73277, so a crate the kit still reads stands in for it.
        server = {
            "cmux-tui/crates/cmux-rd-proto/src/generated/ops_02.rs": "pub struct Op { pub id: u32 }\n",
            "cmux-tui/crates/cmux-rd-proto/src/generated/index.rs": "pub mod ops_02;\n",
        }
        ffi = {"cmux-tui/crates/cmux-rd-ffi/src/lib.rs": '#[no_mangle]\npub extern "C" fn rd() {}\n'}
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            git = ["git", "-C", tmp, "-c", "user.email=t@t", "-c", "user.name=t"]
            subprocess.run([*git, "init", "-q"], check=True)
            for rel, text in {**server, **ffi}.items():
                (root / rel).parent.mkdir(parents=True, exist_ok=True)
                (root / rel).write_text(text)
            subprocess.run([*git, "add", "-A"], check=True)
            subprocess.run([*git, "commit", "-qm", "head"], check=True)
            for rel in [*server, *ffi]:
                (root / rel).unlink()  # what the sparse checkout leaves on disk: nothing under cmux-tui/
            self.assertFalse(fv.affects(list(server), root=root))
            self.assertFalse(fv.plan(list(server), root=root)["run"])
            self.assertTrue(fv.affects(list(ffi), root=root))
            self.assertTrue(fv.affects(["cmux-tui/crates/cmux-rd-proto/src/gone.rs"], root=root))

    def test_the_matrix_cells_run_the_tests_that_read_them(self) -> None:
        p = self.plan("cmux-next-ios/reliability-matrix/cells.json")
        self.assertEqual(p["tests"], ["CmuxMobileLiveTests"])
        self.assertFalse(p["app"])
        self.assertFalse(p["build"])

    def test_a_base_that_named_the_bindings_builds(self) -> None:
        # A removed uniffi export changes the bindings though the head no longer names it.
        path = "cmux-next-ios/rust/crates/cmux-mobile-link-ffi/src/api.rs"
        root = self.rust_root({path: "pub fn ping() {}\n"})
        self.assertFalse(fv.plan([path], root=root)["run"])
        self.assertTrue(fv.plan([path], root=root, base_marked={path})["build"])

    def test_the_base_grep_reads_the_base_tree(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            git = ["git", "-C", tmp, "-c", "user.email=t@t", "-c", "user.name=t"]
            subprocess.run([*git, "init", "-q"], check=True)
            marked, plain = "cmux-tui/crates/a/src/lib.rs", "cmux-tui/crates/b/src/lib.rs"
            for rel, text in ((marked, "#[uniffi::export]\nfn f() {}\n"), (plain, "fn g() {}\n")):
                (Path(tmp) / rel).parent.mkdir(parents=True, exist_ok=True)
                (Path(tmp) / rel).write_text(text)
            subprocess.run([*git, "add", "-A"], check=True)
            subprocess.run([*git, "commit", "-qm", "base"], check=True)
            cwd = os.getcwd()
            os.chdir(tmp)
            try:
                got = fv.base_marked_paths([marked, plain, "cmux-tui/Cargo.lock", "docs/a.md"], base="HEAD")
            finally:
                os.chdir(cwd)
            self.assertEqual(got, {marked})

    def test_the_ere_and_the_regex_agree(self) -> None:
        for text in ("uniffi::Record", 'extern "C" fn', "#[no_mangle]", 'cfg(target_os = "macos")',
                     'cfg(target_vendor="apple")', "fn plain()", 'target_os = "linux"'):
            with self.subTest(text=text):
                ere = subprocess.run(["grep", "-qE", fv.RUST_SWIFT_MARK_ERE], input=text, text=True).returncode == 0
                self.assertEqual(bool(fv.RUST_SWIFT_MARK.search(text)), ere)

    def test_a_rust_crate_the_ffi_does_not_compile_plans_nothing(self) -> None:
        import ios_link_ffi_key
        packages, _ = ios_link_ffi_key.closure("HEAD")
        crates = ROOT / "cmux-tui" / "crates"
        other = sorted(d.name for d in crates.iterdir() if d.is_dir() and f"cmux-tui/crates/{d.name}" not in packages)
        if not other:
            self.skipTest("the FFI compiles every cmux-tui crate")
        path = f"cmux-tui/crates/{other[0]}/src/lib.rs"
        self.assertFalse(self.plan(path)["run"])
        self.assertFalse(fv.affects([path]))

    def test_affects_matches_the_plan(self) -> None:
        for path in ("docs/a.md", "web/app/page.tsx", KIT + "README.md", KIT + "Package.swift",
                     "cmux-next-ios/App/A.swift", KIT + "Tests/CmuxMobileInstantPerfTests/A.swift"):
            with self.subTest(path=path):
                # A skipped test target is still an iOS path: the router holds the status for it.
                self.assertEqual(fv.affects([path]), self.plan(path)["run"] or "/Tests/" in path)

    def test_every_planned_target_exists(self) -> None:
        have = fv.test_targets(fv.ROOT)
        self.assertTrue(have, "the kit has test targets")
        sources = ROOT / KIT / "Sources"
        for module in sorted(d.name for d in sources.iterdir() if d.is_dir()):
            with self.subTest(module=module):
                p = self.plan(f"{KIT}Sources/{module}/X.swift")
                self.assertTrue(set(p["tests"]) <= have)
                self.assertTrue(p["tests"] or p["build"], "a changed kit module always gets a verdict")

    def test_the_skipped_targets_never_run(self) -> None:
        p = self.plan(KIT + "Tests/CmuxMobileInstantPerfTests/A.swift", KIT + "Tests/CmuxMobileLinkFFILinuxTests/B.swift")
        self.assertEqual(p["tests"], [])
        self.assertFalse(p["run"])

    def test_a_module_without_tests_builds_the_kit(self) -> None:
        have = fv.test_targets(fv.ROOT)
        bare = [d.name for d in (ROOT / KIT / "Sources").iterdir() if d.is_dir() and d.name + "Tests" not in have]
        if not bare:
            self.skipTest("every kit module has a test target")
        p = self.plan(f"{KIT}Sources/{bare[0]}/X.swift")
        self.assertEqual(p["tests"], [])
        self.assertTrue(p["build"])

    def test_the_app_builds_the_app(self) -> None:
        p = self.plan("cmux-next-ios/App/Sources/RootView.swift", "cmux-next-ios/project.yml")
        self.assertTrue(p["app"])
        self.assertEqual(p["tests"], [])
        self.assertFalse(p["build"])

    def test_the_package_manifest_builds_the_kit(self) -> None:
        p = self.plan(KIT + "Package.swift")
        self.assertTrue(p["build"])

    def test_a_path_ios_kit_does_not_route_plans_nothing(self) -> None:
        for path in ("docs/a.md", "web/app/page.tsx", "cmux-next-ios/verify/parity-mac/row.md", KIT + "README.md"):
            with self.subTest(path=path):
                p = self.plan(path)
                self.assertFalse(p["run"])
                self.assertEqual(fv.summary(p), "no iOS target changed")

    def test_its_own_files_build_the_kit(self) -> None:
        # The check runs on the pull request that changes it.
        for path in fv.SELF:
            with self.subTest(path=path):
                self.assertTrue(self.plan(path)["build"])

    def test_only_its_own_files_need_no_flow_proof(self) -> None:
        # cmux#62950 changed only ios_fast_verdict.sh: the kit built, then cmux/ios-fast waited on an ios-flows record
        # that `cmux ios verify` never posts for a diff no flow reads, so the status stayed pending for good.
        self.assertFalse(self.plan(*fv.SELF)["proof"])
        self.assertTrue(self.plan(fv.SELF[0], KIT + "Sources/CmuxMobileKit/A.swift")["proof"])
        self.assertFalse(self.plan("docs/a.md")["proof"])
        for wf in ("pr-router.yml", "ios-fast-verdict-dispatch.yml"):
            with self.subTest(workflow=wf):
                text = (ROOT / ".github/workflows" / wf).read_text()
                self.assertIn("PROOF: ${{ needs.pipeline.outputs.ios_fast_proof }}", text)
                self.assertIn('[ "$PROOF" != false ] && [ "$NEED_PROOF" = true ]', text)
        pipeline = _workflow_doc("pr-pipeline.yml")
        self.assertEqual(pipeline["jobs"]["ios-fast-runner"]["outputs"]["proof"], "${{ steps.plan.outputs.proof }}")

    def test_many_targets_fall_back_to_a_build(self) -> None:
        have = sorted(fv.test_targets(fv.ROOT) - fv.SKIPPED_TESTS)
        self.assertGreater(len(have), fv.MAX_TEST_TARGETS)
        p = self.plan(*(f"{KIT}Tests/{t}/A.swift" for t in have))
        self.assertEqual(p["tests"], [])
        self.assertTrue(p["build"])

    def test_tests_and_a_build_run_the_tests_only(self) -> None:
        # A test run builds the kit's bundle: no separate build-for-testing.
        p = self.plan(KIT + "Sources/CmuxMobileShell/Foo.swift", KIT + "Package.swift")
        self.assertEqual(p["tests"], ["CmuxMobileShellTests"])
        self.assertFalse(p["build"])

    def test_why_is_capped(self) -> None:
        p = self.plan(*(f"{KIT}Sources/CmuxMobileShell/F{i}.swift" for i in range(50)))
        self.assertEqual(len(p["why"]), fv.MAX_WHY + 1)

    def test_the_cli_writes_one_line_outputs(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            paths = Path(tmp, "paths")
            paths.write_bytes(f"{KIT}Sources/CmuxMobileShell/Foo.swift\0cmux-next-ios/App/A.swift\0".encode())
            out = Path(tmp, "out")
            env = {**os.environ, "GITHUB_OUTPUT": str(out)}
            subprocess.run([sys.executable, str(ROOT / "scripts/ci/ios_fast_verdict.py"), "plan", "--paths-file",
                            str(paths)], check=True, capture_output=True, env=env)
            lines = dict(line.split("=", 1) for line in out.read_text().splitlines())
        self.assertEqual(lines["run"], "true")
        self.assertEqual(json.loads(lines["plan"])["tests"], ["CmuxMobileShellTests"])
        self.assertEqual(lines["summary"], "tests CmuxMobileShellTests; app build")

    def test_status_without_a_token_warns_and_passes(self) -> None:
        env = {k: v for k, v in os.environ.items() if k not in ("TOKENS", "REPO", "SHA")}
        r = subprocess.run([sys.executable, str(ROOT / "scripts/ci/ios_fast_verdict.py"), "status", "success", "x"],
                           capture_output=True, text=True, env=env)
        self.assertEqual(r.returncode, 0)
        self.assertIn("not posted", r.stdout)

    def test_status_refused_on_every_token_fails_so_it_can_be_rerun(self) -> None:
        # cmux#64513: every token refused on a spent rate limit; the job passed, so the verdict was lost.
        def refuse(req, seconds=0, **kw):
            return 403, b'{"message": "API rate limit exceeded for installation."}', {}

        old, old_sleep = fv.gh_http.request, fv.time.sleep
        fv.gh_http.request, fv.time.sleep = refuse, (lambda s: None)
        env = {"REPO": "o/r", "SHA": "abc", "TOKENS": "t1 t2", "GITHUB_RUN_ID": "77"}
        out = io.StringIO()
        try:
            with mock.patch.dict(os.environ, env), contextlib.redirect_stdout(out), \
                    contextlib.redirect_stderr(io.StringIO()):
                code = fv.main(["status", "success", "Passed: kit build"])
        finally:
            fv.gh_http.request, fv.time.sleep = old, old_sleep
        self.assertEqual(code, 1)
        self.assertIn("::error::cmux/ios-fast (success) was not posted at abc", out.getvalue())
        self.assertIn("gh run rerun 77 --failed", out.getvalue())

    def test_status_posts_the_context_capped(self) -> None:
        seen = []

        def fake(req, seconds=0, **kw):
            seen.append((req.full_url, json.loads(req.data), req.headers["Authorization"]))
            if len(seen) == 1:
                raise OSError("spent")
            return 201, b"{}", {}

        old = fv.gh_http.request
        fv.gh_http.request = fake
        try:
            self.assertTrue(fv.post_status("pending", "d" * 300, "o/r", "abc", ["t1", "t2"], pause=0))
        finally:
            fv.gh_http.request = old
        self.assertEqual([s[2] for s in seen], ["Bearer t1", "Bearer t2"])
        self.assertEqual(seen[1][0], "https://api.github.com/repos/o/r/statuses/abc")
        self.assertEqual(seen[1][1]["context"], "cmux/ios-fast")
        self.assertEqual(len(seen[1][1]["description"]), 140)


    def post_against(self, answers, env):
        """post_status against ANSWERS (token -> list of (status, headers)), the clock moved by its sleeps."""
        clock, slept, asked = [1000.0], [], []

        def fake(req, seconds=0, **kw):
            token = req.headers["Authorization"].split()[-1]
            asked.append(token)
            queue = answers[token]
            status, headers = queue.pop(0) if len(queue) > 1 else queue[0]
            body = b'{"message": "API rate limit exceeded for installation."}' if status == 403 else b"{}"
            return status, body, headers

        def sleep(s):
            slept.append(s)
            clock[0] += s

        old = (fv.gh_http.request, fv.time.sleep)
        fv.gh_http.request, fv.time.sleep = fake, sleep
        try:
            with mock.patch.dict(os.environ, env, clear=False), contextlib.redirect_stderr(io.StringIO()):
                for k in ("JOB_END_EPOCH", "GH_HTTP_DEADLINE_AT", "GH_HTTP_DEADLINE_S"):
                    if k not in env:
                        os.environ.pop(k, None)
                ok = fv.post_status("success", "d", "o/r", "abc", list(answers), pause=0,
                                    clock=lambda: clock[0], now=lambda: clock[0])
        finally:
            fv.gh_http.request, fv.time.sleep = old
        return ok, slept, asked

    def test_a_rate_limit_on_every_live_token_waits_for_its_reset(self) -> None:
        # Jobs 141764218409, 141701361944, 141697724686: GITHUB_TOKEN refused for its hour with the reset 5-25 min
        # out, both pool tokens 401, and the job went red at 240 s; its rerun posted.
        limited = (403, {"x-ratelimit-remaining": "0", "x-ratelimit-reset": str(1000 + 1200)})
        ok, slept, asked = self.post_against({"job": [limited, (201, {})], "pool1": [(401, {})], "pool2": [(401, {})]},
                                             {"JOB_END_EPOCH": str(1000 + 3840)})
        self.assertTrue(ok)
        self.assertEqual(len(slept), 1)
        self.assertAlmostEqual(slept[0], 1203, delta=2)
        self.assertEqual(asked, ["job", "pool1", "pool2", "job"])

    def test_the_soonest_reset_of_several_limited_tokens_is_waited(self) -> None:
        ok, slept, _ = self.post_against({
            "app": [(403, {"x-ratelimit-remaining": "0", "x-ratelimit-reset": "1300"}), (201, {})],
            "job": [(403, {"x-ratelimit-remaining": "0", "x-ratelimit-reset": "2000"})]},
            {"JOB_END_EPOCH": "5000"})
        self.assertTrue(ok)
        self.assertAlmostEqual(slept[0], 303, delta=2)

    def test_a_reset_past_the_jobs_bound_is_not_waited(self) -> None:
        limited = (403, {"x-ratelimit-remaining": "0", "x-ratelimit-reset": str(1000 + 1200)})
        ok, slept, _ = self.post_against({"job": [limited]}, {"JOB_END_EPOCH": str(1000 + 240)})
        self.assertFalse(ok)
        self.assertEqual(slept, [])

    def test_a_non_quota_refusal_is_three_rounds(self) -> None:
        ok, slept, asked = self.post_against({"job": [(500, {})]}, {})
        self.assertFalse(ok)
        self.assertEqual(asked, ["job"] * 3)

    def test_status_job_waits_an_hour_and_posts_with_the_app_token_first(self) -> None:
        for name in ("pr-router.yml", "ios-fast-verdict-dispatch.yml"):
            text = (ROOT / ".github/workflows" / name).read_text()
            job = text[text.index("  ios-fast-status:"):]
            job = job[:job.index("python3 -I scripts/ci/ios_fast_verdict.py status")]
            self.assertIn("timeout-minutes: 65", job, name)
            self.assertIn('GH_HTTP_DEADLINE_S: "3840"', job, name)
            self.assertIn("TOKENS: ${{ steps.status-token.outputs.token }} ${{ github.token }}", job, name)


class ReuseTest(unittest.TestCase):
    """A head whose cmux/ios-fast passed on the same iOS inputs takes no Mac again (30 of 156 jobs, 405 of 2154 Mac
    min in the 4 h to 2026-11-27 23:00Z)."""

    PLAN = {"run": True, "tests": ["CmuxMobileShellTests"], "build": False, "app": True, "proof": True, "why": []}

    def repo(self, tmp: str, files: dict[str, str]) -> None:
        for path, text in files.items():
            Path(tmp, path).parent.mkdir(parents=True, exist_ok=True)
            Path(tmp, path).write_text(text)
        git = ["git", "-C", tmp, "-c", "user.email=a@b", "-c", "user.name=a"]
        subprocess.run(["git", "init", "-q", tmp], check=True)
        subprocess.run([*git, "add", "-A"], check=True)
        subprocess.run([*git, "commit", "-qm", "x", "--allow-empty"], check=True)

    def digest(self, files: dict[str, str], plan: dict | None = None) -> str | None:
        with tempfile.TemporaryDirectory() as tmp:
            self.repo(tmp, files)
            cwd = os.getcwd()
            os.chdir(tmp)
            try:
                return fv.inputs_digest(plan or self.PLAN)
            finally:
                os.chdir(cwd)

    def test_the_digest_reads_the_routed_files_only(self) -> None:
        base = {KIT + "Sources/CmuxMobileShell/Foo.swift": "a", "docs/x.txt": "1"}
        d = self.digest(base)
        self.assertRegex(d or "", r"^[0-9a-f]{12}$")
        self.assertEqual(self.digest({**base, "docs/x.txt": "2"}), d)
        self.assertNotEqual(self.digest({**base, KIT + "Sources/CmuxMobileShell/Foo.swift": "b"}), d)
        self.assertNotEqual(self.digest(base, {**self.PLAN, "app": False}), d)

    def test_no_tree_is_no_digest(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            cwd = os.getcwd()
            os.chdir(tmp)
            try:
                self.assertIsNone(fv.inputs_digest(self.PLAN))
            finally:
                os.chdir(cwd)

    def statuses(self, rows) -> bool:
        def fake(req, seconds=0, **kw):
            self.assertIn("/commits/abc/statuses", req.full_url)
            self.assertLessEqual(kw.get("budget_s", 1e9), fv.REUSE_READ_S)
            self.assertLessEqual(kw.get("rate_budget_s", 1e9), fv.REUSE_READ_S)
            if isinstance(rows, Exception):
                raise rows
            return 200, json.dumps(rows).encode(), {}

        old = fv.gh_http.request
        fv.gh_http.request = fake
        try:
            return fv.passed_at("o/r", "abc", "0123456789ab", "t")
        finally:
            fv.gh_http.request = old

    def test_only_a_pass_on_the_same_inputs_counts(self) -> None:
        tag = "[inputs 0123456789ab]"
        row = {"context": "cmux/ios-fast", "state": "success", "description": f"Passed: {tag} tests X"}
        self.assertTrue(self.statuses([{"context": "cmux/ios-fast", "state": "pending"}, row]))
        self.assertFalse(self.statuses([{**row, "description": "Passed: [inputs ffffffffffff] tests X"}]))
        self.assertFalse(self.statuses([{**row, "state": "failure", "description": f"Failed: {tag} tests X"}]))
        self.assertFalse(self.statuses([{**row, "description": f"Build passed; {tag} no proof"}]))
        self.assertFalse(self.statuses([{**row, "description": fv.REUSED.format("0123456789ab")}]))
        self.assertFalse(self.statuses([{**row, "context": "other"}]))
        self.assertFalse(self.statuses(OSError("down")))

    def test_rate_limited_reuse_read_builds_inside_the_job_timeout(self) -> None:
        # A 403 that names a reset 20 min out was waited on past the plan job's 5-min timeout (job cancelled, no
        # verdict). The optional read now gives up inside REUSE_READ_S and the Mac builds.
        clock = [0.0]
        reset = str(int(time.time()) + 1200)

        def answer(req, seconds, **kw):
            return 403, b'{"message": "API rate limit exceeded"}', {"x-ratelimit-remaining": "0", "x-ratelimit-reset": reset}

        def sleep(s):
            clock[0] += s

        real = fv.gh_http.request
        old = (fv.gh_http.request, fv.gh_http.deadline_http.request)
        fv.gh_http.deadline_http.request = answer
        fv.gh_http.request = lambda req, seconds=30.0, **kw: real(req, seconds, sleep=sleep, clock=lambda: clock[0],
                                                                  log=lambda line: None, **kw)
        try:
            self.assertFalse(fv.passed_at("o/r", "abc", "0123456789ab", "t"))
        finally:
            fv.gh_http.request, fv.gh_http.deadline_http.request = old
        self.assertLess(clock[0], 5 * 60 - 60)

    def run_reuse(self, passed: bool, plan: dict | None = None) -> dict:
        old = (fv.inputs_digest, fv.head_sha, fv.passed_at)
        fv.inputs_digest = lambda result: "0123456789ab"
        fv.head_sha = lambda: "abc"
        fv.passed_at = lambda repo, sha, digest, token: passed
        try:
            return fv.reuse(plan or self.PLAN, {"REPO": "o/r", "GH_TOKEN": "t"})
        finally:
            fv.inputs_digest, fv.head_sha, fv.passed_at = old

    def test_a_head_that_passed_on_these_inputs_takes_no_mac(self) -> None:
        r = self.run_reuse(True)
        self.assertFalse(r["run"])
        self.assertFalse(r["proof"])
        self.assertEqual(fv.summary(r), "Reused the pass at this head [inputs 0123456789ab]")

    def test_a_new_build_names_its_inputs_in_its_pass(self) -> None:
        r = self.run_reuse(False)
        self.assertTrue(r["run"])
        self.assertEqual(fv.summary(r), "[inputs 0123456789ab] tests CmuxMobileShellTests; app build")
        self.assertTrue(f"Passed: {fv.summary(r)}".startswith("Passed: " + fv.INPUTS_TAG.format(r["inputs"])))

    def test_a_plan_that_builds_nothing_reads_nothing(self) -> None:
        nothing = {**self.PLAN, "run": False}
        self.assertEqual(self.run_reuse(True, nothing), nothing)

    def test_the_status_posts_say_reused(self) -> None:
        for f in ("pr-router.yml", "ios-fast-verdict-dispatch.yml"):
            text = (ROOT / ".github/workflows" / f).read_text()
            self.assertIn('case "$SUMMARY" in Reused*) desc="$SUMMARY"', text, f)

    def test_the_plan_and_its_callers_may_read_statuses(self) -> None:
        pipeline = _workflow_doc("pr-pipeline.yml")
        runner = pipeline["jobs"]["ios-fast-runner"]
        self.assertEqual(runner["permissions"].get("statuses"), "read")
        plan = next(s for s in runner["steps"] if s.get("id") == "plan")
        self.assertEqual(set(plan["env"]), {"REPO", "GH_TOKEN"})
        for f in ("pr-router.yml", "ios-fast-verdict-dispatch.yml"):
            jobs = _workflow_doc(f)["jobs"]
            for name, job in jobs.items():
                if job.get("uses") == "./.github/workflows/pr-pipeline.yml":
                    self.assertIn(job["permissions"].get("statuses"), ("read", "write"), f"{f} {name}")


class RouterStatusTest(unittest.TestCase):
    """pr_router.ios_status: the `cmux/ios-fast` state the route posts."""

    @classmethod
    def setUpClass(cls) -> None:
        if getattr(cls, "_setup_done", False):
            return
        import pr_router
        cls.status = staticmethod(pr_router.ios_status)
        cls._setup_done = True

    def event(self, draft: bool = False, base: str = "feat-cmux-next", fork: bool = False) -> dict:
        return {"pull_request": {"draft": draft, "base": {"ref": base, "repo": {"full_name": "o/r"}},
                                 "head": {"repo": {"full_name": "x/r" if fork else "o/r"}}}}

    def test_a_head_that_touches_nothing_ios_is_success_at_once(self) -> None:
        state, desc = self.status(self.event(), ["web/app/page.tsx", "docs/a.md"], [], "pending")
        self.assertEqual(state, "success")
        self.assertLessEqual(len(desc), 140)

    def test_an_ios_head_the_pipeline_runs_is_pending(self) -> None:
        self.assertEqual(self.status(self.event(), [KIT + "Package.swift"], ["pr-pipeline.yml"], "success")[0],
                         "pending")

    def test_a_cheap_ios_head_waits_for_the_land(self) -> None:
        state, desc = self.status(self.event(), ["cmux-tui/crates/cmux-wg/src/a.rs"], [], "pending")
        self.assertEqual(state, "pending")
        self.assertIn("ready-to-land", desc)

    def test_a_carried_ios_head_carries(self) -> None:
        self.assertEqual(self.status(self.event(), [KIT + "Package.swift"], [], "success")[0], "success")

    def test_unknown_files_are_ios(self) -> None:
        self.assertEqual(self.status(self.event(), None, [], "pending")[0], "pending")

    def test_no_status_where_the_land_rule_does_not_apply(self) -> None:
        for event in (self.event(draft=True), self.event(base="main"), self.event(fork=True)):
            self.assertEqual(self.status(event, [KIT + "Package.swift"], [], ""), ("", ""))

    def test_the_switch_off_is_success(self) -> None:
        old = os.environ.get("CI_IOS_FAST_VERDICT")
        os.environ["CI_IOS_FAST_VERDICT"] = "0"
        try:
            self.assertEqual(self.status(self.event(), [KIT + "Package.swift"], ["pr-pipeline.yml"], "")[0],
                             "success")
        finally:
            if old is None:
                os.environ.pop("CI_IOS_FAST_VERDICT")
            else:
                os.environ["CI_IOS_FAST_VERDICT"] = old

    def test_every_description_fits(self) -> None:
        for args in ((["docs/a.md"], [], ""), ([KIT + "P.swift"], ["pr-pipeline.yml"], ""),
                     ([KIT + "P.swift"], [], "success"), ([KIT + "P.swift"], [], "pending")):
            self.assertLessEqual(len(self.status(self.event(), *args)[1]), 140)


class LandAffectedRouteTest(unittest.TestCase):
    """pr_router.route on a landing head the hourly full tier rule keeps on the affected tier: an iOS-affecting one
    starts pr-pipeline.yml for the ios fast verdict alone, so nothing iOS merges uncompiled (Leo, 2026-11-27: "like
    idk if he just kept getting bottled on random stuff that we can juts fix fundamentally")."""

    @classmethod
    def setUpClass(cls) -> None:
        if getattr(cls, "_setup_done", False):
            return
        import head_tier
        import pr_router
        cls.router = pr_router
        cls.callees = pr_router.load_manifest()
        cls.affected = ("cheap", head_tier.LAND_AFFECTED_REASON + ": the full tier runs once an hour")
        cls._setup_done = True

    def event(self) -> dict:
        return {"action": "synchronize", "pull_request": {
            "draft": False, "labels": [{"name": "ready-to-land"}],
            "base": {"ref": "feat-cmux-next", "repo": {"full_name": "o/r"}},
            "head": {"ref": "lane/x", "repo": {"full_name": "o/r"}}}}

    def route(self, files: list[str] | None, decided: tuple[str, str] | None = None) -> tuple[list[str], dict]:
        return self.router.route(self.event(), self.callees, files, decided=decided or self.affected)

    def test_an_ios_landing_head_starts_the_verdict(self) -> None:
        start, why = self.route([KIT + "Tests/CmuxMobileKitTests/A.swift"])
        self.assertIn("pr-pipeline.yml", start)
        self.assertIn("ios fast verdict", why["pr-pipeline.yml"])
        # No table job: linux, web-browser, ios and mac stay off (pr-pipeline.yml's job ifs read `[]`).
        self.assertEqual(self.router.table_jobs_routed(self.callees, [KIT + "Package.swift"], full=False), [])
        self.assertEqual(self.router.ios_status(self.event(), [KIT + "Package.swift"], start, "success")[0],
                         "pending")

    def test_an_ffi_crate_landing_head_starts_the_verdict(self) -> None:
        self.assertIn("pr-pipeline.yml", self.route(["cmux-tui/crates/cmux-wg/src/a.rs"])[0])

    def test_unknown_files_start_the_verdict(self) -> None:
        self.assertIn("pr-pipeline.yml", self.route(None)[0])

    def test_a_landing_head_off_ios_starts_no_ios_verdict(self) -> None:
        self.assertNotIn("pr-pipeline.yml", self.route(["docs/a.md"])[0])
        # A web head starts pr-pipeline.yml for the nightly gate's web typecheck alone, never the ios fast verdict.
        start, why = self.route(["web/app/page.tsx"])
        self.assertNotIn("ios fast verdict", why.get("pr-pipeline.yml", ""))

    def test_a_push_onto_a_ready_to_land_pr_starts_the_verdict(self) -> None:
        # The land-ask rule's cheap tier (a later push of a ready-to-land PR) left cmux/ios-fast pending with no run:
        # land-judge's iOS gate refuses before its land-tier pulse, so nothing ever started it (cmux#64037 at
        # 61cd686c, 2026-11-29: pending 50+ min). Leo: "We cannot ever afford to wait like this."
        import head_tier
        asked = ("cheap", head_tier.LAND_ASK_REASON + ": a later push of a ready-to-land pull request runs the cheap tier")
        start, why = self.route([KIT + "Package.swift"], decided=asked)
        self.assertIn("pr-pipeline.yml", start)
        self.assertIn("ios fast verdict", why["pr-pipeline.yml"])
        self.assertEqual(self.router.table_jobs_routed(self.callees, [KIT + "Package.swift"], full=False), [])
        self.assertEqual(self.router.ios_status(self.event(), [KIT + "Package.swift"], start, "pending")[1][:25],
                         "iOS fast verdict runs on ")
        # Off iOS it still starts nothing.
        self.assertNotIn("pr-pipeline.yml", self.route(["docs/a.md"], decided=asked)[0])

    def test_at_land_defers_a_later_push_to_the_land_label(self) -> None:
        # vars.CI_IOS_FAST_AT_LAND=1: a later push of a ready-to-land PR (land-ask or affected tier) starts no verdict;
        # cmux/ios-fast says the label gate's words, so land-judge re-adds ready-to-land (land_tier.GATE_SAID) and
        # that event runs it. Never a carried success there. Leo, 2026-11-29: "whatever we need to cut, we cut."
        import head_tier
        asked = ("cheap", head_tier.LAND_ASK_REASON + ": a later push of a ready-to-land pull request runs the cheap tier")
        gate = re.compile(r"runs? when\b.{0,120}?(?<![\w-])ready-to-land(?![\w-]).{0,120}?\bis added\b", re.I)
        with mock.patch.dict(os.environ, {"CI_IOS_FAST_AT_LAND": "1"}):
            for decided in (asked, self.affected):
                with self.subTest(decided=decided[1][:20]):
                    start, why = self.route([KIT + "Package.swift"], decided=decided)
                    # The pipeline may still start for a landing gate's steps; never for the verdict, whose runner
                    # the route skips (ios_fast_skip below).
                    self.assertNotIn("ios fast verdict", why.get("pr-pipeline.yml", ""))
                    state, desc = self.router.ios_status(self.event(), [KIT + "Package.swift"], start, "success",
                                                         decided)
                    self.assertEqual(state, "pending")
                    self.assertRegex(desc, gate)
                    self.assertIn("iOS-affecting", desc)
                    self.assertLessEqual(len(desc), 140)
            self.assertTrue(self.router.ios_fast_skip([KIT + "Package.swift"], self.event())[0])
            # The handoff itself (ready-to-land or full-ci added) still runs it.
            for label in ("ready-to-land", "full-ci"):
                handoff = dict(self.event(), action="labeled", label={"name": label})
                self.assertIn("pr-pipeline.yml",
                              self.router.route(handoff, self.callees, [KIT + "Package.swift"],
                                                decided=self.affected)[0])
                self.assertFalse(self.router.ios_fast_skip([KIT + "Package.swift"], handoff)[0])
            # No ready-to-land label, a fork, another base: unchanged.
            bare = self.event()
            bare["pull_request"]["labels"] = []
            self.assertFalse(self.router.ios_fast_at_land(bare))
            fork = self.event()
            fork["pull_request"]["head"]["repo"]["full_name"] = "x/r"
            self.assertFalse(self.router.ios_fast_at_land(fork))
        for value in ("", "0"):
            with mock.patch.dict(os.environ, {"CI_IOS_FAST_AT_LAND": value}):
                self.assertIn("pr-pipeline.yml", self.route([KIT + "Package.swift"], decided=asked)[0])
                self.assertFalse(self.router.ios_fast_skip([KIT + "Package.swift"], self.event())[0])

    def test_a_cheap_head_not_landing_still_waits(self) -> None:
        start, why = self.route([KIT + "Package.swift"], decided=("cheap", "ready head before ready-to-land"))
        self.assertNotIn("pr-pipeline.yml", start)

    def test_the_switch_off_starts_nothing(self) -> None:
        old = os.environ.get("CI_IOS_FAST_VERDICT")
        os.environ["CI_IOS_FAST_VERDICT"] = "0"
        try:
            # The switch turns off the ios fast verdict's start only. pr-pipeline.yml can still start on the same head
            # for another reason (the nightly gate's egress-scan-guards step routes the kit's Package.swift), and
            # that start is not the verdict's.
            start, why = self.route([KIT + "Package.swift"])
            self.assertNotIn("ios fast verdict", why.get("pr-pipeline.yml", ""))
            if "pr-pipeline.yml" in start:
                self.assertIn("nightly gate", why["pr-pipeline.yml"])
        finally:
            if old is None:
                os.environ.pop("CI_IOS_FAST_VERDICT")
            else:
                os.environ["CI_IOS_FAST_VERDICT"] = old


class WorkflowTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if getattr(cls, "_setup_done", False):
            return
        cls.jobs = _workflow_doc("pr-pipeline.yml")["jobs"]
        cls._setup_done = True

    def test_the_default_on_switch_normalizes_an_unset_variable(self) -> None:
        # GitHub coerces null and '0' to numeric zero. String normalization keeps an
        # unset switch enabled and still lets an explicit '0' disable the verdict.
        # The hosted control probe is recorded in the 2026-11-27-ios-fast-unset-switch workflow note.
        # cmux#72470: a pull request never starts the picker; a push, nightly or dispatch still does.
        self.assertEqual(self.jobs["ios-fast-runner"]["if"],
                         "${{ github.event_name != 'pull_request' && !cancelled() && !inputs.web_browser_only && "
                         "!inputs.ios_fast_skip && format('{0}', vars.CI_IOS_FAST_VERDICT) != '0' }}")

    def test_the_picker_plans_then_picks_only_when_a_target_changed(self) -> None:
        runner = dict(self.jobs["ios-fast-runner"])
        # RFD 0284's lay steps (scripts/ci, and since cmux#79206 the copied tests) are not this job's own.
        runner["steps"] = [s for s in runner["steps"]
                           if not str(s.get("name", "")).startswith("Lay ci-stable ")]
        self.assertEqual(runner["steps"][0]["with"]["fetch-depth"], 2)
        self.assertIs(runner["steps"][0]["with"]["persist-credentials"], False)
        plan_index = next(i for i, step in enumerate(runner["steps"]) if step.get("id") == "plan")
        self.assertIn("scripts/ci/ios_fast_verdict.py plan", runner["steps"][plan_index]["run"])
        pick = next(s for s in runner["steps"] if s.get("id") == "pool")
        # The token mints and the pick; the markers after it follow the pick's own outputs.
        for step in runner["steps"][plan_index + 1:runner["steps"].index(pick) + 1]:
            with self.subTest(step=step["name"]):
                self.assertIn("steps.plan.outputs.run == 'true'", step.get("if", ""))
        for step in runner["steps"][runner["steps"].index(pick) + 1:]:
            with self.subTest(step=step["name"]):
                self.assertRegex(step["if"], r"steps\.(pool\.outputs\.persistent|marker\.outputs\.path)")
        self.assertIn("--lane pipeline", pick["run"])
        self.assertIn("--device-family iphone", pick["run"])
        # A secret-holding job reads no overflow switch (cmux#79871; tests/test_secret_jobs_owned_only_overflow.py).
        self.assertEqual(
            runner["runs-on"],
            "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.event_name == "
            "'pull_request' && github.event.pull_request.head.repo.full_name != github.repository && "
            "'ubuntu-24.04' || 'cmux-linux' }}",
        )

    def test_the_fast_verdict_alone_can_name_its_hosted_mac(self) -> None:
        # vars.CI_IOS_FAST_RUNNER (unset: off) sends only the fast verdict to a larger hosted Mac; the fork and
        # non-manaflow clauses still come first, and the shared MACOS_RUNNER_* chain follows unchanged.
        pick = next(s for s in self.jobs["ios-fast-runner"]["steps"] if s.get("id") == "pool")
        variable = pick["env"]["RUNNER_VARIABLE"]
        self.assertIn("'macos-26' || vars.CI_IOS_FAST_RUNNER || vars.MACOS_RUNNER_TESTS || "
                      "vars.MACOS_RUNNER_IOS }}", variable)
        self.assertLess(variable.index("head.repo.full_name != github.repository"), variable.index("CI_IOS_FAST_RUNNER"))
        others = [s for job, spec in self.jobs.items() if job != "ios-fast-runner" for s in spec.get("steps", [])
                  if "CI_IOS_FAST_RUNNER" in str(s.get("env", {}))]
        self.assertEqual(others, [])

    def test_a_skipped_caller_need_never_skips_the_picker(self) -> None:
        # pr-router.yml's pipeline needs fast-gates, which skips on a landing head; the implicit success() reads the
        # caller's needs too, so without !cancelled() the picker skipped and cmux/ios-fast stayed pending (cmux#57755).
        # Any status function anywhere in the expression drops the implicit success(), so its place does not matter
        # (cmux#72470 put the pull_request clause ahead of it).
        expr = self.jobs["ios-fast-runner"]["if"]
        self.assertTrue(expr.startswith("${{ ") and expr.endswith(" }}"), expr)
        self.assertRegex(expr, r"(?:^\$\{\{ |&& )!cancelled\(\) &&")
        self.assertNotRegex(expr, r"\|\|")

    def test_the_mac_job_runs_the_plan_warm(self) -> None:
        job = self.jobs["ios-fast"]
        self.assertEqual(job["name"], "ios fast verdict")
        self.assertEqual(job["needs"], ["ios-fast-runner"])
        # A pass on the same inputs (ios-fast-runner's reuse lookup) skips the Mac.
        self.assertEqual(job["if"], "${{ needs.ios-fast-runner.outputs.run == 'true' && needs.ios-fast-runner.outputs.reused != 'true' }}")
        self.assertIn("needs.ios-fast-runner.outputs.runs_on", job["runs-on"])
        owned = next(s for s in job["steps"] if s.get("name") == "Checkout the merge commit")
        self.assertIs(owned["with"]["clean"], False)
        # A hosted Mac starts empty: it fetches blobless and leaves out only the verify/ proof media (47 of 54 s
        # was the fetch, run 46185444100); an owned Mac's reused workspace keeps the full checkout.
        hosted = job["steps"][0]
        self.assertIn("hosted Mac", hosted["name"])
        self.assertIn("startsWith(runner.name, 'blacksmith')", hosted["if"])
        self.assertIn("CI_IOS_FAST_SPARSE_CHECKOUT", hosted["if"])
        self.assertEqual(owned["if"], "${{ !(" + hosted["if"][4:-3] + ") }}")
        self.assertEqual(hosted["with"]["filter"], "blob:none")
        # Kit tests read verify/agent-cli-hybrid/ from disk (AgentCLIHybridProofTests), so it stays in (#66070).
        self.assertEqual(hosted["with"]["sparse-checkout"].split(),
                         ["/*", "!/cmux-next-ios/verify/", "/cmux-next-ios/verify/agent-cli-hybrid/"])
        names = [s.get("name") for s in job["steps"]]
        run = next(s for s in job["steps"] if "ios_fast_verdict.sh" in s.get("run", ""))
        # owned_pool_rescue.py reads "Select Xcode" by name; the run needs the selected Xcode.
        self.assertLess(names.index("Select Xcode"), names.index(run["name"]))
        self.assertEqual(run["env"]["PLAN"], "${{ needs.ios-fast-runner.outputs.plan }}")
        self.assertLessEqual(job["timeout-minutes"], 60)

    def test_it_is_additive(self) -> None:
        # The full matrix's ios job is unchanged and never waits on the fast check.
        self.assertNotIn("needs", self.jobs["ios"])
        self.assertNotIn("ios-fast", json.dumps({k: v for k, v in self.jobs.items() if not k.startswith("ios-fast")}))
        # No branch rule or merge gate names it.
        for path in (ROOT / ".github").rglob("*.json"):
            with self.subTest(path=str(path.relative_to(ROOT))):
                self.assertNotIn("ios fast verdict", path.read_text(errors="replace"))

    def test_the_verdict_reaches_the_router(self) -> None:
        call = _workflow_doc("pr-pipeline.yml")
        outputs = call.get("on", call.get(True))["workflow_call"]["outputs"]
        # A reused pass reads success; else the Mac job's own verdict.
        self.assertEqual(outputs["ios_fast_verdict"]["value"],
                         "${{ jobs.ios-fast.outputs.verdict || (jobs.ios-fast-runner.outputs.reused == 'true' && 'success' || '') }}")
        self.assertEqual(outputs["ios_fast_run"]["value"], "${{ jobs.ios-fast-runner.outputs.run }}")
        record = next(s for s in self.jobs["ios-fast"]["steps"] if s.get("id") == "verdict")
        self.assertIn("success() || failure()", record["if"])
        router = _workflow_doc("pr-router.yml")["jobs"]
        status = router["ios-fast-status"]
        self.assertEqual(status["needs"], ["route", "fast-gates", "pipeline"])
        self.assertIn("needs.route.outputs.ios_status == 'pending'", status["if"])
        self.assertEqual(status["permissions"]["statuses"], "write")
        # The route's checkout is not its first step (a deadline step leads it): find it by its action.
        checkout = next(s for s in router["route"]["steps"] if str(s.get("uses", "")).startswith("actions/checkout@"))
        self.assertIn("scripts/ci/ios_fast_verdict.py", checkout["with"]["sparse-checkout"])
        post = next(s for s in router["route"]["steps"] if s.get("name") == "Post the iOS fast verdict status")
        self.assertIn("ios_fast_verdict.py status", post["run"])

    def test_an_unset_switch_runs_the_picker(self) -> None:
        # GitHub compares null to '0' as numbers, 0 == 0: the bare comparison skipped the picker
        # with the variable unset, so a landing head's pipeline skipped whole and `cmux/ios-fast` stayed pending
        # (cmux#57010, run 45957942340). Only the switch's own '0' turns it off.
        cond = gh_expr.condition(self.jobs["ios-fast-runner"]["if"])
        for value, runs in ((None, True), ("", True), ("1", True), ("0", False)):
            with self.subTest(value=value):
                self.assertIs(gh_expr.truthy(gh_expr.evaluate(cond, {"vars": {"CI_IOS_FAST_VERDICT": value}}, {"cancelled": False})), runs)

    def test_a_pending_the_route_started_is_always_answered(self) -> None:
        # The route posted pending because it started pr-pipeline.yml: a skipped pipeline (red fast gates, or a job
        # if that skipped it whole) still gets an error post, never a silent pending. One the route did not start
        # stays pending for the land handoff's run.
        router = _workflow_doc("pr-router.yml")["jobs"]
        cond = gh_expr.condition(router["ios-fast-status"]["if"])
        same = {"full_name": "o/r"}

        def runs(pipeline: str, start: list[str]) -> bool:
            context = {"needs": {"route": {"outputs": {"ios_status": "pending", "start": json.dumps(start)}},
                                 "pipeline": {"result": pipeline}},
                       "github": {"repository": "o/r", "event": {"pull_request": {"head": {"repo": same}}}}}
            return gh_expr.truthy(gh_expr.evaluate(cond, context, {"cancelled": False}))

        self.assertTrue(runs("skipped", ["pr-pipeline.yml"]))
        self.assertTrue(runs("success", ["pr-pipeline.yml"]))
        self.assertFalse(runs("skipped", ["cmux-next-fast-gates.yml"]))
        # A runner the route skipped (CI_IOS_FAST_AT_LAND) keeps the route's label-gate pending: no error post.
        context = {"needs": {"route": {"outputs": {"ios_status": "pending", "ios_fast_skip": "true",
                                                   "start": json.dumps(["pr-pipeline.yml"])}},
                             "pipeline": {"result": "success"}},
                   "github": {"repository": "o/r", "event": {"pull_request": {"head": {"repo": same}}}}}
        self.assertFalse(gh_expr.truthy(gh_expr.evaluate(cond, context, {"cancelled": False})))
        post = next(s for s in router["ios-fast-status"]["steps"] if s.get("name") == "Post the verdict")
        self.assertEqual(post["env"]["PIPELINE"], "${{ needs.pipeline.result }}")
        out = subprocess.run(["bash", "-c", post["run"].replace("python3 -I scripts/ci/ios_fast_verdict.py status",
                                                                "echo")],
                             env=git_fixture_env.fixture_env({"PATH": os.environ["PATH"], "PIPELINE": "skipped",
                                                              "RUN": "", "VERDICT": "", "NEED_PROOF": "true"}),
                             capture_output=True, text=True, check=True).stdout
        self.assertTrue(out.startswith("error No verdict: the pr pipeline did not start"), out)
        self.assertLessEqual(len(out.split(" ", 1)[1].strip()), 140)

    def test_every_ios_fast_producer_honors_the_verdict_opt_out(self) -> None:
        # A gate and its producers must agree (hq docs/handbook/compile-missing-no-producer.md, cause 13). With
        # vars.CI_IOS_FAST_VERDICT=0 the router posts `cmux/ios-fast` success "verdict is off"; the recovery
        # dispatch then ran no verdict and posted error "the pr pipeline did not start" over it (cmux#82490 at
        # 24c44d9b6bab, 2026-12-13 18:17Z), so land-judge refused a head for a check nothing would ever produce.
        # Every workflow step that posts `cmux/ios-fast` is found here, so a new producer is held to the switch too.
        posts = []
        for path in sorted((ROOT / ".github/workflows").glob("*.yml")):
            text = path.read_text()
            if "ios_fast_verdict.py status" not in text:
                continue
            for job in (_safe_load_yaml(text).get("jobs") or {}).values():
                for step in job.get("steps") or ():
                    if "ios_fast_verdict.py status" in str(step.get("run") or ""):
                        posts.append((path.name, step))
        self.assertGreaterEqual({name for name, _ in posts}, {"ios-fast-verdict-dispatch.yml", "pr-router.yml"})
        # The route's own post carries pr_router.ios_status, which reads CI_IOS_FAST_VERDICT itself (checked below);
        # every other post reads the switch through IOS_FAST_ENABLED.
        routed = "${{ steps.route.outputs.ios_status }}"
        for workflow, post in posts:
            env = post.get("env") or {}
            if env.get("STATE") == routed:
                continue
            self.assertIn("IOS_FAST_ENABLED", env,
                          f"{workflow}: a step posting cmux/ios-fast must read vars.CI_IOS_FAST_VERDICT")
        with mock.patch.dict(os.environ, {"CI_IOS_FAST_VERDICT": "0"}):
            import pr_router
            self.assertFalse(pr_router.ios_verdict_on())
        posts = [(w, s) for w, s in posts if (s.get("env") or {}).get("STATE") != routed]
        for workflow, post in posts:
            enabled = gh_expr.condition(post["env"]["IOS_FAST_ENABLED"])
            run = post["run"].replace("python3 -I scripts/ci/ios_fast_verdict.py status", "echo")
            for value, want in (("0", "success iOS fast verdict is off (CI_IOS_FAST_VERDICT=0)"),
                                (None, "error No verdict: the pr pipeline did not start"),
                                ("1", "error No verdict: the pr pipeline did not start")):
                with self.subTest(workflow=workflow, value=value):
                    active = gh_expr.evaluate(enabled, {"vars": {"CI_IOS_FAST_VERDICT": value}}, {})
                    env = git_fixture_env.fixture_env({
                        "PATH": os.environ["PATH"], "GITHUB_EVENT_NAME": "workflow_dispatch", "PIPELINE": "skipped",
                        "FAST_GATES": "", "IOS_FAST_ENABLED": str(active).lower(),
                        "RUN": "", "VERDICT": "", "PROOF": "", "NEED_PROOF": "true",
                    })
                    out = subprocess.run(["bash", "-c", run], env=env, capture_output=True, text=True, check=True)
                    self.assertTrue(out.stdout.startswith(want), out.stdout)

    def test_a_red_fast_gate_is_named_in_the_post(self) -> None:
        # cmux#68795: the cmux-tui compile timed out at 25 min, and ios-fast posted "the pr pipeline did not start"
        # on a head with no iOS change, which read as an iOS failure. The post names the red gate instead.
        router = _workflow_doc("pr-router.yml")["jobs"]
        self.assertIn("fast-gates", router["ios-fast-status"]["needs"])
        self.assertEqual(router["ios-fast-status"]["permissions"].get("actions"), "read")
        post = next(s for s in router["ios-fast-status"]["steps"] if s.get("name") == "Post the verdict")
        self.assertEqual(post["env"]["FAST_GATES"], "${{ needs.fast-gates.result }}")
        jobs = {"jobs": [
            {"name": "cmux-next fast gates / head fail-fast after the Rust compile / head fail-fast", "conclusion": "failure"},
            {"name": "cmux-next fast gates / compile (changed cmux-tui crates)", "conclusion": "failure"},
            {"name": "pr router", "conclusion": "success"}]}
        run = post["run"].replace("python3 -I scripts/ci/ios_fast_verdict.py status", "echo")
        with tempfile.TemporaryDirectory() as bin_dir:
            stub = Path(bin_dir) / "gh"
            # The stub answers the jobs call as GitHub would, with --jq applied by jq itself.
            stub.write_text("#!/bin/bash\nq=; while [ $# -gt 0 ]; do [ \"$1\" = --jq ] && q=\"$2\"; shift; done\n"
                            f"echo '{json.dumps(jobs)}' | jq -r \"$q\"\n")
            stub.chmod(0o755)
            base = {"PATH": f"{bin_dir}:{os.environ['PATH']}", "PIPELINE": "skipped", "RUN": "", "VERDICT": "",
                    "NEED_PROOF": "true", "REPO": "o/r", "GITHUB_RUN_ID": "1", "GITHUB_RUN_ATTEMPT": "1"}
            for gates, want in (("failure", "error No verdict: fast gate 'compile (changed cmux-tui crates)' failed"),
                                ("skipped", "error No verdict: the pr pipeline did not start")):
                with self.subTest(fast_gates=gates):
                    out = subprocess.run(["bash", "-c", run], env={**base, "FAST_GATES": gates},
                                         capture_output=True, text=True, check=True).stdout
                    self.assertTrue(out.startswith(want), out)
                    self.assertLessEqual(len(out.split(" ", 1)[1].strip()), 140)
            # No answer from GitHub still posts the error, naming no gate.
            stub.write_text("#!/bin/bash\nexit 1\n")
            out = subprocess.run(["bash", "-c", run],
                                 env={**base, "FAST_GATES": "failure", "IOS_FAST_ENABLED": "false"},
                                 capture_output=True, text=True, check=True).stdout
            self.assertTrue(out.startswith("error No verdict: fast gate 'unnamed' failed"), out)

    # Bare `vars.NAME == '0'` / `!= '0'` reads an unset variable as '0' (null coerces to 0). These predate the guard;
    # each one's unset behavior is its effective default today, so a fix there is a default change for its owner.
    BARE_ZERO_SWITCHES = frozenset({
        "CI_FAST_TIER_CARGO_BOT_READ",
        "CI_FAST_TIER_PR_SCOPE",
        "CI_REACT_SHARD_RECEIPT",
        "CI_SKIP_WHILE_BASE_RED",
        "CMUX_NEXT_LANGUAGE_PACKS",
        "CMUX_NEXT_TOOL_PACKS",
        "FIXIT_HANDOFF",
        "IOS_BASE_BISECT",
    })

    def test_no_new_switch_reads_unset_as_zero(self) -> None:
        bare = re.compile(r"(?<!format\('\{0\}', )\bvars\.([A-Z0-9_]+) *(?:!=|==) *'0'")
        # A YAML comment that names the switch is prose, not an expression (pr-pipeline.yml's CI_RUN_FAIL_FAST note
        # "with vars.CI_PR_PIPELINE_LINUX_FAIL_FAST == '0'" turned this red on the base with no bare read anywhere).
        found = {m.group(1) for f in (ROOT / ".github/workflows").glob("*.y*ml")
                 for line in f.read_text().splitlines() if not line.lstrip().startswith("#")
                 for m in bare.finditer(line)}
        self.assertEqual(found - self.BARE_ZERO_SWITCHES, set(),
                         "use format('{0}', vars.NAME) != '0' (or (vars.NAME || '1') == '0'): unset reads as '0'")

    def test_the_runner_script_parses(self) -> None:
        subprocess.run(["bash", "-n", str(ROOT / "scripts/ci/ios_fast_verdict.sh")], check=True)

    def test_the_kit_tests_are_bounded(self) -> None:
        # A hung kit test is named by the stall window; the total bound is a backstop under the job's ceiling.
        text = (ROOT / "scripts/ci/ios_fast_verdict.sh").read_text()
        run = text[text.index('if [[ -n "$tests" ]]; then'):text.index('phase "kit tests')]
        self.assertIn("hung_test_watchdog.py", run)
        self.assertIn('--stall-seconds "${IOS_FAST_TEST_STALL_SECONDS:-300}"', run)
        self.assertIn('--timeout-seconds "${IOS_FAST_TEST_TIMEOUT_SECONDS:-2100}"', run)
        self.assertLess(run.index("hung_test_watchdog.py"), run.index("xcodebuild test-without-building"))

    def test_the_watchdog_sees_each_test(self) -> None:
        # Runs 46183201681 and 46183241499 (cmux#65273, two Macs): with -quiet the watchdog saw only "Testing started",
        # and the 900 s total killed CmuxMobileLiveTests (1962 s healthy, run 46154061623) as "no test was in flight".
        text = (ROOT / "scripts/ci/ios_fast_verdict.sh").read_text()
        run = text[text.index('if [[ -n "$tests" ]]; then'):text.index('phase "kit tests')]
        line = run[run.index("xcodebuild test-without-building"):].split("\n", 1)[0]
        self.assertNotIn('"${common[@]}"', line)
        self.assertIn('"${test_common[@]}"', line)
        self.assertIn('[[ "$arg" == -quiet ]] || test_common+=("$arg")', run)
        # The total bound fits under the job's ceiling with the setup and the kit build before it.
        self.assertLess(2100 + 300, self.jobs["ios-fast"]["timeout-minutes"] * 60 + 1)

    def test_the_kit_build_is_outside_the_test_bound(self) -> None:
        # cmux#59376 run 46168068598: the bound covered the build too; the kit was still compiling at 900 s.
        text = (ROOT / "scripts/ci/ios_fast_verdict.sh").read_text()
        run = text[text.index('if [[ -n "$tests" ]]; then'):text.index('phase "kit tests')]
        self.assertLess(run.index("xcodebuild build-for-testing"), run.index("hung_test_watchdog.py"))
        self.assertNotIn("xcodebuild test \"", run)

    def test_the_kit_test_run_streams_so_a_hang_is_named(self) -> None:
        # cmux#59376 run 46185679058: -quiet left the watchdog "Testing started" only, 15 min, no test named.
        text = (ROOT / "scripts/ci/ios_fast_verdict.sh").read_text()
        run = text[text.index('if [[ -n "$tests" ]]; then'):text.index('phase "kit tests')]
        test_run = run[run.index("hung_test_watchdog.py"):]
        self.assertIn('"${test_common[@]}"', test_run)
        self.assertNotIn('"${common[@]}"', test_run)
        self.assertIn('[[ "$arg" == -quiet ]] ||', run)
        self.assertIn("--stall-seconds", test_run)
        self.assertIn("--sample-also", test_run)


class LinuxAppBuildTest(unittest.TestCase):
    """RFD 0051 route 9: CMUX_IOS_APP_BUILD_LINUX routes the ios-fast app build to the build fleet's Linux pool."""

    SCRIPT = (ROOT / "scripts/ci/ios_fast_verdict.sh").read_text()

    @classmethod
    @functools.lru_cache(maxsize=1)
    def _head_sha(cls) -> str:
        return subprocess.run(["git", "rev-parse", "HEAD"], cwd=ROOT, capture_output=True, text=True).stdout.strip()

    def harness(self, mode: str | None, client_exit: int | None, mac_exit: int = 0,
                oidc_exit: int | None = None, token_sha: str | None = "HEAD") -> tuple[int, str, str]:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        d = Path(tmp.name)
        client = d / "cmux-ci"
        if client_exit is not None:
            client.write_text(f"#!/usr/bin/env bash\necho \"client $*\"\nexit {client_exit}\n")
            client.chmod(0o755)
        leg = self.SCRIPT[self.SCRIPT.index("# --- the app on the build fleet's Linux pool"):
                          self.SCRIPT.index("# --- CmuxMobileLinkFFI.xcframework")]
        verdict = self.SCRIPT[self.SCRIPT.index("# The app's verdict:"):
                              self.SCRIPT.index("# --- the kit: the changed targets'")]
        shadow = self.SCRIPT[self.SCRIPT.index("# Shadow: the Mac's app verdict stands"):
                             self.SCRIPT.index('phase "fast verdict total"')]
        summary = d / "summary.md"
        body = "\n".join([
            "set -uo pipefail", f"tmp={d}", "app=1", 'phase() { echo "phase $1"; }',
            'sleep() { command sleep 0.02; }', 'mac_app=""',
            f'app_build() {{ echo MAC_APP_BUILD; mac_app={mac_exit}; return {mac_exit}; }}',
            f"summary={summary}", leg, verdict, "status=0", "app_verdict || status=1", shadow, 'exit "$status"'])
        env = git_fixture_env.fixture_env({"PATH": os.environ["PATH"], "CMUX_CI_CLIENT": str(client), "HOME": str(d)})
        if oidc_exit is not None:
            public = d / "fleet_ios_build.py"
            public.write_text(f"import sys\nprint('PUBLIC_ROUTE_CALLED', *sys.argv[1:])\nsys.exit({oidc_exit})\n")
            env["IOS_FAST_LINUX_PUBLIC"] = str(public)
            env["ACTIONS_ID_TOKEN_REQUEST_URL"] = "https://token.invalid/"
            head = self._head_sha()
            if token_sha is not None:
                env["GITHUB_SHA"] = head if token_sha == "HEAD" else token_sha
        if mode is not None:
            env["CMUX_IOS_APP_BUILD_LINUX"] = mode
        r = subprocess.run(["bash", "-c", body], cwd=ROOT, env=env, capture_output=True, text=True, timeout=60)
        return r.returncode, r.stdout + r.stderr, summary.read_text() if summary.exists() else ""

    def agreement(self, out: str) -> dict:
        line = next(l for l in out.splitlines() if l.startswith("IOS_APP_BUILD_AGREEMENT "))
        return json.loads(line.split(" ", 1)[1])

    def test_unset_is_shadow_the_mac_verdict_with_linux_recorded(self) -> None:
        code, out, summary = self.harness(None, client_exit=0)
        self.assertEqual(code, 0)
        self.assertIn("MAC_APP_BUILD", out)
        self.assertIn("app build on Linux (shadow): build fleet ios-build sim-products at ", out)
        a = self.agreement(out)
        self.assertEqual((a["linux"], a["mac"], a["agree"]), ("pass", "pass", "yes"))
        self.assertIn("Linux shadow", summary)

    def test_shadow_never_changes_the_verdict(self) -> None:
        code, out, _ = self.harness("shadow", client_exit=1, mac_exit=0)
        self.assertEqual(code, 0)
        a = self.agreement(out)
        self.assertEqual((a["linux"], a["mac"], a["agree"]), ("fail", "pass", "no"))
        code, out, _ = self.harness("shadow", client_exit=0, mac_exit=1)
        self.assertEqual(code, 1)

    def test_shadow_no_answer_does_not_count(self) -> None:
        _, out, _ = self.harness("shadow", client_exit=4)
        self.assertEqual(self.agreement(out)["agree"], "none")

    def test_on_a_linux_pass_takes_no_mac(self) -> None:
        code, out, _ = self.harness("on", client_exit=0, mac_exit=1)
        self.assertEqual(code, 0)
        self.assertNotIn("MAC_APP_BUILD", out)
        self.assertNotIn("IOS_APP_BUILD_AGREEMENT", out)

    def test_on_a_linux_failure_is_red(self) -> None:
        code, out, _ = self.harness("on", client_exit=1, mac_exit=0)
        self.assertEqual(code, 1)
        self.assertNotIn("MAC_APP_BUILD", out)

    def test_on_no_answer_falls_back_to_the_mac(self) -> None:
        code, out, _ = self.harness("on", client_exit=5, mac_exit=0)
        self.assertEqual(code, 0)
        self.assertIn("MAC_APP_BUILD", out)
        self.assertIn("no answer from the build fleet", out)

    def test_no_client_is_the_mac_only(self) -> None:
        for mode in ("on", "shadow"):
            with self.subTest(mode=mode):
                code, out, _ = self.harness(mode, client_exit=None, mac_exit=0)
                self.assertEqual(code, 0)
                self.assertIn("MAC_APP_BUILD", out)
                self.assertNotIn("IOS_APP_BUILD_AGREEMENT", out)

    def test_no_client_with_a_token_builds_by_oidc(self) -> None:
        # Every Blacksmith Mac is off the tailnet: 0 of 10 ios-fast runs from 05:20Z to 08:20Z on 2026-11-29 had a shadow.
        code, out, _ = self.harness("shadow", client_exit=None, oidc_exit=0, mac_exit=0)
        self.assertEqual(code, 0)
        self.assertIn("MAC_APP_BUILD", out)
        self.assertIn("by this job's OIDC token", out)
        a = self.agreement(out)
        self.assertEqual((a["linux"], a["mac"], a["agree"]), ("pass", "pass", "yes"))

    def test_oidc_shadow_never_changes_the_verdict(self) -> None:
        code, out, _ = self.harness("shadow", client_exit=None, oidc_exit=1, mac_exit=0)
        self.assertEqual(code, 0)
        self.assertEqual(self.agreement(out)["agree"], "no")
        # fleet_ios_build.py's 2 is no answer (no token, route down, deadline): not counted.
        code, out, _ = self.harness("shadow", client_exit=None, oidc_exit=2, mac_exit=0)
        self.assertEqual(code, 0)
        self.assertEqual(self.agreement(out)["agree"], "none")

    def test_oidc_on_no_answer_falls_back_to_the_mac(self) -> None:
        code, out, _ = self.harness("on", client_exit=None, oidc_exit=2, mac_exit=0)
        self.assertEqual(code, 0)
        self.assertIn("MAC_APP_BUILD", out)

    def test_a_checkout_that_is_not_the_tokens_commit_is_the_mac_only(self) -> None:
        # A dispatched verdict checks out the PR's merge commit; its token names the branch tip, which the route builds.
        code, out, _ = self.harness("shadow", client_exit=None, oidc_exit=0, token_sha="0" * 40)
        self.assertEqual(code, 0)
        self.assertIn("is not the token's commit", out)
        self.assertNotIn("by this job's OIDC token", out)
        self.assertNotIn("IOS_APP_BUILD_AGREEMENT", out)

    def test_the_client_wins_over_oidc(self) -> None:
        _, out, _ = self.harness("shadow", client_exit=0, oidc_exit=1)
        self.assertNotIn("OIDC", out)
        self.assertEqual(self.agreement(out)["linux"], "pass")

    def test_the_ios_fast_job_may_mint_an_oidc_token(self) -> None:
        wf = _workflow_doc("pr-pipeline.yml")
        self.assertEqual(wf["jobs"]["ios-fast"]["permissions"].get("id-token"), "write")
        # A reusable workflow's job gets only what every caller grants.
        for caller in ("pr-router.yml", "ios-fast-verdict-dispatch.yml"):
            jobs = _workflow_doc(caller)["jobs"]
            for job in jobs.values():
                if job.get("uses") == "./.github/workflows/pr-pipeline.yml":
                    with self.subTest(caller=caller):
                        self.assertEqual(job.get("permissions", {}).get("id-token"), "write")

    def test_off_starts_no_linux_build(self) -> None:
        code, out, _ = self.harness("off", client_exit=0)
        self.assertEqual(code, 0)
        self.assertIn("MAC_APP_BUILD", out)
        self.assertNotIn("app build on Linux", out)

    def test_the_pipeline_passes_the_switch_shadow_by_default(self) -> None:
        jobs = _workflow_doc("pr-pipeline.yml")["jobs"]
        run = next(s for s in jobs["ios-fast"]["steps"] if "ios_fast_verdict.sh" in s.get("run", ""))
        self.assertEqual(run["env"]["CMUX_IOS_APP_BUILD_LINUX"], "${{ vars.CMUX_IOS_APP_BUILD_LINUX || 'shadow' }}")



class FailedCaseRerunTest(unittest.TestCase):
    """cmux#70817 run 46566464554: the Macs' /bin/bash 3.2 has no mapfile, so after real failures the verdict died on
    "failed_ids: unbound variable" and never named the failed tests. The rerun block runs here under set -u with
    mapfile and readarray disabled, as bash 3.2 has them."""

    SCRIPT = (ROOT / "scripts/ci/ios_fast_verdict.sh").read_text()

    def run_block(self, failed: str, test_exit: int, rerun_exit: int) -> tuple[int, str]:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        d = Path(tmp.name)
        (d / "cmux-next-ios/CmuxMobileKit").mkdir(parents=True)
        (d / "scripts/ci").mkdir(parents=True)
        (d / "scripts/ci/hung_test_watchdog.py").write_text(
            "import sys\nprint('RERUN', *sys.argv[1:])\nsys.exit(%d)\n" % rerun_exit)
        failed_file = d / "failed.txt"
        failed_file.write_text(failed)
        block = self.SCRIPT[self.SCRIPT.index("    # FLAKE_RERUN_ALONE"):
                            self.SCRIPT.index('phase "kit rerun of the failed cases"')]
        body = "\n".join([
            "enable -n mapfile readarray", "set -uo pipefail", f"tmp={d}", f"failed_file={failed_file}",
            f"GITHUB_WORKSPACE_ROOT={d}", f"summary={d}/summary.md", "width=4", "status=1",
            f"test_exit={test_exit}", "test_common=(-scheme X)", 'phase() { echo "phase $1"; }',
            "if true; then", block, "    fi", "fi", 'echo "STATUS=$status"'])
        r = subprocess.run(["bash", "-c", body], cwd=d, capture_output=True, text=True, timeout=60)
        return r.returncode, r.stdout + r.stderr

    def test_failures_are_named_and_rerun_without_mapfile(self) -> None:
        code, out = self.run_block("A/B/one()\nA/B/two()\n", test_exit=65, rerun_exit=0)
        self.assertEqual(code, 0, out)
        self.assertNotIn("unbound variable", out)
        self.assertNotIn("command not found", out)
        self.assertIn("rerunning 2 failed case(s) alone: A/B/one() A/B/two()", out)
        self.assertIn("-only-testing:A/B/one() -only-testing:A/B/two()", out)
        self.assertIn("STATUS=0", out)

    def test_a_second_failure_stays_red(self) -> None:
        code, out = self.run_block("A/B/one()\n", test_exit=65, rerun_exit=1)
        self.assertNotIn("unbound variable", out)
        self.assertIn("STATUS=1", out)

    def test_no_failed_ids_is_no_crash(self) -> None:
        # A crash before any case result (an empty file, or no trailing newline) reads as zero ids, not a crash.
        for failed in ("", "A/B/one()"):
            code, out = self.run_block(failed, test_exit=65, rerun_exit=0)
            self.assertNotIn("unbound variable", out)
            self.assertEqual(code, 0, out)

    def test_no_bash4_only_builtins(self) -> None:
        # The Macs run /bin/bash 3.2: no mapfile/readarray, associative arrays, case-folding expansions or wait -n.
        code = "\n".join(l for l in self.SCRIPT.splitlines() if not l.lstrip().startswith("#"))
        for pattern in (r"\bmapfile\b", r"\breadarray\b", r"declare -A", r"\$\{\w+(,,|\^\^)\}", r"wait -n"):
            self.assertIsNone(re.search(pattern, code), pattern)



def _available_cpus_ios_fast_verdict():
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


@contextlib.contextmanager
def _managed_fork_pool_ios_fast_verdict(workers):
    pool = multiprocessing.get_context("fork").Pool(processes=workers)
    try:
        yield pool
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: pool workers terminated above
        raise
    else:
        pool.close()
        pool.join()  # bounded: pool closed after all tests finished


def _run_one_ios_fast_verdict_test(item):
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


def _run_parallel_ios_fast_verdict():
    t0 = time.perf_counter()
    loader = unittest.defaultTestLoader
    work = []
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
        ):
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    work.sort()
    if not work:
        return 0
    # Pre-warm immutable caches & class setups before fork() so workers share them COW.
    import ci_steps  # noqa: PLC0415
    _orig_ci_steps_load = ci_steps.load
    _default_table = _orig_ci_steps_load()
    def _cached_ci_steps_load(path=ci_steps.TABLE):
        if path == ci_steps.TABLE:
            return ci_steps.Table(
                jobs=dict(_default_table.jobs),
                steps=dict(_default_table.steps),
                setup=dict(_default_table.setup),
                tools=dict(_default_table.tools),
            )
        return _orig_ci_steps_load(path)
    ci_steps.load = _cached_ci_steps_load
    _workflow_doc("pr-pipeline.yml")
    RouterStatusTest.setUpClass()
    LandAffectedRouteTest.setUpClass()
    WorkflowTest.setUpClass()

    workers = min(len(work), min(_available_cpus_ios_fast_verdict(), 8))
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0
    with _managed_fork_pool_ios_fast_verdict(workers) as pool:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_ios_fast_verdict_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp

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
        and os.environ.get("TEST_CI_IOS_FAST_VERDICT_SERIAL") != "1"
        and _available_cpus_ios_fast_verdict() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and hasattr(os, "fork")
    ):
        sys.exit(_run_parallel_ios_fast_verdict())
    unittest.main()
