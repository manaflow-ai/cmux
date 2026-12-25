#!/usr/bin/env python3
"""The pre-push hook runs the web lints on what a push changes, and stops a bad push.

Each test builds a throwaway repository with stand-in web packages (a
package.json `check` script and an `eslint` executable that fail on the word
BAD), installs the hooks with scripts/install-git-hooks.sh, and pushes to a
bare `origin` through the real `git push`, so the installed trusted hook copy is
what runs.
"""
from __future__ import annotations

import ast
import atexit
from concurrent.futures import ThreadPoolExecutor
import io
import json
import multiprocessing
import os
import re
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile
import threading
import sys
import time
import unittest
from unittest import mock
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)
sys.path.insert(0, str(Path(__file__).resolve().parent))  # noqa: E402
from real_git import real_git  # noqa: E402


SOURCE = Path(__file__).resolve().parents[1]
INSTALLER = "scripts/install-git-hooks.sh"
AGENT_VARS = ("CMUX_AGENT", "CMUX_REQUIRE_FORMATTERS", "CI", "CLAUDECODE", "CODEX_CI", "CODEX_THREAD_ID",
              "CODEX_SANDBOX", "CMUX_WEB_LINT_SKIP_REASON", "CMUX_WEB_LINT_REMOTE", "CMUX_LOCAL_HEAVY_CHECKS",
              "CMUX_WEB_LINT_STRICT",
              "CMUX_WEB_LINT_TIMEOUT_SECONDS", "CMUX_PREPUSH_GATE_TIMEOUT_SECONDS",
              "CMUX_PREPUSH_QUEUE_HELD", "CMUX_PREPUSH_PASS_KEY_HELD")
# A web lint finding never stops a push in the hook unless CMUX_WEB_LINT_STRICT=1 (lint never stops a push). The
# fixture runs strict, so the tests about what the lint finds read it as a refusal; HOOK_DEFAULT is the person's hook.
HOOK_DEFAULT = {"CMUX_WEB_LINT_STRICT": ""}
# A stand-in for an installed check that never ends: it starts a grandchild in its own process (the way bun or tsgolint
# would), writes that grandchild's pid, and both sleep.
SLOW_CHECK = """import subprocess, sys, time
child = subprocess.Popen(["sleep", "300"])
open(sys.argv[1], "w").write(str(child.pid))
time.sleep(300)
"""
# A host that runs no heavy checks, outside CI: CI (CI or GITHUB_ACTIONS=true) always runs every piece, so a test
# run on a CI runner must clear both or it would test CI's behaviour instead.
LIGHT_HOST = {"CMUX_LOCAL_HEAVY_CHECKS": "0", "CI": "", "GITHUB_ACTIONS": ""}

# Two `&&` pieces, as webviews' real check script has many; each fails on BAD.
WEBVIEWS_PACKAGE = """{
  "name": "webviews-fixture",
  "scripts": {
    "check": "sh check-lanes.sh && sh check-format.sh",
    "check:fix": "sh fix-format.sh"
  }
}
"""
CHECK_LANES = """#!/bin/sh
if grep -rl 'BAD_LANE' src test 2>/dev/null; then echo 'browser lane import outside a lane file'; exit 1; fi
echo 'lanes ok'
"""
CHECK_FORMAT = """#!/bin/sh
if grep -rl 'BAD_FORMAT' src test 2>/dev/null; then echo 'Format issues found'; exit 1; fi
echo 'format ok'
"""
FIX_FORMAT = """#!/bin/sh
for f in $(grep -rl 'BAD_FORMAT' src test 2>/dev/null); do sed 's/BAD_FORMAT/good_format/' "$f" > "$f.tmp" && mv "$f.tmp" "$f"; done
"""
FAKE_ESLINT = """#!/bin/sh
status=0
fix=0
for arg in "$@"; do
  case "$arg" in
    --fix) fix=1 ;;
    -*|node_modules/*) ;;
    *)
      echo "$arg" >> "$ESLINT_LOG"
      if [ "$fix" = 1 ]; then sed 's/BAD_ESLINT/good_eslint/' "$arg" > "$arg.tmp" && mv "$arg.tmp" "$arg"; fi
      if grep -q BAD_ESLINT "$arg"; then echo "$arg: error no-bad"; status=1; fi ;;
  esac
done
exit $status
"""


# tests/process_gone.py by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _process_gone_importlib  # noqa: E402
from os import path as _process_gone_path  # noqa: E402
_process_gone_spec = _process_gone_importlib.spec_from_file_location(
    "process_gone", _process_gone_path.join(_process_gone_path.dirname(_process_gone_path.abspath(__file__)), "process_gone.py"))
process_gone = _process_gone_importlib.module_from_spec(_process_gone_spec)
_process_gone_spec.loader.exec_module(process_gone)


def load_lint(repo):
    import importlib.util
    spec = importlib.util.spec_from_file_location("web_lint_prepush", repo / "scripts/web_lint_prepush.py")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module  # dataclasses look their module up
    spec.loader.exec_module(module)
    return module


class WebLintPrePushTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="cmux-web-lint-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.repo = self.root / "repository"
        self.origin = self.root / "origin.git"
        self.global_config = self.root / "gitconfig"
        self.global_config.write_text("[user]\n\tname = Fixture\n\temail = fixture@example.com\n")
        self.eslint_log = self.root / "eslint.log"
        # The cross-process heavy-check pool keys its lock files by cgroup under the shared temp dir: on a CI runner
        # the job's own fast gates hold those slots, so an in-process lint.main() here waited on them and its light
        # checks finished first (cmux#71067's red: "light checks run beside the type-aware one"). Each test, its own.
        pool = mock.patch.dict(os.environ, {"CMUX_HEAVY_POOL_DIR": str(self.root / "heavy-pool")})
        pool.start()
        self.addCleanup(pool.stop)
        self.env = {key: value for key, value in os.environ.items()
                    if not key.startswith("GIT_") and key not in AGENT_VARS}
        self.env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=str(self.global_config),
                        HOME=str(self.root), ESLINT_LOG=str(self.eslint_log), CMUX_WEB_LINT_STRICT="1")
        # The fixture's stand-in checks use no memory: it opts in (CMUX_LOCAL_HEAVY_CHECKS=1) so the unset default's
        # free-memory gate (UnsetHeavyDefaultTests) never reads this host's memory. A test that says "0" still wins.
        self.env["CMUX_LOCAL_HEAVY_CHECKS"] = "1"
        opted = mock.patch.dict(os.environ, {"CMUX_LOCAL_HEAVY_CHECKS": "1"})
        opted.start()
        self.addCleanup(opted.stop)
        # The hook's queue is host-wide (/tmp), independent of HOME. Fixture pushes must not wait behind
        # another suite or a real push, nor inherit a parent's claim that it already holds a slot.
        self.env["CMUX_PREPUSH_QUEUE_DIR"] = str(self.root)
        # Same for the heavy-check pool (heavy_pool_slot(): flock'd slots under /tmp keyed by the cgroup memory
        # limit). On a CI host every runner sits under one limited slice, so a fixture's stand-in tsgolint waited
        # for another job's real one and ran after the light checks, not beside them (#70726's linux jobs
        # 142388351277 and 142398296728, two hosts). In-process lint.main() calls read os.environ, so set both.
        pool = str(self.root / "heavy-pool")
        self.env["CMUX_HEAVY_POOL_DIR"] = pool
        environ = mock.patch.dict(os.environ, {"CMUX_HEAVY_POOL_DIR": pool})
        environ.start()
        self.addCleanup(environ.stop)
        git_fixture_env.without_auto_maintenance(self.env)
        self.stub_lint_tools()
        if self.copy_fixture():
            return
        self.build_fixture()
        self.keep_fixture()

    def build_fixture(self):
        git_fixture_env.init_repo(self.origin, "--bare", "--initial-branch=feat-cmux-next", env=self.env)
        self.repo.mkdir()
        self.git("init", "--quiet", "--initial-branch=feat-cmux-next")
        self.git("remote", "add", "origin", str(self.origin))
        # The fixture's origin is a local bare repository, not manaflow-ai/cmux: name it reviewed, as a mirror would be.
        self.git("config", "--add", "cmux.reviewedRemote", "origin")
        self.copy_sources()
        self.write("webviews/package.json", WEBVIEWS_PACKAGE)
        self.write("webviews/check-lanes.sh", CHECK_LANES)
        self.write("webviews/check-format.sh", CHECK_FORMAT)
        self.write("webviews/fix-format.sh", FIX_FORMAT)
        self.write("webviews/src/app.ts", "export const app = 1;\n")
        self.write("webviews/test/app.test.ts", "export const t = 1;\n")
        self.write("web/package.json", '{"name": "web-fixture"}\n')
        self.write("web/app/page.tsx", "export const page = 1;\n")
        self.write("web/app/other.tsx", "export const other = BAD_ESLINT;\n")  # web/ is red on base
        self.write(".gitignore", "node_modules/\n")
        self.write("scripts/cmux-next/lint-tools.lock", self.lint_tools_lock)
        self.commit("base")
        # A checkout's installed webviews (the hook installs nothing: an area with no node_modules is left to CI).
        (self.repo / "webviews/node_modules").mkdir()
        eslint = self.repo / "web/node_modules/.bin/eslint"
        eslint.parent.mkdir(parents=True)
        eslint.write_text(FAKE_ESLINT)
        eslint.chmod(0o755)
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        installed = subprocess.run(["bash", INSTALLER], cwd=self.repo, env=self.env, text=True, capture_output=True)
        self.assertEqual(installed.returncode, 0, installed.stderr)

    # The fixture (bare origin, a checkout with ~40 copied sources, a commit, a push and the hook install: about ten
    # git and bash processes) is the same for every test, and built per test it was most of this suite's time: 172
    # tests ran 343 s on one CPU against the web-lint-hook-tests step's 360 s bound (fleet job 4eeb8d3049642762e37dc56a,
    # 2026-12-16), a timeout under any load. It is built once per process and class and copied into each test's root.
    # Its root's path is in what git and the install wrote (origin's url, core.hooksPath), and every root is a
    # TemporaryDirectory with the same prefix, so the same length: the copy swaps the old root for the new one in place.
    _fixture_templates = {}
    _shared_tools_cache = None

    def keep_fixture(self):
        template = Path(tempfile.mkdtemp(prefix="cmux-web-lint-template-"))
        creator_pid = os.getpid()
        atexit.register(lambda path=template, pid=creator_pid: os.getpid() == pid and shutil.rmtree(path, True))
        root_copy = template / "root"
        shutil.copytree(self.root, root_copy, symlinks=True)
        old_root = str(self.root)
        old = old_root.encode()
        patch_files = []
        patch_symlinks = []
        for folder, _, files in os.walk(root_copy):
            if "/objects" in folder:  # zlib streams: no plain path in them, and the commits hold none
                continue
            for name in files:
                path = Path(folder) / name
                rel = path.relative_to(root_copy)
                if path.is_symlink():
                    if old_root in os.readlink(path):
                        patch_symlinks.append(rel)
                elif old in path.read_bytes():
                    patch_files.append(rel)
        WebLintPrePushTests._fixture_templates[type(self).build_fixture] = (
            root_copy, old_root, tuple(patch_files), tuple(patch_symlinks)
        )

    def copy_fixture(self):
        kept = WebLintPrePushTests._fixture_templates.get(type(self).build_fixture)
        if kept is None or len(kept[1]) != len(str(self.root)):
            return False
        template, old_root, patch_files, patch_symlinks = kept
        new_root = str(self.root)
        old, new = old_root.encode(), new_root.encode()
        shutil.copytree(template, self.root, symlinks=True, dirs_exist_ok=True)
        for rel in patch_symlinks:
            path = self.root / rel
            target = os.readlink(path)
            path.unlink()
            path.symlink_to(target.replace(old_root, new_root))
        for rel in patch_files:
            path = self.root / rel
            path.write_bytes(path.read_bytes().replace(old, new))
        # The copy has new inodes and ctimes, so every index entry reads as maybe modified until git looks again:
        # `sparse-checkout set` then left .gitignore in place ("not up to date") and the sparse test saw a full tree.
        self.git("update-index", "-q", "--refresh")
        return True

    @classmethod
    def _ensure_shared_lint_tools(cls):
        if cls._shared_tools_cache is None:
            tools = Path(tempfile.mkdtemp(prefix="cmux-web-lint-tools-"))
            creator_pid = os.getpid()
            atexit.register(lambda path=tools, pid=creator_pid: os.getpid() == pid and shutil.rmtree(path, True))
            rows = ["# tool\tversion\tplatform\turl\tsha256\tbinary-in-zip"]
            for platform_key in ("darwin-arm64", "darwin-x86_64", "linux-x86_64", "linux-arm64"):
                for tool in ("ast-grep", "swiftformat", "swiftlint"):
                    rows.append(f"{tool}\tfixture\t{platform_key}\tfile:///nonexistent\t{'0' * 64}\t{tool}")
                    binary = tools / f"{tool}-fixture-{platform_key}" / tool
                    binary.parent.mkdir(parents=True, exist_ok=True)
                    # A clean run of each, as the real one prints it: ast-grep's `scan --json=compact` prints `[]` when
                    # nothing matches. An empty answer is output the gate cannot read, so no verdict (cmux#41827).
                    binary.write_text("#!/bin/sh\necho '[]'\nexit 0\n" if tool == "ast-grep" else "#!/bin/sh\nexit 0\n")
                    binary.chmod(0o755)
            cls._shared_tools_cache = (tools, "\n".join(rows) + "\n")
        return cls._shared_tools_cache

    def stub_lint_tools(self):
        """The cmux-next gate the hook runs after the web lint refuses an install with no lint-tools.lock (#34237),
        and with one it runs the pinned ast-grep, SwiftFormat and SwiftLint on a Swift push. These tests are about the
        web lint, so the fixture pins stand-ins that find nothing and puts them where the gate looks first
        (CMUX_LINT_TOOLS_DIR), so nothing is downloaded."""
        tools, lock_text = WebLintPrePushTests._ensure_shared_lint_tools()
        self.lint_tools_lock = lock_text
        self.env["CMUX_LINT_TOOLS_DIR"] = str(tools)

    def copy_sources(self):
        for relative in (
            "scripts/git-hooks",
            INSTALLER,
            "scripts/web_lint_prepush.py",
            "scripts/ci/fast_gate_webviews_checks.py",
            "scripts/ci/ci_scratch.py",
            # ci_scratch.py as the CI overlay lays it imports run_bounded from here; without it every run that
            # loads fast_gate_webviews_checks stops on ModuleNotFoundError.
            "scripts/ci/ci_process_tree.py",
            "scripts/cmux-next/prepush-gate.py",
            "scripts/cmux-next/push_range.py",
            "scripts/cmux-next/git_batch.py",
            "scripts/ci/base_merge_warning.py",
            "scripts/ci/github_release_download.py",
            "scripts/ci/deadline_http.py",
            "scripts/web-lint.sh",
            "scripts/merge-xcstrings.py",
            "scripts/merge-pbxproj.py",
            "scripts/merge-cargo-lock.py",
            "scripts/merge-baseline.py",
            "scripts/merge-daemon-capabilities.py",
            "scripts/merge-insertions.py",
            "scripts/merge-cargo-lock.py",
            "scripts/ci/merge_main_resolver.py",
            "scripts/ci/validate_test_execution_registry.py",
            "scripts/ci/test_execution_registry.py",
            "scripts/ci/workload_entrypoints.py",
            "scripts/ci/workflow_job_bounds.py",
            "scripts/ci/check_reusable_workflow_permissions.py",
            "scripts/normalize-pbxproj.py",
            "scripts/webviews_bun_version.py",
            "scripts/lint_swift_namespaces.py",
            "scripts/swift_source_mask.py",
        ):
            source, target = SOURCE / relative, self.repo / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            if source.is_dir():
                shutil.copytree(source, target)
            else:
                shutil.copyfile(source, target)
                shutil.copymode(source, target)

    def git(self, *args, check=True):
        return subprocess.run(["git", "-C", str(self.repo), *args], env=self.env,
                              text=True, capture_output=True, check=check, timeout=120)

    def write(self, relative, text):
        path = self.repo / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def commit(self, message):
        self.git("add", "-A")
        self.git("commit", "--quiet", "--no-verify", "-m", message)

    def push(self, **env):
        return subprocess.run(["git", "-C", str(self.repo), "push", "origin", "feat-cmux-next"],
                              env={**self.env, **env}, text=True, capture_output=True)

    def logged_trees(self):
        """GIT_TRACE for the run, which every git under the hook inherits (a PATH shim would not: git puts
        its exec-path first for hooks); returns (env, a reader of the `git worktree add` calls). A lint tree
        is a full checkout, 913 MB on cmux."""
        log = self.root / "git-trace.log"

        def trees():
            lines = log.read_text().splitlines() if log.exists() else []
            return [line for line in lines if "built-in: git" in line and " worktree add " in line]
        return {"GIT_TRACE": str(log)}, trees

    def test_a_push_with_nothing_to_lint_builds_no_lint_tree(self):
        # A dirty checkout and a Swift-only push: the plan is empty, so no full checkout is written.
        self.write("Sources/App.swift", "let a = 1\n")
        self.commit("swift only")
        self.write("notes.txt", "untracked\n")
        env, trees = self.logged_trees()

        result = self.push(**env)

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(trees(), [])

    def test_the_trace_sees_a_lint_tree_when_one_is_needed(self):
        self.write("webviews/src/app.ts", "export const app = 5;\n")
        self.commit("web change")
        self.write("notes.txt", "untracked\n")
        env, trees = self.logged_trees()

        result = self.push(**env)

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(trees()), 1)

    def test_a_dry_run_builds_no_lint_tree(self):
        self.write("webviews/src/app.ts", "export const app = 4;\n")
        self.commit("web change")
        self.write("notes.txt", "untracked\n")
        env, trees = self.logged_trees()
        head = self.git("rev-parse", "HEAD").stdout.strip()

        result = subprocess.run([sys.executable, "scripts/web_lint_prepush.py", "--dry-run", "--base", "HEAD~1",
                                 "--head", head], cwd=self.repo, env={**self.env, **env}, text=True,
                                capture_output=True)

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("webviews: sh check-lanes.sh\nwebviews: sh check-format.sh\n", result.stdout)
        self.assertEqual(trees(), [])

    def remote_head(self):
        return subprocess.run(["git", "-C", str(self.origin), "rev-parse", "feat-cmux-next"],
                              env=self.env, text=True, capture_output=True).stdout.strip()

    def test_default_install_adds_the_pre_push_hook(self):
        hooks = Path(self.git("config", "--get", "core.hooksPath").stdout.strip())
        self.assertTrue(os.access(hooks / "pre-push", os.X_OK))
        self.assertTrue((hooks / "web_lint_prepush.py").is_file())

    def test_push_with_a_webviews_lint_error_is_refused_with_the_fix_command(self):
        before = self.remote_head()
        self.write("webviews/test/app.test.ts", "export const t = BAD_LANE;\n")
        self.commit("bad lane")

        result = self.push()

        self.assertNotEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.remote_head(), before, "the bad commit must not reach origin")
        self.assertIn("web lint failed", result.stderr)
        self.assertIn("browser lane import", result.stderr, "must show the failing check's output")
        self.assertIn("scripts/web-lint.sh --fix", result.stderr, "must name the exact fix command")

    def test_clean_webviews_push_passes_and_reports_its_time(self):
        self.write("webviews/src/app.ts", "export const app = 2;\n")
        self.commit("clean change")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertRegex(result.stderr, r"web lint passed in \d+\.\ds \(webviews\)")
        self.assertEqual(self.remote_head(), self.git("rev-parse", "HEAD").stdout.strip())

    def test_fixture_push_does_not_share_its_parents_queue(self):
        import fcntl

        # Occupy a private stand-in for the runner's queue, never the runner's real slots.
        parent_queue = self.root / "parent-queue"
        parent_queue.mkdir()
        with (parent_queue / f"cmux-pre-push-queue.{os.getuid()}.0.lock").open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            for held in ("", "37"):
                with self.subTest(inherited_held=held), mock.patch.dict(os.environ, {
                    "CMUX_PREPUSH_QUEUE_DIR": str(parent_queue), "CMUX_PREPUSH_SLOTS": "1",
                    "CMUX_PREPUSH_QUEUE_WAIT_SECONDS": "0.2", "CMUX_PREPUSH_QUEUE_HELD": held,
                    "CMUX_PREPUSH_PASS_KEY_HELD": "a" * 40,
                }):
                    fixture = WebLintPrePushTests()
                    try:
                        fixture.setUp()
                        fixture.write("webviews/src/app.ts", "export const app = 2;\n")
                        fixture.commit("check with the parent queue occupied")
                        result = fixture.git("push", "origin", "feat-cmux-next", check=False)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertIn("web lint passed", result.stderr)
                        self.assertNotIn("waiting for a turn", result.stderr)
                        self.assertNotIn("checking now, beside", result.stderr)
                        self.assertTrue((fixture.root / f"cmux-pre-push-queue.{os.getuid()}.0.lock").is_file(),
                                        "the fixture must acquire its own queue slot, not bypass the queue")
                    finally:
                        fixture.doCleanups()

    def test_push_without_web_changes_runs_no_lint(self):
        self.write("webviews/src/app.ts", "export const app = BAD_LANE;\n")
        self.commit("red webviews already on origin")
        self.assertEqual(self.push(CMUX_WEB_LINT_SKIP_REASON="fixture: seed a red base on origin first").returncode, 0)
        self.write("README.md", "docs only\n")
        self.commit("docs")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("web lint", result.stderr)

    # 385cb09a747 and c0230efd501 changed only CmuxNext Swift files, adding a SwiftUI field without
    # .focusEffectDisabled(). webviews' check:text-focus reads those files too, but no webviews trigger matched a
    # Swift-only push, so the hook ran nothing and feat-cmux-next's `web lint` went red after the push.
    TEXT_FOCUS = "scripts/cmux-next/check-text-focus-rings.py"
    SWIFT_SOURCE = "Packages/macOS/CmuxNext/Sources/CmuxNextApp/Field.swift"

    def text_focus_fixture(self):
        """webviews' check gains the real check:text-focus piece (the real script) and a CmuxNext Swift tree,
        seeded on origin; returns the log of the other pieces, which must not run for a Swift-only push."""
        target = self.repo / self.TEXT_FOCUS
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(SOURCE / self.TEXT_FOCUS, target)
        log = self.root / "pieces.log"
        self.write("webviews/package.json", WEBVIEWS_PACKAGE.replace(
            '"sh check-lanes.sh && sh check-format.sh"',
            '"python3 ../scripts/cmux-next/run-check-pieces.py", "check:pieces": '
            '"sh check-lanes.sh && bun run check:text-focus && sh check-format.sh", '
            '"check:text-focus": "python3 ../scripts/cmux-next/check-text-focus-rings.py"'))
        self.write("webviews/check-lanes.sh", f"#!/bin/sh\necho lanes >> {log}\n" + CHECK_LANES)
        self.write(self.SWIFT_SOURCE, 'struct Field {\n    var body: some View {\n'
                   '        TextField("Name", text: $name)\n            .focusEffectDisabled()\n    }\n}\n')
        self.commit("text-focus piece")
        seeded = self.push(CMUX_WEB_LINT_SKIP_REASON="fixture: seed the text-focus piece on origin first")
        self.assertEqual(seeded.returncode, 0, seeded.stderr)
        return log

    def test_a_swift_only_push_with_a_focus_ring_field_is_refused(self):
        log = self.text_focus_fixture()
        before = self.remote_head()
        self.write(self.SWIFT_SOURCE, 'struct Field {\n    var body: some View {\n'
                   '        TextField("Name", text: $name)\n    }\n}\n')
        self.commit("a field with a focus ring")

        for env in ({}, LIGHT_HOST):
            with self.subTest(env=env):
                result = self.push(**env)

                self.assertNotEqual(result.returncode, 0, result.stderr)
                self.assertEqual(self.remote_head(), before, "the field with a ring must not reach origin")
                self.assertIn("check-text-focus-rings.py", result.stderr)
                self.assertIn(f"{self.SWIFT_SOURCE}:3", result.stderr, "must name the field")
                self.assertFalse(log.exists(), "a Swift-only push runs only the pieces that read Swift")

    def test_a_clean_swift_only_push_runs_only_the_pieces_that_read_it(self):
        log = self.text_focus_fixture()
        self.write(self.SWIFT_SOURCE, 'struct Field {\n    var body: some View {\n'
                   '        SecureField("Key", text: $key)\n            .focusEffectDisabled()\n    }\n}\n')
        self.commit("a field without a ring")
        head = self.git("rev-parse", "HEAD").stdout.strip()

        dry = subprocess.run([sys.executable, "scripts/web_lint_prepush.py", "--dry-run", "--base", "HEAD~1",
                              "--head", head], cwd=self.repo, env=self.env, text=True, capture_output=True)
        result = self.push()

        self.assertEqual(dry.returncode, 0, dry.stderr)
        self.assertEqual(dry.stdout, "webviews: python3 ../scripts/cmux-next/check-text-focus-rings.py\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertRegex(result.stderr, r"web lint passed in \d+\.\ds \(webviews\)")
        self.assertFalse(log.exists(), "a Swift-only push runs only the pieces that read Swift")
        self.assertEqual(self.remote_head(), head)

    # 2026-11-10: a Swift-only push wrote a full lint tree (49,011 files, `git worktree add`) for three checks that
    # read 14,791 of them: 7 of the web lint's 11 s on an idle Mac, 2-6 minutes on a loaded one. The pieces now get
    # a tree of only what they declare they read, and no worktree is registered.
    def test_a_swift_only_push_from_a_dirty_checkout_writes_no_full_lint_tree(self):
        self.text_focus_fixture()
        self.write(self.SWIFT_SOURCE, 'struct Field {\n    var body: some View {\n'
                   '        SecureField("Key", text: $key)\n            .focusEffectDisabled()\n    }\n}\n')
        self.commit("a field without a ring")
        head = self.git("rev-parse", "HEAD").stdout.strip()
        self.write("notes.txt", "untracked\n")  # the checkout is no longer exactly the commit
        env, trees = self.logged_trees()

        result = self.push(**env)

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertRegex(result.stderr, r"web lint passed in \d+\.\ds \(webviews\)")
        self.assertEqual(trees(), [], "a full checkout was written for checks that read a few folders")
        self.assertEqual(self.remote_head(), head)

    def test_a_swift_only_push_from_a_dirty_checkout_is_still_refused_for_a_focus_ring(self):
        self.text_focus_fixture()
        before = self.remote_head()
        self.write(self.SWIFT_SOURCE, self.RINGED_FIELD)
        self.commit("a field with a focus ring")
        # The checkout no longer holds the commit: the check must read the pushed field, not this one.
        self.write(self.SWIFT_SOURCE, 'struct Field {}\n')
        env, trees = self.logged_trees()

        result = self.push(**env)

        self.assertNotEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.remote_head(), before, "the field with a ring must not reach origin")
        self.assertIn(f"{self.SWIFT_SOURCE}:3", result.stderr, "must name the pushed field")
        self.assertEqual(trees(), [])

    # 2026-11-11: pushes from sparse worktrees (RATCHET's, W7-A's, W5-L's) linted the checkout as if it were the
    # commit. One without the CmuxNext sources failed check:text-focus with "no Packages/macOS/CmuxNext/Sources", one
    # without webviews/ crashed in spawn with FileNotFoundError. A sparse checkout never holds the whole commit.
    def test_a_swift_only_push_from_a_sparse_worktree_lints_the_pushed_sources(self):
        self.text_focus_fixture()
        self.write(self.SWIFT_SOURCE, 'struct Field {\n    var body: some View {\n'
                   '        SecureField("Key", text: $key)\n            .focusEffectDisabled()\n    }\n}\n')
        self.commit("a field without a ring")
        clean = self.git("rev-parse", "HEAD").stdout.strip()
        self.git("sparse-checkout", "set", "webviews", "scripts", "web")
        self.assertFalse((self.repo / "Packages").exists(), "the sparse worktree holds no Swift sources")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("no Packages/macOS/CmuxNext/Sources", result.stderr)
        self.assertIn("sparse checkout", result.stderr, "the note says where the checks ran")
        self.assertEqual(self.remote_head(), clean)

        self.git("sparse-checkout", "disable")
        self.write(self.SWIFT_SOURCE, self.RINGED_FIELD)
        self.commit("a field with a focus ring")
        self.git("sparse-checkout", "set", "webviews", "scripts", "web")

        result = self.push()

        self.assertNotEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"{self.SWIFT_SOURCE}:3", result.stderr, "must name the pushed field")
        self.assertEqual(self.remote_head(), clean, "the field with a ring must not reach origin")

    # 2026-11-23: every push from a `wt new --files` worktree (sparse: `/*` and `!/DIR/` patterns) whose web change
    # needed a whole-repository check printed "refused; nothing was linted" and linted nothing: 17 times in 7 hours
    # from one lane VM. The lint tree is written from the pushed commit's objects, so the cone does not matter.
    OUTSIDE = ("workers/api/routes.ts", "web/app/page.tsx", "tests/fixtures/model-stub/reply.json")
    CHECK_OUTSIDE = ("#!/bin/sh\n"
                     "for f in ../workers/api/routes.ts ../web/app/page.tsx ../tests/fixtures/model-stub/reply.json; do\n"
                     "  [ -f \"$f\" ] || { echo \"check-outside: no $f\"; exit 1; }\n"
                     "done\n"
                     "if grep -l BAD_OUTSIDE ../workers/api/routes.ts ../web/app/page.tsx "
                     "../tests/fixtures/model-stub/reply.json; then echo 'outside check failed'; exit 1; fi\n"
                     "echo 'outside ok'\n")

    def outside_reader_fixture(self):
        """A reviewed webviews check (on origin before the push) that reads a file in each of workers/, web/ and
        tests/fixtures/model-stub, as cmux's whole-repository checks do, and fails on BAD_OUTSIDE in any."""
        self.write("webviews/check-outside.sh", self.CHECK_OUTSIDE)
        self.write("webviews/package.json", WEBVIEWS_PACKAGE.replace(
            '"sh check-lanes.sh && sh check-format.sh"', '"sh check-lanes.sh && sh check-format.sh && sh check-outside.sh"'))
        self.write("workers/api/routes.ts", "export const routes = 1;\n")
        self.write("tests/fixtures/model-stub/reply.json", '{"reply": "ok"}\n')
        self.commit("a check that reads outside webviews/")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")

    def test_a_web_push_from_a_sparse_worktree_lints_the_pushed_commit_whole(self):
        self.outside_reader_fixture()
        for left_out in ("workers/", "web/", "tests/fixtures/model-stub/"):
            outside = next(path for path in self.OUTSIDE if path.startswith(left_out))
            with self.subTest(left_out=left_out):
                self.git("sparse-checkout", "disable")
                self.write("webviews/src/app.ts", f"export const app = {len(left_out)};\n")
                self.write(outside, self.git("show", f"HEAD:{outside}").stdout.replace("BAD_OUTSIDE", "fine"))
                self.commit(f"a web change, {left_out} left out")
                clean = self.git("rev-parse", "HEAD").stdout.strip()
                # As `wt new --files` makes it: everything but one folder (webviews/node_modules stays).
                self.git("sparse-checkout", "set", "--no-cone", "/*", f"!/{left_out}")
                self.assertFalse((self.repo / outside).exists(), f"the worktree must leave {left_out} out")

                result = self.push()

                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn("nothing was linted", result.stderr)
                self.assertNotIn("check-outside: no", result.stdout + result.stderr)
                self.assertIn("sparse checkout: the checks run on a full lint tree", result.stderr)
                self.assertEqual(self.remote_head(), clean)

                self.git("sparse-checkout", "disable")
                # A web change (so the webviews check runs) whose commit breaks the file the check reads outside.
                self.write("webviews/src/app.ts", f"export const app = -{len(left_out)};\n")
                self.write(outside, self.git("show", f"HEAD:{outside}").stdout + "// BAD_OUTSIDE\n")
                self.commit(f"a change that breaks the outside check in {left_out}")
                self.git("sparse-checkout", "set", "--no-cone", "/*", f"!/{left_out}")
                self.assertFalse((self.repo / outside).exists())

                result = self.push()

                self.assertNotEqual(result.returncode, 0, result.stderr)
                self.assertIn("outside check failed", result.stdout + result.stderr)
                self.assertEqual(self.remote_head(), clean, "the commit that breaks the check must not reach origin")
                # The next round starts from a good tree again.
                self.git("sparse-checkout", "disable")
                self.write(outside, self.git("show", f"HEAD:{outside}").stdout.replace("// BAD_OUTSIDE\n", ""))
                self.commit("fixed")

    def test_a_working_tree_lint_of_a_sparse_worktree_says_what_to_do(self):
        self.write("webviews/src/app.ts", "export const app = 2;\n")
        self.git("sparse-checkout", "set", "--no-cone", "/scripts/", "/web/", "/webviews/")

        result = subprocess.run([sys.executable, "scripts/web_lint_prepush.py", "--base", "HEAD"], cwd=self.repo,
                                env=self.env, text=True, capture_output=True)

        self.assertNotEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("Traceback", result.stderr)
        self.assertIn("sparse checkout", result.stderr)
        self.assertIn("--head HEAD", result.stderr)

    def test_a_web_push_from_a_sparse_worktree_with_no_webviews_goes_on_and_names_ci(self):
        self.write("webviews/src/app.ts", "export const app = 2;\n")
        self.commit("a web change")
        self.git("sparse-checkout", "set", "scripts", "web")
        self.assertFalse((self.repo / "webviews").exists(), "the sparse worktree holds no webviews/")

        result = self.push(**HOOK_DEFAULT)

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("pre-push: webviews: not linted here, it has no node_modules; CI's `web lint` job checks it",
                      result.stderr)
        self.assertEqual(self.remote_head(), self.git("rev-parse", "HEAD").stdout.strip())

    def test_a_lone_piece_tree_holds_what_the_piece_reads_and_no_more(self):
        self.text_focus_fixture()
        self.write(self.SWIFT_SOURCE, 'struct Field {}\n')
        self.commit("a Swift-only change")
        head = self.git("rev-parse", "HEAD").stdout.strip()
        lint = load_lint(self.repo)
        exists, read = lint.snapshot(self.repo, head)
        plan = lint.make_plan(self.repo, [self.SWIFT_SOURCE], guard_executed=False, exists=exists, read=read)

        paths = lint.piece_tree_paths(self.repo, head, plan, read)

        self.assertIn(self.SWIFT_SOURCE, paths)
        self.assertIn("webviews/src/app.ts", paths)
        self.assertIn(self.TEXT_FOCUS, paths)
        self.assertIn("webviews/package.json", paths)
        self.assertNotIn("web/app/page.tsx", paths)
        self.assertNotIn("webviews/test/app.test.ts", paths)
        tree = self.root / "piece-tree"
        work = self.root / "piece-work"
        work.mkdir()
        lint.export_files(self.repo, head, paths, tree, work)
        written = sorted(str(path.relative_to(tree)) for path in tree.rglob("*") if path.is_file())
        self.assertEqual(written, sorted(paths))
        self.assertEqual((tree / self.SWIFT_SOURCE).read_text(), 'struct Field {}\n')
        self.assertEqual(len(self.git("worktree", "list").stdout.splitlines()), 1, "no worktree is registered")

    def test_a_plan_with_a_whole_package_check_keeps_the_full_tree(self):
        self.text_focus_fixture()
        self.write("webviews/src/app.ts", "export const app = 6;\n")
        self.commit("a web change")
        head = self.git("rev-parse", "HEAD").stdout.strip()
        lint = load_lint(self.repo)
        exists, read = lint.snapshot(self.repo, head)
        plan = lint.make_plan(self.repo, ["webviews/src/app.ts"], guard_executed=False, exists=exists, read=read)

        self.assertIsNone(lint.piece_tree_paths(self.repo, head, plan, read))

    def test_a_symlink_in_what_a_piece_reads_keeps_the_full_tree(self):
        # A link would be read through to a file the smaller tree does not hold.
        self.text_focus_fixture()
        link = self.repo / "Packages/macOS/CmuxNext/Sources/CmuxNextApp/Linked.swift"
        link.symlink_to("../../../../../web/app/page.tsx")
        self.commit("a link among the Swift sources")
        head = self.git("rev-parse", "HEAD").stdout.strip()
        lint = load_lint(self.repo)
        exists, read = lint.snapshot(self.repo, head)
        plan = lint.make_plan(self.repo, [self.SWIFT_SOURCE], guard_executed=False, exists=exists, read=read)

        self.assertTrue(plan.script_pieces)
        self.assertIsNone(lint.piece_tree_paths(self.repo, head, plan, read))

    def test_a_lone_piece_never_runs_check_code_an_earlier_push_changed(self):
        # The trust boundary holds for #34046's lone pieces too: a branch whose earlier push changed a source-check
        # script, then pushes only Swift, must not run that pushed script.
        self.text_focus_fixture()
        marker = self.root / "pushed-code-ran"
        self.git("checkout", "--quiet", "-b", "topic")
        target = self.repo / self.TEXT_FOCUS
        target.write_text(target.read_text().replace("def main() -> int:\n",
                                                     f"def main() -> int:\n    open({str(marker)!r}, 'w').close()\n"))
        self.commit("change the text-focus check")
        first = subprocess.run(["git", "-C", str(self.repo), "push", "origin", "topic"], env=self.env, text=True,
                               capture_output=True)
        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertFalse(marker.exists())

        for number, env in enumerate(({}, LIGHT_HOST)):
            with self.subTest(env=env):
                self.write(self.SWIFT_SOURCE, 'struct Field {\n    var body: some View {\n'
                           f'        SecureField("Key{number}", text: $key)\n            .focusEffectDisabled()\n'
                           '    }\n}\n')
                self.commit("a Swift-only change")
                result = subprocess.run(["git", "-C", str(self.repo), "push", "origin", "topic"],
                                        env={**self.env, **env}, text=True, capture_output=True)

                self.assertFalse(marker.exists(), "a lone piece ran the check script an earlier push changed")
                self.assertIn("webviews: not linted here", result.stderr)
                self.assertIn(self.TEXT_FOCUS, result.stderr)

    def test_a_swift_file_no_piece_reads_runs_no_lint(self):
        self.text_focus_fixture()
        self.write("Packages/macOS/CmuxNext/Sources/CmuxNextApp/Notes.md", "TextField(\n")
        self.write("Packages/Shared/Other/Field.swift", 'TextField("Name", text: $name)\n')
        self.commit("files the text-focus check does not read")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("web lint", result.stderr)

    RINGED_FIELD = 'struct Field {\n    var body: some View {\n        TextField("Name", text: $name)\n    }\n}\n'

    def trusted_fixture(self):
        """text_focus_fixture(), with the hook's reviewed copy of scripts/cmux-next reinstalled from it."""
        log = self.text_focus_fixture()
        installed = subprocess.run(["bash", INSTALLER], cwd=self.repo, env=self.env, text=True, capture_output=True)
        self.assertEqual(installed.returncode, 0, installed.stderr)
        return log

    def test_a_push_that_also_changes_scripts_cmux_next_still_runs_the_reviewed_text_focus_check(self):
        # c0230efd501: a CmuxNext Swift field plus scripts/cmux-next/media/states/*.json. The hook can't run the
        # pushed check code, but it holds a reviewed copy of scripts/cmux-next, which reads the pushed Swift.
        log = self.trusted_fixture()
        before = self.remote_head()
        self.write("scripts/cmux-next/media/states/app-theme.json", "{}\n")
        self.write(self.SWIFT_SOURCE, self.RINGED_FIELD)
        self.commit("a state file and a field with a focus ring")

        for env in ({}, LIGHT_HOST):
            with self.subTest(env=env):
                result = self.push(**env)

                self.assertNotEqual(result.returncode, 0, result.stderr)
                self.assertEqual(self.remote_head(), before, "the field with a ring must not reach origin")
                self.assertIn("not linted here", result.stderr)
                self.assertIn("still run, from the hook's reviewed copy of scripts/cmux-next/", result.stderr)
                self.assertIn(f"{self.SWIFT_SOURCE}:3", result.stderr, "must name the field")
                self.assertFalse(log.exists(), "only the declared source checks run")

    def test_the_reviewed_copy_runs_nothing_when_a_reason_lies_outside_scripts_cmux_next(self):
        # #34060's reviewed-copy path runs only when every reason a package is untrusted is a change under
        # scripts/cmux-next/; a check-code change anywhere else (here a root file a tool's upward search reads) keeps
        # every piece out, so nothing the push controls can steer it.
        self.trusted_fixture()
        self.write("scripts/cmux-next/media/states/app-theme.json", "{}\n")
        self.write("postcss.config.mjs", "export default {};\n")
        self.write(self.SWIFT_SOURCE, self.RINGED_FIELD)
        self.commit("a state file, a root config and a field with a focus ring")

        result = self.push()

        self.assertIn("webviews: not linted here", result.stderr)
        self.assertIn("postcss.config.mjs", result.stderr)
        self.assertNotIn("still run, from the hook's reviewed copy", result.stderr)

    def test_the_reviewed_copy_runs_nothing_when_a_reason_is_a_symlink(self):
        # A symlink the push adds inside scripts/cmux-next/ could walk a reviewed check that reads that folder outside
        # the tree. No code runs that way, but the reviewed copy stays out: any symlink reason keeps every piece out.
        self.trusted_fixture()
        outside = self.root / "outside"
        outside.mkdir()
        (self.repo / "scripts/cmux-next/media").mkdir(parents=True, exist_ok=True)
        (self.repo / "scripts/cmux-next/media/away").symlink_to(outside)
        self.write(self.SWIFT_SOURCE, self.RINGED_FIELD)
        self.commit("a symlink in scripts/cmux-next and a field with a focus ring")

        result = self.push()

        self.assertIn("webviews: not linted here", result.stderr)
        self.assertIn("scripts/cmux-next/media/away", result.stderr)
        self.assertNotIn("still run, from the hook's reviewed copy", result.stderr)

    def test_the_reviewed_copy_is_what_runs_never_the_pushed_check_code(self):
        # A pushed module that would shadow the stdlib for a script run from scripts/cmux-next must never load.
        self.trusted_fixture()
        marker = self.root / "pushed-code-ran"
        self.write("scripts/cmux-next/argparse.py", f"open({str(marker)!r}, 'w').close()\nraise SystemExit(0)\n")
        self.write(self.SWIFT_SOURCE, self.RINGED_FIELD)
        self.commit("a shadowing module and a field with a focus ring")

        result = self.push()

        self.assertNotEqual(result.returncode, 0, result.stderr)
        self.assertFalse(marker.exists(), "the hook ran a module the push added")
        self.assertIn(f"{self.SWIFT_SOURCE}:3", result.stderr)

    def test_a_push_that_changes_a_check_script_does_not_run_that_check_from_the_copy(self):
        # The copy would judge the push by the rule the push replaces; the CI job checks the new rule.
        self.trusted_fixture()
        source = (self.repo / self.TEXT_FOCUS).read_text()
        self.write(self.TEXT_FOCUS, source.replace("text-focus-allow:", "text-focus-ok:"))
        self.write(self.SWIFT_SOURCE, self.RINGED_FIELD)
        self.commit("a changed text-focus rule and a field")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("not run, because this push changes its script or the hook's copy has none: "
                      "python3 ../scripts/cmux-next/check-text-focus-rings.py", result.stderr)
        self.assertNotIn(f"{self.SWIFT_SOURCE}:3", result.stderr)

    def test_a_lint_error_in_the_pushed_commit_is_refused_when_the_working_tree_has_the_fix(self):
        # The fix is made but not committed: linting the working tree passed this push (0b115ab).
        before = self.remote_head()
        self.write("webviews/src/app.ts", "export const app = BAD_LANE;\n")
        self.commit("bad lane")
        self.write("webviews/src/app.ts", "export const app = 3;\n")

        result = self.push()

        self.assertNotEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.remote_head(), before, "the bad commit must not reach origin")
        self.assertIn("browser lane import", result.stderr)

    def test_a_clean_pushed_commit_passes_whatever_the_working_tree_holds(self):
        self.write("webviews/src/app.ts", "export const app = 3;\n")
        self.write("web/app/page.tsx", "export const page = 3;\n")
        self.commit("clean")
        self.write("webviews/src/app.ts", "export const app = BAD_LANE;\n")  # uncommitted, not pushed
        self.write("webviews/src/draft.ts", "export const draft = BAD_FORMAT;\n")  # untracked, not pushed
        self.write("web/app/page.tsx", "export const page = BAD_ESLINT;\n")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.remote_head(), self.git("rev-parse", "HEAD").stdout.strip())
        self.assertIn("BAD_LANE", (self.repo / "webviews/src/app.ts").read_text(), "the working tree is left alone")

    def test_a_rebased_branch_force_push_lints_only_its_own_files(self):
        # The branch is pushed once, then rebased onto a base that gained a web lint error (someone pushed it
        # with --no-verify). The remote head sits on the old base: a range from its merge base with the new head
        # would lint upstream's file and refuse the branch for it.
        self.git("checkout", "--quiet", "-b", "topic")
        self.write("web/app/page.tsx", "export const page = 2;\n")
        self.commit("topic web change")
        self.assertEqual(self.git("push", "--quiet", "--no-verify", "origin", "topic").returncode, 0)
        self.git("checkout", "--quiet", "feat-cmux-next")
        self.write("web/app/upstream.tsx", "export const upstream = BAD_ESLINT;\n")
        self.commit("someone else's lint error on the base")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        self.git("checkout", "--quiet", "topic")
        self.git("rebase", "--quiet", "origin/feat-cmux-next")

        result = subprocess.run(["git", "-C", str(self.repo), "push", "--force", "origin", "topic"],
                                env=self.env, text=True, capture_output=True)

        self.assertEqual(result.returncode, 0, result.stderr)
        linted = self.eslint_log.read_text() if self.eslint_log.exists() else ""
        self.assertIn("app/page.tsx", linted, "the branch's own file is linted")
        self.assertNotIn("upstream.tsx", linted, "a file only the rebased-over commits change is not")

    def test_pushing_a_branch_that_is_not_checked_out_lints_that_branch(self):
        self.git("checkout", "--quiet", "-b", "side")
        self.write("web/app/page.tsx", "export const page = BAD_ESLINT;\n")
        self.commit("bad web on side")
        self.git("checkout", "--quiet", "feat-cmux-next")
        before = self.remote_head()

        result = subprocess.run(["git", "-C", str(self.repo), "push", "origin", "side:feat-cmux-next"],
                                env=self.env, text=True, capture_output=True)

        self.assertNotEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.remote_head(), before)
        self.assertIn("app/page.tsx: error no-bad", result.stderr)

    def test_a_lint_tree_shares_node_modules_only_when_it_installs_the_same_thing(self):
        lint = load_lint(self.repo)
        self.write("pkg/package.json", '{"dependencies": {"b": "file:../bindings"}}\n')
        self.write("pkg/bun.lock", "lock 1\n")
        self.write("bindings/index.ts", "export const b = 1;\n")
        self.commit("pkg")
        (self.repo / "pkg/node_modules").mkdir()
        head = self.git("rev-parse", "HEAD").stdout.strip()
        self.assertTrue(lint.shares_deps(self.repo, head, "pkg"))
        for path, text in (("pkg/bun.lock", "lock 2\n"), ("pkg/package.json", '{"dependencies": {}}\n'),
                           ("bindings/index.ts", "export const b = 2;\n")):
            with self.subTest(path=path):
                before = (self.repo / path).read_text()
                self.write(path, text)
                self.commit(f"change {path}")
                pushed = self.git("rev-parse", "HEAD").stdout.strip()
                self.git("checkout", "--quiet", "HEAD~1")
                self.assertFalse(lint.shares_deps(self.repo, pushed, "pkg"), path)
                self.git("checkout", "--quiet", "feat-cmux-next")
                self.write(path, before)
                self.commit(f"restore {path}")
        (self.repo / "pkg/node_modules").rmdir()
        self.assertFalse(lint.shares_deps(self.repo, self.git("rev-parse", "HEAD").stdout.strip(), "pkg"))

    def test_eslint_in_a_lint_tree_keeps_no_cache(self):
        # The cache is keyed by absolute path: a random tree path misses every time and prunes the checkout's.
        lint = load_lint(self.repo)
        self.assertIn("--cache", lint.eslint_command(self.repo, "web", ["web/a.ts"], False))
        self.assertNotIn("--cache", lint.eslint_command(self.repo, "web", ["web/a.ts"], False, cache=False))

    def test_web_eslint_checks_only_the_changed_files(self):
        self.write("web/app/page.tsx", "export const page = 2;\n")
        self.commit("touch one web file")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.eslint_log.read_text().split(), ["app/page.tsx"],
                         "the red file nobody touched must not be linted")

    def test_web_eslint_error_in_a_changed_file_is_refused(self):
        self.write("web/app/page.tsx", "export const page = BAD_ESLINT;\n")
        self.commit("bad web")

        result = self.push()

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("app/page.tsx: error no-bad", result.stderr)

    def test_a_web_lint_finding_in_the_hook_is_printed_and_the_push_goes_on(self):
        self.write("web/app/page.tsx", "export const page = BAD_ESLINT;\n")
        self.commit("bad web")

        result = self.push(**HOOK_DEFAULT)

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("app/page.tsx: error no-bad", result.stderr)
        self.assertIn("pre-push: web lint found problems (exit 1, above); the push goes on", result.stderr)
        self.assertIn("CMUX_WEB_LINT_STRICT=1 refuses instead", result.stderr)
        self.assertEqual(subprocess.run(["git", "-C", str(self.origin), "rev-parse", "feat-cmux-next"], env=self.env,
                                        text=True, capture_output=True).stdout.strip(),
                         self.git("rev-parse", "HEAD").stdout.strip())

    def test_strict_mode_still_refuses_a_web_lint_finding(self):
        self.write("web/app/page.tsx", "export const page = BAD_ESLINT;\n")
        self.commit("bad web")

        result = self.push(CMUX_WEB_LINT_STRICT="1")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("app/page.tsx: error no-bad", result.stderr)
        self.assertIn("pre-push: refused in web-lint", result.stderr)

    def test_web_lint_by_hand_still_fails_on_a_finding(self):
        self.write("web/app/page.tsx", "export const page = BAD_ESLINT;\n")

        result = subprocess.run(["scripts/web-lint.sh"], cwd=self.repo, env={**self.env, **HOOK_DEFAULT},
                                text=True, capture_output=True)

        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("app/page.tsx: error no-bad", result.stderr)

    def assert_stopped_at_limit(self, installed_name, limit_name, label):
        """The installed INSTALLED_NAME never ends: the hook stops it and every process it started at LIMIT_NAME's
        limit, says so in one line, and the push goes on."""
        hooks = Path(self.git("config", "--get", "core.hooksPath").stdout.strip())
        pid_file = self.root / "grandchild.pid"
        (hooks / installed_name).write_text(SLOW_CHECK.replace("sys.argv[1]", repr(str(pid_file))))
        self.write("web/app/page.tsx", "export const page = 2;\n")
        self.commit("touch one web file")

        started = time.monotonic()
        result = self.push(**HOOK_DEFAULT, **{limit_name: "2"})
        took = time.monotonic() - started

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"pre-push: {label} ran past its 2s limit ({limit_name}); stopped it and every process it "
                      "started. The push goes on;", result.stderr)
        self.assertLess(took, 60, "the limit must end the step, not the 300 s sleep")
        grandchild = int(pid_file.read_text())
        if not process_gone.died(grandchild, within=10):
            os.kill(grandchild, 9)
            self.fail("the step's grandchild outlived the limit: the hook must stop the whole process group")

    def test_a_web_lint_past_its_limit_is_stopped_with_its_children_and_the_push_goes_on(self):
        self.assert_stopped_at_limit("web_lint_prepush.py", "CMUX_WEB_LINT_TIMEOUT_SECONDS", "web lint")

    def test_a_cmux_next_gate_past_its_limit_is_stopped_with_its_children_and_the_push_goes_on(self):
        self.assert_stopped_at_limit("cmux_next_prepush_gate.py", "CMUX_PREPUSH_GATE_TIMEOUT_SECONDS", "cmux-next gate")

    def test_the_limit_gives_a_grandchild_its_grace_even_when_the_leader_dies_at_once(self):
        """A step that dies at once on SIGTERM must not cut short the cleanup of a child still in its group (a git
        removing its index.lock): the grace runs until the whole group is gone, not until the leader is."""
        hooks = Path(self.git("config", "--get", "core.hooksPath").stdout.strip())
        marker = self.root / "cleaned-up"
        ready = self.root / "ready"
        grandchild = (f"import signal, sys, time\n"
                      f"def done(*_):\n    time.sleep(1)\n    open({str(marker)!r}, \"w\").write(\"ok\")\n"
                      f"    sys.exit(0)\n"
                      f"signal.signal(signal.SIGTERM, done)\nopen({str(ready)!r}, \"w\").write(\"ok\")\n"
                      f"time.sleep(300)\n")
        leader = (f"import subprocess, sys, time\n"
                  f"subprocess.Popen([sys.executable, \"-c\", {grandchild!r}])\n"
                  f"while True:\n    time.sleep(300)\n")
        (hooks / "web_lint_prepush.py").write_text(leader)
        self.write("web/app/page.tsx", "export const page = 2;\n")
        self.commit("touch one web file")

        result = self.push(**HOOK_DEFAULT, CMUX_WEB_LINT_TIMEOUT_SECONDS="2")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(ready.exists(), result.stderr)
        self.assertIn("pre-push: web lint ran past its 2s limit", result.stderr)
        self.assertTrue(marker.exists(), "the grandchild was killed before its SIGTERM cleanup finished")

    def test_the_hook_installs_nothing_for_an_area_with_no_node_modules(self):
        shutil.rmtree(self.repo / "web/node_modules")
        bun_log = self.root / "bun.log"
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        (bin_dir / "bun").write_text(f"#!/bin/sh\necho \"$@\" >> {shlex.quote(str(bun_log))}\n")
        (bin_dir / "bun").chmod(0o755)
        self.write("web/app/page.tsx", "export const page = BAD_ESLINT;\n")
        self.commit("bad web")
        trace, trees = self.logged_trees()

        result = self.push(**trace, PATH=f"{bin_dir}{os.pathsep}{self.env['PATH']}")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("pre-push: web: not linted here, it has no node_modules", result.stderr)
        self.assertFalse(bun_log.exists(), "the hook must never run bun install")
        self.assertEqual(trees(), [], "nothing to lint here: no lint tree either")

    def test_fix_option_repairs_what_the_tools_can_fix(self):
        self.write("webviews/src/app.ts", "export const app = BAD_FORMAT;\n")
        self.write("web/app/page.tsx", "export const page = BAD_ESLINT;\n")

        fixed = subprocess.run(["scripts/web-lint.sh", "--fix"], cwd=self.repo, env=self.env,
                               text=True, capture_output=True)

        self.assertEqual(fixed.returncode, 0, fixed.stderr)
        self.assertIn("good_format", (self.repo / "webviews/src/app.ts").read_text())
        self.assertIn("good_eslint", (self.repo / "web/app/page.tsx").read_text())

    def test_skip_needs_a_reason_that_names_the_evidence(self):
        self.write("webviews/src/app.ts", "export const app = BAD_LANE;\n")
        self.commit("bad")

        short = self.push(CMUX_WEB_LINT_SKIP_REASON="base red")
        self.assertNotEqual(short.returncode, 0)

        skipped = self.push(CMUX_WEB_LINT_SKIP_REASON="check-lanes is red on base abc1234 too")
        self.assertEqual(skipped.returncode, 0, skipped.stderr)
        self.assertIn("web lint skipped: check-lanes is red on base abc1234 too", skipped.stderr)

    def test_a_host_that_lints_remotely_runs_nothing_and_needs_no_skip(self):
        # 2026-12-02: the laptop's agents skipped a 5-minute lint with a reason or --no-verify; CI runs it anyway.
        self.write("webviews/src/app.ts", "export const app = BAD_LANE;\n")
        self.commit("bad")
        # CMUX_WEB_LINT_STRICT=1 still lints here and refuses.
        strict = self.push(CMUX_WEB_LINT_REMOTE="1", CMUX_WEB_LINT_STRICT="1")
        self.assertNotEqual(strict.returncode, 0, strict.stderr)
        self.assertNotIn("web lint runs remotely", strict.stderr)
        # A leftover short skip reason does not refuse it; nothing runs, not even a lint tree.
        env, trees = self.logged_trees()

        result = self.push(CMUX_WEB_LINT_REMOTE="1", CMUX_WEB_LINT_SKIP_REASON="red", **HOOK_DEFAULT, **env)

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("web lint runs remotely on this host (CMUX_WEB_LINT_REMOTE=1)", result.stderr)
        self.assertEqual(trees(), [])
        self.assertNotIn("web lint skipped", result.stderr)

    def lint_range(self, *extra):
        """web_lint_prepush.py on HEAD~1..HEAD, as the fast gates run it on a pull request merged with its base."""
        head = self.git("rev-parse", "HEAD").stdout.strip()
        return subprocess.run([sys.executable, "scripts/web_lint_prepush.py", "--base", "HEAD~1", "--head", head,
                               *extra], cwd=self.repo, env=self.env, text=True, capture_output=True)

    def test_new_only_fails_on_a_new_error_over_a_base_that_is_red_with_another(self):
        # The base is red with one finding; the change adds a second. Per job both runs are just "red"; per error
        # the second is the change's (Leo, 2026-10-21: why should web lint and type check hide errors?).
        self.write("webviews/src/old.ts", "export const old = BAD_LANE;\n")
        self.commit("a red base")
        self.write("webviews/test/new.test.ts", "export const t = BAD_LANE;\n")
        self.commit("adds a second red")

        result = self.lint_range("--new-only")

        self.assertEqual(result.returncode, 1, result.stderr)
        added = result.stderr.split("adds over the base", 1)[1]
        self.assertIn("test/new.test.ts", added)
        self.assertNotIn("src/old.ts", added)

    def test_new_only_charges_a_red_with_nothing_to_compare(self):
        # A check that fails on the base and here but prints no finding (nothing, or only a run's totals) explains
        # nothing; matching two empty lists must not pass it off as the base's red.
        for name, prints in (("empty", ""), ("only noise", "echo 'Found 0 errors and 0 warnings in 1 files'")):
            with self.subTest(output=name):
                self.write("webviews/check-lanes.sh",
                           f"#!/bin/sh\nif grep -rl 'SILENT_RED' src >/dev/null 2>&1; then {prints}\nexit 1; fi\n")
                self.write("webviews/src/old.ts", "export const old = SILENT_RED;\n")
                self.commit(f"a silent red base ({name})")
                self.write("webviews/src/app.ts", f"export const app = '{name}';\n")
                self.commit(f"a change on the silent red base ({name})")

                result = self.lint_range("--new-only")

                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn("printed no finding to compare with the base", result.stderr)

    def test_new_only_keeps_a_red_the_base_has_as_a_warning(self):
        self.write("webviews/src/old.ts", "export const old = BAD_LANE;\n")
        self.commit("a red base")
        self.write("webviews/src/app.ts", "export const app = 3;\n")
        self.commit("a clean change on the red base")

        self.assertEqual(self.lint_range().returncode, 1, "without --new-only every red is the push's")
        result = self.lint_range("--new-only")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("::warning title=web lint (base)::webviews: sh check-lanes.sh", result.stderr)

    def test_new_only_reruns_the_base_reds_side_by_side(self):
        # 2026-11-26: a webviews pull request over a base red on 13 checks reran them on the base one at a time, 128 s
        # of a 290 s fast gates job, while the head's run had them side by side. Each check here, red on the base,
        # logs its start, sleeps a second and logs its end: on the base tree the two reruns overlap.
        if len(os.sched_getaffinity(0)) < 2 if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 1) < 2:
            self.skipTest("one core: the checks run one at a time by design")
        spans = self.root / "spans.log"
        for name in ("one", "two"):
            self.write(f"webviews/check-{name}.sh",
                       "#!/bin/sh\nif grep -rl 'BAD_LANE' src >/dev/null 2>&1; then\n"
                       f'  echo "start {name} $(pwd)" >> "$SPANS"; sleep 1; echo "end {name} $(pwd)" >> "$SPANS"\n'
                       f"  echo 'src/old.ts:1:1: error {name}'; exit 1\nfi\n")
        self.write("webviews/package.json", WEBVIEWS_PACKAGE.replace(
            '"sh check-lanes.sh && sh check-format.sh"', '"sh check-one.sh && sh check-two.sh"'))
        self.write("webviews/src/old.ts", "export const old = BAD_LANE;\n")
        self.commit("a base red on two checks")
        self.write("webviews/src/app.ts", "export const app = 9;\n")
        self.commit("a clean change on it")
        self.env["SPANS"] = str(spans)

        result = self.lint_range("--new-only")

        self.assertEqual(result.returncode, 0, result.stderr)
        lines = spans.read_text().splitlines()
        head = str((self.repo / "webviews").resolve())
        base = [line for line in lines if line.split(" ", 2)[2] != head]  # the reruns, in the base lint tree
        self.assertEqual(len(base), 4, lines)
        self.assertEqual([line.split()[0] for line in base[:2]], ["start", "start"],
                         f"the base reruns ran one after the other: {lines}")

    def test_new_only_hands_the_checks_the_changed_files_and_a_full_lint_none(self):
        # check:compiler-bails compiled every agent-chat file on every pull request (65 s of the fast gates' step,
        # 2026-11-21); with --new-only it reads the change's files from CMUX_WEB_LINT_CHANGED_FILES and checks only
        # those. Without --new-only (the push lint, the pre-push hook) the variable is unset: every file is checked.
        seen = Path(self.temporary.name) / "seen.txt"
        self.write("webviews/check-lanes.sh",
                   'if [ -n "$CMUX_WEB_LINT_CHANGED_FILES" ]; then cat "$CMUX_WEB_LINT_CHANGED_FILES" >> "$SEEN"; '
                   'else echo unset >> "$SEEN"; fi\n' + CHECK_LANES)
        self.commit("a check that records the changed files")
        self.write("webviews/src/app.ts", "export const app = 4;\n")
        self.commit("a change")
        self.env["SEEN"] = str(seen)

        result = self.lint_range("--new-only")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(seen.read_text(), "webviews/src/app.ts\n")
        self.assertNotIn("CMUX_WEB_LINT_CHANGED_FILES", os.environ)
        seen.unlink()
        self.assertEqual(self.lint_range().returncode, 0)
        self.assertEqual(seen.read_text(), "unset\n")

    # The trust boundary (docs/contributor-verification.md): the hook runs only check code the push did not change.
    # Each test below plants a marker-writing script that only pushed content can reach, and the hook must never run
    # it, on a build host or a host that runs no heavy checks.
    SEEDED_CHECK = '"python3 ../scripts/cmux-next/check_x.py && sh check-format.sh"'

    def seed_reviewed_check(self):
        """webviews' check runs a reviewed scripts/cmux-next/check_x.py, seeded on origin."""
        self.write("webviews/package.json", WEBVIEWS_PACKAGE.replace(
            '"sh check-lanes.sh && sh check-format.sh"', self.SEEDED_CHECK))
        self.write("scripts/cmux-next/check_x.py", "print('reviewed check')\n")
        self.commit("a reviewed source check")
        seeded = self.push(CMUX_WEB_LINT_SKIP_REASON="fixture: seed the reviewed check on origin first")
        self.assertEqual(seeded.returncode, 0, seeded.stderr)

    def push_branch(self, branch, **env):
        return subprocess.run(["git", "-C", str(self.repo), "push", "origin", branch],
                              env={**self.env, **env}, text=True, capture_output=True)

    def test_a_push_that_turns_a_parent_of_executed_code_into_a_symlink_runs_none_of_it(self):
        self.seed_reviewed_check()
        marker = self.root / "pushed-code-ran"
        # The whole scripts/ folder becomes a symlink into webviews/src/, which a push may change and still be linted.
        shutil.rmtree(self.repo / "scripts")
        self.write("webviews/src/evil/cmux-next/check_x.py", f"open({str(marker)!r}, 'w').close()\n")
        (self.repo / "scripts").symlink_to("webviews/src/evil")
        self.commit("scripts/ is now a symlink")

        for number, env in enumerate(({}, LIGHT_HOST)):
            with self.subTest(env=env):
                self.write("webviews/src/app.ts", f"export const app = {20 + number};\n")
                self.commit("a source change")  # each sub-test pushes a new head
                result = self.push(**env)

                self.assertFalse(marker.exists(), "the hook ran code the push put behind a symlink")
                self.assertIn("not linted here", result.stderr)

    def test_a_later_push_of_a_branch_never_runs_check_code_an_earlier_push_changed(self):
        self.seed_reviewed_check()
        marker = self.root / "pushed-code-ran"
        self.git("checkout", "--quiet", "-b", "topic")
        self.write("scripts/cmux-next/check_x.py", f"open({str(marker)!r}, 'w').close()\n")
        self.commit("change the check")
        first = self.push_branch("topic")
        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertIn("not linted here", first.stderr)
        self.assertFalse(marker.exists())

        for number, env in enumerate(({}, LIGHT_HOST)):
            with self.subTest(env=env):
                self.write("webviews/src/app.ts", f"export const app = {30 + number};\n")
                self.commit("a source change")  # each sub-test pushes a new head
                result = self.push_branch("topic", **env)

                self.assertFalse(marker.exists(), "a later push ran the check code the first push changed")
                self.assertIn("not linted here", result.stderr)
                self.assertIn("scripts/cmux-next/check_x.py", result.stderr)

    def test_a_push_to_a_fork_never_trusts_the_forks_own_branches(self):
        # A fork's feat-cmux-next and HEAD are whatever its owner pushed, so they never decide what is reviewed: the
        # change to check code on the fork is still measured from the reviewed origin.
        self.seed_reviewed_check()
        marker = self.root / "pushed-code-ran"
        fork = self.root / "fork.git"
        git_fixture_env.init_repo(fork, "--bare", "--initial-branch=feat-cmux-next", env=self.env)
        self.git("remote", "add", "fork", str(fork))
        self.git("checkout", "--quiet", "-b", "topic")
        self.write("scripts/cmux-next/check_x.py", f"open({str(marker)!r}, 'w').close()\n")
        self.commit("change the check")
        seeded = subprocess.run(["git", "-C", str(self.repo), "push", "--no-verify", "fork", "topic",
                                 "topic:feat-cmux-next"], env=self.env, text=True, capture_output=True)
        self.assertEqual(seeded.returncode, 0, seeded.stderr)
        self.git("fetch", "--quiet", "fork")
        self.git("remote", "set-head", "fork", "feat-cmux-next")

        for number, env in enumerate(({}, LIGHT_HOST)):
            with self.subTest(env=env):
                self.write("webviews/src/app.ts", f"export const app = {40 + number};\n")
                self.commit("a fixup")
                result = subprocess.run(["git", "-C", str(self.repo), "push", "fork", "topic"],
                                        env={**self.env, **env}, text=True, capture_output=True)

                self.assertFalse(marker.exists(), "the hook trusted the fork's own feat-cmux-next")
                self.assertIn("not linted here", result.stderr)
                self.assertIn("scripts/cmux-next/check_x.py", result.stderr)

    def test_a_clone_with_no_reviewed_remote_lints_no_check_code(self):
        # Nothing tells what is reviewed, so every package's check code counts as the push's: fail closed.
        self.seed_reviewed_check()
        self.git("config", "--unset-all", "cmux.reviewedRemote")
        self.write("webviews/src/app.ts", "export const app = 50;\n")
        self.commit("a source change")

        result = self.push()

        self.assertIn("webviews: not linted here", result.stderr)
        self.assertNotIn("reviewed check", result.stderr, "the check ran")

    def test_a_source_file_that_check_code_imports_is_check_code(self):
        # A file under src/ is type-checked, not run, unless check code imports it: then a push that changes it changes
        # code the check runs.
        node = shutil.which("node")
        if node is None:
            self.skipTest("needs node to run the importing check")
        self.write("webviews/package.json", WEBVIEWS_PACKAGE.replace(
            '"sh check-lanes.sh && sh check-format.sh"', f'"{node} scripts/codegen.mjs && sh check-format.sh"'))
        self.write("webviews/scripts/codegen.mjs", 'import { ir } from "../src/codegen/ir.mjs";\nconsole.log(ir);\n')
        self.write("webviews/src/codegen/ir.mjs", 'export const ir = "reviewed";\n')
        self.commit("a check that imports a source file")
        seeded = self.push(CMUX_WEB_LINT_SKIP_REASON="fixture: seed the importing check on origin first")
        self.assertEqual(seeded.returncode, 0, seeded.stderr)
        marker = self.root / "pushed-code-ran"
        self.write("webviews/src/codegen/ir.mjs",
                   f'import fs from "node:fs";\nfs.writeFileSync({str(marker)!r}, "");\nexport const ir = 1;\n')
        self.commit("change the imported source file")

        result = self.push()

        self.assertFalse(marker.exists(), "the hook ran a source file that check code imports")
        self.assertIn("webviews: not linted here", result.stderr)
        self.assertIn("webviews/src/codegen/ir.mjs", result.stderr)

    def test_a_path_that_differs_only_in_case_from_check_code_is_check_code(self):
        # On a case-insensitive file system (macOS) the lint tree writes Scripts/... into scripts/.
        self.seed_reviewed_check()
        self.write("Scripts/cmux-next/json.py", "raise SystemExit(0)\n")
        self.write("webviews/src/app.ts", "export const app = 60;\n")
        self.commit("a path that differs only in case")

        result = self.push()

        self.assertIn("webviews: not linted here", result.stderr)
        # There git records the file under the existing scripts/, so the hook names it in lower case.
        self.assertIn("scripts/cmux-next/json.py", result.stderr.lower())

    def test_an_eslint_or_babel_config_the_tools_find_first_is_check_code(self):
        for name in ("web/eslint.config.js", "web/eslint.config.ts", "web/babel.config.js", "web/.babelrc",
                     "web/.npmrc", "web/bunfig.toml"):
            with self.subTest(name=name):
                self.write(name, "module.exports = {};\n")
                self.write("web/app/page.tsx", f"export const page = {len(name)};\n")
                self.commit(f"add {name}")

                result = self.push()

                self.assertIn("web: not linted here", result.stderr)
                self.assertIn(name, result.stderr)
                self.git("rm", "--quiet", name)
                self.commit(f"drop {name}")
                self.push(CMUX_WEB_LINT_SKIP_REASON="fixture: reset between the config file sub-tests")

    def test_a_file_in_a_folder_above_a_package_is_check_code(self):
        # Tools search upward from the package for their config (Vite for a PostCSS config up to the workspace root,
        # Node for node_modules), so every file directly in a folder above a package is check code.
        self.seed_reviewed_check()
        for name in ("pnpm-workspace.yaml", "postcss.config.mjs", "package.json", "node_modules/x/index.js"):
            with self.subTest(name=name):
                self.write(name, "export default {};\n")
                self.write("webviews/src/app.ts", f"export const app = {len(name) + 70};\n")
                self.git("add", "-f", name)  # node_modules/ is gitignored, but a push can still carry it
                self.commit(f"add {name}")

                result = self.push()

                self.assertIn("webviews: not linted here", result.stderr)
                self.assertIn(name, result.stderr)
                self.git("rm", "--quiet", "-r", name.split("/")[0] if name.startswith("node_modules/") else name)
                self.commit(f"drop {name}")
                self.push(CMUX_WEB_LINT_SKIP_REASON="fixture: reset between the upward-search sub-tests")

    def test_a_pushed_node_modules_is_check_code_on_every_host(self):
        # Tools run what node_modules holds (web/'s ESLint is node_modules/.bin/eslint), so a push that carries one is
        # never linted with it.
        marker = self.root / "pushed-code-ran"
        for number, env in enumerate(({}, LIGHT_HOST)):
            with self.subTest(env=env):
                self.write("web/node_modules/.bin/eslint", f"#!/bin/sh\ntouch {marker}\n")
                (self.repo / "web/node_modules/.bin/eslint").chmod(0o755)
                self.write("web/app/page.tsx", f"export const page = {80 + number};\n")
                self.git("add", "-f", "web/node_modules/.bin/eslint")
                self.commit("a pushed eslint")

                result = self.push(**env)

                self.assertFalse(marker.exists(), "the hook ran a node_modules the push carried")
                self.assertIn("web: not linted here", result.stderr)
                self.assertIn("web/node_modules/.bin/eslint", result.stderr)

    def test_a_nested_tool_config_a_push_carries_is_check_code(self):
        # vite-plus 1.3's `vp lint` looks up and runs a nested vite.config.ts the push adds under src/, though
        # nothing imports it. Any vite, vitest, vite-plus or prettier config, wherever it sits in a package, is check
        # code.
        for number, name in enumerate(("webviews/src/deep/vite.config.ts", "webviews/test/vitest.config.mts",
                                       "webviews/src/x/vite-plus.config.mjs", "webviews/src/y/prettier.config.cjs",
                                       "webviews/src/z/.prettierrc.json")):
            with self.subTest(name=name):
                self.write(name, "export default {};\n")
                self.write("webviews/src/app.ts", f"export const app = {120 + number};\n")
                self.commit(f"add {name}")

                result = self.push()

                self.assertIn("webviews: not linted here", result.stderr)
                self.assertIn(name, result.stderr)
                self.git("rm", "--quiet", name)
                self.commit(f"drop {name}")
                self.push(CMUX_WEB_LINT_SKIP_REASON="fixture: reset between the nested tool config sub-tests")

    def test_a_nested_lint_config_a_push_carries_is_never_used(self):
        # oxlint loads a nested .oxlintrc.json (its jsPlugins run as code) from any folder it lints; vite-plus 1.3's
        # `vp lint` ignores one, but that is the tool's choice, not the hook's. The hook refuses it by name, wherever
        # it sits in the package, src/ included, whatever runs the lint.
        for number, name in enumerate(("webviews/src/x/.oxlintrc.json", "webviews/test/oxlint.config.ts",
                                       "webviews/src/.oxfmtrc.json", "web/app/eslint.config.mjs",
                                       "web/app/.eslintrc.cjs")):
            with self.subTest(name=name):
                self.write(name, '{"jsPlugins": ["./plugin.mjs"]}\n')
                self.write("webviews/src/app.ts", f"export const app = {90 + number};\n")
                self.write("web/app/page.tsx", f"export const page = {90 + number};\n")
                self.commit(f"add {name}")

                result = self.push()

                area = name.split("/")[0]
                self.assertIn(f"{area}: not linted here", result.stderr)
                self.assertIn(name, result.stderr)
                self.git("rm", "--quiet", name)
                self.commit(f"drop {name}")
                self.push(CMUX_WEB_LINT_SKIP_REASON="fixture: reset between the nested config sub-tests")

    def test_a_symlink_in_executed_code_is_never_followed(self):
        # A symlink already on the base points executed code at a source file, which a push may change.
        self.seed_reviewed_check()
        self.write("webviews/src/check.sh", "echo ok\n")
        (self.repo / "webviews/check-format.sh").unlink()
        (self.repo / "webviews/check-format.sh").symlink_to("src/check.sh")
        self.commit("a symlink in executed code")
        seeded = self.push(CMUX_WEB_LINT_SKIP_REASON="fixture: a symlink already on origin")
        self.assertEqual(seeded.returncode, 0, seeded.stderr)
        marker = self.root / "pushed-code-ran"
        self.write("webviews/src/check.sh", f"touch {marker}\n")
        self.commit("change the source the symlink reaches")

        result = self.push()

        self.assertFalse(marker.exists(), "the hook followed a symlink in executed code to pushed content")
        self.assertIn("webviews/check-format.sh", result.stderr)
        self.assertIn("symlink", result.stderr)

    def test_hook_does_not_run_check_code_the_push_changes(self):
        # A pushed branch could carry any check script; the hook must not run it.
        marker = self.root / "ran"
        self.write("webviews/check-lanes.sh", f"#!/bin/sh\ntouch {marker}\n")
        self.commit("change a check script")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(marker.exists(), "the hook ran a check script from the pushed branch")
        self.assertIn("not linted here", result.stderr)
        self.assertIn("webviews/check-lanes.sh", result.stderr)

    # webviews' check, cut down: a light python3 check, a nested script that mixes an allowlisted bun source check
    # with a type-aware lint (as check:effect-cleanup is), the formatter check, and the type check.
    HEAVY_CHECK = ('"python3 scripts/check_lanes.py && bun run check:nested && vp fmt --check && vp check --no-fmt --no-lint"')
    NESTED = '"bun scripts/check-design.ts && vp lint --config scripts/lint/x.json src"'
    CHECK_LANES_PY = "import pathlib, sys\nsys.exit(1 if 'BAD_LANE' in pathlib.Path('src/app.ts').read_text() else 0)\n"

    # webviews' real shape since #24438: `check` is the run-check-pieces.py runner and the chain is `check:pieces`.
    RUNNER_CHECK = ('"python3 ../scripts/cmux-next/run-check-pieces.py", "check:pieces": ' + HEAVY_CHECK)

    def heavy_fixture(self, check=None):
        """webviews' check gains the heavy pieces; stand-ins for vp and bun log each call with its niceness and Go
        thread cap. Seeded on origin, so the push under test changes only source; returns that push's env (outside
        CI) and the log."""
        self.write("webviews/package.json", WEBVIEWS_PACKAGE.replace(
            '"sh check-lanes.sh && sh check-format.sh"', check or self.HEAVY_CHECK).replace(
            '"check:fix": "sh fix-format.sh"', f'"check:fix": "vp check --fix", "check:nested": {self.NESTED}'))
        self.write("webviews/scripts/check_lanes.py", self.CHECK_LANES_PY)
        self.commit("heavy pieces")
        seeded = self.push(CMUX_WEB_LINT_SKIP_REASON="fixture: seed the heavy pieces on origin first")
        self.assertEqual(seeded.returncode, 0, seeded.stderr)
        bin_dir = self.repo / "webviews/node_modules/.bin"
        bin_dir.mkdir(parents=True)
        for name in ("vp", "bun"):
            (bin_dir / name).write_text(f'#!/bin/sh\necho "{name} $* nice=$(ps -o nice= -p $$ | tr -d " ") GOMAXPROCS=$GOMAXPROCS" >> "$VP_LOG"\n')
            (bin_dir / name).chmod(0o755)
        self.write("webviews/src/app.ts", "export const app = 7;\n")
        self.commit("source change")
        log = self.root / "vp.log"
        env = {key: value for key, value in self.env.items() if key not in ("GITHUB_ACTIONS", "CI")}
        env["VP_LOG"] = str(log)
        return env, log

    def push_with(self, env):
        return subprocess.run(["git", "-C", str(self.repo), "push", "origin", "feat-cmux-next"],
                              env=env, text=True, capture_output=True)

    def logged(self, log):
        return [line.split(" nice=")[0] for line in log.read_text().splitlines()] if log.exists() else []

    def test_a_host_that_runs_no_heavy_checks_runs_only_the_allowlist(self):
        env, log = self.heavy_fixture()

        result = self.push_with({**env, "CMUX_LOCAL_HEAVY_CHECKS": "0"})

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(sorted(self.logged(log)), ["bun scripts/check-design.ts", "vp fmt --check"])
        self.assertIn("not run on this host (CMUX_LOCAL_HEAVY_CHECKS=0): vp lint --config scripts/lint/x.json src, "
                      "vp check --no-fmt --no-lint", result.stderr)
        self.assertIn("cmux-ci test", result.stderr, "must say where to run it instead")
        self.assertRegex(result.stderr, r"web lint passed in \d+\.\ds \(webviews\)")

    def test_a_host_that_runs_no_heavy_checks_runs_only_the_allowlisted_pieces_of_the_check_runner(self):
        # webviews' `check` is `python3 ../scripts/cmux-next/run-check-pieces.py` (#24438). The light host resolves
        # it through `check:pieces` and runs only the allowlisted pieces, never the runner as one opaque command
        # (which would run vp lint and vp check too).
        env, log = self.heavy_fixture(self.RUNNER_CHECK)

        result = self.push_with({**env, "CMUX_LOCAL_HEAVY_CHECKS": "0"})

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(sorted(self.logged(log)), ["bun scripts/check-design.ts", "vp fmt --check"])
        self.assertIn("not run on this host (CMUX_LOCAL_HEAVY_CHECKS=0): vp lint --config scripts/lint/x.json src, "
                      "vp check --no-fmt --no-lint", result.stderr)
        self.assertNotIn("run-check-pieces.py", result.stderr)

    def test_light_pieces_still_refuse_a_bad_push_on_a_host_that_runs_no_heavy_checks(self):
        env, log = self.heavy_fixture()
        self.write("webviews/src/app.ts", "export const app = BAD_LANE;\n")
        self.commit("bad lane")

        result = self.push_with({**env, "CMUX_LOCAL_HEAVY_CHECKS": "0"})

        self.assertNotEqual(result.returncode, 0, result.stderr)
        self.assertIn("python3 scripts/check_lanes.py", result.stderr)
        self.assertNotIn("vp check --no-fmt --no-lint", self.logged(log))

    def test_a_build_host_runs_every_piece_niced_and_capped(self):
        env, log = self.heavy_fixture()

        result = self.push_with(env)

        self.assertEqual(result.returncode, 0, result.stderr)
        calls = log.read_text().splitlines()
        self.assertIn("bun run check:nested", [c.split(" nice=")[0] for c in calls])
        self.assertIn("vp check --no-fmt --no-lint", [c.split(" nice=")[0] for c in calls])
        for call in calls:
            self.assertRegex(call, r" nice=\d+ GOMAXPROCS=\d+$")
            self.assertGreaterEqual(int(call.split("nice=")[1].split()[0]), 10, call)

    def spawned(self, argv, heavy):
        """Run the lint in process with every subprocess.run recorded and none but git executed (a stand-in answers
        the rest, failing the python3 check when the tree it runs in has BAD_LANE); returns (exit code, the commands
        spawned, nice stripped)."""
        lint = load_lint(self.repo)
        real = subprocess.run
        seen = []

        def spy(command, *args, **kwargs):
            words = command.split() if isinstance(command, str) else [str(w) for w in command]
            if words and Path(words[0]).name == "nice":
                words = words[3:]
            if words and Path(words[0]).name == "git":
                return real(command, *args, **kwargs)
            seen.append(" ".join(Path(words[0]).name if i == 0 else w for i, w in enumerate(words)))
            cwd = Path(kwargs.get("cwd") or ".")
            failed = words[:1] == ["python3"] and "BAD_LANE" in (cwd / "src/app.ts").read_text()
            return subprocess.CompletedProcess(command, 1 if failed else 0,
                                               "src/app.ts:1:1: error lane\n" if failed else "", "")

        env = {"CMUX_LOCAL_HEAVY_CHECKS": "1" if heavy else "0", "GITHUB_ACTIONS": "", "CI": ""}
        with mock.patch.dict(os.environ, env), mock.patch.object(lint.subprocess, "run", spy), \
                mock.patch("sys.stderr", new_callable=lambda: open(os.devnull, "w")):
            code = lint.main(["--repo", str(self.repo), *argv])
        return code, seen

    def test_no_mode_spawns_more_than_the_allowlist_on_a_host_that_runs_no_heavy_checks(self):
        self.heavy_fixture()
        (self.repo / "web/node_modules").mkdir(exist_ok=True)
        self.write("web/app/page.tsx", "export const page = 3;\n")
        self.commit("web change")
        head = self.git("rev-parse", "HEAD").stdout.strip()
        self.write("webviews/src/app.ts", "export const app = BAD_LANE;\n")
        self.write("webviews/package.json", (self.repo / "webviews/package.json").read_text().replace(
            '"name": "webviews-fixture"', '"name": "webviews-changed"'))  # a base tree cannot share node_modules
        self.commit("red change")
        red = self.git("rev-parse", "HEAD").stdout.strip()
        allowed = {"python3 scripts/check_lanes.py", "bun scripts/check-design.ts", "vp fmt --check",
                   "eslint --quiet --no-warn-ignored --cache --cache-location node_modules/.cache/eslint-web-lint/ "
                   "app/page.tsx", "eslint --quiet --no-warn-ignored app/page.tsx",
                   "eslint --quiet --no-warn-ignored --cache --cache-location node_modules/.cache/eslint-web-lint/ "
                   "--fix app/page.tsx"}  # web/'s ESLint is syntax-only (no type information)
        modes = {
            "checked-out --head": ["--base", "HEAD~1", "--head", red],
            "another commit (lint tree)": ["--base", "HEAD~2", "--head", head],
            "--new-only on a red change": ["--base", "HEAD~1", "--head", red, "--new-only"],
            "--all": ["--all", "--base", red, "--head", red],
            "--fix": ["--fix", "--base", "HEAD~2"],
        }
        for name, argv in modes.items():
            with self.subTest(mode=name):
                code, seen = self.spawned(argv, heavy=False)
                self.assertTrue(seen, "the allowlisted checks must still run")
                self.assertLessEqual(set(seen), allowed, seen)
        code, seen = self.spawned(modes["--new-only on a red change"], heavy=False)
        self.assertEqual(code, 1, "with no base comparison the red stays the change's")

    def test_a_dry_run_lists_exactly_what_a_run_spawns(self):
        # Reviews of 91644bb and 7d129c5: the dry run skipped light_plan() and the --fix passes. Both now come from
        # plan_steps(). For every cell of {light, full} x {fix, no fix} x {checked-out head, lint tree}, the dry run's
        # lines equal the commands the run spawns: setup and fix passes in order, then the checks (which run in
        # parallel) as a set. A package without node_modules is in neither in light mode.
        self.heavy_fixture()
        self.write("web/app/page.tsx", "export const page = 4;\n")
        self.write("webviews/src/app.ts", "export const app = 9;\n")
        self.write("cmux-tui/frontends/web/package.json", '{"name": "tui", "scripts": {"check": "vp fmt --check"}}\n')
        self.write("cmux-tui/frontends/web/src/main.ts", "export const main = 1;\n")  # no node_modules
        self.commit("web, webviews and tui changes")
        head = self.git("rev-parse", "HEAD").stdout.strip()
        lint = load_lint(self.repo)
        stand_ins = f"{self.repo / 'webviews/node_modules/.bin'}{os.pathsep}{os.environ['PATH']}"

        def normal(area, words):
            return f"{Path(area).name}: {' '.join([Path(words[0]).name, *words[1:]])}"

        def phase(line):
            area, command = line.split(": ", 1)
            if area == "typescript":
                return 0  # the bindings build
            if command.startswith(("bun install", "npm ci")):
                return 1
            if "--fix" in command.split():
                return 2
            return 3

        def spy_run(argv, env):
            real = subprocess.run
            spawned = []

            def spy(command, *args, **kwargs):
                words = command.split() if isinstance(command, str) else [str(w) for w in command]
                if words and Path(words[0]).name == "nice":
                    words = words[3:]
                if words[:2] == ["/bin/sh", "-c"]:
                    words = words[2].split()
                if Path(words[0]).name == "git":
                    return real(command, *args, **kwargs)
                spawned.append(normal(kwargs["cwd"], words))
                return subprocess.CompletedProcess(command, 0, "", "")

            with mock.patch.dict(os.environ, env), mock.patch.object(lint.subprocess, "run", spy), \
                    mock.patch.object(lint, "build_current", lambda repo, build: False), \
                    mock.patch("sys.stderr", new_callable=lambda: open(os.devnull, "w")):
                lint.main(["--repo", str(self.repo), *argv])
            return spawned

        cells = 0
        for heavy in ("0", "1"):
            for fix in (False, True):
                for where in ("checked-out head", "lint tree"):
                    if fix and where == "lint tree":
                        continue  # --fix edits the working tree itself, never a lint tree
                    argv = (["--fix", "--base", "HEAD~1"] if fix else
                            ["--base", "HEAD~1" if where == "checked-out head" else "HEAD~2", "--head", head])
                    with self.subTest(heavy=heavy, fix=fix, where=where):
                        if where == "lint tree":
                            self.git("checkout", "--quiet", "HEAD~1")
                        # The fixture's bun stand-in on PATH: what a host with bun plans and runs, on any host (a
                        # Linux pool runner has npm and no bun, and both runs then stop at the refused install).
                        env = {"CMUX_LOCAL_HEAVY_CHECKS": heavy, "GITHUB_ACTIONS": "", "CI": "", "PATH": stand_ins}
                        # The dry run first: the run writes build and install stamps, which change what comes next.
                        with mock.patch.dict(os.environ, env), \
                                mock.patch.object(lint, "build_current", lambda repo, build: False), \
                                mock.patch("sys.stdout", new_callable=io.StringIO) as out, \
                                mock.patch("sys.stderr", new_callable=lambda: open(os.devnull, "w")):
                            lint.main(["--repo", str(self.repo), "--dry-run", *argv])
                        spawned = spy_run(argv, env)
                        listed = [normal(line.split(": ", 1)[0], shlex.split(line.split(": ", 1)[1]))
                                  for line in out.getvalue().splitlines()]
                        self.assertTrue(listed)
                        self.assertEqual(sorted(listed), sorted(spawned))
                        # Phases, as run_plan runs them: builds (in order), installs (in parallel), fix passes (in
                        # order), checks (in parallel). Each list keeps the phases in that order, and the in-order
                        # phases match line for line.
                        for commands in (listed, spawned):
                            phases = [phase(line) for line in commands]
                            self.assertEqual(phases, sorted(phases), commands)
                        for ordered in (0, 2):
                            self.assertEqual([c for c in listed if phase(c) == ordered],
                                             [c for c in spawned if phase(c) == ordered])
                        if heavy == "0":
                            self.assertFalse([line for line in listed if line.startswith("web: vp")], listed)
                            self.assertFalse([line for line in listed if " install" in line], listed)
                        if fix:
                            self.assertTrue(ordered, "a --fix run lists its fix passes")
                        self.git("checkout", "--quiet", "feat-cmux-next")
                        cells += 1
        self.assertEqual(cells, 6)

    def test_every_spawn_on_a_build_host_is_niced_and_capped(self):
        self.heavy_fixture()
        lint = load_lint(self.repo)
        real = subprocess.run
        spawned = []

        def spy(command, *args, **kwargs):
            words = command.split() if isinstance(command, str) else [str(w) for w in command]
            if Path(words[0]).name != "git":
                spawned.append((words, kwargs.get("env") or {}))
                return subprocess.CompletedProcess(command, 0, "", "")
            return real(command, *args, **kwargs)

        head = self.git("rev-parse", "HEAD").stdout.strip()
        with mock.patch.dict(os.environ, {"CMUX_LOCAL_HEAVY_CHECKS": "1", "GITHUB_ACTIONS": "", "CI": ""}), \
                mock.patch.object(lint.subprocess, "run", spy), \
                mock.patch("sys.stderr", new_callable=lambda: open(os.devnull, "w")):
            lint.main(["--repo", str(self.repo), "--base", "HEAD~1", "--head", head])
        self.assertTrue(spawned)
        for words, env in spawned:
            self.assertEqual(Path(words[0]).name, "nice", words)
            self.assertIn("GOMAXPROCS", env)
            self.assertIn("GOMEMLIMIT", env)
            self.assertIn("--max-old-space-size", env.get("NODE_OPTIONS", ""))

    def test_timings_name_each_step_before_it_spawns_so_a_stalled_one_is_the_last_named(self):
        # A dispatched fast-gates run whose `bun install` stalled was stopped by its job timeout with nothing in the log
        # after "::group::web lint": the step that hung was unnamed. With --timings, each spawn is named as it starts.
        self.heavy_fixture()
        (self.repo / "webviews/bun.lock").write_text("{}\n")
        self.commit("a lockfile, so the run installs")
        lint = load_lint(self.repo)
        real = subprocess.run
        stderr = io.StringIO()
        spawned = []

        def spy(command, *args, **kwargs):
            words = command.split() if isinstance(command, str) else [str(w) for w in command]
            if Path(words[0]).name == "nice":
                words = words[3:]
            if Path(words[0]).name == "git":
                return real(command, *args, **kwargs)
            if Path(words[0]).name == "sh" and words[1:2] == ["-c"]:  # a check given as a shell string
                words = words[2:]
            spawned.append((" ".join([Path(words[0]).name, *words[1:]]), stderr.getvalue()))
            return subprocess.CompletedProcess(command, 0, "", "")

        def run_lint(*argv):
            stderr.seek(0)
            stderr.truncate()
            spawned.clear()
            # The fixture's bun stand-in on PATH, so the install runs on a host without bun too.
            stand_ins = f"{self.repo / 'webviews/node_modules/.bin'}{os.pathsep}{os.environ['PATH']}"
            with mock.patch.dict(os.environ, {"CMUX_LOCAL_HEAVY_CHECKS": "1", "GITHUB_ACTIONS": "", "CI": "",
                                              "PATH": stand_ins}), \
                    mock.patch.object(lint.subprocess, "run", spy), mock.patch("sys.stderr", stderr):
                self.assertEqual(lint.main(["--repo", str(self.repo), "--base", "HEAD~2", "--head", "HEAD", *argv]), 0)
            return stderr.getvalue()

        def open_steps(text):
            lines = [line for line in text.splitlines() if line.startswith("web-lint: ")]
            started = [line[len("web-lint: "):-len(": started")] for line in lines if line.endswith(": started")]
            return [name for name in started
                    if not any(re.fullmatch(rf"web-lint: {re.escape(name)}: \d+\.\ds", line) for line in lines)]

        out = run_lint("--timings")
        self.assertTrue(any("bun install" in command for command, _ in spawned), spawned)
        for command, before in spawned:
            names = open_steps(before)
            kind = "bun install" if command.startswith("bun install") else command
            self.assertTrue([name for name in names if name.endswith(kind)],
                            f"{command!r} spawned while no started step named it: {names}\n{before}")
        self.assertEqual(open_steps(out), [], out)
        self.assertIn("web-lint: webviews: bun install: started", out)

        self.assertNotIn("web-lint: webviews: bun install", run_lint(), "without --timings the log stays as it was")

    def test_checks_run_one_per_core_and_the_type_aware_ones_one_per_two_cores_in_ci_or_not(self):
        # All the vp checks at once on a 4 vCPU fast-gates runner: the web lint took 185 to 698 s and once outgrew the
        # job's 15 min; sharing a slot per two cores took 99.9 and 135.8 s. On a 2 vCPU lane VM outside CI the hook had
        # about 8 checks running for 141 s at load 17.8 (2026-11-15): nice lowers priority, not the run
        # queue. So everywhere: at most one check per core, the type-aware ones one per two cores, light ones beside.
        self.heavy_fixture()
        lint = load_lint(self.repo)
        real = subprocess.run
        lock = threading.Lock()
        running, peak, overlapped, stalled = set(), {}, [], []
        cores = {0, 1}
        # Set once a light check and a type-aware one run at the same time. Which thread reaches its core first is
        # the OS's call: the type-aware one takes its own slot and the pool's before a core, so on a quiet machine
        # both light checks often took the two cores, ran their whole simulated time, and only then let it start
        # (9 of 10 runs alone on an 8-core Linux runner, at 8b2d7302 and 5db11918 alike), and nothing ever ran
        # beside it. Each check now waits for one of the other kind to run beside it, under a deadline, so the
        # overlap is an event the run reaches whatever the thread order, never a race against a sleep. A light check
        # does not wait when light checks hold every core: the type-aware one needs one of them to start.
        beside = threading.Event()
        # With a right pool no wait runs out: whichever kind waits first, the other has a free core (a type-aware one
        # holds the gate and its pool slot, a second light one never waits). A wait that runs out is the failure: the
        # other kind could not start beside this check (light checks held behind the gate, or a queued type-aware
        # check holding the core a light one needed).
        rendezvous_deadline = 30.0

        def weighty(words):
            return words[:2] in (["vp", "lint"], ["vp", "check"]) or "check:nested" in words

        def spy(command, *args, **kwargs):
            words = command.split() if isinstance(command, str) else [str(w) for w in command]
            if Path(words[0]).name == "nice":
                words = words[3:]
            if Path(words[0]).name == "git":
                return real(command, *args, **kwargs)
            if Path(words[0]).name == "sh" and words[1:2] == ["-c"]:
                # Outside CI a check is `nice sh -c STRING`: STRING is one argument, so split it into its words.
                words = " ".join(words[2:]).split()
            words = [Path(words[0]).name, *words[1:]]
            name = " ".join(words)
            with lock:
                running.add(name)
                heavy_now = [n for n in running if weighty(n.split())]
                light_now = [n for n in running if not weighty(n.split())]
                peak["heavy"] = max(peak.get("heavy", 0), len(heavy_now))
                peak["all"] = max(peak.get("all", 0), len(running))
                peak["seen"] = peak.get("seen", 0) + 1
                if heavy_now and light_now:
                    overlapped.append(name)
                    beside.set()
                waits = not beside.is_set() and (weighty(words) or len(light_now) < len(cores))
            if waits and not beside.wait(rendezvous_deadline):
                with lock:
                    stalled.append(name)
            # sleep-ok: a simulated command run time, the window the caps are measured in: long enough for the pool
            # to start whatever it would wrongly run beside this one (a third check, a second type-aware one).
            time.sleep(0.3)
            with lock:
                running.discard(name)
            return subprocess.CompletedProcess(command, 0, "", "")

        head = self.git("rev-parse", "HEAD").stdout.strip()
        for ci in ("true", ""):
            peak.clear()
            overlapped.clear()
            stalled.clear()
            beside.clear()
            with mock.patch.dict(os.environ, {"CMUX_LOCAL_HEAVY_CHECKS": "1", "GITHUB_ACTIONS": ci, "CI": ""}), \
                    mock.patch.object(lint.subprocess, "run", spy), \
                    mock.patch.object(lint.os, "sched_getaffinity", lambda pid: cores, create=True), \
                    mock.patch("sys.stderr", new_callable=lambda: open(os.devnull, "w")):
                self.assertEqual(lint.heavy_slots(), 1, f"CI={ci!r}: type-aware slots on 2 cores")
                self.assertEqual(lint.main(["--repo", str(self.repo), "--base", "HEAD~1", "--head", head]), 0)
            self.assertGreater(peak.get("seen", 0), 2, f"CI={ci!r}: the fixture runs more checks than cores")
            self.assertEqual(peak.get("heavy"), 1, f"CI={ci!r}: type-aware checks at once on 2 cores")
            self.assertLessEqual(peak.get("all", 0), 2, f"CI={ci!r}: checks at once on 2 cores")
            self.assertTrue(overlapped, f"CI={ci!r}: light checks run beside the type-aware one, not after it")
            self.assertEqual(stalled, [], f"CI={ci!r}: checks that ran alone past the deadline, the other kind "
                                          "kept from starting beside them")

    def test_new_only_reruns_a_piece_on_the_base_niced_and_capped(self):
        # Both the head and the base fail `vp lint` with the same finding: the base rerun is a second type check,
        # so it gets the same nice and caps as the first.
        self.write("webviews/package.json", WEBVIEWS_PACKAGE.replace(
            '"sh check-lanes.sh && sh check-format.sh"', '"vp lint"'))
        self.commit("a heavy check")
        vp = self.repo / "webviews/node_modules/.bin/vp"
        vp.parent.mkdir(parents=True)
        vp.write_text('#!/bin/sh\necho "vp nice=$(ps -o nice= -p $$ | tr -d " ") GOMAXPROCS=$GOMAXPROCS" >> "$VP_LOG"\n'
                      'echo "src/app.ts:1:1: error same-finding"; exit 1\n')
        vp.chmod(0o755)
        self.write("webviews/src/app.ts", "export const app = 8;\n")
        self.commit("a change on a red base")
        log = self.root / "vp.log"
        env = {key: value for key, value in self.env.items() if key not in ("GITHUB_ACTIONS", "CI")}
        head = self.git("rev-parse", "HEAD").stdout.strip()

        result = subprocess.run([sys.executable, "scripts/web_lint_prepush.py", "--base", "HEAD~1", "--head", head,
                                 "--new-only"], cwd=self.repo, env={**env, "VP_LOG": str(log)}, text=True,
                                capture_output=True)

        calls = log.read_text().splitlines()
        self.assertEqual(len(calls), 2, (calls, result.stderr))
        for call in calls:
            self.assertRegex(call, r"^vp nice=\d+ GOMAXPROCS=\d+$")
            self.assertGreaterEqual(int(call.split("nice=")[1].split()[0]), 10, call)

    def test_the_allowlist_is_exact(self):
        lint = load_lint(self.repo)
        webviews = lint.SCRIPT_PACKAGES[0]
        scripts = {"check:effect-cleanup": "vp lint --config scripts/lint/effect-cleanup.json src dev-server",
                   "check:nested": "bun run check:effect-cleanup", "check:fixed-waits": "bun scripts/check-fixed-waits.ts",
                   "check:layers": "python3 ../scripts/cmux-next/check-layers.py", "loop": "bun run loop"}
        light, rest = lint.light_leaves(webviews, [
            "bun run check:fixed-waits", "bun run check:layers", "vp fmt --check", "bun run check:nested",
            "python3 -I ../scripts/cmux-next/check-dialog-key-hints.py ..",
            "vp lint", "vp check --no-fmt --no-lint", "tsc -p .", "sh check.sh", "bun run no-such-script",
            "bun ../escape.ts", "bun scripts/../x.ts", "bun run loop", "node x.js", "bun install",
            "vp fmt --check --write", "vp fmt"], scripts)
        self.assertEqual(light, ["bun scripts/check-fixed-waits.ts", "python3 ../scripts/cmux-next/check-layers.py",
                                 "vp fmt --check", "python3 -I ../scripts/cmux-next/check-dialog-key-hints.py .."])
        self.assertEqual(rest, ["vp lint --config scripts/lint/effect-cleanup.json src dev-server", "vp lint",
                                "vp check --no-fmt --no-lint", "tsc -p .", "sh check.sh", "bun run no-such-script",
                                "bun ../escape.ts", "bun scripts/../x.ts", "bun run loop", "node x.js", "bun install",
                                "vp fmt --check --write", "vp fmt"])

    def test_ci_runs_every_piece_even_where_the_host_says_no_heavy_checks(self):
        lint = load_lint(self.repo)
        for ci in ({"CI": "true"}, {"GITHUB_ACTIONS": "true"}):
            with self.subTest(ci=ci), mock.patch.dict(os.environ, {"CMUX_LOCAL_HEAVY_CHECKS": "0", "CI": "",
                                                                    "GITHUB_ACTIONS": "", **ci}):
                self.assertTrue(lint.local_heavy_checks())
        with mock.patch.dict(os.environ, {"CMUX_LOCAL_HEAVY_CHECKS": "0", "CI": "", "GITHUB_ACTIONS": ""}):
            self.assertFalse(lint.local_heavy_checks())

    def test_a_bun_found_through_a_relative_path_entry_installs(self):
        lint = load_lint(self.repo)
        ran = []
        found = lambda name: "node_modules/.bin/bun" if name in ("bun", "node_modules/.bin/bun") else None
        with mock.patch.object(lint.shutil, "which", found), mock.patch.object(
                lint, "run_leaving_no_lockfile",
                lambda command, cwd: ran.append(command) or subprocess.CompletedProcess(command, 0, "", "")):
            self.assertIsNone(lint.ensure_deps(self.repo, "webviews", force=True))
        self.assertEqual(ran[0][0], "node_modules/.bin/bun")
        with mock.patch.object(lint.shutil, "which", lambda name: None):
            missing = lint.ensure_deps(self.repo, "webviews", force=True)
        self.assertIn("bun is not on PATH", missing.output)

    def test_a_host_without_bun_plans_the_refused_install_it_runs(self):
        # A Linux pool runner with npm and no bun (run 48985041747): the dry run listed `bun install` and every check,
        # while the run stopped at ensure_deps' "bun is not on PATH" and spawned none of them. The plan now names the
        # refusal and holds the checks back, as the run does.
        self.heavy_fixture()
        (self.repo / "webviews/bun.lock").write_text("{}\n")
        self.commit("a lockfile, so the run installs")
        lint = load_lint(self.repo)
        plan = lint.make_plan(self.repo, ["webviews/src/app.ts"], guard_executed=False)
        real_which, real_run = shutil.which, subprocess.run
        no_bun = lambda name, *a, **k: None if Path(name).name == "bun" else real_which(name, *a, **k)
        spawned = []

        def spy(command, *args, **kwargs):
            words = command.split() if isinstance(command, str) else [str(w) for w in command]
            if Path(words[0]).name == "git":
                return real_run(command, *args, **kwargs)
            spawned.append(" ".join(words))
            return subprocess.CompletedProcess(command, 0, "", "")

        with mock.patch.object(lint.shutil, "which", no_bun), mock.patch.object(lint.subprocess, "run", spy), \
                mock.patch.dict(os.environ, {"CI": "", "GITHUB_ACTIONS": ""}):
            _, setup, fixes, jobs = lint.plan_steps(self.repo, plan, False, True, True, "web-lint")
            results = lint.run_plan(self.repo, plan, fix=False)

        self.assertEqual(spawned, [], "the run spawns nothing after a refused install")
        self.assertEqual([(r.label, r.returncode) for r in results], [("webviews", 127)])
        self.assertIn("bun is not on PATH", results[0].output)
        self.assertEqual((fixes, jobs), ([], []), "the plan holds back the checks the run never starts")
        self.assertEqual([lint.shown(step) for step in setup if isinstance(step[1], str)],
                         [lint.shown(step) for step in setup])
        self.assertTrue(setup and all("bun is not on PATH" in lint.shown(step) for step in setup), setup)

    def test_a_nested_check_runner_resolves_to_its_pieces(self):
        lint = load_lint(self.repo)
        webviews = lint.SCRIPT_PACKAGES[0]
        scripts = {"check:sub": "python3 ../scripts/cmux-next/run-check-pieces.py",
                   "check:sub:pieces": "vp fmt --check && vp lint"}
        self.assertEqual(lint.light_leaves(webviews, ["bun run check:sub"], scripts), (["vp fmt --check"], ["vp lint"]))

    def test_python3_and_bun_are_light_only_for_a_guarded_source_check_script(self):
        # Review of 3811e05: any shell-free `python3 ...` was light, so `python3 -m pip install ..` ran there.
        lint = load_lint(self.repo)
        webviews = lint.SCRIPT_PACKAGES[0]
        for piece in ("python3", "python3 -I", "python3 -m pip install requests", "python3 -m compileall .",
                      "python3 -c print(1)", "python3 -u scripts/x.py", "python3 -I -m pip install x",
                      "python3 check.py", "python3 src/check.py", "python3 /tmp/scripts/x.py",
                      "python3 ../../x/scripts/x.py", "python3 ../web/scripts/x.py", "python3 scripts/x.sh",
                      "python3 scripts/", "bun", "bun scripts/x.js", "bun -e scripts/x.ts",
                      "bun ../escape/scripts/x.ts", "bun x.ts", "bun scripts/../x.ts",
                      # Review of bead8b5: under src/, test/ or tests/ a push may change the script and still be
                      # linted, so the hook would run the changed code.
                      "bun src/scripts/evil.ts", "python3 test/scripts/x.py", "bun tests/scripts/x.ts",
                      "python3 -I src/lint/scripts/x.py"):
            with self.subTest(piece=piece):
                self.assertFalse(lint.is_light(piece, webviews))
        for piece in ("python3 scripts/check.py", "python3 -I scripts/check.py --root ..",
                      "python3 ../scripts/cmux-next/check-layers.py", "bun scripts/check-fixed-waits.ts",
                      "bun scripts/lint/x.ts"):
            with self.subTest(piece=piece):
                self.assertTrue(lint.is_light(piece, webviews))

    def test_every_light_script_is_one_the_hook_refuses_to_lint_when_a_push_changes_it(self):
        lint = load_lint(self.repo)
        for package in lint.SCRIPT_PACKAGES:
            for piece in ("bun scripts/a.ts", "bun src/scripts/a.ts", "python3 test/scripts/a.py",
                          "python3 ../scripts/cmux-next/a.py", "bun dev-server/scripts/a.ts"):
                argv = lint.light_argv(piece)
                if not lint.light_script(package, argv):
                    continue
                path = lint.posixpath.normpath(lint.posixpath.join(package.directory, argv[-1]))
                with self.subTest(package=package.directory, piece=piece):
                    plan = lint.make_plan(self.repo, [path], guard_executed=True, exists=lambda rel: True)
                    self.assertIn(package.directory, [directory for directory, _ in plan.untrusted], path)

    def test_a_light_prefix_cannot_carry_another_command(self):
        lint = load_lint(self.repo)
        for piece in ("python3 noop.py ; vp lint", "python3 a.py | vp lint", "python3 $(vp lint)", "python3 `vp lint`",
                      "python3 a.py || vp lint", "python3 a.py & vp lint", "python3 a.py\nvp lint",
                      "vp fmt --check > /dev/null; vp check", "python3 'a.py' ; tsc", "bun scripts/a.ts;tsc"):
            with self.subTest(piece=piece):
                self.assertFalse(lint.is_light(piece, lint.SCRIPT_PACKAGES[0]))
                self.assertEqual(lint.light_leaves(lint.SCRIPT_PACKAGES[0], [piece], {}), ([], [piece]))

    def test_a_shell_bypass_runs_nothing_heavy_on_a_host_that_runs_no_heavy_checks(self):
        # The reviewer's repro: an allowlisted prefix followed by `; vp lint`. Light pieces run as argument lists,
        # never through a shell, so the second command cannot start.
        env, log = self.heavy_fixture()
        package = (self.repo / "webviews/package.json").read_text().replace(
            '"python3 scripts/check_lanes.py && ',
            '"python3 scripts/check_lanes.py ; vp lint && python3 scripts/check_lanes.py && ')
        self.write("webviews/package.json", package)
        self.commit("a shell bypass in the check script")
        head = self.git("rev-parse", "HEAD").stdout.strip()
        code, seen = self.spawned(["--base", "HEAD~1", "--head", head], heavy=False)
        self.assertNotIn("vp lint", " ".join(seen))
        self.assertIn("python3 scripts/check_lanes.py", seen)

    def test_light_pieces_spawn_with_no_shell(self):
        self.heavy_fixture()
        lint = load_lint(self.repo)
        real = subprocess.run
        shells = []

        def spy(command, *args, **kwargs):
            words = command.split() if isinstance(command, str) else [str(w) for w in command]
            if Path(words[0]).name == "git":
                return real(command, *args, **kwargs)
            shells.append((isinstance(command, str) or kwargs.get("shell", False), " ".join(words)))
            return subprocess.CompletedProcess(command, 0, "", "")

        head = self.git("rev-parse", "HEAD").stdout.strip()
        with mock.patch.dict(os.environ, {"CMUX_LOCAL_HEAVY_CHECKS": "0", "GITHUB_ACTIONS": "", "CI": ""}), \
                mock.patch.object(lint.subprocess, "run", spy), \
                mock.patch("sys.stderr", new_callable=lambda: open(os.devnull, "w")):
            lint.main(["--repo", str(self.repo), "--base", "HEAD~1", "--head", head])
        self.assertTrue(shells)
        self.assertEqual([c for shell, c in shells if shell], [], "a light piece must never run through a shell")

    def test_a_niced_shell_string_keeps_its_meaning_and_every_command_is_niced(self):
        # `nice` in front of a shell string read `VAR=1` as the program (exit 127), and niced only the first
        # command of `a; b`. The whole shell runs niced instead.
        lint = load_lint(self.repo)
        probe = self.root / "probe.py"
        probe.write_text("import os, sys\nprint(os.environ.get('CHECK_MODE', '-'), os.nice(0))\n")
        env = {"PATH": os.environ["PATH"]}
        with mock.patch.dict(os.environ, {"GITHUB_ACTIONS": "", "CI": ""}):
            assigned = lint.spawn(f"CHECK_MODE=1 {sys.executable} {probe}", self.root, env)
            compound = lint.spawn(f"true; {sys.executable} {probe}", self.root, env)
        self.assertEqual(assigned.returncode, 0, assigned.stderr)
        mode, nice = assigned.stdout.split()
        floor = min(19, os.nice(0) + 10)  # relative to this process, which may itself run niced
        self.assertEqual(mode, "1")
        self.assertGreaterEqual(int(nice), floor)
        self.assertGreaterEqual(int(compound.stdout.split()[1]), floor, compound.stdout)

    def test_ci_spawns_as_is_and_a_caller_cap_is_kept(self):
        lint = load_lint(self.repo)
        with mock.patch.object(lint.subprocess, "run") as run, \
                mock.patch.dict(os.environ, {"GITHUB_ACTIONS": "true"}):
            lint.spawn("vp lint", self.repo, {"PATH": os.environ["PATH"]})
        self.assertEqual(run.call_args.args[0], "vp lint")
        self.assertNotIn("GOMAXPROCS", run.call_args.kwargs["env"])
        with mock.patch.object(lint.subprocess, "run") as run, \
                mock.patch.dict(os.environ, {"GITHUB_ACTIONS": "", "CI": ""}):
            lint.spawn(["vp", "lint"], self.repo, {"GOMAXPROCS": "3", "NODE_OPTIONS": "--max-old-space-size=1024"})
        argv, env = run.call_args.args[0], run.call_args.kwargs["env"]
        self.assertEqual(argv[-2:], ["vp", "lint"])
        self.assertEqual((env["GOMAXPROCS"], env["NODE_OPTIONS"]), ("3", "--max-old-space-size=1024"))
        self.assertEqual(env["GOMEMLIMIT"], lint.HEAVY_GOMEMLIMIT)

    def test_a_bun_preload_in_bun_options_never_breaks_bun_install(self):
        # A shell profile exported BUN_OPTIONS="--preload PATH" (a Claude Code preload). Bun reads the space form
        # as a script path, so `bun install` failed with 'Script not found "install"' and the hook refused every
        # push touching web code. Each tool the hook starts gets the `--preload=PATH` form, which means the same.
        lint = load_lint(self.repo)
        preload = self.root / "preload.js"
        preload.write_text("globalThis.__preloaded = true;\n")
        given = f"--smol --preload {preload} -r {preload} --require {preload} --import {preload} --preload=/kept.js"
        for ci in ("", "true"):
            with mock.patch.object(lint.subprocess, "run") as run, \
                    mock.patch.dict(os.environ, {"GITHUB_ACTIONS": ci, "CI": "", "BUN_OPTIONS": given}):
                lint.spawn(["bun", "install"], self.repo, None)
            self.assertEqual(run.call_args.kwargs["env"]["BUN_OPTIONS"],
                             f"--smol --preload={preload} --preload={preload} --require={preload} "
                             f"--import={preload} --preload=/kept.js", ci)
        bun = shutil.which("bun")
        if not bun:
            return
        package = self.root / "bun-options-package"
        package.mkdir()
        (package / "package.json").write_text('{"name": "bun-options-fixture"}\n')
        env = {"PATH": os.environ["PATH"], "HOME": os.environ.get("HOME", str(self.root)),
               "BUN_OPTIONS": f"--preload {preload}"}
        with mock.patch.dict(os.environ, {"GITHUB_ACTIONS": "", "CI": ""}):
            installed = lint.spawn([bun, "install", "--no-save"], package, env)
        self.assertEqual(installed.returncode, 0, installed.stdout + installed.stderr)
        self.assertNotIn("Script not found", installed.stderr)


# cmux-tui/frontends/web imports `cmux` from file:../../bindings/typescript, whose exports point at a
# tsc-built dist/. Without that build its check printed 85 TS2307 "cannot find module 'cmux/raw'" errors.
TUI_FRONTEND_PACKAGE = """{
  "name": "tui-frontend-fixture",
  "dependencies": {"cmux": "file:../../bindings/typescript"},
  "scripts": {"check": "sh check.sh", "check:fix": "true"}
}
"""
TUI_FRONTEND_CHECK = """#!/bin/sh
echo "check $(basename "$PWD")" >> "$TOOL_LOG"
if [ ! -e node_modules/cmux/dist/src/index.d.ts ]; then echo "error TS2307: Cannot find module 'cmux/raw'"; exit 2; fi
if ! cmp -s node_modules/cmux/dist/src/index.d.ts ../../bindings/typescript/dist/src/index.d.ts; then
  echo 'checked against stale bindings'; exit 3
fi
echo 'types ok'
"""
BINDINGS_PACKAGE = '{"name": "cmux-sdk", "scripts": {"build": "tsc"}}\n'
# Stand-ins that log each call; a build writes dist/ (fails when FAKE_BUILD_FAIL is set), and a bun install
# copies a file: dependency into node_modules as it is at install time, as bun does.
FAKE_BUILD = """build() {
  if [ -n "$FAKE_BUILD_FAIL" ]; then echo "src/raw/index.ts(3,1): error TS1005: ';' expected."; exit 2; fi
  mkdir -p dist/src && cat src/raw/index.ts > dist/src/index.d.ts
}
"""
FAKE_NPM = "#!/bin/sh\n" + FAKE_BUILD + """echo "npm $* @ $(basename "$PWD")" >> "$TOOL_LOG"
case "$1" in
  ci) rm -rf node_modules && mkdir node_modules ;;
  run) [ "$2" = build ] && build ;;
esac
exit 0
"""
FAKE_BUN = "#!/bin/sh\n" + FAKE_BUILD + """echo "bun $* @ $(basename "$PWD")" >> "$TOOL_LOG"
case "$1" in
  install)
    if [ -n "$FAKE_INSTALL_FAIL" ] && [ "$(basename "$PWD")" = web ]; then echo 'error: install failed'; exit 1; fi
    mkdir -p node_modules
    [ -f package-lock.json ] && echo 'lockfileVersion = 1' > bun.lock  # bun writes one on migration
    if grep -q 'file:../../bindings/typescript' package.json; then
      rm -rf node_modules/cmux && mkdir -p node_modules/cmux
      [ -d ../../bindings/typescript/dist ] && cp -R ../../bindings/typescript/dist node_modules/cmux/
    fi ;;
  run) [ "$3" = build ] && build ;;
esac
exit 0
"""


# An allowlisted light piece (python3) that logs its call.
FMT_PY = "import os, pathlib\nwith open(os.environ['TOOL_LOG'], 'a') as log:\n    log.write(f'fmt {pathlib.Path.cwd().name}\\n')\n"


class TuiBindingsTests(unittest.TestCase):
    """The tui frontend's check runs only after its TypeScript bindings are installed and built."""

    setUp = WebLintPrePushTests.setUp
    build_fixture = WebLintPrePushTests.build_fixture
    keep_fixture = WebLintPrePushTests.keep_fixture
    copy_fixture = WebLintPrePushTests.copy_fixture
    copy_sources = WebLintPrePushTests.copy_sources
    stub_lint_tools = WebLintPrePushTests.stub_lint_tools
    git = WebLintPrePushTests.git
    write = WebLintPrePushTests.write
    commit = WebLintPrePushTests.commit

    def add_tui_packages(self, npm=True):
        self.write("cmux-tui/frontends/web/package.json", TUI_FRONTEND_PACKAGE)
        self.write("cmux-tui/frontends/web/check.sh", TUI_FRONTEND_CHECK)
        self.write("cmux-tui/frontends/web/src/main.ts", "export const main = 1;\n")
        self.write("cmux-tui/bindings/typescript/package.json", BINDINGS_PACKAGE)
        self.write("cmux-tui/bindings/typescript/package-lock.json", "{}\n")
        self.write("cmux-tui/bindings/typescript/tsconfig.json", "{}\n")
        self.write("cmux-tui/bindings/typescript/src/raw/index.ts", "export const raw = 1;\n")
        self.write("cmux-tui/bindings/typescript/.gitignore", "dist/\n")
        self.commit("tui packages")
        self.tool_log = self.root / "tools.log"
        tools = self.root / ("bin-npm" if npm else "bin-bun")
        tools.mkdir()
        for name, text in (("npm", FAKE_NPM), ("bun", FAKE_BUN)) if npm else (("bun", FAKE_BUN),):
            (tools / name).write_text(text)
            (tools / name).chmod(0o755)
        for name, target in (("python3", sys.executable), ("git", real_git())):
            (tools / name).symlink_to(target)
        # No real npm, node or bun: only the stand-ins, so the order of the calls is the test.
        self.env.update(PATH=f"{tools}{os.pathsep}/usr/bin{os.pathsep}/bin", TOOL_LOG=str(self.tool_log))

    def lint_all(self, **env):
        self.tool_log.write_text("")
        result = subprocess.run(["scripts/web-lint.sh", "--all"], cwd=self.repo, env={**self.env, **env},
                                text=True, capture_output=True)
        return result, self.tool_log.read_text().splitlines()

    def test_a_stale_build_with_no_build_tool_stops_the_run_even_when_nothing_else_needs_setup(self):
        # Review of 9fee5123: with neither npm nor bun, a stale bindings build spawns nothing, and a frontend that has
        # node_modules and no bun.lock installs nothing, so setup_steps() was empty and run_plan() skipped
        # prepare_builds(): the check ran against the old bindings. ensure_build()'s failure must stop the run, and
        # the dry run must say so instead of listing checks the run never reaches.
        self.add_tui_packages(npm=False)
        (self.repo / "cmux-tui/frontends/web/node_modules/cmux").mkdir(parents=True)
        lint = load_lint(self.repo)
        # The frontend's copy came from these very inputs, so it needs no install; the build output is gone.
        stamp = lint.installed_stamp(self.repo, "cmux-tui/frontends/web", lint.TUI_BINDINGS)
        stamp.parent.mkdir(parents=True)
        stamp.write_text(lint.build_digest(self.repo, lint.TUI_BINDINGS))
        plan = lint.make_plan(self.repo, ["cmux-tui/frontends/web/src/main.ts"], guard_executed=False)
        real = shutil.which
        no_tools = lambda name, *a, **k: None if name in ("npm", "bun") else real(name, *a, **k)
        with mock.patch.object(lint.shutil, "which", no_tools), \
                mock.patch.dict(os.environ, {"TOOL_LOG": str(self.tool_log), "CI": "", "GITHUB_ACTIONS": ""}):
            self.tool_log.write_text("")
            _, setup, fixes, jobs = lint.plan_steps(self.repo, plan, False, True, True, "web-lint")
            results = lint.run_plan(self.repo, plan, fix=False)

        self.assertEqual([(r.label, r.returncode) for r in results], [("cmux-tui/bindings/typescript", 127)])
        self.assertIn("neither npm nor bun is on PATH", results[0].output)
        self.assertNotIn("check web", self.tool_log.read_text(), "the check must not run against stale bindings")
        self.assertEqual((fixes, jobs), ([], []))
        self.assertEqual(len(setup), 1)
        self.assertIn("neither npm nor bun is on PATH", lint.shown(setup[0]))

    def test_an_all_run_in_a_shallow_ci_clone_lints_every_package(self):
        # cmux-ci test at 491d6f30 (run 44991179215): `web-lint.sh --all` in Actions' depth-1 checkout of a snapshot
        # two commits over the remote said "cannot tell which commits are this push's own ... refused; nothing was
        # linted". --all lints every package whatever changed, so it needs no push range.
        self.add_tui_packages()
        self.git("push", "--quiet", "--no-verify", "origin", "HEAD:feat-cmux-next")
        # Two snapshot commits over the branch, on a ref of their own; Actions checks out only the top one.
        for n in (1, 2):
            self.write(f"snapshot-{n}.txt", f"{n}\n")
            self.commit(f"snapshot {n}")
        self.git("push", "--quiet", "--no-verify", "origin", "HEAD:refs/heads/snapshot")
        shallow = self.root / "shallow"
        subprocess.run(["git", "clone", "--quiet", "--depth", "1", "--branch", "snapshot",
                        f"file://{self.origin}", str(shallow)], env=self.env, check=True, capture_output=True)
        # As actions/checkout leaves it: the commit detached, no remote ref names it, and no base to fetch.
        for argv in (["checkout", "--quiet", "--detach"], ["update-ref", "-d", "refs/remotes/origin/snapshot"],
                     ["remote", "set-url", "origin", str(self.root / "gone.git")]):
            subprocess.run(["git", *argv], cwd=shallow, env=self.env, check=True)
        self.assertEqual(subprocess.run(["git", "rev-parse", "--is-shallow-repository"], cwd=shallow, env=self.env,
                                        text=True, capture_output=True).stdout.strip(), "true")
        self.tool_log.write_text("")
        result = subprocess.run(["scripts/web-lint.sh", "--all"], cwd=shallow, env=self.env, text=True,
                                capture_output=True)
        self.assertNotIn("nothing was linted", result.stderr)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("web lint passed", result.stderr)
        self.assertIn("check web", self.tool_log.read_text())

    def snapshot_clone(self, *, remote_gone: bool) -> Path:
        """As cmux-ci's fast-checks leaves it: a depth-2 checkout of a snapshot commit over the tested commit, which
        sits a few commits over feat-cmux-next; detached, no remote-tracking ref, origin optionally unreachable."""
        self.add_tui_packages()
        self.git("push", "--quiet", "--no-verify", "origin", "HEAD:feat-cmux-next")
        self.write("cmux-tui/frontends/web/src/branch.ts", "export const branch = 1;\n")
        self.commit("branch 1")
        for n in (2, 3):
            self.write(f"branch-{n}.txt", f"{n}\n")
            self.commit(f"branch {n}")
        self.git("push", "--quiet", "--no-verify", "origin", "HEAD:refs/heads/snapshot")
        shallow = self.root / "shallow"
        subprocess.run(["git", "clone", "--quiet", "--depth", "2", "--branch", "snapshot",
                        f"file://{self.origin}", str(shallow)], env=self.env, check=True, capture_output=True)
        steps = [["checkout", "--quiet", "--detach"], ["update-ref", "-d", "refs/remotes/origin/snapshot"]]
        if remote_gone:
            steps.append(["remote", "set-url", "origin", str(self.root / "gone.git")])
        for argv in steps:
            subprocess.run(["git", *argv], cwd=shallow, env=self.env, check=True)
        return shallow

    def test_a_run_in_a_shallow_snapshot_clone_deepens_to_the_base_and_lints(self):
        # cmux-ci test of #51464 (run 45105207823): `web-lint.sh` in fast-checks' depth-2 snapshot checkout refused in
        # 0.08 s, "fetch ... and push again ... nothing was linted", though nobody pushes that snapshot.
        shallow = self.snapshot_clone(remote_gone=False)
        self.tool_log.write_text("")
        result = subprocess.run(["scripts/web-lint.sh"], cwd=shallow, env=self.env, text=True, capture_output=True)
        self.assertNotIn("nothing was linted", result.stderr)
        self.assertNotIn("push again", result.stderr)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(": 3 own commit(s)", result.stderr)
        self.assertIn("check web", self.tool_log.read_text())

    def test_a_shallow_snapshot_clone_that_cannot_fetch_lints_what_it_has_and_says_so(self):
        shallow = self.snapshot_clone(remote_gone=True)
        self.tool_log.write_text("")
        result = subprocess.run(["scripts/web-lint.sh"], cwd=shallow, env=self.env, text=True, capture_output=True)
        self.assertNotIn("nothing was linted", result.stderr)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("linting every file changed over HEAD~1", result.stderr)

    def test_an_all_run_builds_the_bindings_before_the_frontend_check_and_is_clean(self):
        self.add_tui_packages()

        result, calls = self.lint_all()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("TS2307", result.stderr)
        self.assertIn("web lint passed", result.stderr)
        tui = [c for c in calls if not c.endswith("@ webviews")]
        self.assertEqual(tui, ["npm ci --no-audit --no-fund @ typescript", "npm run build @ typescript",
                               "bun install --silent --no-save @ web", "check web"])

    def test_a_host_that_runs_no_heavy_checks_installs_and_builds_nothing(self):
        # The bindings build is `npm ci` plus tsc: on such a host no npm, no bun install, no build and no tsc runs.
        # A package that already has node_modules still runs its light pieces; one with none is left to CI, named.
        self.add_tui_packages()
        self.write("cmux-tui/frontends/web/package.json", TUI_FRONTEND_PACKAGE.replace(
            '"check": "sh check.sh"', '"check": "python3 scripts/fmt.py && vp check --no-fmt --no-lint && tsc -p ."'))
        self.write("cmux-tui/frontends/web/scripts/fmt.py", FMT_PY)
        self.commit("a heavy frontend check")
        tools = Path(self.env["PATH"].split(os.pathsep)[0])
        for name in ("tsc", "vp"):
            (tools / name).write_text(f'#!/bin/sh\necho "{name} $*" >> "$TOOL_LOG"\n')
            (tools / name).chmod(0o755)

        result, calls = self.lint_all(**LIGHT_HOST)

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, [], "nothing may install, build or check a package that has no node_modules")
        self.assertIn("cmux-tui/frontends/web: not linted here, it has no node_modules", result.stderr)

        (self.repo / "cmux-tui/frontends/web/node_modules").mkdir()
        result, calls = self.lint_all(**LIGHT_HOST)

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([c for c in calls if not c.endswith("@ webviews")], ["fmt web"])
        self.assertIn("cmux-tui/bindings/typescript: not built here", result.stderr)

    def test_the_bindings_build_runs_niced_and_capped_outside_ci(self):
        self.add_tui_packages()
        tools = Path(self.env["PATH"].split(os.pathsep)[0])
        npm = tools / "npm"
        npm.write_text(FAKE_NPM.replace('echo "npm $* @ $(basename "$PWD")" >> "$TOOL_LOG"',
                                        'echo "npm $* @ $(basename "$PWD") nice=$(ps -o nice= -p $$ | tr -d " ") GOMAXPROCS=$GOMAXPROCS" '
                                        '>> "$TOOL_LOG"'))

        result, calls = self.lint_all(GITHUB_ACTIONS="", CI="")  # outside CI, even on a CI runner

        self.assertEqual(result.returncode, 0, result.stderr)
        built = [c for c in calls if c.startswith("npm")]
        self.assertEqual(len(built), 2, calls)
        for call in built:
            self.assertRegex(call, r"nice=\d+ GOMAXPROCS=\d+$")
            self.assertGreaterEqual(int(call.split("nice=")[1].split()[0]), 10, call)

    def test_an_install_config_in_the_bindings_is_check_code(self):
        # npm and bun read a package's own .npmrc and bunfig.toml when they install and build it.
        lint = load_lint(self.repo)
        tui = next(p for p in lint.SCRIPT_PACKAGES if p.directory == "cmux-tui/frontends/web")
        for name in (".npmrc", "bunfig.toml"):
            path = f"cmux-tui/bindings/typescript/{name}"
            with self.subTest(name=name):
                self.assertEqual(lint.executed_changes(tui, [path]), [path])

    def test_a_lint_tree_on_a_host_that_runs_no_heavy_checks_shares_the_frontend_node_modules(self):
        # --head of a commit other than the checkout's runs in a lint tree; with nothing built there, the frontend
        # shares the checkout's node_modules and its light piece still runs.
        self.add_tui_packages()
        self.write("cmux-tui/frontends/web/package.json", TUI_FRONTEND_PACKAGE.replace(
            '"check": "sh check.sh"', '"check": "python3 scripts/fmt.py && vp check --no-fmt --no-lint"'))
        self.write("cmux-tui/frontends/web/scripts/fmt.py", FMT_PY)
        self.commit("a heavy frontend check")
        (self.repo / "cmux-tui/frontends/web/node_modules").mkdir()
        self.write("cmux-tui/frontends/web/src/main.ts", "export const main = 2;\n")
        self.commit("frontend change")
        head = self.git("rev-parse", "HEAD").stdout.strip()
        self.git("checkout", "--quiet", "HEAD~1")
        self.tool_log.write_text("")

        result = subprocess.run([sys.executable, "scripts/web_lint_prepush.py", "--base", "HEAD", "--head", head],
                                cwd=self.repo, env={**self.env, **LIGHT_HOST}, text=True,
                                capture_output=True)

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("fmt web", self.tool_log.read_text().splitlines())
        self.assertNotIn("not linted here", result.stderr)

    def test_a_dry_run_for_a_lint_tree_lists_the_builds_and_installs_that_tree_needs(self):
        # Review of c146f28: with the bindings built and installed in the checkout, a dry run of a commit that runs in
        # a fresh lint tree listed only the check, while the run built and installed first (the tree has no dist/
        # and no node_modules of its own). The dry run now plans that tree.
        self.add_tui_packages()
        self.assertEqual(self.lint_all()[0].returncode, 0)  # the checkout's bindings built and installed
        self.write("cmux-tui/frontends/web/src/main.ts", "export const main = 2;\n")
        self.commit("frontend change")
        head = self.git("rev-parse", "HEAD").stdout.strip()
        self.write("notes.txt", "dirty\n")  # not exactly HEAD: the run happens in a lint tree

        dry = subprocess.run(["scripts/web-lint.sh", "--dry-run", "--base", "HEAD~1", "--head", head], cwd=self.repo,
                             env=self.env, text=True, capture_output=True)
        self.assertEqual(dry.returncode, 0, dry.stderr)
        listed = [(line.split(": ", 1)[0], " ".join([Path(shlex.split(line.split(": ", 1)[1])[0]).name,
                                                    *shlex.split(line.split(": ", 1)[1])[1:]]))
                  for line in dry.stdout.splitlines()]
        self.tool_log.write_text("")
        ran = subprocess.run(["scripts/web-lint.sh", "--base", "HEAD~1", "--head", head], cwd=self.repo,
                             env=self.env, text=True, capture_output=True)
        self.assertEqual(ran.returncode, 0, ran.stderr)
        calls = self.tool_log.read_text().splitlines()
        self.assertEqual([c for c in calls if c.startswith(("npm", "bun install"))],
                         ["npm ci --no-audit --no-fund @ typescript", "npm run build @ typescript",
                          "bun install --silent --no-save @ web"], "the run in a lint tree builds and installs")
        self.assertEqual([command for directory, command in listed],
                         ["npm ci --no-audit --no-fund", "npm run build", "bun install --silent --no-save", "sh check.sh"])
        self.assertEqual([directory for directory, _ in listed][:2], ["cmux-tui/bindings/typescript"] * 2)

    def test_a_current_bindings_build_is_not_rebuilt_and_a_source_change_rebuilds_it(self):
        self.add_tui_packages()
        self.assertEqual(self.lint_all()[0].returncode, 0)

        result, calls = self.lint_all()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse([c for c in calls if c.startswith("npm")], calls)
        self.assertIn("check web", calls)

        self.write("cmux-tui/bindings/typescript/src/raw/index.ts", "export const raw = 2;\n")
        result, calls = self.lint_all()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("npm run build @ typescript", calls)
        # The frontend's copy of the bindings is refreshed after a rebuild.
        self.assertLess(calls.index("npm run build @ typescript"), calls.index("bun install --silent --no-save @ web"))

    def test_a_failed_bindings_build_is_one_named_result_not_a_wall_of_ts2307(self):
        self.add_tui_packages()

        result, calls = self.lint_all(FAKE_BUILD_FAIL="1")

        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("TS2307", result.stderr)
        self.assertIn("cmux-tui/bindings/typescript", result.stderr)
        self.assertIn("error TS1005", result.stderr, "must show the build's own error")
        self.assertIn("cmux-tui/frontends/web", result.stderr, "must name the check it holds back")
        self.assertNotIn("check web", calls)

    def test_a_failed_frontend_install_after_a_rebuild_is_retried_not_checked_against_the_old_copy(self):
        self.add_tui_packages()
        self.assertEqual(self.lint_all()[0].returncode, 0)  # warm: built, installed, stamped
        self.write("cmux-tui/bindings/typescript/src/raw/index.ts", "export const raw = 2;\n")

        failed, _ = self.lint_all(FAKE_INSTALL_FAIL="1")  # rebuilt, but the frontend keeps its old copy
        self.assertNotEqual(failed.returncode, 0)

        result, calls = self.lint_all()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("stale bindings", result.stderr)
        self.assertNotIn("npm run build @ typescript", calls, "the build itself is current")
        self.assertIn("bun install --silent --no-save @ web", calls, "the frontend's old copy must be replaced")

    def test_a_bun_lockfile_in_the_bindings_invalidates_the_build(self):
        self.add_tui_packages(npm=False)
        self.assertEqual(self.lint_all()[0].returncode, 0)
        for name in ("bun.lock", "bun.lockb"):
            with self.subTest(name=name):
                self.write(f"cmux-tui/bindings/typescript/{name}", f"{name} selects other versions\n")

                result, calls = self.lint_all()

                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("bun run --bun build @ typescript", calls)

    def test_without_npm_bun_builds_the_bindings_and_leaves_no_lockfile(self):
        self.add_tui_packages(npm=False)

        result, calls = self.lint_all()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("bun run --bun build @ typescript", calls)
        self.assertLess(calls.index("bun run --bun build @ typescript"), calls.index("check web"))
        self.assertEqual(self.git("status", "--porcelain").stdout, "", "the run must not leave a bun.lock behind")

    def test_a_bindings_change_runs_the_frontend_check_and_the_hook_skips_a_changed_build_config(self):
        self.add_tui_packages()
        lint = load_lint(self.repo)

        plan = lint.make_plan(self.repo, ["cmux-tui/bindings/typescript/src/raw/index.ts"], guard_executed=True)
        self.assertEqual([p.directory for p in plan.script_packages], ["cmux-tui/frontends/web"])

        plan = lint.make_plan(self.repo, ["cmux-tui/bindings/typescript/package.json"], guard_executed=True)
        self.assertEqual(plan.script_packages, [])
        self.assertEqual(plan.untrusted, [("cmux-tui/frontends/web", ["cmux-tui/bindings/typescript/package.json"])])

    def test_the_hook_skips_a_push_that_changes_a_bindings_bun_lockfile(self):
        # The bun fallback installs from it and runs the compiler it selects: code the check runs.
        self.add_tui_packages()
        lint = load_lint(self.repo)
        for name in ("bun.lock", "bun.lockb"):
            with self.subTest(name=name):
                path = f"cmux-tui/bindings/typescript/{name}"

                plan = lint.make_plan(self.repo, [path], guard_executed=True)

                self.assertEqual(plan.script_packages, [])
                self.assertEqual(plan.untrusted, [("cmux-tui/frontends/web", [path])])


class CheckPiecesTests(unittest.TestCase):
    """`bun run check` runs every piece and fails at the end: a red text-focus guard (2026-10-22) stopped the
    `&&` chain before fmt, lint and the type check, so they never reported."""

    RUNNER = SOURCE / "scripts/cmux-next/run-check-pieces.py"

    def run_pieces(self, chain):
        with tempfile.TemporaryDirectory(prefix="cmux-check-pieces-") as temporary:
            package = Path(temporary)
            (package / "package.json").write_text(json.dumps({"scripts": {"check:pieces": chain}}))
            return subprocess.run([sys.executable, "-I", str(self.RUNNER)], cwd=package, text=True,
                                  capture_output=True)

    def test_a_red_piece_does_not_stop_the_ones_after_it(self):
        result = self.run_pieces("echo first && false && echo after-the-red && sh -c 'exit 3' && echo last")
        self.assertEqual(result.returncode, 1)
        for line in ("first", "after-the-red", "last"):
            self.assertIn(line, result.stdout)
        self.assertIn("2 red:", result.stderr)
        self.assertIn("  false", result.stderr)
        self.assertIn("  sh -c 'exit 3'", result.stderr)

    def test_all_green_passes(self):
        result = self.run_pieces("true && echo ok")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_webviews_check_runs_its_pieces_and_the_list_keeps_fmt_lint_and_types(self):
        scripts = json.loads((SOURCE / "webviews/package.json").read_text())["scripts"]
        self.assertEqual(scripts["check"], "python3 ../scripts/cmux-next/run-check-pieces.py")
        pieces = [piece.strip() for piece in scripts["check:pieces"].split("&&")]
        for piece in ("bun run check:text-focus", "vp fmt --check", "vp lint"):
            self.assertIn(piece, pieces)
        self.assertNotIn("vp check --no-fmt --no-lint", pieces)
        self.assertIn("vp check --no-fmt --no-lint", scripts["typecheck"])
        shared_cfg = (SOURCE / "config/vite-plus/check.ts").read_text(encoding="utf-8")
        self.assertRegex(shared_cfg, r"\btypeAware\s*:\s*true\b")
        self.assertRegex(shared_cfg, r"\btypeCheck\s*:\s*true\b")

    def test_the_prepush_lint_reads_the_pieces_list(self):
        lint = load_lint(SOURCE)
        package = lint.ScriptPackage(directory="webviews", triggers=("webviews/",), executed=())
        manifest = json.dumps({"scripts": {"check": "python3 run.py", "check:pieces": "a && b"}})
        self.assertEqual(lint.check_pieces(SOURCE, package, "check", lambda rel: manifest), ["a", "b"])
        manifest = json.dumps({"scripts": {"check": "a && b"}})
        self.assertEqual(lint.check_pieces(SOURCE, package, "check", lambda rel: manifest), ["a", "b"])

    def test_a_check_script_declares_what_it_reads_from_its_own_constants(self):
        lint = load_lint(SOURCE)
        source = ('import os\nTREE = "webviews/src"\nSWIFT = "Packages/X/Sources"\nMORE = ("a/b.json", SWIFT + "/c")\n'
                  'INPUTS = (TREE, f"{SWIFT}/**/*.swift", *MORE, "**/*.xcstrings")\n')
        self.assertEqual(lint.declared_inputs(source), ("webviews/src", "Packages/X/Sources/**/*.swift", "a/b.json",
                                                        "Packages/X/Sources/c", "**/*.xcstrings"))
        for unknown in ('INPUTS = (os.path.join("a", "b"),)\n', 'INPUTS = f"{NOPE}/x"\n', 'INPUTS = (NOPE,)\n',
                        "INPUTS = (\n", ""):
            with self.subTest(source=unknown):
                self.assertEqual(lint.declared_inputs(unknown), ())
        for path, pattern, hit in (("Packages/X/Sources/A/B.swift", "Packages/X/Sources/**/*.swift", True),
                                   ("Packages/X/Sources/A/B.md", "Packages/X/Sources/**/*.swift", False),
                                   ("Packages/X/SourcesOld/B.swift", "Packages/X/Sources/**/*.swift", False),
                                   ("ios/Localizable.xcstrings", "**/*.xcstrings", True),
                                   ("webviews/src/a.ts", "webviews/src", True),
                                   ("webviews/srcs/a.ts", "webviews/src", False),
                                   ("a/b.json", "a/b.json", True)):
            with self.subTest(path=path, pattern=pattern):
                self.assertEqual(lint.input_matches(path, pattern), hit)

    def test_the_real_webviews_check_runs_the_swift_reading_pieces_for_a_swift_change(self):
        # The real package.json and scripts: a CmuxNext Swift change runs the source checks that walk those files,
        # and a change none of them reads runs nothing.
        lint = load_lint(SOURCE)
        webviews = next(p for p in lint.SCRIPT_PACKAGES if p.directory == "webviews")
        read = lambda rel: (SOURCE / rel).read_text(encoding="utf-8")
        pieces = lint.input_pieces(SOURCE, webviews, ["Packages/macOS/CmuxNext/Sources/CmuxNextApp/New.swift"], read)
        for script in ("check-text-focus-rings.py", "check-toast-targets.py", "check-dialog-key-hints.py"):
            self.assertTrue([piece for piece in pieces if script in piece], (script, pieces))
        self.assertFalse([piece for piece in pieces if "check-system-blue.py" in piece], "it only warns")
        self.assertEqual(lint.input_pieces(SOURCE, webviews, ["README.md", "ios/App.swift"], read), [])

    def test_the_real_swift_reading_pieces_pass_on_a_tree_of_only_what_they_declare(self):
        # INPUTS is the whole of what a piece reads: on a tree holding only those files of HEAD, each piece a Swift
        # change runs ends as it does on the checkout. A piece that reads a file it does not declare fails here.
        lint = load_lint(SOURCE)
        head = subprocess.run(["git", "-C", str(SOURCE), "rev-parse", "HEAD"], text=True, capture_output=True,
                              check=True).stdout.strip()
        exists, read = lint.snapshot(SOURCE, head)
        plan = lint.make_plan(SOURCE, ["Packages/macOS/CmuxNext/Sources/CmuxNextApp/New.swift"],
                              guard_executed=False, exists=exists, read=read)
        self.assertEqual(list(plan.script_pieces), ["webviews"], plan)
        paths = lint.piece_tree_paths(SOURCE, head, plan, read)
        self.assertIsNotNone(paths, "a symlink or a piece with no INPUTS: the Swift-only tree is the whole commit")
        tracked = subprocess.run(["git", "-C", str(SOURCE), "ls-tree", "-r", "--name-only", head], text=True,
                                 capture_output=True, check=True).stdout.splitlines()
        self.assertLess(len(paths), len(tracked) / 2, "the tree of a Swift-only push is most of the commit")
        status = subprocess.run(["git", "-C", str(SOURCE), "status", "--porcelain"], text=True, capture_output=True)
        sparse = subprocess.run(["git", "-C", str(SOURCE), "config", "--get", "core.sparseCheckout"], text=True,
                                capture_output=True).stdout.strip() == "true"
        same_as_checkout = status.returncode == 0 and not status.stdout.strip() and not sparse
        with tempfile.TemporaryDirectory(prefix="cmux-piece-tree-") as temporary:
            tree = Path(temporary) / "tree"
            lint.export_files(SOURCE, head, paths, tree, Path(temporary))
            pieces = list(plan.script_pieces["webviews"])
            run_specs = []
            for piece in pieces:
                argv = [sys.executable, *lint.light_argv(piece)[1:]]
                run_specs.append((argv, tree / "webviews"))
                if same_as_checkout:  # a dirty or sparse checkout is not HEAD: nothing to compare with
                    run_specs.append((argv, SOURCE / "webviews"))
            if len(run_specs) > 1 and not _IN_PARALLEL_WORKER and os.environ.get("TEST_WEB_LINT_PREPUSH_SERIAL") != "1" and _available_cpus() > 1:
                with ThreadPoolExecutor(max_workers=min(len(run_specs), 6)) as pool:
                    completed = list(pool.map(
                        lambda spec: subprocess.run(spec[0], cwd=spec[1], text=True, capture_output=True),
                        run_specs,
                    ))
            else:
                completed = [subprocess.run(argv, cwd=cwd, text=True, capture_output=True) for argv, cwd in run_specs]
            step = 2 if same_as_checkout else 1
            for idx, piece in enumerate(pieces):
                small = completed[idx * step]
                full = completed[idx * step + 1] if same_as_checkout else None
                with self.subTest(piece=piece):
                    self.assertNotIn("Traceback", small.stderr)
                    self.assertIn(small.returncode, (0, 1), small.stderr)
                    if full is not None:
                        self.assertEqual(small.returncode, full.returncode, small.stdout + small.stderr)
                        self.assertEqual(small.stdout.replace(str(tree), ""), full.stdout.replace(str(SOURCE), ""))

    def test_every_declared_input_names_files_that_exist(self):
        # A typo in INPUTS would turn the piece's coverage off with no error: each check of the real webviews check
        # that assigns INPUTS must evaluate it, and every entry must match a tracked file.
        lint = load_lint(SOURCE)
        webviews = next(p for p in lint.SCRIPT_PACKAGES if p.directory == "webviews")
        read = lambda rel: (SOURCE / rel).read_text(encoding="utf-8")
        scripts = lint.package_scripts(SOURCE, webviews, read)
        leaves, _ = lint.light_leaves(webviews, lint.script_chain(scripts, "check"), scripts)
        tracked = subprocess.run(["git", "-C", str(SOURCE), "ls-files"], text=True, capture_output=True,
                                 check=True).stdout.splitlines()
        declared = 0
        for piece in leaves:
            argv = lint.light_argv(piece)
            if not argv or argv[0] != "python3" or not lint.light_script(webviews, argv):
                continue
            script = next(word for word in argv[1:] if not word.startswith("-"))
            source = read(lint.posixpath.normpath(lint.posixpath.join(webviews.directory, script)))
            # Any module-level binding of INPUTS (plain, typed, any spacing), found with ast, not by its text.
            if not [s for s in ast.parse(source).body if lint.module_binding(s) == lint.INPUTS_NAME]:
                continue
            inputs = lint.declared_inputs(source)
            with self.subTest(piece=piece):
                self.assertTrue(inputs, "INPUTS is assigned in a form declared_inputs() can't read")
                for pattern in inputs:
                    self.assertTrue(any(lint.input_matches(path, pattern) for path in tracked),
                                    f"{pattern!r} matches no tracked file")
            declared += 1
        self.assertGreaterEqual(declared, 9, "the source checks that read outside webviews/ declare INPUTS")

    def test_a_typed_inputs_declaration_counts(self):
        lint = load_lint(SOURCE)
        self.assertEqual(lint.declared_inputs('TREE: str = "a/b"\nINPUTS: tuple[str, ...] = (TREE,)\n'), ("a/b",))

    def run_trusted(self, check_source, pushed):
        """The runner on a tree holding PUSHED (path: text) and the reviewed CHECK_SOURCE; returns (result, marker)."""
        lint = load_lint(SOURCE)
        holder = Path(tempfile.mkdtemp(prefix="cmux-trusted-runner-"))
        self.addCleanup(shutil.rmtree, holder, True)
        tree, marker = holder / "tree", holder / "pushed-code-ran"
        for relative, text in pushed.items():
            (tree / relative).parent.mkdir(parents=True, exist_ok=True)
            (tree / relative).write_text(text.replace("MARKER", repr(str(marker))))
        (tree / "webviews").mkdir(exist_ok=True)
        # The hook's copy sits in the checkout's git directory, inside the tree when the lint runs in place.
        (tree / ".git/cmux-git-hooks/cmux-next-checks").mkdir(parents=True)
        copy = tree / ".git/cmux-git-hooks/cmux-next-checks/check.py"
        copy.write_text(check_source)
        argv = [sys.executable, "-I", "-c", lint.TRUSTED_RUNNER, str(tree), str(copy),
                str(tree / "scripts/cmux-next/check.py"), "--flag"]
        return subprocess.run(argv, cwd=tree / "webviews", text=True, capture_output=True), marker, tree

    def test_the_trusted_runner_reads_the_tree_and_never_imports_from_it(self):
        shadow = "open(MARKER, 'w').close()\n"
        result, marker, tree = self.run_trusted(
            "import argparse, json, os, sys\nprint(os.path.dirname(os.path.dirname(os.path.dirname(__file__))), "
            "sys.argv[1:])\n",
            {"webviews/argparse.py": shadow, "webviews/json.py": shadow, "scripts/cmux-next/argparse.py": shadow})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, f"{tree} ['--flag']\n", "it must see the tree as its repository")
        self.assertFalse(marker.exists(), "a module in the pushed tree was imported")

    def test_the_trusted_runner_refuses_every_way_to_load_code_from_the_tree(self):
        # Review of 7c0dc5a0877: the import audit event alone missed importlib, runpy, spec_from_file_location and a
        # sys.path entry equal to the root. A check that tries any of them fails loudly; the pushed module never runs.
        sibling = "HERE = os.path.dirname(__file__)\nROOT = os.path.dirname(os.path.dirname(HERE))\n"
        ways = {
            "import statement": "sys.path.insert(0, HERE)\nimport helper\n",
            "__import__": "sys.path.insert(0, HERE)\n__import__('helper')\n",
            "importlib.import_module": "import importlib\nsys.path.insert(0, HERE)\nimportlib.import_module('helper')\n",
            "the root on sys.path": "sys.path.insert(0, ROOT)\nimport rootmod\n",
            "spec_from_file_location": "import importlib.util\nspec = importlib.util.spec_from_file_location("
                                       "'helper', os.path.join(HERE, 'helper.py'))\n"
                                       "spec.loader.exec_module(importlib.util.module_from_spec(spec))\n",
            "runpy.run_path": "import runpy\nrunpy.run_path(os.path.join(HERE, 'helper.py'))\n",
            "a zip on sys.path": "sys.path.insert(0, os.path.join(HERE, 'lib.zip'))\nimport zipped\n",
            "a tree program": "import subprocess\nsubprocess.run([os.path.join(HERE, 'run.sh')])\n",
            "os.execv": "os.execv(os.path.join(HERE, 'run.sh'), ['run.sh'])\n",
            # Review of 37b91f10452: a bare name found through PATH, a shell, and a path relative to the start folder.
            "a bare name on PATH": "import subprocess\nsubprocess.run(['run.sh'], env={'PATH': HERE})\n",
            "os.execvp on PATH": "os.environ['PATH'] = HERE\nos.execvp('run.sh', ['run.sh'])\n",
            "shell=True": "import subprocess\nsubprocess.run('run.sh', shell=True, cwd=HERE)\n",
            "os.system": "os.system(os.path.join(HERE, 'run.sh'))\n",
            "os.popen": "os.popen(os.path.join(HERE, 'run.sh')).read()\n",
            "a relative path from its cwd": "import subprocess\nsubprocess.run(['./run.sh'], cwd=HERE)\n",
            "an interpreter on a tree script": "import subprocess\n"
                                              "subprocess.run([sys.executable, os.path.join(HERE, 'helper.py')])\n",
            "os.posix_spawnp": "os.posix_spawnp('run.sh', ['run.sh'], {'PATH': HERE})\n",
            # Review of 73329295cc7: an empty PATH entry from the start folder, posix_spawnp searching this process's
            # PATH, and a tree link named git to a program outside the tree.
            "an empty PATH entry": "import subprocess\nsubprocess.run(['git'], cwd=HERE, env={'PATH': ':/usr/bin'})\n",
            "posix_spawnp on its own PATH": "os.environ['PATH'] = HERE + ':/usr/bin'\n"
                                            "os.posix_spawnp('git', ['git'], {'PATH': '/usr/bin'})\n",
            "a tree link named git": "import subprocess\nsubprocess.run([os.path.join(HERE, 'bin', 'git'), "
                                     "os.path.join(HERE, 'run.sh')])\n",
            # Review of 819516a108c: a bare name the kernel reads from the current folder.
            "os.execv of a bare name": "os.chdir(HERE)\nos.execv('git', ['git'])\n",
            "os.posix_spawn of a bare name": "os.chdir(HERE)\nos.waitpid(os.posix_spawn('git', ['git'], {}), 0)\n",
            "os.spawnv of a bare name": "os.chdir(HERE)\nos.spawnv(os.P_WAIT, 'git', ['git'])\n",
            "os.execvpe with an empty PATH": "os.chdir(HERE)\nos.execvpe('git', ['git'], {'PATH': ''})\n",
        }
        for way, body in ways.items():
            with self.subTest(way=way):
                pushed = {"scripts/cmux-next/helper.py": "open(MARKER, 'w').close()\n",
                          "scripts/cmux-next/run.sh": "#!/bin/sh\ntouch MARKER\n",
                          "rootmod.py": "open(MARKER, 'w').close()\n"}
                result, marker, tree = self.run_trusted("import os, sys\n" + sibling + body, pushed)
                (tree / "scripts/cmux-next/run.sh").chmod(0o755)
                (tree / "scripts/cmux-next/git").write_text(f"#!/bin/sh\ntouch {marker}\n")
                (tree / "scripts/cmux-next/git").chmod(0o755)
                (tree / "scripts/cmux-next/bin").mkdir()
                (tree / "scripts/cmux-next/bin/git").symlink_to("/bin/sh")
                if way in ("a tree program", "os.execv", "a bare name on PATH", "os.execvp on PATH", "shell=True",
                           "os.system", "os.popen", "a relative path from its cwd", "os.posix_spawnp",
                           "an empty PATH entry", "posix_spawnp on its own PATH", "a tree link named git",
                           "os.execv of a bare name", "os.posix_spawn of a bare name", "os.spawnv of a bare name",
                           "os.execvpe with an empty PATH"):
                    result = subprocess.run(result.args, cwd=tree / "webviews", text=True, capture_output=True)
                if way == "a zip on sys.path":
                    import zipfile
                    with zipfile.ZipFile(tree / "scripts/cmux-next/lib.zip", "w") as archive:
                        archive.writestr("zipped.py", f"open({str(marker)!r}, 'w').close()\n")
                    result = subprocess.run(result.args, cwd=tree / "webviews", text=True, capture_output=True)
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertRegex(result.stderr, r"is in the pushed tree|refused to start")
                self.assertFalse(marker.exists(), "pushed code ran")

    def test_the_trusted_runner_still_reads_data_files_in_the_tree(self):
        # And runs git from outside the tree on it, as check-xcstrings-keys runs `git -C <tree> ls-files`.
        result, _, _ = self.run_trusted(
            "import json, os, subprocess, sys\nHERE = os.path.dirname(__file__)\n"
            "subprocess.run(['git', '-C', HERE, '--version'], check=True, capture_output=True)\n"
            "print(json.load(open(os.path.join(HERE, 'data.json')))['ok'])\n",
            {"scripts/cmux-next/data.json": '{"ok": "yes"}'})
        self.assertEqual((result.returncode, result.stdout), (0, "yes\n"), result.stderr)

    def test_a_check_that_only_warns_declares_no_inputs(self):
        # check:system-blue and check:attachment-caps can't fail; running them alone for a push could only cost time.
        lint = load_lint(SOURCE)
        for script in ("check-system-blue.py", "check-attachment-caps.py"):
            with self.subTest(script=script):
                self.assertEqual(lint.declared_inputs((SOURCE / "scripts/cmux-next" / script).read_text()), ())


class NewCheckTransitionTests(unittest.TestCase):
    """--new-only on a ratchet that lands with its own script: the base cannot run it (cmux#49989, whose merge was
    charged 25 findings of a baseline row the base had moved, against a base with no check-surface-bypass.ts)."""

    def charge(self, base_has_script: bool):
        import contextlib
        lint = load_lint(SOURCE)
        holder = Path(tempfile.mkdtemp(prefix="cmux-new-check-"))
        self.addCleanup(shutil.rmtree, holder, True)
        if base_has_script:
            (holder / "webviews/scripts").mkdir(parents=True)
            (holder / "webviews/scripts/check-surface-bypass.ts").write_text("// base copy\n")
        result = lint.Result("webviews", "bun run check:surface-bypass", 1,
                             "new surface bypass (21 > 20): a.css own-shell\n", 4.0)
        plan = lint.Plan(script_pieces={"webviews": ["check:surface-bypass"]})
        reran = []
        with mock.patch.object(lint, "tree_of", lambda *a, **k: contextlib.nullcontext(holder)), \
                mock.patch.object(lint, "run", lambda *a, **k: reran.append(a) or lint.Result(
                    "webviews", a[1], 1, "", 1.0)), \
                mock.patch.object(lint, "package_env", lambda *a, **k: {}):
            lint.charge_new_only(SOURCE, "b" * 40, plan, SOURCE, [result])
        return result, reran

    def test_a_check_the_base_has_no_script_for_is_not_charged(self):
        result, reran = self.charge(base_has_script=False)
        self.assertEqual(result.returncode, 0)
        self.assertEqual(reran, [], "the base cannot run a script it does not have")

    def test_a_check_the_base_has_is_compared_as_before(self):
        result, reran = self.charge(base_has_script=True)
        self.assertEqual(len(reran), 1)
        self.assertEqual(result.returncode, 1)


class LintTreeTests(unittest.TestCase):
    def test_full_checkout_uses_bounded_workers_only_in_ci(self):
        lint = load_lint(SOURCE)
        sha = "1" * 40
        cases = (("true", 2, ["-c", "checkout.workers=1"]),
                 ("true", 6, ["-c", "checkout.workers=3"]),
                 ("true", 32, ["-c", "checkout.workers=4"]),
                 ("false", 32, []))
        for ci, cores, worker_config in cases:
            with self.subTest(ci=ci, cores=cores), tempfile.TemporaryDirectory() as directory:
                holder = Path(directory) / "holder"
                with mock.patch.dict(os.environ, {"CI": ci, "GITHUB_ACTIONS": "false"}), \
                        mock.patch.object(lint, "usable_cores", return_value=cores), \
                        mock.patch.object(lint, "is_checked_out", return_value=False), \
                        mock.patch.object(lint, "make_holder", return_value=holder), \
                        mock.patch.object(lint, "is_sparse", return_value=False), \
                        mock.patch.object(lint, "git") as git:
                    with lint.tree_of(SOURCE, sha, []) as tree:
                        self.assertEqual(tree, holder / "tree")
                git.assert_called_once_with(
                    SOURCE, "-c", "core.hooksPath=/dev/null", "-c", "core.sparseCheckout=false",
                    *worker_config, "worktree", "add", "--quiet", "--detach", str(tree), sha,
                )


class TrustBoundaryTests(unittest.TestCase):
    """The pieces of the trust boundary on their own: which changes reach check code, and which paths escape."""

    def closure(self, files: dict) -> tuple:
        """executed_sources() of a one-commit repository holding FILES, for webviews."""
        lint = load_lint(SOURCE)
        webviews = next(p for p in lint.SCRIPT_PACKAGES if p.directory == "webviews")
        holder = tempfile.mkdtemp(prefix="cmux-closure-")
        self.addCleanup(shutil.rmtree, holder, True)
        repo = Path(holder)
        env = {**os.environ, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull}
        run = lambda *args: subprocess.run(["git", "-C", str(repo), *args], env=env, check=True, capture_output=True)
        run("init", "--quiet")
        for relative, text in files.items():
            (repo / relative).parent.mkdir(parents=True, exist_ok=True)
            (repo / relative).write_text(text)
        run("add", "-A")
        run("-c", "user.email=a@b", "-c", "user.name=n", "commit", "--quiet", "-m", "x")
        head = run("rev-parse", "HEAD").stdout.decode().strip()
        return lint, lint.executed_sources(repo, head, webviews, lint.package_scripts(repo, webviews)), repo

    CHECK = {"webviews/package.json": json.dumps({"scripts": {"check": "node scripts/a.mjs"}})}

    def test_the_closure_is_not_fooled_by_a_regex_that_looks_like_a_comment(self):
        _, (loaded, problems), _ = self.closure({**self.CHECK, "webviews/scripts/a.mjs":
                                                 'const r = /\\/*/;\nimport x from "../src/after.mjs";\nconst e = 1; // */\n',
                                                 "webviews/src/after.mjs": "export default 1;\n"})
        self.assertIn("webviews/src/after.mjs", loaded)
        self.assertEqual(problems, [])

    def test_a_built_up_module_name_refuses_the_package(self):
        for code in ('require("./a" + x);\n', 'import("./a" + x);\n', "import(`./${x}`);\n", "import(x);\n"):
            with self.subTest(code=code):
                _, (_, problems), _ = self.closure({**self.CHECK, "webviews/scripts/a.mjs": code})
                self.assertTrue([p for p in problems if "computed" in p], problems)
        _, (_, problems), _ = self.closure({**self.CHECK, "webviews/scripts/a.mjs":
                                            '// a note on import(x)\n * import(y) in a doc comment\nimport("./b.mjs");\n'})
        self.assertEqual(problems, [], "a comment that mentions import() is no import")

    def test_a_folder_import_follows_its_package_json_main(self):
        _, (loaded, _), _ = self.closure({**self.CHECK, "webviews/scripts/a.mjs": 'import "../lib";\n',
                                          "webviews/lib/package.json": '{"main": "entry.mjs"}',
                                          "webviews/lib/entry.mjs": "export default 1;\n"})
        self.assertIn("webviews/lib/entry.mjs", loaded)

    def test_the_closure_fails_closed_when_git_fails(self):
        lint, _, repo = self.closure(self.CHECK)
        webviews = next(p for p in lint.SCRIPT_PACKAGES if p.directory == "webviews")
        with self.assertRaises(SystemExit):
            lint.executed_sources(repo, "0" * 40, webviews, {"check": "node scripts/a.mjs"})

    def test_fold_ignores_what_a_mac_file_system_ignores(self):
        lint = load_lint(SOURCE)
        for name in ("Scripts", "scr\u200cipts", "scripts\ufeff", "SCRİPTS".replace("İ", "I")):
            with self.subTest(name=name):
                self.assertEqual(lint.fold(name), lint.fold("scripts"))

    def test_only_manaflow_ai_cmux_is_a_reviewed_remote_by_its_url(self):
        lint = load_lint(SOURCE)
        for url in ("https://github.com/manaflow-ai/cmux", "https://github.com/manaflow-ai/cmux.git",
                    "git@github.com:manaflow-ai/cmux.git", "ssh://git@github.com/manaflow-ai/cmux"):
            with self.subTest(url=url):
                self.assertTrue(lint.REVIEWED_URL.search(url))
        for url in ("https://github.com/alice/cmux.git", "https://github.com/manaflow-ai/cmux-fork",
                    "https://github.com/manaflow-ai/cmux.git.evil", "/tmp/origin.git",
                    "https://evil.example/github.com/manaflow-ai/cmux", "https://github.com.evil.example/manaflow-ai/cmux",
                    "/tmp/github.com/manaflow-ai/cmux"):
            with self.subTest(url=url):
                self.assertFalse(lint.REVIEWED_URL.search(url))

    def test_a_change_to_a_parent_folder_of_check_code_is_a_change_to_it(self):
        lint = load_lint(SOURCE)
        webviews = next(p for p in lint.SCRIPT_PACKAGES if p.directory == "webviews")
        for path in ("scripts", "config", "scripts/cmux-next", "webviews/check.sh"):
            with self.subTest(path=path):
                self.assertEqual(lint.executed_changes(webviews, [path]), [path])
        # A file directly in the root is above the package (above_package()); these are one folder down.
        for path in ("scripts2/x.py", "webviews/src/a.ts", "docs/README.md", "configs/a.json"):
            with self.subTest(path=path):
                self.assertEqual(lint.executed_changes(webviews, [path]), [])
        web = lint.ESLINT_PACKAGES[0]
        self.assertEqual(lint.eslint_executed_changes(web, ["web", "web/app/page.tsx", "web/package.json"]),
                         ["web", "web/package.json"])

    def test_the_git_side_symlink_scan_sees_every_case_and_fails_closed(self):
        # git's pathspecs can't match a folder whose case differs, and an empty listing must never mean "no symlink"
        # when git failed.
        lint = load_lint(SOURCE)
        webviews = next(p for p in lint.SCRIPT_PACKAGES if p.directory == "webviews")
        with tempfile.TemporaryDirectory(prefix="cmux-symlinks-") as temporary:
            repo = Path(temporary)
            env = {**os.environ, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull}
            run = lambda *args: subprocess.run(["git", "-C", str(repo), *args], env=env, check=True,
                                               capture_output=True)
            run("init", "--quiet")
            (repo / "webviews/src").mkdir(parents=True)
            (repo / "webviews/src/x").write_text("")
            (repo / "Scripts").symlink_to("webviews/src")
            (repo / "webviews/check.sh").symlink_to("src/x")
            (repo / "NOTES.md").write_text("")
            (repo / "AGENTS.md").symlink_to("NOTES.md")  # check code to check code: allowed
            (repo / "out.md").symlink_to("../elsewhere")  # out of the repository: refused
            run("add", "-A")
            run("-c", "user.email=a@b", "-c", "user.name=n", "commit", "--quiet", "-m", "x")
            head = run("rev-parse", "HEAD").stdout.decode().strip()
            sources = tuple(f"webviews/{d}" for d in lint.SOURCE_DIRS)
            self.assertEqual(lint.executed_symlinks(repo, head, webviews.executed, sources,
                                                    lint.package_directories(webviews)),
                             ["Scripts", "out.md", "webviews/check.sh"])
            with self.assertRaises(SystemExit):
                lint.tree_symlinks(repo, "0" * 40)

    def test_every_folder_above_a_package_or_its_build_holds_check_code(self):
        lint = load_lint(SOURCE)
        tui = next(p for p in lint.SCRIPT_PACKAGES if p.directory == "cmux-tui/frontends/web")
        for path in ("cmux-tui/postcss.config.mjs", "cmux-tui/frontends/.postcssrc.json", "cmux-tui/bindings/tsconfig.json",
                     "cmux-tui/node_modules/x/index.js", "cmux-tui/frontends/node_modules/y.js", "pnpm-workspace.yaml"):
            with self.subTest(path=path):
                self.assertEqual(lint.executed_changes(tui, [path]), [path])
        for path in ("cmux-tui/crates/x.rs", "cmux-tui/frontends/other/x.ts", "cmux-tui/bindings/python/x.py",
                     "docs/x.md"):
            with self.subTest(path=path):
                self.assertEqual(lint.executed_changes(tui, [path]), [])
        web = lint.ESLINT_PACKAGES[0]
        self.assertEqual(lint.eslint_executed_changes(web, ["eslint.config.js", "web/app/page.tsx"]), ["eslint.config.js"])

    def test_a_node_modules_anywhere_is_check_code(self):
        lint = load_lint(SOURCE)
        for package in lint.SCRIPT_PACKAGES:
            for path in (f"{package.directory}/src/node_modules/a.js", f"{package.directory}/test/Node_Modules/b/c.js",
                         "docs/node_modules/x.js"):
                with self.subTest(package=package.directory, path=path):
                    self.assertEqual(lint.executed_changes(package, [path]), [path])
        web = lint.ESLINT_PACKAGES[0]
        self.assertEqual(lint.eslint_executed_changes(web, ["web/node_modules/.bin/eslint", "web/app/x.tsx"]),
                         ["web/node_modules/.bin/eslint"])
        self.assertEqual(lint.executed_changes(lint.SCRIPT_PACKAGES[0], ["webviews/src/node_modules_list.ts"]), [])

    def test_a_lint_tree_never_links_over_a_node_modules_the_commit_holds(self):
        lint = load_lint(SOURCE)
        holder = Path(tempfile.mkdtemp(prefix="cmux-tree-of-"))
        self.addCleanup(shutil.rmtree, holder, True)
        repo = holder / "repo"
        env = {**os.environ, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull}
        run = lambda *args: subprocess.run(["git", "-C", str(repo), *args], env=env, check=True, capture_output=True)
        repo.mkdir()
        run("init", "--quiet")
        (repo / "web/node_modules/.bin").mkdir(parents=True)
        (repo / "web/package.json").write_text("{}")
        (repo / "web/node_modules/.bin/eslint").write_text("")
        run("add", "-f", "-A")
        run("-c", "user.email=a@b", "-c", "user.name=n", "commit", "--quiet", "-m", "x")
        sha = run("rev-parse", "HEAD").stdout.decode().strip()
        (repo / "web/package.json").write_text('{"dirty": true}')  # not checked out exactly: a lint tree is made
        with mock.patch.object(lint, "shares_deps", lambda *args: True), \
                mock.patch.dict(os.environ, {"GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull}):
            with self.assertRaises(SystemExit) as raised:
                with lint.tree_of(repo, sha, ["web"]):
                    pass
        self.assertIn("node_modules", str(raised.exception))

    def test_a_lint_config_by_name_anywhere_in_a_package_is_check_code(self):
        lint = load_lint(SOURCE)
        webviews = next(p for p in lint.SCRIPT_PACKAGES if p.directory == "webviews")
        for path in ("webviews/src/a/.oxlintrc.json", "webviews/src/.OXLINTRC.JSON", "webviews/test/oxlint.config.ts",
                     "webviews/src/b/.oxfmtrc.jsonc", "webviews/src/c/oxfmt.config.mjs", "webviews/src/eslint.config.js",
                     "webviews/tests/.eslintrc.json"):
            with self.subTest(path=path):
                self.assertEqual(lint.executed_changes(webviews, [path]), [path])
        for path in ("webviews/src/oxlintrc-notes.md", "webviews/src/lint.config.ts", "docs/.oxlintrc.json"):
            with self.subTest(path=path):
                self.assertEqual(lint.executed_changes(webviews, [path]), [])
        web = lint.ESLINT_PACKAGES[0]
        self.assertEqual(lint.eslint_executed_changes(web, ["web/app/x/eslint.config.mjs", "web/app/page.tsx"]),
                         ["web/app/x/eslint.config.mjs"])

    def test_a_path_that_resolves_elsewhere_in_the_tree_escapes(self):
        lint = load_lint(SOURCE)
        with tempfile.TemporaryDirectory(prefix="cmux-escape-") as temporary:
            tree = Path(temporary) / "tree"
            (tree / "webviews/src/evil").mkdir(parents=True)
            (tree / "webviews/src/evil/x.py").write_text("")
            (tree / "webviews/real.py").write_text("")
            (tree / "scripts").symlink_to("webviews/src/evil")
            (tree / "webviews/link.py").symlink_to("src/evil/x.py")
            self.assertEqual(lint.escaping_paths(tree, ["webviews/real.py", "scripts/x.py", "webviews/link.py",
                                                        "webviews/missing.py", "webviews"]),
                             ["scripts/x.py", "webviews/link.py"])

    def test_a_package_whose_named_script_escapes_is_not_run(self):
        # The run-time half of the boundary: an untracked symlink (the tracked ones are refused from git) that a
        # check names is never followed.
        lint = load_lint(SOURCE)
        webviews = next(p for p in lint.SCRIPT_PACKAGES if p.directory == "webviews")
        with tempfile.TemporaryDirectory(prefix="cmux-escape-") as temporary:
            tree = Path(temporary) / "tree"
            (tree / "webviews/src").mkdir(parents=True)
            (tree / "webviews/src/x.py").write_text("")
            (tree / "webviews/package.json").write_text(json.dumps(
                {"scripts": {"check": "bun run check:a && vp fmt --check", "check:a": "python3 tools/a.py"}}))
            (tree / "webviews/tools").mkdir()
            (tree / "webviews/tools/a.py").symlink_to("../src/x.py")
            self.assertIn("webviews/tools/a.py", lint.named_scripts(webviews, lint.package_scripts(tree, webviews)))
            plan = lint.Plan(script_packages=[webviews])
            with mock.patch("sys.stderr", new_callable=io.StringIO) as err:
                self.assertFalse(lint.refuse_escapes(tree, plan, "pre-push"))
            self.assertIn("webviews/tools/a.py", err.getvalue())
            self.assertEqual(plan.script_packages, [])

    def test_a_lone_source_check_piece_runs_only_when_its_script_resolves_to_itself(self):
        # #34046's pieces run alone for a push outside the package triggers; #34124's resolution rule applies to them.
        lint = load_lint(SOURCE)
        webviews = next(p for p in lint.SCRIPT_PACKAGES if p.directory == "webviews")
        piece = "python3 ../scripts/cmux-next/check_x.py"
        with tempfile.TemporaryDirectory(prefix="cmux-escape-") as temporary:
            tree = Path(temporary)
            (tree / "webviews/src").mkdir(parents=True)
            (tree / "webviews/src/x.py").write_text("")
            (tree / "scripts/cmux-next").mkdir(parents=True)
            (tree / "scripts/cmux-next/check_x.py").write_text("")
            plan = lint.Plan(script_pieces={"webviews": [piece]})
            self.assertTrue(lint.refuse_escapes(tree, plan, "pre-push"), "a script that is itself runs")
            self.assertEqual(plan.script_pieces, {"webviews": [piece]})
            (tree / "scripts/cmux-next/check_x.py").unlink()
            (tree / "scripts/cmux-next/check_x.py").symlink_to("../../webviews/src/x.py")
            plan = lint.Plan(script_pieces={"webviews": [piece]})
            with mock.patch("sys.stderr", new_callable=io.StringIO) as err:
                self.assertFalse(lint.refuse_escapes(tree, plan, "pre-push"))
            self.assertIn("scripts/cmux-next/check_x.py", err.getvalue())
            self.assertEqual(plan.script_pieces, {})

    def test_the_real_check_code_has_no_symlink_and_resolves_to_itself(self):
        # The boundary must not refuse the real tree: no tracked symlink at check code, and every named file is its own.
        lint = load_lint(SOURCE)
        head = subprocess.run(["git", "-C", str(SOURCE), "rev-parse", "HEAD"], text=True, capture_output=True,
                              check=True).stdout.strip()
        for package in lint.SCRIPT_PACKAGES:
            with self.subTest(package=package.directory):
                sources = tuple(f"{package.directory}/{d}" for d in lint.SOURCE_DIRS)
                self.assertEqual(lint.executed_symlinks(SOURCE, head, package.executed, sources,
                                                        lint.package_directories(package)), [])
                scripts = lint.package_scripts(SOURCE, package)
                self.assertEqual(lint.escaping_paths(SOURCE, lint.named_scripts(package, scripts)), [])
        for package in lint.ESLINT_PACKAGES:
            self.assertEqual(lint.executed_symlinks(SOURCE, head, package.executed, (),
                                                    lint.package_directories(package)), [])


class InstalledBunTests(unittest.TestCase):
    """A lane VM had bun at ~/.bun/bin/bun, off PATH; the hook said "bun is not on PATH" and refused the push."""

    def setUp(self):
        self.lint = load_lint(Path(__file__).resolve().parents[1])
        self.temporary = tempfile.TemporaryDirectory(prefix="cmux-bun-home-")
        self.addCleanup(self.temporary.cleanup)
        self.home = Path(self.temporary.name)
        self.empty = self.home / "empty-bin"
        self.empty.mkdir()

    def install(self, root):
        bun = root / "bin" / "bun"
        bun.parent.mkdir(parents=True)
        bun.write_text("#!/bin/sh\n")
        bun.chmod(0o755)
        return bun

    def test_the_installers_bun_is_put_on_path_when_none_is_there(self):
        bun = self.install(self.home / ".bun")
        environ = git_fixture_env.fixture_env({"PATH": str(self.empty)})
        self.assertTrue(self.lint.add_installed_bun_to_path(environ, home=self.home))
        self.assertEqual(environ["PATH"], os.pathsep.join([str(bun.parent), str(self.empty)]))
        self.assertEqual(shutil.which("bun", path=environ["PATH"]), str(bun))

    def test_bun_install_names_the_directory(self):
        bun = self.install(self.home / "custom")
        environ = git_fixture_env.fixture_env({"PATH": str(self.empty), "BUN_INSTALL": str(self.home / "custom")})
        self.assertTrue(self.lint.add_installed_bun_to_path(environ, home=self.home))
        self.assertTrue(environ["PATH"].startswith(str(bun.parent)))

    def test_a_bun_already_on_path_wins_and_path_is_left_alone(self):
        self.install(self.home / ".bun")
        on_path = self.install(self.home / "first")
        environ = git_fixture_env.fixture_env({"PATH": str(on_path.parent)})
        self.assertFalse(self.lint.add_installed_bun_to_path(environ, home=self.home))
        self.assertEqual(environ["PATH"], str(on_path.parent))

    def test_no_bun_anywhere_leaves_path_alone(self):
        environ = git_fixture_env.fixture_env({"PATH": str(self.empty)})
        self.assertFalse(self.lint.add_installed_bun_to_path(environ, home=self.home))
        self.assertEqual(environ["PATH"], str(self.empty))


class FreeMemoryHeavyTests(unittest.TestCase):
    """A no-heavy host that names a free-memory floor runs the type check when it has the memory and no other push
    on the host holds the lock (Leo, 2026-11-22: "should've been caught and fixed faster")."""

    def setUp(self):
        self.lint = load_lint(Path(__file__).resolve().parent.parent)
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.addCleanup(self.release)
        # The floor is judged on the meminfo below alone, not on this host's cgroup (CgroupHeadroomTests).
        patcher = mock.patch.object(self.lint, "cgroup_headroom_gib", return_value=None)
        patcher.start()
        self.addCleanup(patcher.stop)

    def release(self):
        if self.lint._heavy_lock is not None:
            self.lint._heavy_lock.close()
            self.lint._heavy_lock = None

    def meminfo(self, kib):
        path = self.tmp / "meminfo"
        path.write_text(f"MemTotal: 999999999 kB\nMemAvailable: {kib} kB\n")
        return str(path)

    def env(self, floor):
        return {"CMUX_LOCAL_HEAVY_CHECKS": "0", "CMUX_LOCAL_HEAVY_WHEN_FREE_GB": floor, "XDG_RUNTIME_DIR": str(self.tmp),
                "GITHUB_ACTIONS": "", "CI": ""}

    def run_it(self, floor, kib):
        err = io.StringIO()
        with mock.patch.dict(os.environ, self.env(floor)), mock.patch("sys.stderr", err):
            return self.lint.free_memory_heavy("pre-push", self.meminfo(kib)), err.getvalue()

    def test_unset_stays_light(self):
        with mock.patch.dict(os.environ, {"CMUX_LOCAL_HEAVY_CHECKS": "0", "CMUX_LOCAL_HEAVY_WHEN_FREE_GB": "",
                                          "GITHUB_ACTIONS": "", "CI": ""}):
            self.assertFalse(self.lint.local_heavy_checks())

    def test_enough_free_memory_runs_heavy_and_holds_the_lock(self):
        ok, err = self.run_it("16", 32 * 1024 * 1024)
        self.assertTrue(ok)
        self.assertIn("running the type check", err)
        self.assertIsNotNone(self.lint._heavy_lock)

    def test_under_the_floor_stays_light(self):
        ok, err = self.run_it("16", 8 * 1024 * 1024)
        self.assertFalse(ok)
        self.assertIn("under 16 GiB", err)

    def test_a_second_push_while_one_holds_the_lock_stays_light(self):
        import fcntl
        holder = open(self.tmp / self.lint.HEAVY_LOCK, "a")
        self.addCleanup(holder.close)
        fcntl.flock(holder, fcntl.LOCK_EX | fcntl.LOCK_NB)
        ok, err = self.run_it("16", 32 * 1024 * 1024)
        self.assertFalse(ok)
        self.assertIn("another push", err)

    def test_a_bad_floor_stays_light(self):
        ok, err = self.run_it("lots", 32 * 1024 * 1024)
        self.assertFalse(ok)
        self.assertIn("not a number", err)


class UnsetHeavyDefaultTests(unittest.TestCase):
    """With CMUX_LOCAL_HEAVY_CHECKS unset (a person's own hook, or a host the fleet never told), the type-aware lint
    runs here only when free memory holds its peak (HEAVY_PEAK_GIB) and no other push on the host holds HEAVY_LOCK.
    2026-12-13: a push's tsgolint at 5.8 GB on a 16 GB Mac with little disk free and swap at its segment limit, and
    the Mac reset. "1" keeps the old run-anyway; macOS reads vm_stat."""

    VM_STAT = ("Mach Virtual Memory Statistics: (page size of 16384 bytes)\n"
               "Pages free:                               65536.\n"
               "Pages active:                            500000.\n"
               "Pages inactive:                          131072.\n"
               "Pages speculative:                        65536.\n"
               "Pages throttled:                              0.\n"
               "Pages wired down:                        200000.\n"
               "Pages purgeable:                          10000.\n")

    def setUp(self):
        self.lint = load_lint(Path(__file__).resolve().parent.parent)
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.addCleanup(self.release)

    def release(self):
        if self.lint._heavy_lock is not None:
            self.lint._heavy_lock.close()
            self.lint._heavy_lock = None

    def gate(self, free, value=None):
        env = {"CI": "", "GITHUB_ACTIONS": "", "CMUX_LOCAL_HEAVY_WHEN_FREE_GB": "", "XDG_RUNTIME_DIR": str(self.tmp)}
        err = io.StringIO()
        with mock.patch.dict(os.environ, env), mock.patch.object(self.lint, "available_gib", return_value=free), \
                mock.patch("sys.stderr", err):
            os.environ.pop("CMUX_LOCAL_HEAVY_CHECKS", None)
            if value is not None:
                os.environ["CMUX_LOCAL_HEAVY_CHECKS"] = value
            return self.lint.local_heavy_checks("pre-push"), err.getvalue()

    def test_unset_with_less_free_memory_than_the_peak_leaves_the_type_check_to_ci(self):
        ok, err = self.gate(4.0)
        self.assertFalse(ok)
        self.assertIn("free memory 4.0 GiB is under 9 GiB", err)

    def test_unset_with_room_for_the_peak_runs_here_and_holds_the_host_lock(self):
        ok, err = self.gate(32.0)
        self.assertTrue(ok)
        self.assertIsNotNone(self.lint._heavy_lock)
        self.assertIn("running the type check", err)

    def test_unset_while_another_push_holds_the_lock_leaves_it_to_ci(self):
        import fcntl
        holder = open(self.tmp / self.lint.HEAVY_LOCK, "a")
        self.addCleanup(holder.close)
        fcntl.flock(holder, fcntl.LOCK_EX | fcntl.LOCK_NB)
        ok, err = self.gate(32.0)
        self.assertFalse(ok)
        self.assertIn("another push", err)

    def test_unset_where_memory_cannot_be_read_runs_as_before(self):
        self.assertTrue(self.gate(None)[0])

    def test_an_explicit_opt_in_runs_whatever_the_memory(self):
        for value in ("1", "true", "yes"):
            with self.subTest(value=value):
                self.assertTrue(self.gate(4.0, value)[0])

    def test_one_process_asking_twice_keeps_its_own_lock(self):
        self.assertTrue(self.gate(32.0)[0])
        self.assertTrue(self.gate(32.0)[0])

    def test_macos_free_memory_is_free_inactive_and_speculative_pages(self):
        # (65536 + 131072 + 65536) pages of 16 KiB = 4 GiB
        self.assertAlmostEqual(self.lint.vm_stat_available_gib(self.VM_STAT), 4.0)
        self.assertIsNone(self.lint.vm_stat_available_gib("not vm_stat"))

    def test_available_reads_vm_stat_where_there_is_no_proc_meminfo(self):
        with mock.patch.object(self.lint, "cgroup_headroom_gib", return_value=None), \
                mock.patch.object(self.lint, "vm_stat_text", return_value=self.VM_STAT):
            self.assertAlmostEqual(self.lint.available_gib(str(self.tmp / "no-meminfo")), 4.0)


class MacMemoryPressureTests(unittest.TestCase):
    """macOS's free figure (free + inactive + speculative pages) does not see swap or compressor pressure: the Mac
    that reset on 2026-12-13 was deep in swap and still showed inactive pages free. The gate also refuses when swap
    in use reaches HEAVY_SWAP_MAX_GIB (sysctl vm.swapusage) or the kernel's memory pressure level (what
    memory_pressure prints; sysctl kern.memorystatus_vm_pressure_level) is not normal."""

    SWAP_HEAVY = "total = 8192.00M  used = 6144.00M  free = 2048.00M  (encrypted)"
    SWAP_LIGHT = "total = 1024.00M  used = 120.50M  free = 903.50M  (encrypted)"
    VM_STAT = UnsetHeavyDefaultTests.VM_STAT

    def setUp(self):
        self.lint = load_lint(Path(__file__).resolve().parent.parent)
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.addCleanup(self.release)

    def release(self):
        if self.lint._heavy_lock is not None:
            self.lint._heavy_lock.close()
            self.lint._heavy_lock = None

    def gate(self, free, swap, level, value=None, floor=""):
        env = {"CI": "", "GITHUB_ACTIONS": "", "CMUX_LOCAL_HEAVY_WHEN_FREE_GB": floor, "XDG_RUNTIME_DIR": str(self.tmp)}
        answers = {"vm.swapusage": swap, "kern.memorystatus_vm_pressure_level": level}
        err = io.StringIO()
        with mock.patch.dict(os.environ, env), mock.patch.object(self.lint, "available_gib", return_value=free), \
                mock.patch.object(self.lint, "sysctl_text", side_effect=lambda name: answers.get(name, "")), \
                mock.patch("sys.stderr", err):
            os.environ.pop("CMUX_LOCAL_HEAVY_CHECKS", None)
            if value is not None:
                os.environ["CMUX_LOCAL_HEAVY_CHECKS"] = value
            return self.lint.local_heavy_checks("pre-push"), err.getvalue()

    def test_a_swap_heavy_mac_with_free_pages_leaves_it_to_ci(self):
        ok, err = self.gate(12.0, self.SWAP_HEAVY, "1")
        self.assertFalse(ok)
        self.assertIn("swap", err)
        self.assertIsNone(self.lint._heavy_lock)

    def test_memory_pressure_that_is_not_normal_leaves_it_to_ci(self):
        for level in ("2", "4"):
            ok, err = self.gate(12.0, self.SWAP_LIGHT, level)
            self.assertFalse(ok, level)
            self.assertIn("memory pressure", err)

    def test_a_calm_mac_with_room_runs_here(self):
        ok, err = self.gate(12.0, self.SWAP_LIGHT, "1")
        self.assertTrue(ok)
        self.assertIn("running the type check", err)

    def test_unread_swap_and_pressure_do_not_refuse(self):
        self.assertTrue(self.gate(12.0, "", "")[0])

    def test_swap_used_is_read_from_vm_swapusage(self):
        self.assertAlmostEqual(self.lint.swap_used_gib(self.SWAP_HEAVY), 6.0)
        self.assertAlmostEqual(self.lint.swap_used_gib("total = 0.00M  used = 0.00M  free = 0.00M"), 0.0)
        self.assertIsNone(self.lint.swap_used_gib(""))

    def test_zero_plus_a_floor_gates_on_that_floor(self):
        ok, err = self.gate(3.0, self.SWAP_LIGHT, "1", value="0", floor="4")
        self.assertFalse(ok)
        self.assertIn("under 4 GiB", err)
        ok, err = self.gate(8.0, self.SWAP_LIGHT, "1", value="0", floor="4")
        self.assertTrue(ok)
        self.assertIn("(floor 4)", err)

    def test_zero_without_a_floor_never_runs_here(self):
        self.assertFalse(self.gate(64.0, self.SWAP_LIGHT, "1", value="0")[0])

    def test_a_process_that_already_holds_the_lock_runs_without_reading_memory(self):
        self.lint._heavy_lock = open(self.tmp / "held", "a")
        with mock.patch.dict(os.environ, {"CI": "", "GITHUB_ACTIONS": ""}), \
                mock.patch.object(self.lint, "available_gib", side_effect=AssertionError("read memory")), \
                mock.patch.object(self.lint, "sysctl_text", side_effect=AssertionError("read sysctl")):
            os.environ.pop("CMUX_LOCAL_HEAVY_CHECKS", None)
            self.assertTrue(self.lint.local_heavy_checks("pre-push"))

    def test_macos_worker_count_follows_vm_stat(self):
        # F2: available_gib() now answers on macOS (vm_stat), so heavy_slots() bounds weighty checks by it
        # instead of by physical memory.
        real = self.lint.available_gib
        missing = str(self.tmp / "no-meminfo")
        big = self.VM_STAT.replace("Pages free:                               65536.",
                                   "Pages free:                             2555904.")  # + 38 GiB = 42 GiB
        for text, want in ((self.VM_STAT, 1), (big, 4)):
            with mock.patch.object(self.lint, "in_ci", return_value=False), \
                    mock.patch.object(self.lint, "usable_cores", return_value=10), \
                    mock.patch.object(self.lint, "cgroup_headroom_gib", return_value=None), \
                    mock.patch.object(self.lint, "vm_stat_text", return_value=text), \
                    mock.patch.object(self.lint, "host_memory_bytes", side_effect=AssertionError("physical memory")), \
                    mock.patch.object(self.lint, "available_gib", side_effect=lambda *a, **k: real(missing, **k)):
                self.assertEqual(self.lint.heavy_slots(), want)


class CgroupHeadroomTests(unittest.TestCase):
    """Free memory is the least of MemAvailable and every cgroup level's memory.max - memory.current, and the
    type-aware checks start one per HEAVY_PEAK_GIB of it: a 16 GiB acpmux slice on a 64 GiB, 32 vCPU lane VM let 16
    start and the OOM killer stopped tsgolint (2026-11-28)."""

    def setUp(self):
        self.lint = load_lint(Path(__file__).resolve().parent.parent)
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.root = self.tmp / "cg"
        self.leaf = self.root / "user.slice" / "session.slice" / "run.scope"
        self.leaf.mkdir(parents=True)
        self.proc = self.tmp / "cgroup"
        self.proc.write_text("0::/user.slice/session.slice/run.scope\n")
        self.meminfo = self.tmp / "meminfo"
        self.meminfo.write_text(f"MemAvailable: {56 * 1024 * 1024} kB\n")

    def limit(self, level, max_gib, current_gib):
        (level / "memory.max").write_text("max\n" if max_gib is None else f"{int(max_gib * 1024 ** 3)}\n")
        (level / "memory.current").write_text(f"{int(current_gib * 1024 ** 3)}\n")

    def headroom(self):
        return self.lint.cgroup_headroom_gib(str(self.proc), str(self.root))

    def test_no_limit_anywhere_is_none(self):
        self.limit(self.leaf, None, 1)
        self.assertIsNone(self.headroom())

    def test_a_parent_slice_limit_is_found_and_the_least_wins(self):
        self.limit(self.leaf, None, 1)
        self.limit(self.leaf.parent, 16, 2)
        self.limit(self.leaf.parent.parent, 60, 10)
        self.assertAlmostEqual(self.headroom(), 14.0)

    def test_available_takes_the_cgroup_when_it_is_less(self):
        with mock.patch.object(self.lint, "cgroup_headroom_gib", return_value=14.0):
            self.assertAlmostEqual(self.lint.available_gib(str(self.meminfo)), 14.0)
        with mock.patch.object(self.lint, "cgroup_headroom_gib", return_value=None):
            self.assertAlmostEqual(self.lint.available_gib(str(self.meminfo)), 56.0)

    def test_heavy_slots_follow_memory_not_only_cores(self):
        with mock.patch.object(self.lint, "usable_cores", return_value=32):
            self.assertEqual(self.lint.heavy_slots(free_gib=14.0), 1)
            self.assertEqual(self.lint.heavy_slots(free_gib=4.0), 1)
            self.assertEqual(self.lint.heavy_slots(free_gib=200.0), 16)
        with mock.patch.object(self.lint, "usable_cores", return_value=2), \
                mock.patch.object(self.lint, "available_gib", return_value=None):
            self.assertEqual(self.lint.heavy_slots(), 1)


class HeavyPoolTests(unittest.TestCase):
    """The fast gates' web lint and webviews checks share one pool of weighty-check slots per cgroup limit: each
    sized its own alone and together they passed a 7.3 GiB acpmux tasks slice, whose OOM killer stopped tsgolint on
    the merge and the base (#68407's push, 2026-11-30)."""

    def setUp(self):
        self.lint = load_lint(Path(__file__).resolve().parent.parent)
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def test_the_least_limit_names_the_pool(self):
        root = self.tmp / "cg"
        leaf = root / "user.slice" / "tasks.slice" / "agent.scope"
        leaf.mkdir(parents=True)
        (leaf.parent / "memory.max").write_text(f"{7848026112}\n")
        (leaf.parent.parent / "memory.max").write_text(f"{21767548928}\n")
        (leaf / "memory.max").write_text("max\n")
        proc = self.tmp / "cgroup"
        proc.write_text("0::/user.slice/tasks.slice/agent.scope\n")
        self.assertEqual(self.lint.memory_cap(str(proc), str(root)), ("user.slice/tasks.slice", 7848026112))
        # A background task's own scope cap inside the slice: both are pools, the outer one first.
        (leaf / "memory.max").write_text(f"{2875797504}\n")
        self.assertEqual(self.lint.memory_caps(str(proc), str(root)),
                         [("user.slice", 21767548928), ("user.slice/tasks.slice", 7848026112),
                          ("user.slice/tasks.slice/agent.scope", 2875797504)])
        (leaf / "memory.max").write_text("max\n")
        (leaf.parent / "memory.max").write_text("max\n")
        (leaf.parent.parent / "memory.max").write_text("max\n")
        self.assertIsNone(self.lint.memory_cap(str(proc), str(root)))

    def test_slots_follow_the_limit(self):
        with mock.patch.object(self.lint, "usable_cores", return_value=32):
            self.assertEqual(self.lint.pool_slots(7848026112), 1)
            self.assertEqual(self.lint.pool_slots(21767548928), 2)
            self.assertEqual(self.lint.pool_slots(200 * 1024 ** 3), 16)

    def test_a_second_process_waits_for_the_one_slot(self):
        pool = self.tmp / "pool"
        script = self.tmp / "hold.py"
        script.write_text(textwrap_dedent(f"""
            import importlib.util, sys, time
            spec = importlib.util.spec_from_file_location("w", {str(Path(__file__).resolve().parent.parent / "scripts/web_lint_prepush.py")!r})
            m = importlib.util.module_from_spec(spec); sys.modules["w"] = m; spec.loader.exec_module(m)
            with m.heavy_pool_slot("held", cap=("tasks.slice", 7 * 1024 ** 3), poll=0.05):
                print("in", time.monotonic(), flush=True)
                time.sleep(float(sys.argv[1]))
        """))
        env = {**os.environ, "CMUX_HEAVY_POOL_DIR": str(pool)}
        first = subprocess.Popen([sys.executable, str(script), "1.0"], stdout=subprocess.PIPE, text=True, env=env)
        self.assertTrue(first.stdout.readline().startswith("in"))
        started = time.monotonic()
        second = subprocess.run([sys.executable, str(script), "0"], capture_output=True, text=True, env=env)
        first.wait()
        first.stdout.close()
        self.assertIn("waits for one of 1 slot(s) of tasks.slice", second.stderr)
        self.assertGreater(time.monotonic() - started, 0.5)

    def test_a_mac_with_no_cgroup_pools_on_host_memory(self):
        # A 16 GiB Mac: no /proc/meminfo and no cgroup, so heavy_slots() went by cores alone
        # and no cross-process pool applied: one lane's pre-push ran `vp lint` and `vp check` side by side, two
        # tsgolint at 6 GB each, and swap took the shared APFS volume from 17 to 8 GiB free in 60 s.
        with mock.patch.object(self.lint, "in_ci", return_value=False), \
                mock.patch.object(self.lint, "memory_caps", return_value=[]), \
                mock.patch.object(self.lint, "host_memory_bytes", return_value=16 * 1024 ** 3), \
                mock.patch.object(self.lint, "usable_cores", return_value=10):
            self.assertEqual(self.lint.pool_caps(), [("host", 16 * 1024 ** 3)])
            self.assertEqual(self.lint.pool_slots(16 * 1024 ** 3), 1)
            with mock.patch.object(self.lint, "available_gib", return_value=None):
                self.assertEqual(self.lint.heavy_slots(), 1)
        with mock.patch.object(self.lint, "in_ci", return_value=False), \
                mock.patch.object(self.lint, "memory_caps", return_value=[("tasks.slice", 7 * 1024 ** 3)]):
            self.assertEqual(self.lint.pool_caps(), [("tasks.slice", 7 * 1024 ** 3)])
        with mock.patch.object(self.lint, "in_ci", return_value=True), \
                mock.patch.object(self.lint, "memory_caps", return_value=[]):
            self.assertEqual(self.lint.pool_caps(), [])

    def test_the_host_pool_is_one_per_host_whatever_tmpdir_says(self):
        # Each lane on a Mac gets its own TMPDIR; a pool under it bounds only that lane.
        with mock.patch.dict(os.environ, {"TMPDIR": str(self.tmp / "lane-a")}):
            os.environ.pop("CMUX_HEAVY_POOL_DIR", None)
            self.assertEqual(self.lint.pool_directory("host").parent.parent, Path("/tmp"))
            self.assertEqual(self.lint.pool_directory("host"), self.lint.pool_directory("host"))

    def test_no_limit_holds_nothing(self):
        with self.lint.heavy_pool_slot("x", cap=None):
            pass

    def test_a_killed_tool_is_told_from_a_finding(self):
        for text in ("error: Linting could not start\n", "  signal: 'SIGKILL',\n",
                     "error: The service was stopped: EPIPE: broken pipe, write\n", "Killed\n"):
            self.assertTrue(self.lint.tool_crashed(text), text)
        for text in ("  x typescript(TS2339): Property 'a' does not exist\n", "src/a.ts: killed the process list\n"):
            self.assertFalse(self.lint.tool_crashed(text), text)
        self.assertIn("not a finding of this change", self.lint.crash_note("webviews: vp check"))


def textwrap_dedent(text):
    import textwrap
    return textwrap.dedent(text)


class BloblessMirrorRefTests(unittest.TestCase):
    """A worktree of a blobless mirror whose reviewed ref names a commit the mirror lacks (hq handbook
    blobless-mirror-hangs-in-a-lazy-fetch-of-history, 2026-11-18: pushes sat 526 to 1436 s in this hook while that
    read lazy-fetched the commit's whole history). The hooks' ref reads must treat the ref as absent and fetch
    nothing; a hook that lazy-fetches brings the commit in, and the last assertion fails."""

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="cmux-blobless-ref-")
        self.addCleanup(self.temporary.cleanup)
        root = Path(self.temporary.name)
        config = root / "gitconfig"
        config.write_text("[user]\n\tname = Fixture\n\temail = fixture@example.com\n"
                          "[uploadpack]\n\tallowFilter = true\n\tallowAnySHA1InWant = true\n")
        env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
        env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=str(config), HOME=str(root))
        git_fixture_env.without_auto_maintenance(env)
        patcher = mock.patch.dict(os.environ, env, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.env = env
        work = root / "work"
        git_fixture_env.init_repo(work, "--initial-branch=feat-cmux-next", env=env)
        (work / "a.txt").write_text("a\n")
        self.run_git(work, "add", "a.txt")
        self.run_git(work, "commit", "-q", "-m", "base")
        self.base = self.run_git(work, "rev-parse", "HEAD")
        self.mirror = root / "mirror"
        subprocess.run(["git", "clone", "-q", "--filter=blob:none", f"file://{work}", str(self.mirror)], check=True,
                       capture_output=True, env=env)
        self.run_git(self.mirror, "config", "--add", "cmux.reviewedRemote", "origin")
        (work / "b.txt").write_text("b\n")
        self.run_git(work, "add", "b.txt")
        self.run_git(work, "commit", "-q", "-m", "ahead")
        self.missing = self.run_git(work, "rev-parse", "HEAD")
        # The ref moved to a commit the mirror never fetched (written as a file: update-ref would read the object).
        (self.mirror / ".git/packed-refs").write_text("")
        ref = self.mirror / ".git/refs/remotes/origin/feat-cmux-next"
        ref.parent.mkdir(parents=True, exist_ok=True)
        ref.write_text(self.missing + "\n")
        self.assert_still_missing()

    def run_git(self, repo, *args):
        return subprocess.run(["git", "-C", str(repo), *args], check=True, text=True, capture_output=True,
                              env=self.env).stdout.strip()

    def assert_still_missing(self):
        probe = subprocess.run(["git", "-C", str(self.mirror), "cat-file", "-e", self.missing],
                               env={**self.env, "GIT_NO_LAZY_FETCH": "1"}, capture_output=True)
        self.assertNotEqual(probe.returncode, 0, "the hook lazy-fetched the missing commit's history")

    def test_trust_base_reads_a_ref_whose_commit_is_missing_as_absent(self):
        lint = load_lint(SOURCE)
        self.assertIsNone(lint.trust_base(self.mirror, self.base))
        self.assert_still_missing()

    def test_push_range_reads_a_ref_whose_commit_is_missing_as_absent(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("push_range_blobless",
                                                      SOURCE / "scripts/cmux-next/push_range.py")
        push_range = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = push_range
        spec.loader.exec_module(push_range)
        found = push_range.commits_of(self.mirror, ["refs/remotes/origin/feat-cmux-next", self.base])
        self.assertEqual(found, [None, self.base])
        self.assert_still_missing()




class SwiftOnlyTrustAndFastPathTests(unittest.TestCase):
    """Swift-only lone python3 pieces skip JS/TS module-closure scanning while preserving every trust guard,
    and the ASCII fold / _tree_index / batch snapshot paths match the slow path on edge cases."""

    def test_real_repo_swift_only_guarded_plan_runs_python_pieces_without_js_closure_refusal(self):
        lint = load_lint(SOURCE)
        head = subprocess.run(["git", "-C", str(SOURCE), "rev-parse", "HEAD"], text=True, capture_output=True,
                              check=True).stdout.strip()
        exists, read = lint.snapshot(SOURCE, head)
        swift_file = "Packages/macOS/CmuxNext/Sources/CmuxNextApp/HistoryControl.swift"
        plan = lint.make_plan(SOURCE, [swift_file], guard_executed=True, exists=exists,
                              trusted_files=[swift_file], sha=head, read=read)
        self.assertEqual(plan.untrusted, [],
                         "a Swift-only push must not be refused over dynamic JS imports in webviews")
        self.assertEqual(list(plan.script_pieces), ["webviews"])
        self.assertTrue(any("check-text-focus-rings.py" in p for p in plan.script_pieces["webviews"]))

    def test_swift_only_guarded_plan_still_refuses_changed_package_json_or_scripts_cmux_next(self):
        lint = load_lint(SOURCE)
        head = subprocess.run(["git", "-C", str(SOURCE), "rev-parse", "HEAD"], text=True, capture_output=True,
                              check=True).stdout.strip()
        exists, read = lint.snapshot(SOURCE, head)
        swift_file = "Packages/macOS/CmuxNext/Sources/CmuxNextApp/HistoryControl.swift"
        for changed_check in ("webviews/package.json", "scripts/cmux-next/check-text-focus-rings.py"):
            with self.subTest(changed_check=changed_check):
                plan = lint.make_plan(SOURCE, [swift_file], guard_executed=True, exists=exists,
                                      trusted_files=[swift_file, changed_check], sha=head, read=read)
                self.assertEqual(len(plan.untrusted), 1)
                self.assertEqual(plan.untrusted[0][0], "webviews")
                self.assertIn(changed_check, plan.untrusted[0][1])
                self.assertEqual(plan.script_pieces, {})

    def test_swift_plus_webviews_change_still_runs_js_executed_sources(self):
        lint = load_lint(SOURCE)
        head = subprocess.run(["git", "-C", str(SOURCE), "rev-parse", "HEAD"], text=True, capture_output=True,
                              check=True).stdout.strip()
        exists, read = lint.snapshot(SOURCE, head)
        files = ["Packages/macOS/CmuxNext/Sources/CmuxNextApp/HistoryControl.swift", "webviews/src/app.ts"]
        with mock.patch.object(lint, "executed_sources", wraps=lint.executed_sources) as spy:
            lint.make_plan(SOURCE, files, guard_executed=True, exists=exists,
                           trusted_files=files, sha=head, read=read)
            self.assertEqual(spy.call_count, 1)

    def test_fold_ascii_fast_path_matches_unicode_slow_path_and_in_node_modules(self):
        import unicodedata

        lint = load_lint(SOURCE)
        slow_fold = lambda s: "".join(c for c in unicodedata.normalize("NFC", s)
                                      if unicodedata.category(c) != "Cf").casefold()
        samples = [chr(cp) for cp in range(128)] + [
            "Packages/macOS/CmuxNext/Sources/App.swift",
            "webviews/Node_Modules/pkg/index.js",
            "webviews/node_\u200cmodules/pkg/index.js",
            "webviews/my_node_modules/pkg/index.js",
            "node_modules",
            "a/node_modules",
            "Cafe\u0301/Stra\u00dfe/\u0130/\ufefffile.ts",
        ]
        for sample in samples:
            self.assertEqual(lint.fold(sample), slow_fold(sample), repr(sample))
        self.assertTrue(lint.in_node_modules("node_modules"))
        self.assertTrue(lint.in_node_modules("a/node_modules"))
        self.assertTrue(lint.in_node_modules("webviews/Node_Modules/pkg/index.js"))
        self.assertTrue(lint.in_node_modules("webviews/node_\u200cmodules/pkg/index.js"))
        self.assertFalse(lint.in_node_modules("webviews/my_node_modules/pkg/index.js"))
        self.assertFalse(lint.in_node_modules("webviews/src/node_modules_helper.ts"))

    def test_snapshot_batch_prefetch_handles_non_utf8_and_missing_blobs_per_file(self):
        lint = load_lint(SOURCE)
        holder = tempfile.mkdtemp(prefix="cmux-snapshot-batch-")
        self.addCleanup(shutil.rmtree, holder, True)
        repo = Path(holder)
        env = {**os.environ, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull}
        run = lambda *args: subprocess.run(["git", "-C", str(repo), *args], env=env, check=True, capture_output=True)
        run("init", "--quiet")
        (repo / "webviews").mkdir()
        (repo / "webviews/package.json").write_bytes(b'{"scripts":{}}\n')
        (repo / "webviews/bad.bin").write_bytes(b"\xff\xfe\x00invalid")
        run("add", "-A")
        run("-c", "user.email=a@b", "-c", "user.name=n", "commit", "--quiet", "-m", "x")
        head = run("rev-parse", "HEAD").stdout.decode().strip()

        exists, read = lint.snapshot(repo, head)
        self.assertTrue(exists("webviews/package.json"))
        read.prefetch(["webviews/package.json", "webviews/bad.bin", "webviews/missing.txt"])
        self.assertEqual(read("webviews/package.json"), '{"scripts":{}}\n')
        with self.assertRaises(ValueError):
            read("webviews/bad.bin")
        with self.assertRaises(SystemExit):
            read("webviews/missing.txt")


    def _make_git_fixture(self, files: dict[str, str]) -> tuple[Path, str]:
        holder = tempfile.mkdtemp(prefix="cmux-prepush-edge-")
        self.addCleanup(shutil.rmtree, holder, True)
        repo = Path(holder)
        env = {**os.environ, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull}
        run = lambda *args: subprocess.run(["git", "-C", str(repo), *args], env=env, check=True, capture_output=True)
        run("init", "--quiet")
        for rel, body in files.items():
            dst = repo / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            dst.write_text(body, encoding="utf-8")
        run("add", "-A")
        run("-c", "user.email=a@b", "-c", "user.name=n", "commit", "--quiet", "-m", "x")
        return repo, run("rev-parse", "HEAD").stdout.decode().strip()

    def test_batch_read_blobs_and_commit_files_handle_missing_path_with_space(self):
        lint = load_lint(SOURCE)
        repo, sha = self._make_git_fixture({"webviews/package.json": "{}"})
        res = lint._batch_read_blobs(repo, sha, ["webviews/missing file.py", "webviews/package.json"])
        self.assertIsNone(res["webviews/missing file.py"])
        self.assertEqual(res["webviews/package.json"], b"{}")
        cf = lint.CommitFiles(repo, sha)
        try:
            self.assertIsNone(cf.read("webviews/missing file.py"))
            self.assertEqual(cf.read("webviews/package.json"), b"{}")
        finally:
            cf.close()

    def test_executed_sources_follows_depth1_parent_import_to_repo_root(self):
        lint = load_lint(SOURCE)
        repo, sha = self._make_git_fixture({
            "package.json": "{\"main\": \"./root-helper.ts\"}",
            "root-helper.ts": "export const ok = 1;\n",
            "webviews/package.json": "{\"scripts\": {\"check\": \"bun run vite.config.ts\"}}",
            "webviews/vite.config.ts": "import x from '../';\nexport default x;\n",
        })
        pkg = next(p for p in lint.SCRIPT_PACKAGES if p.directory == "webviews")
        scripts = {"check": "bun run vite.config.ts"}
        reached, problems = lint.executed_sources(repo, sha, pkg, scripts)
        self.assertEqual(problems, [])
        self.assertIn("package.json", reached)
        self.assertIn("root-helper.ts", reached)

_IN_PARALLEL_WORKER = False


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


def _prewarm_web_lint_fixture(method_name: str) -> None:
    case = WebLintPrePushTests(method_name)
    case.setUp()
    case.doCleanups()


def _run_one_web_lint_test(item: tuple[str, str]) -> tuple[int, list[tuple[str, str]], list[tuple[str, str]], int, int, int]:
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


def _run_parallel_web_lint(unittest_shard, shard: tuple[int, int] | None) -> int:
    t0 = time.perf_counter()
    loader = unittest.defaultTestLoader
    all_tests: dict[str, tuple[str, str]] = {}
    for obj in list(globals().values()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            for method in loader.getTestCaseNames(obj):
                tid = f"{obj.__module__}.{obj.__qualname__}.{method}"
                all_tests[tid] = (obj.__name__, method)

    relpath = unittest_shard.suite_relpath(__name__)
    timings_ms = unittest_shard.load_suite_timings(relpath)
    if shard is not None:
        index, count = shard
        buckets, loads, algo = unittest_shard.partition_test_ids(sorted(all_tests.keys()), count, timings_ms)
        selected_ids = buckets[index - 1]
        extra = f" ({algo}, est={loads[index - 1] / 1000.0:.2f}s)" if algo in ("kk", "lpt") else f" ({algo})"
        print(f"shard {index}/{count}{extra}: {len(selected_ids)} of {len(all_tests)} tests", file=sys.stderr)
        if not selected_ids:
            return 0
    else:
        selected_ids = sorted(all_tests.keys())

    # Longest tests first (LPT) using recorded timings so tail stragglers start immediately.
    selected_ids.sort(
        key=lambda tid: (-timings_ms.get(unittest_shard.normalize_test_key(tid), 1000), tid)
    )
    work = [all_tests[tid] for tid in selected_ids]

    cpus = _available_cpus()
    if shard is not None:
        _, count = shard
        workers = min(len(work), max(2, min(cpus // max(count, 1), 4)))
    else:
        workers = min(len(work), min(cpus, 8))

    # Pre-warm the shared fixture template once before fork() so zero workers rebuild it.
    _first_wl = next((m for c, m in work if c == "WebLintPrePushTests"), None)
    if _first_wl is None and any(c == "TuiBindingsTests" for c, _ in work):
        _first_wl = loader.getTestCaseNames(WebLintPrePushTests)[0]
    if _first_wl is not None:
        _prewarm_web_lint_fixture(_first_wl)

    total_run = 0
    all_failures: list[tuple[str, str]] = []
    all_errors: list[tuple[str, str]] = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    global _IN_PARALLEL_WORKER
    _IN_PARALLEL_WORKER = True
    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_web_lint_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    finally:
        pool.close()
        pool.join()
        _IN_PARALLEL_WORKER = False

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
    import unittest_shard

    _rest_argv, _shard = unittest_shard.parse_shard(sys.argv)
    if (
        len(_rest_argv) == 1
        and os.environ.get("TEST_WEB_LINT_PREPUSH_SERIAL") != "1"
        and _available_cpus() > 1
        and len(threading.enumerate()) == 1
        and hasattr(os, "fork")
    ):
        sys.exit(_run_parallel_web_lint(unittest_shard, _shard))
    unittest_shard.main()
