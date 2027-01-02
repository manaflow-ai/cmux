#!/usr/bin/env python3
"""The pre-push hook refuses a push that adds a cmux-next static-check violation.

Each test builds a throwaway repository with the real hook installer, the real
scripts/cmux-next checks and a small CmuxNext package, then pushes to a bare
`origin` through the real `git push`, so the installed trusted hook copy is what
runs. The base already carries a `try!` (base debt): only what a push adds counts.
"""
from __future__ import annotations

import atexit
import codecs
import contextlib
import importlib.util
import io
import json
import multiprocessing
import sys
import os
from pathlib import Path
import shutil
import signal
import subprocess
import tempfile
import threading
import time
import unittest
import unittest.mock
import urllib.request


def _load_git_fixture_env():
    """tests/git_fixture_env.py by path, so `python3 -I` (no script folder on sys.path) runs this file too."""
    spec = importlib.util.spec_from_file_location("git_fixture_env", Path(__file__).resolve().parent / "git_fixture_env.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)  # importing it disables git auto maintenance
    return module


git_fixture_env = _load_git_fixture_env()
_process_gone_spec = importlib.util.spec_from_file_location("process_gone", Path(__file__).resolve().parent / "process_gone.py")
process_gone = importlib.util.module_from_spec(_process_gone_spec)
_process_gone_spec.loader.exec_module(process_gone)


SOURCE = Path(__file__).resolve().parents[1]
CLASSIC_IDS_TSV_MAX_ROWS = 477  # RFD 0212: frozen at the split; it may only fall
INSTALLER = "scripts/install-git-hooks.sh"
GATE = "scripts/cmux-next/prepush-gate.py"

# The fixture is a developer's own push: GITHUB_ACTIONS (set on CI) would turn the guardrails off in the hook
# (prepush-gate.py runs them locally only), and the tests that expect a guardrails line would fail only on CI.
AGENT_VARS = ("CMUX_AGENT", "CMUX_REQUIRE_FORMATTERS", "CI", "CLAUDECODE", "CODEX_CI", "CODEX_THREAD_ID",
              "CODEX_SANDBOX", "CMUX_WEB_LINT_SKIP_REASON", "CMUX_NEXT_CHECKS_SKIP_REASON",
              "CMUX_GUARDRAILS_SKIP_REASON", "GITHUB_ACTIONS")
PKG = "Packages/macOS/CmuxNext"
# The pinned tools are downloaded once per machine; the fixture HOME must not hide that cache.
if os.uname().sysname == "Darwin":
    TOOLS = Path.home() / "Library" / "Caches" / "cmux-lint-tools"
else:
    TOOLS = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache")) / "cmux-lint-tools"
TOOLS = Path(os.environ.get("CMUX_LINT_TOOLS_DIR", TOOLS))


def load_gate_tools():
    """scripts/cmux-next/prepush-gate.py as a module, from this checkout."""
    gate = sys.modules.get('prepush_gate')  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)
    if gate is None:
        spec = importlib.util.spec_from_file_location('prepush_gate', SOURCE / "scripts/cmux-next/prepush-gate.py")
        gate = importlib.util.module_from_spec(spec)
        sys.modules['prepush_gate'] = gate
        spec.loader.exec_module(gate)
    return gate


def _pinned_swiftformat() -> Path:
    """The pinned SwiftFormat the gate downloads into TOOLS (scripts/cmux-next/lint-tools.lock, this platform)."""
    gate = sys.modules.get('prepush_gate')  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)
    if gate is None:
        spec = importlib.util.spec_from_file_location('prepush_gate', SOURCE / "scripts/cmux-next/prepush-gate.py")
        gate = importlib.util.module_from_spec(spec)
        sys.modules['prepush_gate'] = gate
        spec.loader.exec_module(gate)
    row = gate.read_lock(SOURCE / "scripts/cmux-next/lint-tools.lock").get("swiftformat")
    if row is None:
        return TOOLS / "swiftformat-unpinned-on-this-platform" / "swiftformat"
    return TOOLS / f"swiftformat-{row[0]}-{gate.platform_key()}" / "swiftformat"


SWIFTFORMAT = _pinned_swiftformat()
# These tests run the real pinned binary through the real hook; they do not download it (the gate would).
NEEDS_SWIFTFORMAT = unittest.skipUnless(
    SWIFTFORMAT.is_file() and os.access(SWIFTFORMAT, os.X_OK),
    f"the pinned SwiftFormat is not installed at {SWIFTFORMAT} (any push through the hook downloads it once)")
# One `consecutiveBlankLines` hit (scripts/cmux-next/lint/swiftformat.conf): a rule the SwiftLint layer does not have,
# so only the SwiftFormat layer can refuse it, and nothing any other check refuses.
SWIFTFORMAT_HIT = """struct Fresh {
    func a() -> Int { 1 }


    func b() -> Int { 2 }
}
"""
SWIFTFORMAT_CLEAN = SWIFTFORMAT_HIT.replace("\n\n\n", "\n\n")

PACKAGE = """// swift-tools-version: 6.2
import PackageDescription
let uiSwiftSettings: [SwiftSetting] = [.defaultIsolation(MainActor.self)]
let package = Package(
    name: "CmuxNext",
    targets: [
        .target(name: "CmuxNextApp", swiftSettings: uiSwiftSettings),
        .target(name: "CmuxNextKit", swiftSettings: uiSwiftSettings),
    ]
)
"""
APP = """import Foundation
func start() { ChildSignalDefaults.installAppSignalPolicy() }
"""
OLD = """import Foundation
struct Old {
    let regex = try! NSRegularExpression(pattern: "a+")
    func name() -> String { "old" }
}
"""
NEW_WITH_TRY = """import Foundation
struct Fresh {
    func load(_ url: URL) -> Data {
        try! Data(contentsOf: url)
    }
}
"""
NEW_WITH_UNOWNED = """import Foundation
final class Owner {}
final class Fresh {
    unowned let owner: Owner
    init(owner: Owner) { self.owner = owner }
}
"""
# A forced try in a stored property keeps this fixture independent of the guardrails.
NEW_WITH_TRY_ONLY = """import Foundation
struct Fresh {
    private let pattern = try! NSRegularExpression(pattern: "a+")
}
"""
# Clean for the scanners and the guardrails: the read goes through the checked seam (CmuxNextCompat/Threading)
# off the main thread.
NEW_CLEAN = """import Foundation
struct Fresh {
    func load(_ url: URL) async throws -> Data {
        try await Task.detached(priority: .utility) { try Data(blockingContentsOf: url) }.value
    }
}
"""

# A guardrails main-async hit (guardrails.py), not a scanner one.
MAIN_HOP = """func hop() {
    DispatchQueue.main.async { print(1) }
}
"""

# Shared.swift: SHARED_DEBT at the top (base debt upstream later removes), SHARED_MORE far below it (what the
# branch adds: a try! of the same text and a main hop), so the merge has no conflict.
SHARED = """import Foundation
struct Shared {{
{debt}    func name() -> String {{ "shared" }}
    func a() -> Int {{ 1 }}
    func b() -> Int {{ 2 }}
    func c() -> Int {{ 3 }}
    func d() -> Int {{ 4 }}
    func e() -> Int {{ 5 }}
{more}}}
"""
SHARED_DEBT = """    let regex = try! NSRegularExpression(pattern: "a+")
    func hop() {
        DispatchQueue.main.async { print(1) }
    }
"""
SHARED_MORE = """    func branch() -> Int {
        let regex = try! NSRegularExpression(pattern: "a+")
        DispatchQueue.main.async { print(2) }
        return regex.numberOfCaptureGroups
    }
"""

INTENT = """import AppIntents
struct RecordChiefVoiceNoteIntent: AppIntent {
    static let title: LocalizedStringResource = "Record Voice Note for Chief"
    static let description = IntentDescription("It is transcribed on this device and sent to your Chief.")
}
"""

# copy_sources -> (base_dir_path, raw_root_str, resolved_root_str, creator_pid)
# Plain mkdtemp + PID-checked atexit cleanup (never TemporaryDirectory, whose weakref.finalize
# would delete the shared base directory when a forked worker exits).
_BASE_FIXTURES: dict[object, tuple[Path, str, str, int]] = {}


def _cleanup_base_fixtures() -> None:
    pid = os.getpid()
    for base_dir, _, _, creator_pid in list(_BASE_FIXTURES.values()):
        if creator_pid == pid:
            shutil.rmtree(base_dir, ignore_errors=True)


atexit.register(_cleanup_base_fixtures)


def _relocate_git_metadata(repo: Path, old_raw: str, old_real: str, new_root: Path) -> None:
    """Update the two files inside .git/ where install-git-hooks.sh / git fetch record the fixture root."""
    new_raw = str(new_root)
    new_real = str(new_root.resolve())
    for rel in (".git/config", ".git/FETCH_HEAD"):
        target = repo / rel
        if not target.is_file():
            continue
        text = target.read_text(encoding="utf-8", errors="surrogateescape")
        updated = text
        if old_real != new_real:
            updated = updated.replace(old_real, new_real)
        if old_raw != old_real and old_raw != new_raw:
            updated = updated.replace(old_raw, new_raw)
        if updated != text:
            target.write_text(updated, encoding="utf-8", errors="surrogateescape")
    lock_file = repo / ".git" / "cmux-git-hooks" / "install.lock"
    try:
        lock_file.unlink()
    except FileNotFoundError:
        pass
_refresh_checks_spec = importlib.util.spec_from_file_location("refresh_checks_for_gate_tests",
                                                              SOURCE / "scripts/git-hooks/refresh_checks.py")
refresh_checks = importlib.util.module_from_spec(_refresh_checks_spec)
_refresh_checks_spec.loader.exec_module(refresh_checks)


def clone_copy(source, destination):
    """shutil.copytree's copy_function: each fixture shares its files' blocks with the base (an APFS clone or a
    reflink) instead of writing them again; every test copied the repository, its origin and the checks (2026-12-11)."""
    refresh_checks.clone_file(Path(source), Path(destination))
    return destination


class CheckoutCopyClonesTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform == "darwin", "APFS clones: the CI Macs' file system")
    def test_the_installed_checks_share_the_checkouts_blocks(self):
        # 2026-12-11: every install wrote the checks (1,274 files, 23 MB) again, and the gate tests install one per
        # test, so a run filled a Mac's disk. The install clones each file; a plain copy is the fallback only.
        with tempfile.TemporaryDirectory(prefix="cmux-clone-copy-") as root:
            source, destination = Path(root) / "source.py", Path(root) / "copy.py"
            source.write_text("VALUE = 1\n")
            os.chmod(source, 0o755)
            with unittest.mock.patch.object(refresh_checks.shutil, "copy2", side_effect=AssertionError("copied")):
                refresh_checks.clone_file(source, destination)
            self.assertEqual(destination.read_text(), "VALUE = 1\n")
            self.assertEqual(destination.stat().st_mode & 0o777, 0o755)
            source.write_text("VALUE = 2\n")  # copy-on-write: the trusted copy never follows the checkout
            self.assertEqual(destination.read_text(), "VALUE = 1\n")

    def test_a_file_system_without_clones_still_gets_a_copy(self):
        with tempfile.TemporaryDirectory(prefix="cmux-clone-copy-") as root:
            source, destination = Path(root) / "source.py", Path(root) / "copy.py"
            source.write_text("VALUE = 1\n")
            with unittest.mock.patch.object(refresh_checks, "_CLONEFILE", False), \
                    unittest.mock.patch.object(refresh_checks.fcntl, "ioctl", side_effect=OSError("no reflinks")):
                refresh_checks.clone_file(source, destination)
            self.assertEqual(destination.read_text(), "VALUE = 1\n")


class PrePushGateTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="cmux-prepush-gate-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.repo = self.root / "repository"
        self.origin = self.root / "origin.git"
        self.global_config = self.root / "gitconfig"
        # The pushes below go into a local bare origin, whose receive-pack reads only config files (git_fixture_env).
        self.global_config.write_text("[user]\n\tname = Fixture\n\temail = fixture@example.com\n"
                                      + git_fixture_env.CONFIG_FILE_OPT_OUT)
        self.env = {key: value for key, value in os.environ.items()
                    if not key.startswith("GIT_") and key not in AGENT_VARS}
        self.env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=str(self.global_config),
                        HOME=str(self.root), CMUX_LINT_TOOLS_DIR=str(TOOLS),
                        # An idle host for the hook: on a busy one it leaves the CI layers to CI (--defer-ci-layers).
                        CMUX_PREPUSH_CPU_BUSY_FOR_TEST="0")
        git_fixture_env.without_auto_maintenance(self.env)

        # The base (repository, origin, and installed git hooks) is the same for every test of a class's
        # copy_sources: built and installed once per process, then cloned and path-relocated per test.
        base = _BASE_FIXTURES.get(type(self).copy_sources)
        if base is None or not base[0].is_dir():
            git_fixture_env.init_repo(self.origin, "--bare", "--initial-branch=feat-cmux-next", env=self.env)
            self.repo.mkdir()
            self.git("init", "--quiet", "--initial-branch=feat-cmux-next")
            self.git("remote", "add", "origin", str(self.origin))
            self.copy_sources()
            self.write(f"{PKG}/Package.swift", PACKAGE)
            self.write(f"{PKG}/Sources/CmuxNextApp/CmuxNextApp.swift", APP)
            self.write(f"{PKG}/Sources/CmuxNextKit/Old.swift", OLD)  # base debt: one try! already there
            self.commit("base")
            self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
            self.git("fetch", "--quiet", "origin")
            installed = subprocess.run(["bash", INSTALLER], cwd=self.repo, env=self.env, text=True, capture_output=True)
            self.assertEqual(installed.returncode, 0, installed.stderr)
            base_dir = Path(tempfile.mkdtemp(prefix="cmux-prepush-gate-base-"))
            for name in (self.repo.name, self.origin.name):
                shutil.copytree(self.root / name, base_dir / name, symlinks=True, copy_function=clone_copy)
            _BASE_FIXTURES[type(self).copy_sources] = (base_dir, str(self.root), str(self.root.resolve()), os.getpid())
        else:
            base_dir, old_raw, old_real, _ = base
            for name in (self.repo.name, self.origin.name):
                shutil.copytree(base_dir / name, self.root / name, symlinks=True, copy_function=clone_copy)
            _relocate_git_metadata(self.repo, old_raw, old_real, self.root)

    def copy_sources(self):
        tracked = subprocess.run(["git", "-C", str(SOURCE), "ls-files", "scripts/cmux-next"],
                                 text=True, capture_output=True, check=True).stdout.split()
        checks = [p for p in tracked if "/" not in p[len("scripts/cmux-next/"):] or p.startswith("scripts/cmux-next/lint/")]
        for relative in (
            "scripts/git-hooks",
            INSTALLER,
            "scripts/web_lint_prepush.py",
            "scripts/ci/base_merge_warning.py",
            "scripts/ci/workflow_job_bounds.py",
            "scripts/ci/check_reusable_workflow_permissions.py",
            "scripts/ci/github_release_download.py",
            "scripts/ci/deadline_http.py",
            # The generated-file check the gate runs (GENERATED_CHECK) and the helper it imports from beside itself.
            "scripts/ci/generated_files_guard.py",
            "scripts/ci/ci_process_tree.py",
            "scripts/web-lint.sh",
            "scripts/merge-xcstrings.py",
            "scripts/merge-pbxproj.py",
            "scripts/merge-baseline.py",
            "scripts/merge-daemon-capabilities.py",
            "scripts/merge-insertions.py",
            "scripts/merge-cargo-lock.py",
            "scripts/ci/merge_main_resolver.py",
            "scripts/ci/validate_test_execution_registry.py",
            "scripts/ci/test_execution_registry.py",
            "scripts/ci/workload_entrypoints.py",
            "scripts/normalize-pbxproj.py",
            "scripts/webviews_bun_version.py",
            "scripts/swift_source_mask.py",
            # The profanity phase's check and its word list (checks-copy-inputs).
            "scripts/check-profanity.py",
            "scripts/profanity",
            # The What's New validator the highlights layer runs (origin/feat-cmux-next's copy for the hook).
            "scripts/whats-new/digest.py",
            "scripts/whats-new/validate.py",
            # Context files two scanners read (the gate's CONTEXT): without them "Motion and colour tokens" and
            # "Browser chrome icons" crashed alike in both trees, which the gate used to subtract as no finding. It
            # now refuses a check that gave no verdict, so the fixture gives them their inputs.
            "schemas/motion-scale/motion-scale.json",
            f"{PKG}/Sources/CmuxNextIcons/IconName+Members.swift",
            f"{PKG}/Sources/CmuxNextIcons/Resources/icon-catalog.json",
            *checks,
        ):
            source, target = SOURCE / relative, self.repo / relative
            if not source.exists():
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            if source.is_dir():
                shutil.copytree(source, target, copy_function=clone_copy)
            else:
                clone_copy(source, target)

    def git(self, *args, check=True):
        return subprocess.run(["git", "-C", str(self.repo), *args], env=self.env,
                              text=True, capture_output=True, check=check)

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

    def remote_head(self):
        return subprocess.run(["git", "-C", str(self.origin), "rev-parse", "feat-cmux-next"],
                              env=self.env, text=True, capture_output=True).stdout.strip()

    def remote_head_of(self, ref):
        return subprocess.run(["git", "-C", str(self.origin), "rev-parse", ref],
                              env=self.env, text=True, capture_output=True).stdout.strip()

    def push_ref(self, ref, *flags, **env):
        return subprocess.run(["git", "-C", str(self.repo), "push", *flags, "origin", ref],
                              env={**self.env, **env}, text=True, capture_output=True)

    def test_a_push_that_changes_the_perf_cron_never_runs_its_tests_in_the_hook(self):
        # The hook never runs code the push controls (docs/contributor-verification.md, trust boundary). The perf
        # cron's unit tests are the pushed head's own code, so the hook names them and the command to run them on
        # code the person trusts; it never runs them, whatever they hold.
        marker = self.root / "pushed-code-ran"
        self.write("scripts/cmux-next/perf-cron.py", "VALUE = 1\n")
        self.write("scripts/cmux-next/tests/test_perf_cron.py",
                   f"import unittest\nopen({str(marker)!r}, 'w').close()\n"
                   "class T(unittest.TestCase):\n    def test_ok(self):\n        pass\n")
        self.commit("change the perf cron")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(marker.exists(), "the hook ran the pushed head's perf cron tests")
        self.assertIn("perf cron", result.stderr)
        self.assertIn("python3 -I -m unittest discover -s scripts/cmux-next/tests -p 'test_perf_cron*.py'",
                      result.stderr, "must say how to run them")

    def test_the_hook_refuses_a_profane_line_in_its_own_phase(self):
        # CLAUDE.md: no profanity in code, comments or commit messages. The checks copy's check-profanity.py judges the
        # push's net added lines; the word is ROT13 here so this file passes the check.
        self.write("docs/notes.md", "this is " + codecs.decode("fuvg", "rot13") + "\n")
        self.commit("notes")

        result = self.push()

        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("pre-push: refused in profanity", result.stderr)
        self.assertIn("docs/notes.md:1:", result.stdout + result.stderr)

    def test_the_hook_names_each_phase_time_and_what_to_do_next(self):
        # 2026-11-09 (push-reliability): pushes took 34-98 s, and an agent could not tell a slow hook from a slow
        # git or GitHub. The hook prints each phase's time and its total, then says what a failure after it means.
        self.kit("Fresh", NEW_CLEAN)
        self.commit("clean")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        times = [line for line in result.stderr.splitlines() if line.startswith("pre-push: hook times: ")]
        self.assertEqual(len(times), 1, result.stderr)
        for phase in ("fast-tier", "profanity", "web-lint", "cmux-next-gate", "base-merge-warning", "total"):
            self.assertIn(phase, times[0])
        self.assertIn("a failure after this line is git or GitHub", result.stderr)
        self.assertIn("Retry a failed push", result.stderr)

        self.kit("Refused", self.with_try("Refused"))
        self.commit("adds a try!")

        result = self.push()

        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        times = [line for line in result.stderr.splitlines() if line.startswith("pre-push: hook times: ")]
        self.assertEqual(len(times), 1, result.stderr)
        self.assertIn("cmux-next-gate", times[0], "the phase that refused is named with its time")
        self.assertIn("pre-push: refused in cmux-next-gate", result.stderr)
        self.assertIn("do not retry", result.stderr)

    def test_a_ui_font_check_stopped_by_its_read_guard_refuses_the_push(self):
        # Review of #39838: the check stops ("reads X, which is not in INPUTS") on a read outside INPUTS. The base pass
        # and the head pass print the same line, so the gate's base/head diff hid it, and the push went through with
        # the check not run. The gate must refuse with the guard's message.
        snapshot = Path(self.git("config", "--get", "core.hooksPath").stdout.strip()) / "cmux-next-checks"
        installed = snapshot.resolve() / "check-ui-font.py"
        entry = "def check_tree(tree: Tree) -> list[str]:\n"
        text = installed.read_text()
        self.assertIn(entry, text)
        installed.write_text(text.replace(entry, entry + '    tree.read("README.md")\n', 1))
        before = self.remote_head()
        self.write("webviews/src/pages/shared/desktop.css", "/* a webviews change */\n")
        self.commit("a webviews change")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before)
        self.assertIn("README.md, which is not in INPUTS", output)

    def test_the_ui_font_check_runs_only_on_a_push_that_changes_what_it_reads(self):
        # 2026-11-09 (push-reliability): check-ui-font.py reads every webviews/src and Native/OptChat source at the
        # base and again at the head (4268 files on feat-cmux-next). On a push that changed one Python file it took
        # 9.6 s of the gate's 18.8 s, and in this blob:none clone each source blob the clone lacks costs one
        # on-demand fetch (5-8 s measured, 16 missing at the feat tip). A push that changes none of the files it
        # reads cannot change what it finds.
        snapshot = Path(self.git("config", "--get", "core.hooksPath").stdout.strip()) / "cmux-next-checks"
        installed = snapshot.resolve() / "check-ui-font.py"
        runs = self.root / "ui-font-runs"
        # The marker is in check_tree, so it counts the check's passes, not the gate asking it what it reads.
        entry = "def check_tree(tree: Tree) -> list[str]:\n"
        text = installed.read_text()
        self.assertIn(entry, text)
        installed.write_text(text.replace(entry, f"{entry}    open({str(runs)!r}, 'a').write('ran\\n')\n", 1))
        self.kit("Fresh", NEW_CLEAN)
        self.commit("a Swift change only")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(runs.exists(), "the hook ran the UI font check on a push that changes none of its inputs")

        self.write("webviews/src/pages/shared/desktop.css", "/* a webviews change */\n")
        self.commit("a webviews change")

        result = self.push()

        self.assertTrue(runs.exists(), "a push that changes a file the UI font check reads must run it\n"
                        + result.stdout + result.stderr)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)  # the next push holds only its own change

        # A push that changes the check itself runs it too (review of #39765).
        runs.unlink()
        self.write("scripts/cmux-next/check-ui-font.py",
                   (self.repo / "scripts/cmux-next/check-ui-font.py").read_text() + "\n# a change to the check\n")
        self.commit("a change to the UI font check only")

        result = self.push()

        self.assertTrue(runs.exists(), "a push that changes check-ui-font.py must run it\n"
                        + result.stdout + result.stderr)

    def test_ci_advisory_names_an_arch_and_a_guardrails_violation_as_warnings_and_keeps_the_exit_code(self):
        # CI never runs the arch ratchet or the guardrails line rules (the 2026-10-23 no-new-CI rule, since lifted), so a push that
        # skipped the hook landed them unseen. --advisory (the fast gates' prepush gate) names each finding as a
        # ::warning on its file and line and a summary row; the gate's exit code is what it is without it.
        self.copy_arch_rules()
        self.kit("Cache", "final class Cache {\n    var hits = 0\n    static let shared = Cache()\n}\n")
        self.kit("Hop", MAIN_HOP)
        self.commit("adds a stateful singleton and a main hop")
        summary = self.root / "step-summary.md"
        env = {**self.env, "GITHUB_ACTIONS": "true", "GITHUB_STEP_SUMMARY": str(summary)}
        args = ["--base", "origin/feat-cmux-next", "--head", "HEAD"]
        plain = subprocess.run(["python3", "-I", GATE, *args], cwd=self.repo, env=env, text=True, capture_output=True)
        advised = subprocess.run(["python3", "-I", GATE, *args, "--advisory"], cwd=self.repo, env=env, text=True,
                                 capture_output=True)
        output = advised.stdout + advised.stderr
        self.assertEqual(advised.returncode, 0, output)
        self.assertEqual(advised.returncode, plain.returncode, plain.stdout + plain.stderr)
        self.assertNotIn("::warning", plain.stdout, "without --advisory CI shows nothing new")
        self.assertNotIn("prepush-advisory-receipt:", plain.stdout)
        kit = f"{PKG}/Sources/CmuxNextKit"
        self.assertRegex(advised.stdout, rf"::warning file={kit}/Cache\.swift,line=3,title=prepush advisory \(arch "
                                         r"ratchet\) \[stateful_singletons\]::", output)
        self.assertRegex(advised.stdout, rf"::warning file={kit}/Hop\.swift,line=2,title=prepush advisory \(guardrails "
                                         r"line rules\) \[main-async\]::", output)
        table = summary.read_text()
        self.assertIn("| arch ratchet | 1 finding(s)", table)
        self.assertIn("| guardrails line rules | 1 finding(s)", table)
        self.assertIn("| What's New pictures | clean", table)
        self.assertRegex(table, r"\| SwiftFormat \| (clean|skipped: |\d+ finding)")

    def copy_arch_rules(self):
        """The checkout's arch_rules/ (copy_sources copies only the top-level checks): without it the ratchet warns that
        no rule module ran, which the advisory rightly reports as incomplete."""
        shutil.copytree(SOURCE / "scripts/cmux-next/arch_rules", self.repo / "scripts/cmux-next/arch_rules",
                        dirs_exist_ok=True)

    def advisory_run(self, deadline=None):
        summary = self.root / "step-summary.md"
        env = {**self.env, "GITHUB_ACTIONS": "true", "GITHUB_STEP_SUMMARY": str(summary)}
        if deadline is not None:
            env["CMUX_PREPUSH_ADVISORY_SECONDS"] = str(deadline)
        started = time.monotonic()
        result = subprocess.run(["python3", "-I", GATE, "--base", "origin/feat-cmux-next", "--head", "HEAD", "--advisory"],
                                cwd=self.repo, env=env, text=True, capture_output=True, timeout=300)
        return result, time.monotonic() - started, (summary.read_text() if summary.exists() else "")

    def test_ci_advisory_that_stalls_is_killed_at_its_deadline_with_its_process_group_and_the_gate_passes(self):
        # Codex review of #40811 (F1): the advisory ran on a daemon thread, but a stalled check's executor workers are
        # joined at interpreter exit, so the gate's 600 s watchdog failed a gate that had passed. The advisory is a
        # child in its own process group: at its deadline the whole group is killed and the gate's exit code stands.
        mark = self.root / "stalled-pgid"
        self.write("scripts/cmux-next/arch-ratchet.py",
                   "import concurrent.futures, os, subprocess\n"
                   "def push_refusals(repo, ranges, upstream_ref=None):\n"
                   "    pool = concurrent.futures.ThreadPoolExecutor(max_workers=1)\n"
                   "    pool.submit(subprocess.run, ['sleep', '300'])\n"
                   f"    open({str(mark)!r}, 'w').write(str(os.getpgrp()))\n"
                   "    subprocess.run(['sleep', '300'])\n"
                   "    return [], []\n")
        self.kit("Fresh", NEW_CLEAN)
        self.commit("clean")
        result, elapsed, table = self.advisory_run(deadline=3)
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertLess(elapsed, 3 + 60, output)
        self.assertIn("::warning title=prepush advisory timed out::", result.stdout, output)
        self.assertIn("| arch ratchet | incomplete: timed out after 3s |", table)
        pgid = int(mark.read_text())
        self.assertNotEqual(pgid, os.getpgrp(), "the advisory runs in its own process group")
        self.assertTrue(process_gone.group_died(pgid), f"process group {pgid} outlived the gate")

    def test_ci_advisory_marks_a_layer_whose_rule_failed_incomplete_and_names_the_failure(self):
        # Codex review of #40811 (F2): the checkers' own failure notes were dropped, so a broken rule read "clean".
        self.copy_arch_rules()
        self.write("scripts/cmux-next/arch_rules/fixture_boom.py",
                   "def check(base, head, changes):\n    raise RuntimeError('fixture boom')\n")
        self.kit("Fresh", NEW_CLEAN)
        self.commit("clean")
        result, _, table = self.advisory_run()
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertRegex(table, r"\| arch ratchet \| incomplete: 0 finding\(s\), 1 check\(s\) did not run", output)
        self.assertNotIn("| arch ratchet | clean", table)
        self.assertIn("::warning title=prepush advisory (arch ratchet) incomplete::arch-ratchet: WARNING: arch rule "
                      "fixture_boom failed (RuntimeError: fixture boom)", result.stdout, output)

    def kit(self, name, text):
        self.write(f"{PKG}/Sources/CmuxNextKit/{name}.swift", text)

    def with_try(self, name):
        return NEW_WITH_TRY.replace("Fresh", name)

    def base_gains_debt(self, extra=""):
        """Someone else lands a try! (and EXTRA) on feat-cmux-next past the hook (--no-verify); this clone
        fetches it."""
        self.git("checkout", "--quiet", "feat-cmux-next")
        self.kit("BaseDebt", self.with_try("BaseDebt") + extra)
        self.commit("someone else's debt on the base")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")

    def pushed_topic(self, text):
        """A topic branch pushed once past the hook, its one commit carrying TEXT in Earlier.swift."""
        self.git("checkout", "--quiet", "-b", "topic")
        self.kit("Earlier", text)
        self.commit("topic work pushed before")
        first = self.push_ref("topic", "--no-verify")
        self.assertEqual(first.returncode, 0, first.stdout + first.stderr)

    def test_a_rebased_branch_is_judged_on_its_own_commits_not_the_base_it_moved_onto(self):
        # A branch pushed once on the old base, then rebased onto a base that gained debt (a try! someone else
        # pushed with --no-verify). The remote head is still the pre-rebase commit: its merge base with the new
        # head is the old base, so a range from there would judge the base commits the rebase brought in.
        self.pushed_topic(APP.replace("CmuxNextApp", "Earlier"))
        self.base_gains_debt()
        self.git("checkout", "--quiet", "topic")
        self.kit("Topic", self.with_try("Topic"))
        self.commit("the branch's own try!")
        self.git("rebase", "--quiet", "origin/feat-cmux-next")
        self.assertNotEqual(self.git("merge-base", "HEAD", self.remote_head_of("topic")).stdout.strip(),
                            self.git("rev-parse", "origin/feat-cmux-next").stdout.strip(),
                            "control: the remote head sits on the old base")

        refused = self.push_ref("topic", "--force")

        output = refused.stdout + refused.stderr
        self.assertNotEqual(refused.returncode, 0, output)
        self.assertIn("Topic.swift", output, "the rebased commit's own try! is judged")
        self.assertNotIn("BaseDebt.swift", output, "a base commit the rebase brought in is not the branch's")

        self.git("reset", "--quiet", "--hard", "HEAD~1")  # the same rebase without the branch's own try!

        clean = self.push_ref("topic", "--force")

        output = clean.stdout + clean.stderr
        self.assertEqual(clean.returncode, 0, output)
        self.assertNotIn("BaseDebt.swift", output)

    def test_a_force_push_over_a_remote_head_this_clone_does_not_have_is_bounded_by_the_tracking_ref(self):
        # The branch pushed debt once (Earlier.swift); another clone then force pushed the branch, and this clone
        # never fetched it. This clone's tracking ref still says the remote had Earlier.swift's commit.
        self.pushed_topic(self.with_try("Earlier"))
        other = self.root / "other"
        subprocess.run(["git", "clone", "--quiet", "--branch", "topic", str(self.origin), str(other)], env=self.env,
                       check=True, capture_output=True)
        (other / "README").write_text("rewritten elsewhere\n")
        for args in (("add", "-A"), ("commit", "--quiet", "--no-verify", "--amend", "-m", "rewritten elsewhere"),
                     ("push", "--quiet", "--no-verify", "--force", "origin", "topic")):
            subprocess.run(["git", "-C", str(other), *args], env=self.env, check=True, capture_output=True)
        self.assertNotEqual(self.remote_head_of("topic"), self.git("rev-parse", "origin/topic").stdout.strip())
        self.kit("New", self.with_try("New"))
        self.commit("the push's own try!")

        refused = self.push_ref("topic", "--force")

        output = refused.stdout + refused.stderr
        self.assertNotEqual(refused.returncode, 0, output)
        self.assertIn("New.swift", output)
        self.assertNotIn("Earlier.swift", output, "the tracking ref says the remote had that commit")
        self.assertIn("is not in this clone", output)

    def test_a_first_push_of_two_commits_without_the_upstream_ref_judges_both(self):
        # A clone without origin/feat-cmux-next (a single-branch clone of another branch): the first push of a new
        # branch is bounded by the remote's other refs, never by HEAD~1 alone.
        self.pushed_topic(APP.replace("CmuxNextApp", "Earlier"))
        self.git("update-ref", "-d", "refs/remotes/origin/feat-cmux-next")
        self.git("checkout", "--quiet", "-b", "fresh", "feat-cmux-next")
        self.kit("First", self.with_try("First"))
        self.commit("first commit, with the debt")
        self.kit("Second", NEW_CLEAN.replace("Fresh", "Second"))
        self.commit("second commit, clean")

        result = self.push_ref("fresh")

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn("First.swift", output, "the first of a new branch's two commits is the push's own")
        self.assertIn("2 own commit(s)", output)

    def test_a_push_nothing_bounds_defers_to_ci_and_says_what_to_fetch(self):
        # No ref of the remote at all in this clone: nothing can tell the push's own commits (one line per ref, no
        # traceback), and nothing judges HEAD~1 alone. The cmux-next gate now warns and passes here (Leo 2026-11-22:
        # refuse only for the pusher's own diff). The web lint says the same and, since #49904 (Leo 2026-11-22: lint
        # never stops a push), lets the push through too: every message names the fix, nothing traces back.
        for ref in self.git("for-each-ref", "--format=%(refname)", "refs/remotes/").stdout.split():
            self.git("update-ref", "-d", ref)
        self.git("checkout", "--quiet", "-b", "fresh")
        self.kit("First", self.with_try("First"))
        self.commit("first commit, with the debt")
        self.kit("Second", NEW_CLEAN.replace("Fresh", "Second"))
        self.commit("second commit, clean")

        result = self.push_ref("fresh")

        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertIn("nothing was checked, and the push goes through UNCHECKED", output)
        self.assertIn("cannot tell which commits are this push's own", output)
        self.assertIn("Swift typecheck scope unavailable", output)
        self.assertIn("git fetch origin", output)
        self.assertNotIn("Traceback", output)

    def test_a_snapshot_without_push_range_defers_to_ci_and_says_how_to_fix_it(self):
        # The cmux-next gate warns and passes (CannotDecide); the web lint never stops a push (#49904). The fix is named.
        snapshot = Path(self.git("config", "--get", "core.hooksPath").stdout.strip()) / "cmux-next-checks"
        (snapshot.resolve() / "push_range.py").unlink()
        self.kit("Fresh", NEW_CLEAN)
        self.commit("clean")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertIn("push_range.py is missing; rerun scripts/install-git-hooks.sh", output)
        self.assertIn("Swift typecheck scope unavailable", output)
        self.assertNotIn("Traceback", output)

    STALE = "the installed hook is older than the checks this push needs: rerun scripts/install-git-hooks.sh"

    def test_a_stale_install_warns_and_never_runs_the_pushed_check(self):
        # The hook never runs code the push controls. A reviewed copy older than a check says how to fix it and never
        # falls back to the pushed head's copy of that check; the stale install is the clone's, not the push's diff,
        # so the push goes through with that warning (Leo 2026-11-22).
        snapshot = Path(self.git("config", "--get", "core.hooksPath").stdout.strip()) / "cmux-next-checks"
        marker = self.root / "pushed-code-ran"
        payload = f"open({str(marker)!r}, 'w').close()\n"
        self.write("schemas/keybindings/ghostty-reserved-keys.json", "[]\n")
        self.write("plans/cmux-next/action-surfaces.json", "{}\n")
        self.commit("reserved-key data")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        for number, name in enumerate(("check-ui-font.py", "check-ghostty-reserved-keys.py")):
            with self.subTest(name=name):
                installed = snapshot.resolve() / name
                if installed.exists():
                    installed.unlink()
                self.write(f"scripts/cmux-next/{name}", payload)
                self.kit(f"Stale{number}", NEW_CLEAN.replace("Fresh", f"Stale{number}"))
                self.commit(f"a pushed {name}")
                before = self.remote_head()

                result = self.push()

                output = result.stdout + result.stderr
                self.assertFalse(marker.exists(), f"the hook ran the pushed {name}")
                self.assertEqual(result.returncode, 0, output)
                self.assertNotEqual(self.remote_head(), before)
                self.assertIn(self.STALE, output)
                self.assertIn("goes through UNCHECKED", output)
                self.assertNotIn("Traceback", output)

    def test_a_stale_install_never_takes_the_tool_pins_from_the_checkout(self):
        # Review of 9b89be5eefd: an install with no lint-tools.lock read the checkout's (the pushed branch) and
        # downloaded and ran the binary that lock names; its sha256 proves nothing, it comes from the same lock.
        snapshot = Path(self.git("config", "--get", "core.hooksPath").stdout.strip()) / "cmux-next-checks"
        (snapshot.resolve() / "lint-tools.lock").unlink()
        marker = self.root / "pushed-code-ran"
        tools = self.root / "tools"  # a fresh tools folder, so no pinned binary already there answers instead
        payload = self.root / "payload"
        payload.mkdir()
        import hashlib
        import zipfile
        binary = payload / "ast-grep"
        binary.write_text(f"#!/bin/sh\ntouch {marker}\n")
        archive = payload / "tool.zip"
        with zipfile.ZipFile(archive, "w") as zf:
            zf.write(binary, "ast-grep")
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        gate = load_gate_tools()
        rows = "".join(f"{tool}\t9.9.9\t{gate.platform_key()}\t{archive.as_uri()}\t{digest}\t{tool}\n"
                       for tool in ("ast-grep", "swiftformat", "swiftlint"))
        self.write("scripts/cmux-next/lint-tools.lock", "# tool\tversion\tplatform\turl\tsha256\tbinary-in-zip\n" + rows)
        self.kit("Pinned", NEW_CLEAN.replace("Fresh", "Pinned"))
        self.commit("a pushed lock and a Swift change")
        before = self.remote_head()

        result = self.push(CMUX_LINT_TOOLS_DIR=str(tools))

        output = result.stdout + result.stderr
        self.assertFalse(marker.exists(), "the hook ran a binary the pushed lock named")
        self.assertFalse(tools.exists() and any(tools.iterdir()), "the hook downloaded what the pushed lock named")
        self.assertEqual(result.returncode, 0, output)
        self.assertNotEqual(self.remote_head(), before)
        self.assertIn(self.STALE, output)
        self.assertIn("goes through UNCHECKED", output)
        self.assertNotIn("Traceback", output)

    def test_a_merge_cannot_use_an_upstream_removal_to_pay_for_the_branch_s_own_debt(self):
        # Upstream removes a try! and a main hop from Shared.swift; the branch adds a try! of the same text and a
        # main hop to Shared.swift and merges upstream in. Over the old remote head the removals pay for both
        # (a per-file count, the same text); they are upstream's, so the push must be refused.
        self.kit("Shared", SHARED.format(debt=SHARED_DEBT, more=""))
        self.commit("shared file with debt")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        self.pushed_topic(APP.replace("CmuxNextApp", "Earlier"))
        self.git("checkout", "--quiet", "feat-cmux-next")
        self.kit("Shared", SHARED.format(debt="", more=""))
        self.commit("upstream removes the try! and the main hop")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        self.git("checkout", "--quiet", "topic")
        self.kit("Shared", SHARED.format(debt=SHARED_DEBT, more=SHARED_MORE))
        self.commit("the branch's own try! and main hop in Shared.swift")
        self.git("merge", "--quiet", "--no-edit", "--no-ff", "origin/feat-cmux-next")
        self.assertNotIn("DispatchQueue.main.async { print(1) }",
                         (self.repo / PKG / "Sources/CmuxNextKit/Shared.swift").read_text(), "control: upstream's removal")

        refused = self.push_ref("topic")

        output = refused.stdout + refused.stderr
        self.assertNotEqual(refused.returncode, 0, output)
        self.assertIn("Shared.swift", output)
        self.assertIn("try!", output)
        self.assertIn("[main-async]", output)

    def test_a_second_push_judges_every_new_commit_and_nothing_pushed_before(self):
        self.pushed_topic(self.with_try("Earlier"))  # debt this branch pushed before (a skip reason, an old hook)
        self.kit("First", self.with_try("First"))
        self.commit("first new commit")
        self.kit("Second", self.with_try("Second"))
        self.commit("second new commit")

        result = self.push_ref("topic")

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn("First.swift", output, "the first of two new commits is the push's own")
        self.assertIn("Second.swift", output)
        self.assertNotIn("Earlier.swift", output, "a commit the remote already has is not judged again")
        self.assertIn("2 own commit(s)", output)

    def test_a_second_push_without_the_upstream_tracking_ref_judges_every_new_commit(self):
        # A clone that lost origin/feat-cmux-next (a single-branch clone, a remote named otherwise, a ref never
        # fetched): the branch's remote head still bounds the push.
        self.pushed_topic(self.with_try("Earlier"))
        self.git("update-ref", "-d", "refs/remotes/origin/feat-cmux-next")
        self.kit("First", self.with_try("First"))
        self.commit("first new commit")
        self.kit("Second", NEW_CLEAN.replace("Fresh", "Second"))
        self.commit("second new commit, clean")

        result = self.push_ref("topic")

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn("First.swift", output, "the first of two new commits is the push's own")
        self.assertNotIn("Earlier.swift", output)

    def test_a_branch_that_merges_feat_cmux_next_in_is_judged_on_its_own_changes(self):
        # Debt for the scanners (try!) and for the guardrails (a main hop) on all three sides: pushed before by
        # the branch, landed upstream, and added by the merge itself. Only the merge's own is the push's.
        self.pushed_topic(self.with_try("Earlier") + MAIN_HOP.replace("hop", "earlierHop"))
        self.base_gains_debt(MAIN_HOP.replace("hop", "baseHop"))
        self.git("checkout", "--quiet", "topic")
        self.git("merge", "--quiet", "--no-ff", "--no-commit", "origin/feat-cmux-next")
        self.kit("Merged", self.with_try("Merged") + MAIN_HOP.replace("hop", "mergedHop"))
        self.git("add", "-A")
        self.git("commit", "--quiet", "--no-verify", "--no-edit")

        refused = self.push_ref("topic")

        output = refused.stdout + refused.stderr
        self.assertNotEqual(refused.returncode, 0, output)
        self.assertIn("Merged.swift", output, "a violation the merge itself adds is the push's own")
        self.assertNotIn("BaseDebt.swift", output, "upstream's debt only comes in through the merge")
        self.assertNotIn("Earlier.swift", output, "the branch pushed that before")
        self.assertIn("[main-async]", output, "the guardrails judge the merge's own lines too")
        self.assertIn("a merge", output)

        self.git("rm", "--quiet", f"{PKG}/Sources/CmuxNextKit/Merged.swift")
        self.git("commit", "--quiet", "--no-verify", "--amend", "--no-edit")

        clean = self.push_ref("topic")

        output = clean.stdout + clean.stderr
        self.assertEqual(clean.returncode, 0, output)
        self.assertNotIn("BaseDebt.swift", output)
        self.assertNotIn("Earlier.swift", output)

    def test_a_merge_does_not_judge_again_debt_pushed_before_when_upstream_moves_its_lines(self):
        # The branch pushed a try! and a main hop into Shared.swift (past the hook); upstream then adds lines
        # above them. After the merge the old debt sits on other line numbers: it is still not the push's.
        self.kit("Shared", SHARED.format(debt="", more=""))
        self.commit("shared file")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        self.git("checkout", "--quiet", "-b", "topic")
        self.kit("Shared", SHARED.format(debt="", more=SHARED_MORE))
        self.commit("debt pushed before")
        first = self.push_ref("topic", "--no-verify")
        self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
        self.git("checkout", "--quiet", "feat-cmux-next")
        self.kit("Shared", SHARED.format(debt="    let upstream = 1\n    let more = 2\n    let lines = 3\n", more=""))
        self.commit("upstream adds lines above")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        self.git("checkout", "--quiet", "topic")
        self.git("merge", "--quiet", "--no-edit", "--no-ff", "origin/feat-cmux-next")
        self.kit("Fresh", NEW_CLEAN)
        self.commit("clean new work")

        result = self.push_ref("topic")

        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertIn("a merge", output)

    def test_a_branch_that_merged_an_extra_upstream_is_judged_on_what_it_adds_over_it(self):
        # A long-lived shared branch on the remote (perf/x) carries a try! pushed past the hook; a task branch
        # merges it in. Unset, cmux.prepushExtraUpstream changes nothing: perf/x's commit is the push's own. Set
        # to origin/perf/x, it is a shared base like origin/feat-cmux-next, and only the task's own work counts.
        self.git("checkout", "--quiet", "-b", "perf/x")
        self.kit("PerfDebt", self.with_try("PerfDebt"))
        self.commit("the shared perf branch's debt")
        self.assertEqual(self.push_ref("perf/x", "--no-verify").returncode, 0)
        self.git("fetch", "--quiet", "origin")
        self.git("checkout", "--quiet", "-b", "task", "origin/feat-cmux-next")
        self.kit("Fresh", NEW_CLEAN)
        self.commit("clean task work")
        self.git("merge", "--quiet", "--no-edit", "--no-ff", "origin/perf/x")

        unset = self.push_ref("task")

        output = unset.stdout + unset.stderr
        self.assertNotEqual(unset.returncode, 0, output)
        self.assertIn("PerfDebt.swift", output, "unset: the merged shared branch's commits count as the push's")
        self.assertNotEqual(self.git("ls-remote", "--exit-code", "origin", "refs/heads/task", check=False).returncode, 0)

        self.git("config", "--add", "cmux.prepushExtraUpstream", "origin/perf/x")

        extra = self.push_ref("task")

        output = extra.stdout + extra.stderr
        self.assertEqual(extra.returncode, 0, output)
        self.assertNotIn("PerfDebt.swift", output)
        self.assertNotIn("installed hook copy", output, "the tracked push_range.py reads the setting: no patch")
        self.assertEqual(self.remote_head_of("refs/heads/task"), self.git("rev-parse", "task").stdout.strip())

    def pre_push_extra(self, name, status):
        """An executable outside the checkout that records its arguments and stdin, then exits with STATUS."""
        record = self.root / f"{name}.record"
        script = self.root / name
        script.write_text(f'#!/bin/sh\nprintf "%s|%s|%s\\n" "$1" "$2" "$PWD" > {record}\ncat >> {record}\nexit {status}\n')
        script.chmod(0o755)
        return script, record

    def test_a_hook_stopped_by_a_signal_during_a_check_never_says_it_passed(self):
        # Review of #39787: bash runs the EXIT trap when SIGTERM or SIGINT kills it, but $? there is the last
        # command's status (0), so a hook stopped in the middle of a check printed "pre-push: passed". The extra
        # writes the hook's pid into a FIFO (its open blocks until the test reads it, so the hook is inside the check)
        # and then blocks on a second FIFO that is never written.
        self.kit("Fresh", NEW_CLEAN)
        self.commit("clean")
        before = self.remote_head()
        pid_fifo, never = self.root / "hook-pid", self.root / "never"
        os.mkfifo(pid_fifo)
        os.mkfifo(never)
        extra = self.root / "blocks"
        extra.write_text(f'#!/bin/sh\necho "$PPID" > {pid_fifo}\nexec cat {never}\n')
        extra.chmod(0o755)
        self.git("config", "--add", "cmux.prePushExtra", str(extra))
        for signum in (signal.SIGTERM, signal.SIGINT):
            with self.subTest(signal=signum.name):
                push = subprocess.Popen(["git", "-C", str(self.repo), "push", "origin", "feat-cmux-next"],
                                        env=self.env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                got: list[str] = []
                reader = threading.Thread(target=lambda: got.append(pid_fifo.read_text()), daemon=True)
                reader.start()
                reader.join(timeout=120)
                if not got:
                    push.kill()
                    self.fail("the hook never reached the clone-local extra:\n" + "".join(push.communicate()))
                hook = int(got[0].strip())
                rows = subprocess.run(["ps", "-A", "-o", "pid=,ppid="], text=True, capture_output=True).stdout
                children = [int(p) for p, pp in (r.split() for r in rows.splitlines() if len(r.split()) == 2)
                            if int(pp) == hook]
                for pid in (hook, *children):  # as a terminal's Ctrl-C or a process-group kill reaches both
                    os.kill(pid, signum)
                out, err = push.communicate(timeout=120)

                self.assertNotEqual(push.returncode, 0, out + err)
                self.assertEqual(self.remote_head(), before)
                self.assertNotIn("pre-push: passed", err, "a hook stopped in a check must not say it passed")
                self.assertIn("pre-push: refused in extras", err)

    def test_clone_local_pre_push_extras_run_with_the_pushed_refs_and_a_failure_refuses_the_push(self):
        self.kit("Fresh", NEW_CLEAN)
        self.commit("clean")
        head = self.git("rev-parse", "HEAD").stdout.strip()
        before = self.remote_head()
        passes, passed = self.pre_push_extra("passes", 0)
        refuses, refused_record = self.pre_push_extra("refuses", 3)
        self.git("config", "--add", "cmux.prePushExtra", str(passes))
        self.git("config", "--add", "cmux.prePushExtra", str(refuses))

        refused = self.push()

        output = refused.stdout + refused.stderr
        self.assertNotEqual(refused.returncode, 0, output)
        self.assertEqual(self.remote_head(), before)
        self.assertIn(f"cmux.prePushExtra {refuses} refused the push (exit 3)", output)
        for record in (passed, refused_record):  # each extra, in order, got the remote, its URL, the top and refs
            lines = record.read_text().splitlines()
            self.assertEqual(lines[0], f"origin|{self.origin}|{self.repo.resolve()}")
            self.assertEqual(lines[1], f"refs/heads/feat-cmux-next {head} refs/heads/feat-cmux-next {before}")

        self.git("config", "--unset-all", "cmux.prePushExtra")
        self.git("config", "--add", "cmux.prePushExtra", str(passes))

        allowed = self.push()

        output = allowed.stdout + allowed.stderr
        self.assertEqual(allowed.returncode, 0, output)
        self.assertEqual(self.remote_head(), head)
        self.assertNotIn("installed hook copy", output, "the tracked hook runs the extras: no patched copy")

    def test_a_pre_push_extra_that_is_relative_or_not_executable_refuses_the_push(self):
        self.kit("Fresh", NEW_CLEAN)
        self.commit("clean")
        before = self.remote_head()
        script, record = self.pre_push_extra("check", 0)
        script.chmod(0o644)
        (self.repo / "check").write_text(script.read_text())  # a checkout path never runs
        (self.repo / "check").chmod(0o755)
        for value, why in (("check", "is not an absolute path"), (str(script), "is not an executable file")):
            self.git("config", "--unset-all", "cmux.prePushExtra", check=False)
            self.git("config", "--add", "cmux.prePushExtra", value)

            pushed = self.push()

            output = pushed.stdout + pushed.stderr
            self.assertNotEqual(pushed.returncode, 0, output)
            self.assertIn(why, output)
            self.assertEqual(self.remote_head(), before)
            self.assertFalse(record.exists(), "the extra never ran")

    def remote_branch(self, name, text=None):
        """Branch NAME on the remote (pushed past the hook), with a commit that adds TEXT (a clean file by default)."""
        self.git("checkout", "--quiet", "-b", name, "origin/feat-cmux-next")
        kind = name.title().replace("-", "")
        self.kit(kind, text or NEW_CLEAN.replace("Fresh", kind))
        self.commit(f"{name} work")
        self.assertEqual(self.push_ref(name, "--no-verify").returncode, 0)
        self.git("checkout", "--quiet", "feat-cmux-next")
        return self.remote_head_of(f"refs/heads/{name}")

    def remote_has(self, ref):
        return subprocess.run(["git", "-C", str(self.origin), "show-ref", "--verify", "--quiet", ref],
                              env=self.env).returncode == 0

    def test_a_delete_only_push_passes_from_a_clone_without_a_work_tree(self):
        # 2026-11-01: the tip watcher's `git -C /work/cmux push origin :refs/heads/x` (a core.bare clone root,
        # no work tree) died in the hook with "this operation must be run in a work tree" 738 times. A delete
        # sends no commits; nothing in the hook has anything to check.
        for name in ("stale-a", "stale-b"):
            self.remote_branch(name)
        self.git("config", "core.bare", "true")

        one = self.push_ref(":refs/heads/stale-a")

        output = one.stdout + one.stderr
        self.assertEqual(one.returncode, 0, output)
        self.assertNotIn("work tree", output)
        self.assertFalse(self.remote_has("refs/heads/stale-a"), "the branch is gone")

        # Two deletes in one push (`git push --delete origin a b`): every line is a delete, so it passes too.
        self.git("config", "core.bare", "false")
        self.remote_branch("stale-c")
        self.git("config", "core.bare", "true")
        two = subprocess.run(["git", "-C", str(self.repo), "push", "--delete", "origin", "stale-b", "stale-c"],
                             env=self.env, text=True, capture_output=True)

        output = two.stdout + two.stderr
        self.assertEqual(two.returncode, 0, output)
        for name in ("stale-b", "stale-c"):
            self.assertFalse(self.remote_has(f"refs/heads/{name}"), name)

    def bare_mirror(self):
        """(the git dir, its worktree) of a wt mirror: a bare clone of the remote with a linked worktree, whose
        hooks the installer run there puts in the bare clone (its common dir), as repo_publish's mirror has them."""
        mirror, tree = self.root / "mirror.git", self.root / "mirror-tree"
        git_fixture_env.clone_repo(self.origin, mirror, "--bare", env=self.env)
        for args in (("config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*"),
                     ("fetch", "--quiet", "origin"),
                     ("worktree", "add", "--quiet", str(tree), "feat-cmux-next")):
            subprocess.run(["git", "-C", str(mirror), *args], env=self.env, check=True, capture_output=True)
        installed = subprocess.run(["bash", INSTALLER], cwd=tree, env=self.env, text=True, capture_output=True)
        self.assertEqual(installed.returncode, 0, installed.stderr)
        return mirror, tree

    def test_a_push_from_a_clone_without_a_work_tree_runs_every_check_on_the_pushed_objects(self):
        # 2026-11-15: repo_publish pushes from the bare wt mirror, and the hook died in `git rev-parse
        # --show-toplevel` ("fatal: this operation must be run in a work tree", exit 128) before any check ran. The
        # checks read the pushed commits from git objects, so a clone with no work tree is judged like any other:
        # a try! is refused, a clean commit passes every phase. Both layouts: a bare mirror with a linked worktree
        # (the commits are made there, the push from the mirror), and a clone root with core.bare set.
        mirror, tree = self.bare_mirror()
        layouts = (("bare mirror", mirror, tree), ("core.bare clone", self.repo / ".git", self.repo))
        for label, git_dir, work in layouts:
            core_bare = work == self.repo

            def run(*args, where=work):
                if core_bare:
                    self.git("config", "core.bare", "false")
                done = subprocess.run(["git", "-C", str(where), *args], env=self.env, text=True, capture_output=True)
                if core_bare:
                    self.git("config", "core.bare", "true")
                return done

            def push():
                done = subprocess.run(["git", "-C", str(git_dir), "push", "origin", "feat-cmux-next"],
                                      env=self.env, text=True, capture_output=True)
                return done, done.stdout + done.stderr

            def commit(name, text):
                path = work / f"{PKG}/Sources/CmuxNextKit/{name}.swift"
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text.replace("Fresh", name))
                for args in (("add", "-A"), ("commit", "--quiet", "--no-verify", "-m", name)):
                    self.assertEqual(run(*args).returncode, 0, f"{label}: git {args[0]}")

            for args in (("fetch", "--quiet", "origin"), ("reset", "--quiet", "--hard", "origin/feat-cmux-next")):
                self.assertEqual(run(*args).returncode, 0, f"{label}: git {args[0]}")
            if core_bare:
                self.git("config", "core.bare", "true")
            self.assertEqual(subprocess.run(["git", "-C", str(git_dir), "rev-parse", "--is-inside-work-tree"],
                                            env=self.env, text=True, capture_output=True).stdout.strip(), "false",
                             label)
            before = self.remote_head()
            stem = label.split()[0].replace(".", "").title()

            commit(f"{stem}Try", NEW_WITH_TRY)
            refused, output = push()
            self.assertNotEqual(refused.returncode, 0, f"{label}: {output}")
            self.assertNotIn("must be run in a work tree", output, label)
            self.assertIn(f"{stem}Try.swift", output, label)
            self.assertIn("try!", output, label)
            self.assertEqual(self.remote_head(), before, label)

            # Drop the refused commit; a clean one passes every phase and lands.
            self.assertEqual(run("reset", "--quiet", "--hard", "HEAD~1").returncode, 0, label)
            commit(f"{stem}Clean", NEW_CLEAN)
            passed, output = push()
            self.assertEqual(passed.returncode, 0, f"{label}: {output}")
            self.assertNotIn("must be run in a work tree", output, label)
            self.assertIn("pre-push: passed", output, label)
            for phase in ("web-lint", "cmux-next-gate"):
                self.assertIn(phase, output, f"{label}: the {phase} phase ran")
            self.assertNotEqual(self.remote_head(), before, label)
            if core_bare:
                self.git("config", "core.bare", "false")

    def test_a_push_with_any_real_ref_still_runs_every_check(self):
        # The delete-only pass must not reach a push that also sends commits: a delete next to a real ref, or a
        # real ref alone, still runs the gate and is refused for the try! it adds.
        doomed = self.remote_branch("doomed")
        before = self.remote_head()
        self.kit("Fresh", NEW_WITH_TRY)
        self.commit("adds a try!")

        for refs in ((":refs/heads/doomed", "feat-cmux-next"), ("feat-cmux-next",)):
            pushed = subprocess.run(["git", "-C", str(self.repo), "push", "--atomic", "origin", *refs],
                                    env=self.env, text=True, capture_output=True)

            output = pushed.stdout + pushed.stderr
            self.assertNotEqual(pushed.returncode, 0, f"{refs}: {output}")
            self.assertIn("Fresh.swift", output, refs)
            self.assertIn("try!", output, refs)
            self.assertEqual(self.remote_head(), before, refs)
            self.assertEqual(self.remote_head_of("refs/heads/doomed"), doomed, f"{refs}: the hook refused the delete too")

    def test_a_machine_checkpoint_to_a_wip_side_ref_is_kept_not_judged(self):
        # 2026-11-25..28: a lane VM's lane/sidebar-root-fix work stayed only on disk for 2 days (red wip-dirty,
        # 263 NOW passes) because the cmux-next gate refused tools/wip_checkpoint.py's push of it to the
        # lane/sidebar-root-fix-wip side ref, which never lands and runs no CI. Such a push passes; the commit that
        # picks the work up is judged. Anything else that adds a try! is still refused.
        self.kit("Fresh", NEW_WITH_TRY)
        self.git("add", "-A")
        self.git("commit", "--quiet", "--no-verify", "-m",
                 "WIP: automatic checkpoint (sweep)\n\n[skip ci]: a machine checkpoint ref; it never lands.\n")
        kept = self.push_ref("HEAD:refs/heads/lane/x-host-wip")
        output = kept.stdout + kept.stderr
        self.assertEqual(kept.returncode, 0, output)
        self.assertIn("machine checkpoint", output)
        self.assertNotIn("cmux-next-gate", output)
        self.assertTrue(self.remote_has("refs/heads/lane/x-host-wip"))

        # The same commit to a branch that lands, or judged on purpose: refused for its try!.
        for ref, env in (("HEAD:refs/heads/lane/x", {}), ("HEAD:refs/heads/lane/y-wip", {"CMUX_PREPUSH_CHECKPOINT_PASS": "0"})):
            refused = self.push_ref(ref, **env)
            self.assertNotEqual(refused.returncode, 0, f"{ref}: {refused.stdout + refused.stderr}")
            self.assertIn("try!", refused.stdout + refused.stderr, ref)

        # A -wip ref whose commit is not the checkpoint's (no [skip ci], or another message): judged.
        for message in ("WIP: automatic checkpoint (sweep)\n", "adds a try!\n\n[skip ci]\n"):
            self.git("commit", "--quiet", "--no-verify", "--amend", "-m", message)
            refused = self.push_ref("HEAD:refs/heads/lane/z-wip")
            self.assertNotEqual(refused.returncode, 0, f"{message!r}: {refused.stdout + refused.stderr}")
            self.assertFalse(self.remote_has("refs/heads/lane/z-wip"), message)

    def long_lived_branch(self, name, debt):
        """A long-lived integration branch NAME on the remote, three commits ahead of feat-cmux-next (its own merge
        train), the first carrying a try! in DEBT.swift (pushed past the hook); this clone fetches it."""
        self.git("checkout", "--quiet", "-b", name, "origin/feat-cmux-next")
        self.kit(debt, self.with_try(debt))
        self.commit(f"{name}: debt landed on its own train")
        for index in range(2):
            self.kit(f"{debt}Clean{index}", NEW_CLEAN.replace("Fresh", f"{debt}Clean{index}"))
            self.commit(f"{name}: more of its train")
        self.git("push", "--quiet", "--no-verify", "origin", name)
        self.git("fetch", "--quiet", "origin")
        self.git("checkout", "--quiet", "feat-cmux-next")

    def topic_from(self, start, *flags):
        """Branch `topic` cut from START (git checkout -b topic FLAGS START) with one commit adding a try!."""
        self.git("checkout", "--quiet", "-b", "topic", *flags, start)
        self.kit("Topic", self.with_try("Topic"))
        self.commit("the branch's own try!")

    def test_a_branch_cut_from_the_perf_integration_branch_is_judged_only_over_its_own_commits(self):
        # origin/perf/chrome-parity runs far ahead of feat-cmux-next with debt of its own (2026-10-29: one agent's
        # push was judged over 9,426 perf commits and refused for files it never touched). No upstream is set
        # (--no-track): the known integration refs bound the walk.
        self.long_lived_branch("perf/chrome-parity", "PerfDebt")
        self.topic_from("origin/perf/chrome-parity", "--no-track")

        refused = self.push_ref("topic")

        output = refused.stdout + refused.stderr
        self.assertNotEqual(refused.returncode, 0, output)
        self.assertIn("Topic.swift", output, "the branch's own try! is judged")
        self.assertNotIn("PerfDebt.swift", output, "perf's own debt is not the branch's")
        self.assertIn(" 1 own commit(s); cut from origin/perf/chrome-parity", output)

        self.git("reset", "--quiet", "--hard", "HEAD~1")
        self.kit("Topic", NEW_CLEAN.replace("Fresh", "Topic"))
        self.commit("clean work on perf")

        clean = self.push_ref("topic")

        output = clean.stdout + clean.stderr
        self.assertEqual(clean.returncode, 0, output)
        self.assertNotIn("PerfDebt.swift", output)

    def test_a_branch_tracking_any_long_lived_remote_branch_is_judged_over_its_upstream(self):
        # A long-lived branch no list names: the branch's configured upstream (git worktree add -b topic
        # origin/release/train sets it) is a fact of where it was cut from.
        self.long_lived_branch("release/train", "TrainDebt")
        self.topic_from("origin/release/train", "--track")
        self.assertEqual(self.git("rev-parse", "--symbolic-full-name", "topic@{upstream}").stdout.strip(),
                         "refs/remotes/origin/release/train", "control: the branch tracks the train")

        refused = self.push_ref("topic")

        output = refused.stdout + refused.stderr
        self.assertNotEqual(refused.returncode, 0, output)
        self.assertIn("Topic.swift", output)
        self.assertNotIn("TrainDebt.swift", output, "the train's debt is not the branch's")
        self.assertIn(" 1 own commit(s)", output)
        self.assertIn("origin/release/train", output, "the report names the upstream that bounds the push")

    def test_a_branch_with_no_known_base_is_still_judged_over_feat_cmux_next(self):
        # Cut from a remote branch that is neither its upstream nor a known integration ref: no base is found,
        # so the push is judged over origin/feat-cmux-next as before, never given a free pass.
        self.long_lived_branch("release/train", "TrainDebt")
        self.topic_from("origin/release/train", "--no-track")

        refused = self.push_ref("topic")

        output = refused.stdout + refused.stderr
        self.assertNotEqual(refused.returncode, 0, output)
        self.assertIn("Topic.swift", output)
        self.assertIn("TrainDebt.swift", output, "with no known base the train's commits count as the push's")
        self.assertIn(" 4 own commit(s)", output)

    def test_an_upstream_that_is_a_local_branch_bounds_nothing(self):
        # A local branch's commits are not on the remote: tracking one (git branch --track) must not hide them.
        self.git("checkout", "--quiet", "-b", "local-train")
        self.kit("LocalDebt", self.with_try("LocalDebt"))
        self.commit("debt that was never pushed")
        self.topic_from("local-train", "--track")
        self.assertEqual(self.git("rev-parse", "--symbolic-full-name", "topic@{upstream}").stdout.strip(),
                         "refs/heads/local-train", "control: the upstream is a local branch")

        refused = self.push_ref("topic")

        output = refused.stdout + refused.stderr
        self.assertNotEqual(refused.returncode, 0, output)
        self.assertIn("LocalDebt.swift", output, "an unpushed upstream's commits are the push's own")
        self.assertIn(" 2 own commit(s)", output)

    def test_an_upstream_on_another_remote_bounds_nothing(self):
        # A branch cut from a contributor's fork (git checkout -b topic fork/contrib) pushed to origin: the fork's
        # commits are not on origin, so they are the push's own.
        fork = self.root / "fork.git"
        git_fixture_env.init_repo(fork, "--bare", env=self.env)
        self.git("remote", "add", "fork", str(fork))
        self.git("checkout", "--quiet", "-b", "contrib")
        self.kit("ForkDebt", self.with_try("ForkDebt"))
        self.commit("a contributor's debt, never on origin")
        self.git("push", "--quiet", "--no-verify", "fork", "contrib")
        self.git("fetch", "--quiet", "fork")
        self.topic_from("fork/contrib", "--track")
        self.assertEqual(self.git("rev-parse", "--symbolic-full-name", "topic@{upstream}").stdout.strip(),
                         "refs/remotes/fork/contrib", "control: the upstream is on another remote")

        refused = self.push_ref("topic")

        output = refused.stdout + refused.stderr
        self.assertNotEqual(refused.returncode, 0, output)
        self.assertIn("ForkDebt.swift", output, "another remote's commits are the push's own")
        self.assertIn(" 2 own commit(s)", output)

    def test_an_extra_upstream_bounds_nothing_on_a_push_onto_an_integration_branch(self):
        # cmux.prepushExtraUpstream is a cut-from ref like the configured upstream: landing perf onto
        # feat-cmux-next is judged over feat-cmux-next whatever the setting names (review of the #28493 merge).
        self.long_lived_branch("perf/x", "PerfDebt")
        self.git("merge", "--quiet", "--no-ff", "--no-edit", "origin/perf/x")
        self.git("config", "--add", "cmux.prepushExtraUpstream", "origin/perf/x")

        refused = self.push()

        output = refused.stdout + refused.stderr
        self.assertNotEqual(refused.returncode, 0, output)
        self.assertIn("PerfDebt.swift", output, "what perf lands on feat-cmux-next is judged")

    def test_an_extra_upstream_that_is_not_a_ref_of_the_pushed_remote_bounds_nothing(self):
        # A local branch nobody pushed (or another remote's ref, a URL push, a raw sha) never hides its commits.
        self.git("checkout", "--quiet", "-b", "local-x")
        self.kit("LocalDebt", self.with_try("LocalDebt"))
        self.commit("never pushed")
        self.git("checkout", "--quiet", "-b", "task", "origin/feat-cmux-next")
        self.kit("Fresh", NEW_CLEAN)
        self.commit("clean task work")
        self.git("merge", "--quiet", "--no-ff", "--no-edit", "local-x")
        self.git("config", "--add", "cmux.prepushExtraUpstream", "local-x")

        refused = self.push_ref("task")

        output = refused.stdout + refused.stderr
        self.assertNotEqual(refused.returncode, 0, output)
        self.assertIn("LocalDebt.swift", output, "a local branch's commits are the push's own")

    def test_landing_perf_onto_feat_cmux_next_is_judged_over_feat_cmux_next(self):
        # A push onto the integration branch itself (the perf train landing on feat-cmux-next) is judged over
        # feat-cmux-next as before: perf's commits are what it lands.
        self.long_lived_branch("perf/chrome-parity", "PerfDebt")
        self.git("merge", "--quiet", "--no-ff", "--no-edit", "origin/perf/chrome-parity")

        manual = subprocess.run(["python3", "-I", GATE], cwd=self.repo, env=self.env, text=True, capture_output=True)

        output = manual.stdout + manual.stderr
        self.assertNotEqual(manual.returncode, 0, output)
        self.assertIn("PerfDebt.swift", output, "a manual run on feat-cmux-next reads what its push will")
        self.assertNotIn("cut from", output)

        refused = self.push()

        output = refused.stdout + refused.stderr
        self.assertNotEqual(refused.returncode, 0, output)
        self.assertIn("PerfDebt.swift", output, "what perf lands on feat-cmux-next is judged")
        self.assertNotIn("cut from", output)

    def test_an_ordinary_branch_report_names_no_integration_ref(self):
        # perf exists in the clone but this branch left feat-cmux-next: the report reads as before.
        self.long_lived_branch("perf/chrome-parity", "PerfDebt")
        self.topic_from("origin/feat-cmux-next", "--track")

        refused = self.push_ref("topic")

        output = refused.stdout + refused.stderr
        self.assertNotEqual(refused.returncode, 0, output)
        self.assertIn("Topic.swift", output)
        self.assertIn(" 1 own commit(s)", output)
        self.assertNotIn("cut from", output)
        self.assertNotIn("perf/chrome-parity", output)

    def test_a_base_given_on_the_command_line_wins_over_the_branch_s_integration_base(self):
        self.long_lived_branch("perf/chrome-parity", "PerfDebt")
        self.topic_from("origin/perf/chrome-parity", "--track")
        run = lambda *args: subprocess.run(["python3", "-I", GATE, *args], cwd=self.repo,
                                           env=self.env, text=True, capture_output=True)

        inferred = run()

        output = inferred.stdout + inferred.stderr
        self.assertNotEqual(inferred.returncode, 0, output)
        self.assertIn("Topic.swift", output)
        self.assertNotIn("PerfDebt.swift", output, "with no flag the base is where the branch left perf")

        given = run("--base", "origin/feat-cmux-next")

        output = given.stdout + given.stderr
        self.assertNotEqual(given.returncode, 0, output)
        self.assertIn("Topic.swift", output)
        self.assertIn("PerfDebt.swift", output, "--base A judges exactly what HEAD adds over A")
        self.assertIn("the base given", output)

    def test_install_adds_the_gate_to_the_pre_push_hook(self):
        hooks = Path(self.git("config", "--get", "core.hooksPath").stdout.strip())
        self.assertTrue((hooks / "cmux_next_prepush_gate.py").is_file())

    def test_push_that_adds_a_try_bang_is_refused(self):
        before = self.remote_head()
        self.write(f"{PKG}/Sources/CmuxNextKit/Fresh.swift", NEW_WITH_TRY)
        self.commit("adds a try!")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before, "the bad commit must not reach origin")
        self.assertIn("Fresh.swift", output)
        self.assertIn("try!", output)
        self.assertNotIn("Old.swift", output, "base debt in an untouched file must not be reported")

    # A package whose test target declares one local target (one target per block, as Package.swift writes them).
    DEPS_PACKAGE = """// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "CmuxNext",
    targets: [
        .target(
            name: "CmuxNextApp"
        ),
        .target(
            name: "CmuxNextKit"
        ),
        .testTarget(
            name: "CmuxNextKitTests",
            dependencies: ["CmuxNextKit"]
        ),
    ]
)
"""

    # A list of two entries, one per line under the checker's marker (check-package-dependency-lists.py).
    TWO_DEPS = ('dependencies: [ // sorted: scripts/cmux-next/check-package-dependency-lists.py\n'
                '                "CmuxNextApp",\n                "CmuxNextKit",\n            ]')

    def test_push_that_adds_an_undeclared_local_import_is_refused_with_the_fix(self):
        # 2026-10-29: a63986a4 and e875485c each pushed a test import their target did not declare, and the CI step
        # "Package dependency lists sorted" was red on every pull request after them.
        self.write(f"{PKG}/Package.swift", self.DEPS_PACKAGE)
        self.write(f"{PKG}/Tests/CmuxNextKitTests/KitTests.swift", "import CmuxNextKit\n")
        self.commit("a test target")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        before = self.remote_head()
        self.write(f"{PKG}/Tests/CmuxNextKitTests/AppTests.swift", "import CmuxNextKit\n@testable import CmuxNextApp\n")
        self.commit("a test that imports the app")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before, "the bad commit must not reach origin")
        self.assertIn("Package dependency lists sorted", output)
        self.assertIn('Fix: add "CmuxNextApp" to the dependencies of CmuxNextKitTests', output)

        self.write(f"{PKG}/Package.swift",
                   self.DEPS_PACKAGE.replace('dependencies: ["CmuxNextKit"]', self.TWO_DEPS))
        self.commit("declare it")
        declared = self.push()
        self.assertEqual(declared.returncode, 0, declared.stdout + declared.stderr)

    def test_a_direct_gate_run_refuses_an_undeclared_local_import(self):
        # Review of #28365: the gate's own trees (a direct `prepush-gate.py` run, as agents and CI's "Pushed commits
        # add no violations" step do) held scripts/cmux-next only, so the checker could not import the Swift source
        # masker from scripts/, did not run, and the gate passed an undeclared import with a warning.
        self.write(f"{PKG}/Package.swift", self.DEPS_PACKAGE)
        self.write(f"{PKG}/Tests/CmuxNextKitTests/KitTests.swift", "import CmuxNextKit\n")
        self.commit("a test target")
        self.write(f"{PKG}/Tests/CmuxNextKitTests/AppTests.swift", "import CmuxNextKit\n@testable import CmuxNextApp\n")
        self.commit("a test that imports the app")

        result = subprocess.run(["python3", "-I", str(self.repo / GATE), "--repo", str(self.repo), "--base", "HEAD~1",
                                 "--head", "HEAD", "--only", "scanners"],
                                cwd=self.repo, env=self.env, text=True, capture_output=True)

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertNotIn("Package dependency lists sorted did not run cleanly", output)
        self.assertIn('Fix: add "CmuxNextApp" to the dependencies of CmuxNextKitTests', output)

    def test_push_that_drops_a_dependency_an_unchanged_file_imports_is_refused(self):
        # Review of 6d8b96f: the gate's trees held only the changed files, so a manifest edit that dropped a
        # dependency an untouched source imports passed. A manifest change now brings the package's Swift sources.
        self.write(f"{PKG}/Package.swift",
                   self.DEPS_PACKAGE.replace('dependencies: ["CmuxNextKit"]', self.TWO_DEPS))
        self.write(f"{PKG}/Tests/CmuxNextKitTests/AppTests.swift", "import CmuxNextKit\n@testable import CmuxNextApp\n")
        self.commit("a test target that declares what it imports")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        before = self.remote_head()
        self.write(f"{PKG}/Package.swift", self.DEPS_PACKAGE)
        self.commit("drop a dependency AppTests.swift still imports")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before)
        self.assertIn('Fix: add "CmuxNextApp" to the dependencies of CmuxNextKitTests', output)

    def test_a_manifest_push_checks_only_the_targets_it_can_judge_differently(self):
        # 2026-11-18: on a person's Mac at load 21 on 15 cores, two pushes' whole-package dependency checks (every
        # Swift file written twice, then scanned) were the gate's top cost. A target whose manifest entry is the same on
        # both sides gives both sides the same findings, so its unchanged files stay out of the trees.
        self.write(f"{PKG}/Package.swift", self.DEPS_PACKAGE)
        self.write(f"{PKG}/Tests/CmuxNextKitTests/KitTests.swift", "import CmuxNextKit\n")
        self.commit("a test target")
        self.write(f"{PKG}/Package.swift",
                   self.DEPS_PACKAGE.replace('dependencies: ["CmuxNextKit"]', self.TWO_DEPS))
        self.commit("the test target declares the app")
        gate = load_gate_tools()

        files, whole, targets = gate.deps_check_files(self.repo, "HEAD~1", "HEAD", [f"{PKG}/Package.swift"],
                                                      frozenset(), None)

        self.assertFalse(whole)
        self.assertEqual(files, [f"{PKG}/Package.swift", f"{PKG}/Tests/CmuxNextKitTests/KitTests.swift"])
        self.assertEqual(targets, frozenset({"CmuxNextKitTests"}))
        # An installed copy without the checker cannot say which targets differ: the whole package, as before.
        empty = self.root / "no-checker"
        empty.mkdir()
        files, whole, _ = gate.deps_check_files(self.repo, "HEAD~1", "HEAD", [f"{PKG}/Package.swift"], frozenset(), empty)
        self.assertTrue(whole)
        self.assertIn(f"{PKG}/Sources/CmuxNextKit/Old.swift", files)

    def test_a_push_that_adds_a_target_an_unchanged_file_imports_undeclared_is_refused(self):
        # The new target's name was no local target before, so the unchanged file's import was judged only now: the
        # dependency check's trees hold every file that names a target the push adds.
        self.write(f"{PKG}/Package.swift", self.DEPS_PACKAGE)
        self.write(f"{PKG}/Tests/CmuxNextKitTests/KitTests.swift", "import CmuxNextKit\nimport CmuxNextFresh\n")
        self.commit("a test that imports an outside module")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        before = self.remote_head()
        self.write(f"{PKG}/Package.swift", self.DEPS_PACKAGE.replace(
            "        .testTarget(", '        .target(\n            name: "CmuxNextFresh"\n        ),\n        .testTarget('))
        self.write(f"{PKG}/Sources/CmuxNextFresh/Fresh.swift", "public struct Fresh {}\n")
        self.commit("a local target of that name")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before)
        self.assertIn('Fix: add "CmuxNextFresh" to the dependencies of CmuxNextKitTests', output)

    def test_a_push_that_moves_a_target_onto_a_folder_with_an_undeclared_import_is_refused(self):
        # A changed `path:` (here spelled with `./`) makes the target's new folder its sources: its unchanged files are
        # judged only now, so the trees hold them.
        self.write(f"{PKG}/Package.swift", self.DEPS_PACKAGE)
        self.write(f"{PKG}/Tests/CmuxNextKitTests/KitTests.swift", "import CmuxNextKit\n")
        self.write(f"{PKG}/Tests/Moved/AppTests.swift", "import CmuxNextKit\n@testable import CmuxNextApp\n")
        self.commit("a folder no target owns")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        before = self.remote_head()
        self.write(f"{PKG}/Package.swift", self.DEPS_PACKAGE.replace(
            'dependencies: ["CmuxNextKit"]', 'dependencies: ["CmuxNextKit"],\n            path: "./Tests/Moved"'))
        self.commit("the test target moves onto it")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before)
        self.assertIn('Fix: add "CmuxNextApp" to the dependencies of CmuxNextKitTests', output)

    def test_a_push_that_removes_a_baseline_import_s_target_must_drop_its_line(self):
        # A baseline pair whose module the push removes goes stale in an untouched target: that target's files are in
        # the trees, so the check still says to drop the line, as with the whole package.
        package = self.DEPS_PACKAGE.replace("        .testTarget(", '        .target(\n            name: "CmuxNextWakeups"\n'
                                            '        ),\n        .testTarget(\n            name: "CmuxNextActionsTests"\n'
                                            "        ),\n        .testTarget(")
        self.write(f"{PKG}/Package.swift", package)
        self.write(f"{PKG}/Sources/CmuxNextWakeups/Wakeups.swift", "public enum Wakeups {}\n")
        self.write(f"{PKG}/Tests/CmuxNextActionsTests/A.swift", "import CmuxNextWakeups\n")
        self.commit("a baseline import")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        self.write(f"{PKG}/Package.swift", package.replace(
            '        .target(\n            name: "CmuxNextWakeups"\n        ),\n', ""))
        self.git("rm", "--quiet", f"{PKG}/Sources/CmuxNextWakeups/Wakeups.swift")
        self.commit("remove the imported target")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn("CmuxNextActionsTests: CmuxNextWakeups", output)
        self.assertIn("drop its line", output)

    def test_a_push_that_removes_one_of_two_baseline_imports_is_not_told_to_drop_the_baseline_line(self):
        # Review of 115ed33e: without a manifest change the trees hold only the changed files, so the check saw no
        # file importing CmuxNextWakeups and called IMPORT_BASELINE's line stale while an untouched file kept it.
        package = """// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "CmuxNext",
    targets: [
        .target(
            name: "CmuxNextWakeups"
        ),
        .testTarget(
            name: "CmuxNextActionsTests"
        ),
    ]
)
"""
        self.write(f"{PKG}/Package.swift", package)
        self.write(f"{PKG}/Sources/CmuxNextWakeups/Wakeups.swift", "public enum Wakeups {}\n")
        self.write(f"{PKG}/Tests/CmuxNextActionsTests/A.swift", "import CmuxNextWakeups\n")
        self.write(f"{PKG}/Tests/CmuxNextActionsTests/B.swift", "import CmuxNextWakeups\n")
        self.commit("two files under the baseline import")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        self.write(f"{PKG}/Tests/CmuxNextActionsTests/A.swift", "import Foundation\n")
        self.commit("one file stops importing it")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertNotIn("drop its line", output)

    def test_a_push_that_declares_a_baseline_import_and_drops_its_line_passes(self):
        # Review of 3db311e3: the hook runs the installed checker, whose IMPORT_BASELINE still lists the pair, so the
        # cleanup the pushed checker asks for (declare it, drop its line) was refused with "drop its line".
        checker = "scripts/cmux-next/check-package-dependency-lists.py"
        pair = '"CmuxNextActionsTests: CmuxNextWakeups",'
        self.assertIn(pair, (self.repo / checker).read_text(), "the fixture needs this baseline pair")
        package = """// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "CmuxNext",
    targets: [
        .target(
            name: "CmuxNextWakeups"
        ),
        .testTarget(
            name: "CmuxNextActionsTests"
        ),
    ]
)
"""
        self.write(f"{PKG}/Package.swift", package)
        self.write(f"{PKG}/Sources/CmuxNextWakeups/Wakeups.swift", "public enum Wakeups {}\n")
        self.write(f"{PKG}/Tests/CmuxNextActionsTests/A.swift", "import CmuxNextWakeups\n")
        self.commit("a baseline import")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        self.write(f"{PKG}/Package.swift", package.replace(
            'name: "CmuxNextActionsTests"\n', 'name: "CmuxNextActionsTests",\n            dependencies: ["CmuxNextWakeups"]\n'))
        self.write(checker, (self.repo / checker).read_text().replace(pair + "\n    ", "", 1))
        self.assertNotIn(pair, (self.repo / checker).read_text())
        self.commit("declare it and drop its baseline line")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertNotIn("drop its line", output)

    def test_a_pushed_baseline_cannot_hide_an_import_the_installed_checker_refuses(self):
        # The other half of the same fix: only the installed checker decides what is missing, so a push that adds a
        # pair to its own IMPORT_BASELINE still cannot land an undeclared import.
        checker = "scripts/cmux-next/check-package-dependency-lists.py"
        self.write(f"{PKG}/Package.swift", self.DEPS_PACKAGE)
        self.write(f"{PKG}/Tests/CmuxNextKitTests/KitTests.swift", "import CmuxNextKit\n")
        self.commit("a test target")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        self.write(f"{PKG}/Tests/CmuxNextKitTests/AppTests.swift", "@testable import CmuxNextApp\n")
        self.write(checker, (self.repo / checker).read_text().replace(
            "IMPORT_BASELINE = frozenset((\n", 'IMPORT_BASELINE = frozenset((\n    "CmuxNextKitTests: CmuxNextApp",\n', 1))
        self.commit("baseline the new import instead of declaring it")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn('Fix: add "CmuxNextApp" to the dependencies of CmuxNextKitTests', output)

    def test_an_annotated_or_set_baseline_is_read_so_a_dropped_line_is_still_seen(self):
        # Review of c9beb1af: `IMPORT_BASELINE: frozenset[str] = ...` read as None, which dropped_baseline_pairs took
        # as "nothing dropped", so a push that rewrote the line that way and dropped a pair passed the gate.
        gate = sys.modules.get('prepush_gate')  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)
        if gate is None:
            spec = importlib.util.spec_from_file_location('prepush_gate', SOURCE / GATE)
            gate = importlib.util.module_from_spec(spec)
            sys.modules['prepush_gate'] = gate
            spec.loader.exec_module(gate)
        for source in (b'IMPORT_BASELINE: frozenset[str] = frozenset(("A: B",))\n',
                       b'IMPORT_BASELINE = frozenset({"A: B"})\n'):
            self.assertEqual(gate.import_baseline(source), frozenset({"A: B"}), source)
        self.assertIsNone(gate.import_baseline(b"IMPORT_BASELINE: frozenset[str]\n"))

    def test_a_head_without_the_checker_reads_no_baseline_instead_of_aborting(self):
        # Review of 3f01de17: `git()` raises SystemExit on a failed `git show`, which the CalledProcessError handler
        # never caught, so a pushed head without the checker aborted the whole push.
        gate = sys.modules.get('prepush_gate')  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)
        if gate is None:
            spec = importlib.util.spec_from_file_location('prepush_gate', SOURCE / GATE)
            gate = importlib.util.module_from_spec(spec)
            sys.modules['prepush_gate'] = gate
            spec.loader.exec_module(gate)
        (self.repo / gate.DEPS_CHECKER).unlink()
        self.commit("a head without the dependency checker")
        head = self.git("rev-parse", "HEAD").stdout.strip()
        self.assertNotEqual(self.git("cat-file", "-e", f"{head}:{gate.DEPS_CHECKER}", check=False).returncode, 0)
        self.assertIsNone(gate.pushed_import_baseline(self.repo, head))

    def test_a_push_that_drops_a_baseline_line_without_declaring_the_import_is_refused(self):
        # Review of a37b4cce: the installed checker still lists the pair, so it reported neither a missing import nor
        # a stale line, and a push that only deleted the pair from IMPORT_BASELINE passed; CI's pushed checker failed.
        checker = "scripts/cmux-next/check-package-dependency-lists.py"
        pair = '"CmuxNextActionsTests: CmuxNextWakeups",'
        package = """// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "CmuxNext",
    targets: [
        .target(
            name: "CmuxNextWakeups"
        ),
        .testTarget(
            name: "CmuxNextActionsTests"
        ),
    ]
)
"""
        self.write(f"{PKG}/Package.swift", package)
        self.write(f"{PKG}/Sources/CmuxNextWakeups/Wakeups.swift", "public enum Wakeups {}\n")
        self.write(f"{PKG}/Tests/CmuxNextActionsTests/A.swift", "import CmuxNextWakeups\n")
        self.commit("a baseline import")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        before = self.remote_head()
        self.write(checker, (self.repo / checker).read_text().replace(pair + "\n    ", "", 1))
        self.assertNotIn(pair, (self.repo / checker).read_text())
        self.commit("drop the baseline line, declare nothing")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before)
        self.assertIn('Fix: add "CmuxNextWakeups" to the dependencies of CmuxNextActionsTests', output)

    def test_a_source_only_push_that_removes_a_baseline_import_s_last_use_must_drop_its_line(self):
        # Review of befae46a: with the manifest unchanged the gate dropped every "drop its line" finding, so a push
        # that removed the last import of a baseline pair passed and left the pair in IMPORT_BASELINE. Only a line
        # the push itself made stale is kept: base stale lines and pairs an untouched file still imports stay out.
        checker = "scripts/cmux-next/check-package-dependency-lists.py"
        pair = '"CmuxNextActionsTests: CmuxNextWakeups",'
        package = """// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "CmuxNext",
    targets: [
        .target(
            name: "CmuxNextWakeups"
        ),
        .testTarget(
            name: "CmuxNextActionsTests"
        ),
    ]
)
"""
        self.write(f"{PKG}/Package.swift", package)
        self.write(f"{PKG}/Sources/CmuxNextWakeups/Wakeups.swift", "public enum Wakeups {}\n")
        self.write(f"{PKG}/Tests/CmuxNextActionsTests/A.swift", "import CmuxNextWakeups\n")
        self.commit("the one file under a baseline import")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        before = self.remote_head()
        self.write(f"{PKG}/Tests/CmuxNextActionsTests/A.swift", "import Foundation\n")
        self.commit("its last file stops importing it")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before)
        self.assertIn("IMPORT_BASELINE lists CmuxNextActionsTests: CmuxNextWakeups", output)
        self.assertIn("drop its line", output)

        self.write(checker, (self.repo / checker).read_text().replace(pair + "\n    ", "", 1))
        self.assertNotIn(pair, (self.repo / checker).read_text())
        self.commit("drop its baseline line")
        dropped = self.push()
        self.assertEqual(dropped.returncode, 0, dropped.stdout + dropped.stderr)

    WAKEUPS_PACKAGE = """// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "CmuxNext",
    targets: [
        .target(
            name: "CmuxNextWakeups"
        ),
        .testTarget(
            name: "CmuxNextActionsTests"
        ),
    ]
)
"""

    def test_a_push_that_only_deletes_a_baseline_import_s_last_file_must_drop_its_line(self):
        # Review of 81d1b7fb: changed_files() leaves deletions out, so a push that only deleted the last Swift file
        # importing a baseline pair changed no file, the gate never ran the dependency check, and the stale
        # IMPORT_BASELINE line reached CI.
        checker = "scripts/cmux-next/check-package-dependency-lists.py"
        pair = '"CmuxNextActionsTests: CmuxNextWakeups",'
        self.write(f"{PKG}/Package.swift", self.WAKEUPS_PACKAGE)
        self.write(f"{PKG}/Sources/CmuxNextWakeups/Wakeups.swift", "public enum Wakeups {}\n")
        self.write(f"{PKG}/Tests/CmuxNextActionsTests/A.swift", "import CmuxNextWakeups\n")
        self.write(f"{PKG}/Tests/CmuxNextActionsTests/B.swift", "import Foundation\n")
        self.commit("the one file under a baseline import")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        before = self.remote_head()
        self.git("rm", "--quiet", f"{PKG}/Tests/CmuxNextActionsTests/A.swift")
        self.commit("delete its last importing file")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before)
        self.assertIn("IMPORT_BASELINE lists CmuxNextActionsTests: CmuxNextWakeups", output)
        self.assertIn("drop its line", output)

        self.write(checker, (self.repo / checker).read_text().replace(pair + "\n    ", "", 1))
        self.assertNotIn(pair, (self.repo / checker).read_text())
        self.commit("drop its baseline line")
        dropped = self.push()
        self.assertEqual(dropped.returncode, 0, dropped.stdout + dropped.stderr)

    def test_a_push_that_renames_a_baseline_import_s_last_file_is_not_told_to_drop_the_line(self):
        # The rename side of the same fix: the old path is gone but the new one still imports the module.
        self.write(f"{PKG}/Package.swift", self.WAKEUPS_PACKAGE)
        self.write(f"{PKG}/Sources/CmuxNextWakeups/Wakeups.swift", "public enum Wakeups {}\n")
        self.write(f"{PKG}/Tests/CmuxNextActionsTests/A.swift", "import CmuxNextWakeups\n")
        self.commit("the one file under a baseline import")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        self.git("mv", f"{PKG}/Tests/CmuxNextActionsTests/A.swift", f"{PKG}/Tests/CmuxNextActionsTests/C.swift")
        self.commit("rename it")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertNotIn("drop its line", output)

    def test_a_manifest_edit_does_not_put_a_changed_test_under_production_rules(self):
        # Review of 115ed33e: the package's file list for the dependency check replaced ast-grep's list of changed
        # production sources, so a test's try! failed only when the push also changed Package.swift.
        self.write(f"{PKG}/Package.swift", self.DEPS_PACKAGE)
        self.write(f"{PKG}/Tests/CmuxNextKitTests/KitTests.swift", "import CmuxNextKit\n")
        self.commit("a test target")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        self.write(f"{PKG}/Package.swift",
                   self.DEPS_PACKAGE.replace('dependencies: ["CmuxNextKit"]', self.TWO_DEPS))
        self.write(f"{PKG}/Tests/CmuxNextKitTests/TryTests.swift", self.with_try("TryTests"))
        self.commit("a manifest edit and a test with try!")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertNotIn("TryTests.swift", output)

    def test_push_that_adds_a_raw_spawn_in_a_daemon_crate_is_refused(self):
        # Reviews 1 and 2 of pl-holder-11: on macOS a daemon child started any other way than
        # cmux_process::Command can inherit a PTY master the daemon is receiving on another thread.
        self.write("cmux-tui/crates/cmux-tui-core/src/fresh.rs",
                   'pub fn run() { let _ = std::process::Command::new("git").output(); }\n')
        self.commit("adds a raw spawn to the daemon")
        before = self.remote_head()

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before, "the raw spawn must not reach origin")
        self.assertIn("check-no-raw-spawn", output)
        self.assertIn("fresh.rs", output)

    def test_push_with_a_spawn_through_cmux_process_or_outside_the_daemon_passes(self):
        self.write("cmux-tui/crates/cmux-tui-core/src/fresh.rs",
                   'pub fn run() { let _ = cmux_process::Command::new("git").output(); }\n')
        self.write("cmux-tui/crates/cmux-tui-core/tests/fresh.rs",
                   '#[test] fn t() { let _ = std::process::Command::new("git").output(); }\n')
        self.write("cmux-tui/crates/acpmux/src/fresh.rs",
                   'pub fn run() { let _ = std::process::Command::new("git").output(); }\n')
        self.commit("spawns through cmux_process, in a test and in another crate")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_spawn_owner_reads_unchanged_path_declaration_and_refuses_product_spawn(self):
        src = "cmux-tui/crates/fixture/src/"
        self.write(src + "lib.rs", "mod session;\nmod worker;\n")
        self.write(src + "session.rs", '#[cfg(test)]\n#[path = "backpressure.rs"]\nmod bench;\n')
        self.write(src + "worker.rs", "")
        self.commit("crate with a test-only module at a sibling path")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")

        spawn = "pub fn run() {\n    tokio::spawn(async {});\n}\n"
        self.write(src + "backpressure.rs", spawn)
        self.commit("spawn in the test-only module")
        result = self.push()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

        self.write(src + "worker.rs", spawn)
        self.commit("spawn in a production module")
        result = self.push()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("worker.rs has 1 spawn line", result.stdout + result.stderr)

    def test_the_raw_spawn_guard_rules_hold(self):
        # The guard's own rule tests (per-file counts, the ratchet, scope), with the pre-push set.
        result = subprocess.run(["bash", str(SOURCE / "scripts/cmux-next/tests/check-no-raw-spawn.test.sh")],
                                text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_push_that_adds_a_raw_file_lock_is_refused(self):
        # The lock-by-close audit (lane c-agenthost): a lock that only its close releases stays held in a child forked
        # while the descriptor was open; new code takes file locks through cmux_file_lock::FileLock.
        self.write("cmux-tui/crates/cmux-tui-core/src/fresh.rs",
                   "pub fn run(f: &std::fs::File) { let _ = f.lock_exclusive(); }\n")
        self.commit("adds a raw file lock")
        before = self.remote_head()

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before, "the raw file lock must not reach origin")
        self.assertIn("check-no-raw-flock", output)
        self.assertIn("fresh.rs", output)

    def test_push_with_a_file_lock_through_cmux_file_lock_or_in_a_test_passes(self):
        self.write("cmux-tui/crates/cmux-tui-core/src/fresh.rs",
                   "pub fn run(f: std::fs::File) { let _ = cmux_file_lock::FileLock::take(f, Kind::Exclusive); }\n")
        self.write("cmux-tui/crates/cmux-tui-core/tests/fresh.rs",
                   "#[test] fn t() { let f = std::fs::File::open(\"x\").unwrap(); let _ = f.lock_exclusive(); }\n")
        self.write("cmux-tui/crates/cmux-file-lock/src/fresh.rs",
                   "pub fn run(fd: i32) { unsafe { libc::flock(fd, libc::LOCK_EX) }; }\n")
        self.commit("locks through cmux_file_lock, in a test and in the lock crate")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_the_raw_file_lock_guard_rules_hold(self):
        # The guard's own rule tests (per-file counts, the ratchet, scope), with the pre-push set.
        result = subprocess.run(["bash", str(SOURCE / "scripts/cmux-next/tests/check-no-raw-flock.test.sh")],
                                text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_push_that_writes_a_view_in_a_display_hook_is_refused(self):
        # The display-pass audit (2026-12-07): updateLayer runs while Core Animation displays the layers, so a view
        # marked there (an image view's tint marks on every set) makes AppKit display the window again in the same
        # commit and walk every layer of the app.
        self.write(f"{PKG}/Sources/CmuxNextKit/FreshBadgeView.swift",
                   "import AppKit\n\nfinal class FreshBadgeView: NSView {\n    private let icon = NSImageView()\n\n"
                   "    override func updateLayer() {\n        icon.contentTintColor = .labelColor\n    }\n}\n")
        self.commit("adds a view write in a display hook")
        before = self.remote_head()

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before, "the view write in a display hook must not reach origin")
        self.assertIn("check-display-writes", output)
        self.assertIn("FreshBadgeView.swift:7: FreshBadgeView.updateLayer(): icon.contentTintColor", output)

    def test_push_with_a_layer_write_in_a_display_hook_and_the_view_write_at_state_time_passes(self):
        self.write(f"{PKG}/Sources/CmuxNextKit/FreshBadgeView.swift",
                   "import AppKit\n\nfinal class FreshBadgeView: NSView {\n    private let icon = NSImageView()\n"
                   "    private let glow = CALayer()\n\n"
                   "    override func viewDidChangeEffectiveAppearance() {\n        super.viewDidChangeEffectiveAppearance()\n"
                   "        icon.contentTintColor = .labelColor\n    }\n\n"
                   "    override func updateLayer() {\n        glow.frame = bounds\n        glow.isHidden = bounds.isEmpty\n    }\n}\n")
        self.commit("writes its layers in the display hook and its view where the state changes")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_the_display_write_guard_rules_hold(self):
        # The guard's own rule tests (hooks, helpers, other views' setters, the per-file ratchet), with the pre-push set.
        result = subprocess.run(["bash", str(SOURCE / "scripts/cmux-next/tests/check-display-writes.test.sh")],
                                text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_push_that_adds_an_eager_list_is_refused(self):
        # Leo 2026-11-18: "we draw the visible area, right? ... we need to be able to guard against that."
        self.write("Packages/macOS/CmuxNext/Sources/CmuxNextApp/EagerList.swift",
                   "func refresh(table: NSTableView) {\n    table.reloadData()\n}\n")
        self.commit("adds an unconditional reloadData")
        before = self.remote_head()

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before, "the eager list must not reach origin")
        self.assertIn("visible-only-reload-data", output)
        self.assertIn("EagerList.swift", output)

    def test_the_visible_only_guard_rules_hold(self):
        # Each visible-only-* ast-grep rule, its escapes and scope, and the per-file ratchet.
        result = subprocess.run(["bash", str(SOURCE / "scripts/cmux-next/tests/check-visible-only.test.sh")],
                                text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_the_app_id_special_cases_guard_rules_hold(self):
        # Zero first-party privilege (docs/app-store-platonic-ideal.md 5): the guard's own rule tests.
        result = subprocess.run(["bash", str(SOURCE / "scripts/cmux-next/tests/check-app-id-special-cases.test.sh")],
                                text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_push_that_names_an_apple_device_in_an_app_intent_is_refused(self):
        # ITMS-90626 (2026-10-20): Apple rejected cmux INTERNAL builds after upload for this text.
        before = self.remote_head()
        self.write("cmux-next-ios/App/ChiefVoiceIntents.swift", INTENT.replace("this device", "this iPhone"))
        self.commit("intent text names the iPhone")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before, "the rejected text must not reach origin")
        self.assertIn("90626-reserved-term", output)

    def test_push_with_device_neutral_app_intent_text_passes(self):
        self.write("cmux-next-ios/App/ChiefVoiceIntents.swift", INTENT)
        self.commit("intent text for every device")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_push_with_an_unparsable_cargo_manifest_is_refused_even_with_a_skip_reason(self):
        # #60612 (2026-11-27) merged a second `url.workspace = true` into cmux-mobile-link-ffi/Cargo.toml; cargo refused
        # the manifest and every pull request's `plan (changed Cargo workspaces)` failed until #62073.
        before = self.remote_head()
        self.write("crates/ffi/Cargo.toml",
                   '[package]\nname = "ffi"\n\n[dependencies]\nurl.workspace = true\nuuid.workspace = true\n'
                   'url.workspace = true\n')
        self.commit("duplicate dependency key")

        result = self.push(CMUX_NEXT_CHECKS_SKIP_REASON="unrelated")

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before, "the broken manifest must not reach origin")
        self.assertIn("Cargo manifests parse (Cargo.toml)", output)
        self.assertIn("crates/ffi/Cargo.toml: Cannot overwrite a value", output)

    def test_push_with_a_parsable_cargo_manifest_passes_the_manifest_check(self):
        self.write("crates/ffi/Cargo.toml",
                   '[package]\nname = "ffi"\n\n[dependencies]\nurl.workspace = true\nuuid.workspace = true\n')
        self.commit("one url key")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotIn("Cargo manifests parse (Cargo.toml)", output)

    def test_push_that_adds_conflict_markers_is_refused_even_with_a_skip_reason(self):
        # c779988d57d (2026-10-22) landed an unresolved merge in a test file; no scanner reads tests.
        before = self.remote_head()
        self.write(f"{PKG}/Tests/CmuxNextKitTests/MergedTests.swift",
                   "struct T {\n<<<<<<< HEAD\n    let a = 1\n=======\n    let a = 2\n>>>>>>> abc1234 (other)\n}\n")
        self.commit("unresolved merge")

        result = self.push(CMUX_NEXT_CHECKS_SKIP_REASON="unrelated")

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before, "the conflicted file must not reach origin")
        self.assertIn("Merge conflict markers", output)
        self.assertIn("MergedTests.swift:2: <<<<<<< HEAD", output)

    def test_push_that_commits_a_file_a_build_time_generator_writes_is_refused(self):
        # 2026-11-22: #49757 committed SettingsSchema+Appearance5.generated.swift after #50929 moved the settings
        # sources into a SwiftPM build plugin (generated-files.json: settings-sources, status "build"), and the
        # package stopped compiling (two definitions of each setting). The guard that knew (cmux-next-guards.yml,
        # "cmux-next no new generated files") runs on a feat-cmux-next pull request only with full-ci and on a
        # push once per 30-minute window, so nothing judged the merge before it landed.
        output = f"{PKG}/Sources/CmuxNextSettings/Schema/SettingsSchema+Appearance5.generated.swift"
        shutil.copyfile(SOURCE / "scripts/ci/generated-files.json", self.repo / "scripts/ci/generated-files.json")
        self.commit("the generated-files manifest")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        before = self.remote_head()
        self.write(output, "// GENERATED by settings-sources. Do not edit.\nenum Appearance5 {}\n")
        self.commit("commits a build-time output")

        result = self.push()

        text = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, text)
        self.assertEqual(self.remote_head(), before, "the generated file must not reach origin")
        self.assertIn("No new committed generated files", text)
        self.assertIn(f"{output}: a new committed generated file", text)
        self.assertIn("settings-sources, status build", text)

        # The same push without the generated file goes through: only the file is refused.
        self.git("rm", "--quiet", output)
        self.write(f"{PKG}/Sources/CmuxNextSettings/Schema/Appearance5.swift", "enum Appearance5Source {}\n")
        self.commit("the source only")
        result = self.push()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def cargo_workspace(self):
        """A two-crate cmux-tui workspace with a matching Cargo.lock; the push env cargo needs under this HOME."""
        cargo = shutil.which("cargo")
        if cargo is None:
            self.skipTest("no cargo on this host")
        real_home = Path(os.environ.get("HOME", str(Path.home())))
        env = {"CARGO_HOME": os.environ.get("CARGO_HOME", str(real_home / ".cargo")),
               "RUSTUP_HOME": os.environ.get("RUSTUP_HOME", str(real_home / ".rustup")),
               "PATH": f"{Path(cargo).parent}:{self.env.get('PATH', '')}"}
        self.write("cmux-tui/Cargo.toml", '[workspace]\nmembers = ["crates/a", "crates/b"]\nresolver = "2"\n')
        for name in ("a", "b"):
            self.write(f"cmux-tui/crates/{name}/Cargo.toml",
                       f'[package]\nname = "{name}"\nversion = "0.1.0"\nedition = "2021"\n')
            self.write(f"cmux-tui/crates/{name}/src/lib.rs", "")
        made = subprocess.run(["cargo", "generate-lockfile", "--offline"], cwd=self.repo / "cmux-tui",
                              env={**self.env, **env}, text=True, capture_output=True)
        self.assertEqual(made.returncode, 0, made.stderr)
        self.commit("cmux-tui workspace")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        return env

    def test_a_cargo_dependency_moved_without_its_lock_is_refused(self):
        # 2026-11-02: #31462 changed a crate's Cargo.toml and left Cargo.lock behind; every --locked step failed.
        env = self.cargo_workspace()
        before = self.remote_head()
        self.write("cmux-tui/crates/a/Cargo.toml", '[package]\nname = "a"\nversion = "0.1.0"\nedition = "2021"\n'
                   '\n[dependencies]\nb = { path = "../b" }\n')
        self.commit("a uses b")

        result = self.push(**env)

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before)
        self.assertIn("cmux-tui/Cargo.lock: does not match its manifests", output)

    def test_a_manifest_change_that_leaves_another_workspaces_lock_stale_is_refused(self):
        # 2026-11-10: eb4f3eb1d94 changed cmux-tui/Cargo.toml and cmux-tui/Cargo.lock only; cmux-app-ffi, a workspace
        # of its own that builds cmux-tui's crates by path, kept a stale lock and every --locked step there stopped.
        env = self.cargo_workspace()
        self.write("cmux-tui/crates/ffi/Cargo.toml", '[package]\nname = "ffi"\nversion = "0.1.0"\nedition = "2021"\n'
                   '\n[dependencies]\na = { path = "../a" }\n\n[workspace]\n')
        self.write("cmux-tui/crates/ffi/src/lib.rs", "")
        made = subprocess.run(["cargo", "generate-lockfile", "--offline"], cwd=self.repo / "cmux-tui/crates/ffi",
                              env={**self.env, **env}, text=True, capture_output=True)
        self.assertEqual(made.returncode, 0, made.stderr)
        self.commit("ffi workspace")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        before = self.remote_head()
        self.write("cmux-tui/crates/a/Cargo.toml", '[package]\nname = "a"\nversion = "0.1.0"\nedition = "2021"\n'
                   '\n[dependencies]\nb = { path = "../b" }\n')
        locked = subprocess.run(["cargo", "metadata", "--offline", "--format-version", "1"], cwd=self.repo / "cmux-tui",
                                env={**self.env, **env}, capture_output=True, text=True)
        self.assertEqual(locked.returncode, 0, locked.stderr)
        self.commit("a uses b, with cmux-tui's lock only")

        result = self.push(**env)

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before)
        self.assertIn("cmux-tui/crates/ffi/Cargo.lock: does not match its manifests", output)
        self.assertNotIn("cmux-tui/Cargo.lock: does not match", output)
        self.assertIn("cargo-locks.py fix", output)

    def test_a_cargo_dependency_with_its_lock_pushes(self):
        env = self.cargo_workspace()
        self.write("cmux-tui/crates/a/Cargo.toml", '[package]\nname = "a"\nversion = "0.1.0"\nedition = "2021"\n'
                   '\n[dependencies]\nb = { path = "../b" }\n')
        locked = subprocess.run(["cargo", "metadata", "--offline", "--format-version", "1"], cwd=self.repo / "cmux-tui",
                                env={**self.env, **env}, capture_output=True, text=True)
        self.assertEqual(locked.returncode, 0, locked.stderr)
        self.commit("a uses b, with the lock")

        result = self.push(**env)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    CHROME_VECTORS = "schemas/theme/chrome-layer-colors.json"
    CHROME_PALETTE = f"{PKG}/Sources/CmuxNextDesign/MainPane.swift"

    def test_a_chrome_colour_change_without_a_chrome_look_trailer_is_refused_even_with_a_skip_reason(self):
        # #39984 dimmed the sidebar for a non-Leo issue (Leo 2026-11-11: "bro why is the sidebar now a different
        # color?"): the recorded chrome colours change only on Leo's words.
        before = self.remote_head()
        self.write(self.CHROME_VECTORS, '{"cases": [{"theme": "dark", "sidebar": "#141414"}]}\n')
        self.commit("sidebar: dim the list")

        result = self.push(CMUX_NEXT_CHECKS_SKIP_REASON="unrelated")

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before)
        self.assertIn("Chrome layer look", output)
        self.assertIn("no `Chrome-Look-OK:` trailer", output)

    def test_a_chrome_look_trailer_without_leo_is_refused(self):
        # The Sidebar-Look trailer on #39984 quoted another person's issue; this one must quote Leo.
        self.write(self.CHROME_VECTORS, '{"cases": [{"theme": "dark", "sidebar": "#141414"}]}\n')
        self.commit('sidebar: dim the list\n\nChrome-Look-OK: issue 39956 "match the Codex sidebar"')

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn("does not quote Leo", output)

    def test_a_chrome_look_trailer_naming_leo_without_his_words_is_refused(self):
        self.write(self.CHROME_VECTORS, '{"cases": [{"theme": "dark", "sidebar": "#141414"}]}\n')
        self.commit("sidebar: dim the list\n\nChrome-Look-OK: Leo said it was fine")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn("does not quote Leo", output)

    def test_a_chrome_colour_change_quoting_leo_pushes(self):
        self.write(self.CHROME_VECTORS, '{"cases": [{"theme": "dark", "sidebar": "#1E1E1E"}]}\n')
        self.commit('chrome: one surface\n\nChrome-Look-OK: Leo 2026-11-11 "bro why is the sidebar now a different color?"')

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_chrome_token_source_hunk_naming_a_chrome_token_needs_the_trailer(self):
        self.write(self.CHROME_PALETTE, "struct Palette {\n    // the window\n    static let windowBackground = 1\n"
                   "    static let textPrimary = 2\n}\n")
        self.commit('palette: start\n\nChrome-Look-OK: Leo 2026-11-11 "one surface with the chrome"')
        self.write(self.CHROME_PALETTE, "struct Palette {\n    // the window\n    static let windowBackground = 3\n"
                   "    static let textPrimary = 2\n}\n")
        self.commit("palette: a darker window")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn("palette: a darker window", output)
        self.assertIn("no `Chrome-Look-OK:` trailer", output)

    def test_a_chrome_token_source_change_away_from_chrome_tokens_needs_no_trailer(self):
        lines = ["struct Palette {", "    static let windowBackground = 1"] + [f"    // {i}" for i in range(12)]
        self.write(self.CHROME_PALETTE, "\n".join(lines + ["    static let textPrimary = 2", "}"]) + "\n")
        self.commit('palette: start\n\nChrome-Look-OK: Leo 2026-11-11 "one surface with the chrome"')
        self.write(self.CHROME_PALETTE, "\n".join(lines + ["    static let textPrimary = 4", "}"]) + "\n")
        self.commit("palette: brighter text")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_later_commit_does_not_launder_an_earlier_chrome_change(self):
        self.write(self.CHROME_VECTORS, '{"cases": [{"theme": "dark", "sidebar": "#141414"}]}\n')
        self.commit("sidebar: dim the list")
        self.write(self.CHROME_VECTORS, '{"cases": [{"theme": "dark", "sidebar": "#151515"}]}\n')
        self.commit('sidebar: dim less\n\nChrome-Look-OK: Leo 2026-11-11 "one surface with the chrome"')

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn("sidebar: dim the list", output)

    SIDEBAR_VIEW = f"{PKG}/Sources/CmuxNextSidebar/Views/RowView.swift"

    def test_a_sidebar_view_change_without_a_sidebar_look_trailer_is_refused_even_with_a_skip_reason(self):
        # 233 sidebar commits in four days undid each other (Lawrence 2026-10-23): the owner keeps the look.
        before = self.remote_head()
        self.write(self.SIDEBAR_VIEW, "struct RowView {\n    let inset = 22\n}\n")
        self.commit("sidebar: move the title")

        result = self.push(CMUX_NEXT_CHECKS_SKIP_REASON="unrelated")

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before)
        self.assertIn("Sidebar look owner", output)
        self.assertIn("no `Sidebar-Look:` trailer", output)

    def test_a_sidebar_change_outside_views_also_needs_the_trailer(self):
        # a702 (2026-10-25) turned the pinned section's tiles into rows in Sections/, outside Views/.
        self.write(f"{PKG}/Sources/CmuxNextSidebar/Sections/SectionFlow.swift", "struct SectionFlow {\n    let rows = true\n}\n")
        self.commit("sidebar: pinned section draws rows")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn("no `Sidebar-Look:` trailer", output)

    def test_sidebar_strings_need_no_trailer(self):
        self.write(f"{PKG}/Sources/CmuxNextSidebar/Strings.swift", "let hello = \"Hello\"\n")
        self.commit("sidebar: copy")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_visual_sidebar_change_must_update_the_owner_note(self):
        self.write(self.SIDEBAR_VIEW, "struct RowView {\n    let inset = 22\n}\n")
        self.commit("sidebar: move the title\n\nSidebar-Look: Lawrence 11405 text as left as possible")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn("must add its entry under plans/cmux-next/sidebar-owner/", output)

    def test_a_visual_sidebar_change_with_the_note_passes(self):
        self.write(self.SIDEBAR_VIEW, "struct RowView {\n    let inset = 6\n}\n")
        self.write("plans/cmux-next/sidebar-owner.md", "# owner\n- titles at the inset (Lawrence 11405)\n")
        self.commit("sidebar: title at the inset\n\nSidebar-Look: Lawrence 11405 text as left as possible")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_visual_sidebar_change_with_an_entry_file_passes(self):
        # One file per entry (scripts/ci/entry_logs.py): two PRs logging looks never share a line of the note.
        self.write(self.SIDEBAR_VIEW, "struct RowView {\n    let inset = 6\n}\n")
        self.write("plans/cmux-next/sidebar-owner/2026-11-25-title-inset.md",
                   "- 2026-11-25 (lane/x): Sidebar-Look: Lawrence 11405: titles at the inset\n")
        self.commit("sidebar: title at the inset\n\nSidebar-Look: Lawrence 11405 text as left as possible")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_sidebar_change_marked_no_visual_change_passes_without_the_note(self):
        self.write(self.SIDEBAR_VIEW, "struct RowView {\n    let cache = [Int]()\n}\n")
        self.commit("sidebar: cache the rows\n\nSidebar-Look: no visual change")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_later_commit_does_not_launder_an_earlier_sidebar_change(self):
        self.write(self.SIDEBAR_VIEW, "struct RowView {\n    let inset = 22\n}\n")
        self.commit("sidebar: move the title")
        self.write(self.SIDEBAR_VIEW, "struct RowView {\n    let inset = 23\n}\n")
        self.write("plans/cmux-next/sidebar-owner.md", "# owner\n")
        self.commit("sidebar: tweak\n\nSidebar-Look: Lawrence said so")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn("sidebar: move the title", output)

    def test_a_sidebar_change_the_owner_logged_passes_in_the_ci_sweep(self):
        # dcd4316ef5c (2026-10-23) reached the branch from an old hook copy; the owner logs it once.
        self.write(self.SIDEBAR_VIEW, "struct RowView {\n    let flash = true\n}\n")
        self.commit("scrollers: flash on enter")
        first = self.git("rev-parse", "HEAD").stdout.strip()
        base = self.git("rev-parse", "HEAD^").stdout.strip()
        gate = self.repo / "scripts/cmux-next/prepush-gate.py"
        sweep = lambda: subprocess.run(["python3", "-I", str(gate), "--only", "sidebar", "--commits", f"{base}..HEAD"],
                                       cwd=self.repo, env=self.env, text=True, capture_output=True)
        unlogged = sweep()
        self.assertNotEqual(unlogged.returncode, 0, unlogged.stdout + unlogged.stderr)
        self.write("plans/cmux-next/sidebar-owner.md", f"# owner\n- {first[:11]} scrollers (a595), no look change\n")
        self.commit("plans: log the scroller commit")

        logged = sweep()

        self.assertEqual(logged.returncode, 0, logged.stdout + logged.stderr)

    def test_a_sidebar_change_logged_in_an_entry_file_passes_in_the_ci_sweep(self):
        self.write(self.SIDEBAR_VIEW, "struct RowView {\n    let flash = true\n}\n")
        self.commit("scrollers: flash on enter")
        first = self.git("rev-parse", "HEAD").stdout.strip()
        base = self.git("rev-parse", "HEAD^").stdout.strip()
        gate = self.repo / "scripts/cmux-next/prepush-gate.py"
        sweep = lambda: subprocess.run(["python3", "-I", str(gate), "--only", "sidebar", "--commits", f"{base}..HEAD"],
                                       cwd=self.repo, env=self.env, text=True, capture_output=True)
        self.assertNotEqual(sweep().returncode, 0)
        self.write("plans/cmux-next/sidebar-owner/2026-11-25-scrollers.md",
                   f"- {first[:11]} scrollers (a595), no look change\n")
        self.commit("plans: log the scroller commit")

        logged = sweep()

        self.assertEqual(logged.returncode, 0, logged.stdout + logged.stderr)

    def test_a_pull_request_sweep_warns_on_a_base_commit_and_errors_on_its_own(self):
        # 2026-10-29: two feat-cmux-next commits without the owner's record (#24073, #24295) put an ##[error] on
        # every pull request's checks, and next-autoland read it as the PR's own red (#27454). A pull request is
        # judged on its own commits (--own-range); the base's debt is a warning that names the commit there, and
        # stays an error on the branch's push sweep (no --own-range).
        start = self.git("rev-parse", "HEAD").stdout.strip()
        self.write(self.SIDEBAR_VIEW, "struct RowView {\n    let inset = 22\n}\n")
        self.commit("sidebar: a base commit with no record")
        on_base = self.git("rev-parse", "HEAD").stdout.strip()
        gate = self.repo / "scripts/cmux-next/prepush-gate.py"
        sweep = lambda *extra: subprocess.run(
            ["python3", "-I", str(gate), "--only", "sidebar", "--commits", f"{start}..HEAD", *extra],
            cwd=self.repo, env=self.env, text=True, capture_output=True)

        # The pull request adds an unrelated commit: the base commit is only a warning.
        self.write("docs/notes.md", "notes\n")
        self.commit("docs: notes")
        pr_run = sweep("--own-range", f"{on_base}..HEAD")
        output = pr_run.stdout + pr_run.stderr
        self.assertEqual(pr_run.returncode, 0, output)
        self.assertNotIn("::error", output)
        self.assertIn("::warning title=Sidebar look owner (base commit)::", output)
        self.assertIn(on_base[:11], output)
        self.assertIn("plans/cmux-next/sidebar-owner/", output)
        self.assertIn("no `Sidebar-Look:` trailer. Add", output, "the warning carries the whole finding")

        # The branch's push sweep (no --own-range) still fails on the same base commit.
        push_run = sweep()
        self.assertNotEqual(push_run.returncode, 0, push_run.stdout + push_run.stderr)
        self.assertIn("::error title=Sidebar look owner::", push_run.stdout)

        # A sidebar commit of the pull request's own stays an error, next to the base commit's warning.
        self.write(self.SIDEBAR_VIEW, "struct RowView {\n    let inset = 23\n}\n")
        self.commit("sidebar: the pull request's own commit with no record")
        own_commit = self.git("rev-parse", "HEAD").stdout.strip()
        pr_run = sweep("--own-range", f"{on_base}..HEAD")
        output = pr_run.stdout + pr_run.stderr
        self.assertNotEqual(pr_run.returncode, 0, output)
        self.assertIn("::error title=Sidebar look owner::1 commit(s)", output)
        self.assertIn(own_commit[:11], output.split("::warning")[0])
        self.assertIn(f"{on_base[:11]}", output.split("::warning", 1)[1])

    def test_a_fixture_that_mentions_one_marker_passes(self):
        self.write("docs/merging.md", "Git writes a line such as\n<<<<<<< HEAD\nat the top of a hunk.\n")
        self.commit("docs mention a marker")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    # Crash-allow-OK (lead 2026-10-24): the hook runs the installed crash data, so a reviewed allowlist entry needs
    # the commit trailer; only that commit's own additions are read from the push.
    def add_allow_entry(self, path, count=1):
        import json
        allowlist = self.repo / "scripts/cmux-next/crash-allowlist.json"
        data = json.loads(allowlist.read_text())
        data["allow"].append({"path": path, "class": "swift.unowned", "count": count, "reason": "fixture",
                              "reviewer": "fixture review"})
        allowlist.write_text(json.dumps(data, indent=1) + "\n")

    def test_a_crash_allowlist_entry_without_the_trailer_is_refused(self):
        self.write(f"{PKG}/Sources/CmuxNextKit/Fresh.swift", NEW_WITH_UNOWNED)
        self.add_allow_entry(f"{PKG}/Sources/CmuxNextKit/Fresh.swift")
        self.commit("adds an unowned reference and its allowlist entry, no trailer")
        before = self.remote_head()

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn("Crash allowlist review", output)
        self.assertEqual(self.remote_head(), before)

    def test_a_crash_allowlist_entry_with_the_trailer_passes_and_is_named(self):
        self.write(f"{PKG}/Sources/CmuxNextKit/Fresh.swift", NEW_WITH_UNOWNED)
        self.add_allow_entry(f"{PKG}/Sources/CmuxNextKit/Fresh.swift")
        self.commit("adds an unowned reference and its allowlist entry\n\nCrash-allow-OK: review 4 of PL-blocking")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertIn("reviewed raises of the pushed crash data", output)
        self.assertIn("allow swift.unowned in Packages/macOS/CmuxNext/Sources/CmuxNextKit/Fresh.swift", output)

    def test_a_trailer_covers_only_its_own_commit(self):
        self.write(f"{PKG}/Sources/CmuxNextKit/Fresh.swift", NEW_WITH_UNOWNED)
        self.add_allow_entry(f"{PKG}/Sources/CmuxNextKit/Fresh.swift")
        self.commit("adds an unowned reference and its allowlist entry, no trailer")
        self.write(f"{PKG}/Sources/CmuxNextKit/Other.swift", NEW_CLEAN.replace("Fresh", "Other"))
        self.commit("other work\n\nCrash-allow-OK: someone")
        before = self.remote_head()

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertNotIn("reviewed raises of the pushed crash data", output)
        self.assertEqual(self.remote_head(), before)

    # The crash ratchet (scripts/cmux-next/crash_ratchet.py, CI's cmux-next-guards "cmux-next crash ratchet" step)
    # counts the Rust unwraps of each crate against crash-safety-baseline.json (cmux-tui-core: over a thousand). The
    # gate's trees hold only the changed files, so their count never reached the row: #39304's first head (60550abe)
    # added two non-test `.lock().unwrap()`, passed the hook and was refused by CI. A main-based push (no CmuxNext app
    # entry in its tree) got no crash check at all: check-crash-safety.sh died on the missing file and only warned.
    CRATE_FILE = "cmux-tui/crates/cmux-tui-core/src/undo_fixture.rs"
    RUST_CLEAN = """use std::sync::Mutex;

pub struct Snapshot {
    state: Mutex<u32>,
}

impl Snapshot {
    pub fn read(&self) -> u32 {
        *self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }
}
"""
    RUST_LOCK_UNWRAP = RUST_CLEAN.replace("unwrap_or_else(std::sync::PoisonError::into_inner)", "unwrap()")
    RUST_CLEAN_MORE = RUST_CLEAN + """
pub fn twice(value: u32) -> u32 {
    value.saturating_mul(2)
}
"""

    def main_branch(self, *, inherited_swift=None):
        """origin/main as this clone fetched it: cut from feat-cmux-next's base, without the CmuxNext app entry (the
        feat-only path check-crash-safety.sh reads) and with a clean cmux-tui crate file. Pushed past the hook."""
        self.git("checkout", "--quiet", "-b", "main", "origin/feat-cmux-next")
        self.git("rm", "--quiet", f"{PKG}/Sources/CmuxNextApp/CmuxNextApp.swift")
        self.write(self.CRATE_FILE, self.RUST_CLEAN)
        if inherited_swift:
            self.write(inherited_swift, "struct InheritedSwift {}\n")
        self.commit("main: its own tree")
        self.assertEqual(self.push_ref("main", "--no-verify").returncode, 0)
        self.git("fetch", "--quiet", "origin")
        self.git("checkout", "--quiet", "-b", "topic", "--no-track", "origin/main")

    def test_a_new_main_based_branch_typechecks_only_its_own_swift(self):
        self.main_branch(inherited_swift="Inherited.swift")
        self.write("Topic.swift", "struct TopicSwift {}\n")
        self.commit("main-based: add one Swift file")

        checker = self.root / "cmux-typecheck-changed"
        checker.write_text("#!/bin/sh\nprintf 'typecheck target: %s\\n' \"$@\"\n")
        checker.chmod(0o755)
        result = self.push_ref("topic", PATH=f"{self.root}{os.pathsep}{self.env['PATH']}")

        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertIn("cut from origin/main", output)
        self.assertEqual([line for line in output.splitlines() if line.startswith("typecheck target:")],
                         ["typecheck target: Topic.swift"], output)

    def test_a_main_based_push_that_adds_a_lock_unwrap_is_refused(self):
        self.main_branch()
        self.write(self.CRATE_FILE, self.RUST_LOCK_UNWRAP)
        self.commit("main-based: a lock().unwrap() in production code")

        result = self.push_ref("topic")

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertFalse(self.remote_has("refs/heads/topic"), "the unwrap must not reach origin")
        self.assertIn("cut from origin/main", output, "control: the push is judged as main-based")
        self.assertIn("Crash ratchet", output)
        self.assertIn(f"{self.CRATE_FILE}:", output)
        self.assertIn("unwrap", output)

    def test_a_main_based_clean_push_passes_with_no_crash_check_warning(self):
        self.main_branch()
        self.write(self.CRATE_FILE, self.RUST_CLEAN_MORE)
        self.commit("main-based: clean Rust")

        result = self.push_ref("topic")

        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertIn("cut from origin/main", output, "control: the push is judged as main-based")
        self.assertNotIn("FileNotFoundError", output)
        self.assertNotIn("CmuxNextApp.swift", output)
        self.assertNotIn("did not run cleanly", output)

    def test_a_main_based_push_touching_a_shared_package_is_judged_without_the_cmux_next_package(self):
        # main has no Packages/macOS/CmuxNext at all. A main push touching Packages/Shared/ (2026-11-17, a CmuxHomeCore
        # test) ran "Main-thread concurrency", whose check-concurrency.sh opened the missing Package.swift, died with
        # FileNotFoundError in package_targets, and the hook refused the push without a verdict.
        self.main_branch()
        self.git("rm", "-r", "--quiet", PKG)
        self.commit("main: no CmuxNext package")
        self.assertEqual(self.push_ref("HEAD:main", "--no-verify").returncode, 0)
        self.git("fetch", "--quiet", "origin")
        self.git("reset", "--quiet", "--hard", "origin/main")
        self.write("Packages/Shared/CmuxHomeCore/Tests/CmuxHomeCoreTests/FixtureTests.swift",
                   "import Testing\n\n@Test func fixture() {\n    #expect(1 + 1 == 2)\n}\n")
        self.commit("main-based: a shared package test")

        result = self.push_ref("topic")

        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertIn("cut from origin/main", output, "control: the push is judged as main-based")
        self.assertNotIn("FileNotFoundError", output)
        self.assertNotIn("did not run cleanly", output)
        self.assertEqual(self.remote_head_of("topic"), self.git("rev-parse", "HEAD").stdout.strip())

    def test_a_feat_based_push_that_adds_a_lock_unwrap_is_refused(self):
        self.write(self.CRATE_FILE, self.RUST_CLEAN)
        self.commit("base: a clean crate file")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        before = self.remote_head()
        self.write(self.CRATE_FILE, self.RUST_LOCK_UNWRAP)
        self.commit("a lock().unwrap() in production code")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before, "the unwrap must not reach origin")
        self.assertIn("Crash ratchet", output)
        self.assertIn(f"{self.CRATE_FILE}:", output)
        self.assertIn("unwrap", output)

    def test_a_test_only_lock_unwrap_passes(self):
        # The ratchet skips test code: an inline #[cfg(test)] module, and a file a `#[cfg(test)] mod name;` line in
        # an unchanged file declares (the gate's trees need that declaring file to tell).
        self.write("cmux-tui/crates/cmux-tui-core/src/lib.rs", "#[cfg(test)]\nmod test_support;\n")
        self.commit("base: a test-only module declaration")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        self.write("cmux-tui/crates/cmux-tui-core/src/test_support.rs",
                   self.RUST_LOCK_UNWRAP.replace("pub struct", "pub(crate) struct"))
        self.write(self.CRATE_FILE, self.RUST_CLEAN + """
#[cfg(test)]
mod tests {
    #[test]
    fn reads() {
        let state = std::sync::Mutex::new(1);
        assert_eq!(*state.lock().unwrap(), 1);
    }
}
""")
        self.commit("test-only lock().unwrap()")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    # A ratchet row a push lowers or deletes with the sites it removes (lead 2026-11-03, #33091): the installed
    # baseline cannot know the push lowered it, so it read the fix as "fewer than the baseline" and refused it. Each
    # tree reads its own row where that is lower; a raise or a new row still reads the installed copy.
    SCAN = "cmux-tui/crates/fixture/src/scan.rs"

    def scan_source(self, sites):
        return "".join("pub fn exe%d(pid: i32) -> String {\n    format!(\"/proc/{pid}/exe\")\n}\n" % i
                       for i in range(sites))

    def set_scan_row(self, count):
        path = self.repo / "scripts/cmux-next/process-scan-baseline.tsv"
        lines = [line for line in path.read_text().splitlines() if not line.startswith(self.SCAN + "\t")]
        if count:
            lines.append(f"{self.SCAN}\t{count}\tremove\tfixture")
        path.write_text("\n".join(lines) + "\n")

    def install_with_scan_sites(self, sites):
        """A base with SITES process-scan lines and their row, and the hook installed from it."""
        self.write(self.SCAN, self.scan_source(sites))
        self.set_scan_row(sites)
        self.commit(f"base: {sites} process-scan lines")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        installed = subprocess.run(["bash", INSTALLER], cwd=self.repo, env=self.env, text=True, capture_output=True)
        self.assertEqual(installed.returncode, 0, installed.stderr)

    # A file git reports as renamed is the same code, so its baseline rows follow it (scripts/cmux-next/
    # baseline_renames.py). The hook judges a push against the INSTALLED baselines, which have rows for the old path
    # only: 2026-11-24, acpmux's TUI moved into its own acpmux-tui crate with every row moved too, and the hook read
    # each moved unwrap, state root and spawn as a new file's debt three times over. The carry is capped at the old
    # row and at the push's own new row, so a move that adds one more is still refused.
    MOVED_FROM = "cmux-tui/crates/fixture-a/src/lock.rs"
    MOVED_TO = "cmux-tui/crates/fixture-b/src/lock.rs"
    RUST_LOCK_UNWRAP_TWICE = RUST_LOCK_UNWRAP + """
pub fn reset(snapshot: &Snapshot) {
    *snapshot.state.lock().unwrap() = 0;
}
"""

    def set_crash_unwraps(self, rows):
        path = self.repo / "scripts/cmux-next/crash-safety-baseline.json"
        data = json.loads(path.read_text())
        unwraps = data.setdefault("rust", {}).setdefault("unwrap", {})
        for crate, count in rows.items():
            if count:
                unwraps[crate] = count
            else:
                unwraps.pop(crate, None)
        path.write_text(json.dumps(data, indent=1, sort_keys=True) + "\n")

    def move_a_crate_file_with_an_unwrap(self, source):
        """A base whose fixture-a crate has one non-test lock().unwrap() and its baseline row, the hook installed from
        it, then the file `git mv`d to the fixture-b crate holding SOURCE, with the row moved to fixture-b as SOURCE's
        unwrap count."""
        self.write(self.MOVED_FROM, self.RUST_LOCK_UNWRAP)
        self.set_crash_unwraps({"fixture-a": 1})
        self.commit("base: one lock().unwrap() in fixture-a")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        installed = subprocess.run(["bash", INSTALLER], cwd=self.repo, env=self.env, text=True, capture_output=True)
        self.assertEqual(installed.returncode, 0, installed.stderr)
        (self.repo / self.MOVED_TO).parent.mkdir(parents=True)
        self.git("mv", self.MOVED_FROM, self.MOVED_TO)
        self.write(self.MOVED_TO, source)
        self.set_crash_unwraps({"fixture-a": 0, "fixture-b": source.count(".unwrap()")})
        self.commit("moves lock.rs to fixture-b")

    def test_a_renamed_crate_file_with_an_unwrap_passes(self):
        self.move_a_crate_file_with_an_unwrap(self.RUST_LOCK_UNWRAP)

        result = self.push()

        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertIn("rust fixture-a: unwrap -> rust fixture-b: unwrap: 1 (moved with a renamed file)", output)
        self.assertEqual(self.remote_head(), self.git("rev-parse", "HEAD").stdout.strip())

    def test_a_renamed_crate_file_that_adds_an_unwrap_is_refused(self):
        self.move_a_crate_file_with_an_unwrap(self.RUST_LOCK_UNWRAP_TWICE)
        before = self.remote_head()

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before, "the added unwrap must not reach origin")
        self.assertIn(f"{self.MOVED_TO}:", output)
        self.assertIn("unwrap", output)

    def move_old_to_the_app(self, extra=""):
        """`git mv` Old.swift (its base try!) within the Kit module, plus EXTRA lines in its struct."""
        moved = f"{PKG}/Sources/CmuxNextKit/Renamed.swift"
        self.git("mv", f"{PKG}/Sources/CmuxNextKit/Old.swift", moved)
        if extra:
            self.write(moved, OLD.replace('    func name()', extra + '    func name()'))
        self.commit("moves Old.swift to the app")
        return moved

    def test_a_renamed_file_keeps_its_existing_findings(self):
        # 2026-11-27: a695910bf8bb moved SleepySceneView.swift with its two raw font sizes, and the ast-grep layer
        # read them as new: the base run never scanned the old path, the head's keyed the new one.
        self.move_old_to_the_app()

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_renamed_file_that_adds_a_finding_is_refused(self):
        moved = self.move_old_to_the_app('    let other = try! NSRegularExpression(pattern: "b+")\n')
        before = self.remote_head()

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before, "the added try! must not reach origin")
        self.assertIn(f"{moved}:", output)

    def move_the_scan_file(self, sites):
        """install_with_scan_sites(2), then SCAN `git mv`d to another crate with SITES lines and its row moved."""
        moved = "cmux-tui/crates/fixture-moved/src/scan.rs"
        self.install_with_scan_sites(2)
        (self.repo / moved).parent.mkdir(parents=True)
        self.git("mv", self.SCAN, moved)
        self.write(moved, self.scan_source(sites))
        self.set_scan_row(0)
        path = self.repo / "scripts/cmux-next/process-scan-baseline.tsv"
        path.write_text(path.read_text() + f"{moved}\t{sites}\tremove\tfixture\n")
        self.commit("moves scan.rs to another crate")
        return moved

    def test_a_renamed_file_keeps_its_ratchet_row(self):
        moved = self.move_the_scan_file(2)

        result = self.push()

        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertIn(f"process-scan-baseline.tsv: {moved} 0 -> 2 (carried across a rename)", output)

    def test_a_renamed_file_that_adds_a_ratchet_site_is_refused(self):
        moved = self.move_the_scan_file(3)
        before = self.remote_head()

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before, "the added site must not reach origin")
        self.assertIn(moved, output)

    # A reviewed process-scan row (Process-scan-OK): the hook reads the installed table, so a new reviewed exception
    # needs the trailer that names its path and count; CI reads the pushed table and asks for the same trailer.
    HELD = "cmux-tui/crates/fixture/src/held.rs"

    def commit_scan_row(self, sites=2, count=None, kind="keep", reason="one held child", trailer=None, path=None):
        """A commit that adds HELD with SITES process-scan lines, its row (COUNT None: SITES; 0: no row), and TRAILER
        after `Process-scan-OK: ` ("" for none; None: the one that fits)."""
        path, count = path or self.HELD, sites if count is None else count
        self.write(self.HELD, self.scan_source(sites))
        if count:
            table = self.repo / "scripts/cmux-next/process-scan-baseline.tsv"
            kept = [line for line in table.read_text().splitlines() if not line.startswith(path + "\t")]
            table.write_text("\n".join([*kept, f"{path}\t{count}\t{kind}\t{reason}"]) + "\n")
        trailer = f"{path} {count} review 7" if trailer is None else trailer
        self.commit("reads one held child" + (f"\n\nProcess-scan-OK: {trailer}" if trailer else ""))

    def ci_gate(self, *args):
        """CI's own run of the pushed tree's gate, with no installed copy: `--base B --head H --advisory` in a pull
        request's fast gates (cmux_next_fast_gates.py), `--commits RANGE` after a push."""
        return subprocess.run(["python3", "-I", "scripts/cmux-next/prepush-gate.py", *args], cwd=self.repo,
                              env={**self.env, "GITHUB_ACTIONS": "true"}, text=True, capture_output=True)

    def assert_scan_row_refused(self, *said, ci=True):
        """The hook refuses the push and says each of SAID, and so does CI in both of its forms."""
        before = self.remote_head()
        result = self.push()
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before, "the unreviewed site must not reach origin")
        self.assertIn(f"{self.HELD} has ", output)
        for words in said:
            self.assertIn(words, output)
        for form in (("--base", before, "--head", "HEAD", "--advisory"), ("--commits", f"{before}..HEAD")):
            result = self.ci_gate(*form)
            output = result.stdout + result.stderr
            self.assertNotEqual(result.returncode, 0, output)
            for words in said:
                self.assertIn(words, output)

    def test_a_reviewed_process_scan_row_passes_and_is_named(self):
        self.commit_scan_row()
        before = self.remote_head()

        ci = [self.ci_gate("--base", before, "--head", "HEAD", "--advisory"), self.ci_gate("--commits", f"{before}..HEAD")]
        result = self.push()

        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertIn(f"(review 7): {self.HELD} 2 line(s)", output)
        self.assertEqual(self.remote_head(), self.git("rev-parse", "HEAD").stdout.strip())
        for run in ci:
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    def test_a_process_scan_row_without_the_trailer_is_refused(self):
        self.commit_scan_row(trailer="")

        self.assert_scan_row_refused("Process-scan row review", "has no Process-scan-OK trailer")

    def test_a_process_scan_trailer_without_a_row_is_refused(self):
        self.commit_scan_row(count=0, trailer=f"{self.HELD} 2 review 7")

        self.assert_scan_row_refused("baseline 0")

    def test_a_process_scan_trailer_that_names_another_count_is_refused(self):
        for named in (1, 3):
            with self.subTest(named=named):
                self.commit_scan_row(trailer=f"{self.HELD} {named} review 7")
                self.assert_scan_row_refused("is not the row its Process-scan-OK trailer names")
                self.git("reset", "--quiet", "--hard", "HEAD^")

    def test_more_process_scan_lines_than_the_reviewed_row_are_refused(self):
        self.commit_scan_row(sites=3, count=2)

        self.assert_scan_row_refused("has 3 process-scan line(s), baseline 2")

    def test_a_process_scan_trailer_for_another_file_is_refused(self):
        self.commit_scan_row(trailer=f"{self.SCAN} 2 review 7")

        self.assert_scan_row_refused("has no Process-scan-OK trailer")

    def test_a_process_scan_trailer_without_a_reviewer_is_refused(self):
        self.commit_scan_row(trailer=f"{self.HELD} 2")

        self.assert_scan_row_refused("has no Process-scan-OK trailer")

    def test_a_process_scan_row_that_is_not_keep_or_has_no_reason_is_refused(self):
        for kind, reason in (("remove", "later"), ("keep", " ")):
            with self.subTest(kind=kind, reason=reason):
                self.commit_scan_row(kind=kind, reason=reason)
                self.assert_scan_row_refused("is not a `keep` row with a reason")
                self.git("reset", "--quiet", "--hard", "HEAD^")

    def test_a_process_scan_trailer_covers_only_its_own_commit(self):
        self.commit_scan_row(trailer="")
        self.write("docs/notes.md", "notes\n")
        self.commit(f"other work\n\nProcess-scan-OK: {self.HELD} 2 review 7")

        self.assert_scan_row_refused("has no Process-scan-OK trailer")

    def test_a_process_scan_row_raised_after_its_review_is_refused(self):
        self.commit_scan_row()
        self.commit_scan_row(sites=3, trailer="")

        self.assert_scan_row_refused("Process-scan row review")

    def test_a_moved_process_scan_row_needs_no_trailer_in_ci(self):
        self.move_the_scan_file(2)

        result = self.ci_gate("--base", "HEAD^", "--head", "HEAD", "--advisory")

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    # Packages/iOS: of the scanners only the visible-only one (and the fixture host names) judge it, so the fixture
    # repo needs none of the macOS package scanners' data.
    EAGER = "Packages/iOS/CmuxFixture/Sources/CmuxFixture/EagerTable.swift"

    def install_with_eager_reloads(self, sites):
        """A base with SITES reloadData() calls in EAGER and their visible-only row, and the hook installed from it."""
        calls = "".join(f"    table{i}.reloadData()\n" for i in range(sites))
        self.write(self.EAGER, "func refresh() {\n" + calls + "}\n")
        self.set_eager_row(sites)
        self.commit(f"base: {sites} reloadData calls")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        installed = subprocess.run(["bash", INSTALLER], cwd=self.repo, env=self.env, text=True, capture_output=True)
        self.assertEqual(installed.returncode, 0, installed.stderr)

    def set_eager_row(self, count):
        path = self.repo / "scripts/cmux-next/visible-only-baseline.tsv"
        lines = [line for line in path.read_text().splitlines() if not line.startswith(self.EAGER + "\t")]
        if count:
            lines.append(f"{self.EAGER}\tvisible-only-reload-data\t{count}")
        path.write_text("\n".join(lines) + "\n")

    def test_a_push_that_fixes_an_eager_list_must_lower_its_visible_only_row(self):
        self.install_with_eager_reloads(2)
        self.write(self.EAGER, "func refresh() {\n    table0.reloadData()\n}\n")
        self.commit("diffs one table, keeps its row")
        before = self.remote_head()

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn("lower the baseline", output)
        self.assertEqual(self.remote_head(), before)

        self.set_eager_row(1)
        self.commit("lowers the visible-only row")
        self.assertEqual(self.push().returncode, 0)

    def test_an_edit_to_a_baselined_eager_list_line_passes(self):
        # Counts, not lines: rewording a listed reloadData() line is not a new hit.
        self.install_with_eager_reloads(1)
        self.write(self.EAGER, "func refresh() {\n    self.renamedTable.reloadData()\n}\n")
        self.commit("renames the table")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_push_that_lowers_a_ratchet_row_with_its_fix_passes(self):
        self.install_with_scan_sites(2)
        self.write(self.SCAN, self.scan_source(1))
        self.set_scan_row(1)
        self.commit("removes one process-scan line and lowers its row")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_push_that_deletes_the_row_of_a_site_it_removed_passes(self):
        self.install_with_scan_sites(2)
        self.write(self.SCAN, "pub fn other() {}\n")
        self.set_scan_row(0)
        self.commit("removes both process-scan lines and deletes their row")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_push_that_raises_a_ratchet_row_is_still_refused(self):
        self.install_with_scan_sites(2)
        self.write(self.SCAN, self.scan_source(3))
        self.set_scan_row(3)
        self.commit("adds a process-scan line and raises its row")
        before = self.remote_head()

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn("No process scanning", output)
        self.assertIn("has 3 process-scan line(s), baseline 2", output)
        self.assertEqual(self.remote_head(), before)

    def test_a_push_that_lowers_a_row_below_its_sites_is_refused(self):
        self.install_with_scan_sites(2)
        self.write(self.SCAN, self.scan_source(2) + "pub fn other() {}\n")
        self.set_scan_row(1)
        self.commit("lowers the row but keeps both lines")
        before = self.remote_head()

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn("has 2 process-scan line(s), baseline 1", output)
        self.assertEqual(self.remote_head(), before)

    def test_a_direct_run_takes_a_row_added_for_sites_already_on_the_base(self):
        # #37531: a base red's fix adds the row for process-scan sites already on the base and touches no source. The
        # trees held only changed files, so the head read 0 sites against the new row and refused the fix.
        self.write(self.SCAN, self.scan_source(1))
        self.commit("base: a process-scan line with no row")
        self.set_scan_row(1)
        self.write("cmux-tui/crates/fixture/src/other.rs", "pub fn other() {}\n")  # the crate is in the trees
        self.commit("adds its row")

        result = subprocess.run(["python3", "-I", str(self.repo / GATE), "--repo", str(self.repo), "--base", "HEAD~1",
                                 "--head", "HEAD", "--only", "scanners"],
                                cwd=self.repo, env=self.env, text=True, capture_output=True)

        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertNotIn("now has 0 process-scan line(s)", output)

    def test_a_classic_ids_row_added_for_an_untouched_script_puts_the_script_in_the_trees(self):
        # #62254: the state-roots scanner reads scripts/cmux-next too, but ratchet_row_files kept only CHANGED_SCOPES
        # rows, so a row added for an untouched script left it out of both trees and read as "no longer has".
        gate = sys.modules.get('prepush_gate')  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)
        if gate is None:
            spec = importlib.util.spec_from_file_location('prepush_gate', SOURCE / GATE)
            gate = importlib.util.module_from_spec(spec)
            sys.modules['prepush_gate'] = gate
            spec.loader.exec_module(gate)
        script = "scripts/cmux-next/harness/daemon.py"
        self.write(script, 'p = os.path.join(home, "cmux", "harnesses")\n')
        self.commit("base: a harness naming a Classic folder, no row")
        self.write("scripts/cmux-next/classic-ids-baseline.tsv", f'{script}\tjoin(home, "cmux")\t1\tkeep\tharness\n')
        self.commit("adds its row")

        files = gate.ratchet_row_files(self.repo, "HEAD~1", "HEAD")

        self.assertIn(script, files)

    def test_each_ratchet_baseline_shape_takes_only_lower_rows(self):
        gate = sys.modules.get('prepush_gate')  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)
        if gate is None:
            spec = importlib.util.spec_from_file_location('prepush_gate', SOURCE / GATE)
            gate = importlib.util.module_from_spec(spec)
            sys.modules['prepush_gate'] = gate
            spec.loader.exec_module(gate)
        name = "swift-type-scale-baseline.tsv"
        self.write(f"scripts/cmux-next/{name}", "# path\tkind\tcount\nA.swift\tsize\t1\nA.swift\tweight\t5\nC.swift\tsize\t4\n")
        self.commit("pushed type-scale rows: one lower, one higher, one deleted, one new")
        installed = self.root / "installed"
        installed.mkdir()
        (installed / name).write_text("# path\tkind\tcount\nA.swift\tsize\t3\nA.swift\tweight\t2\nB.swift\tsize\t1\n")

        taken = gate.lower_ratchet_baselines(self.repo, "HEAD", installed)

        self.assertEqual((installed / name).read_text(), "# path\tkind\tcount\nA.swift\tsize\t1\nA.swift\tweight\t2\n")
        self.assertEqual(sorted(taken), [f"{name}: A.swift size 3 -> 1", f"{name}: B.swift size 1 -> 0 (row deleted)"])
        self.assertEqual(set(gate.RATCHET_BASELINES), {
            "process-scan-baseline.tsv", "state-roots-baseline.tsv", "raw-spawn-baseline.tsv",
            "raw-flock-baseline.tsv", "spawn-owner-baseline.tsv", "app-id-special-cases-baseline.tsv",
            "swift-type-scale-baseline.tsv", "focus-routes-baseline.tsv", "visible-only-baseline.tsv",
            "keychain-no-prompt-baseline.tsv", "classic-ids-baseline.tsv", "display-writes-baseline.tsv",
            "native-scroll-edges-baseline.tsv", "dev-build-state-baseline.tsv"})

    def test_a_native_scroll_edges_row_the_push_lowers_is_taken(self):
        # check-native-scroll-edges.py's baseline (path, rule, hits, why): a push that removes a listed hand-drawn
        # edge and lowers or deletes its row must read its own lower row, not the installed one ("lower the row").
        gate = sys.modules.get('prepush_gate')  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)
        if gate is None:
            spec = importlib.util.spec_from_file_location('prepush_gate', SOURCE / GATE)
            gate = importlib.util.module_from_spec(spec)
            sys.modules['prepush_gate'] = gate
            spec.loader.exec_module(gate)
        name = "native-scroll-edges-baseline.tsv"
        self.write(f"scripts/cmux-next/{name}", "# path\trule\thits\twhy\nA.swift\tfade-type\t1\ttab strip\n")
        self.commit("pushed: A.swift's row lowered, B.swift's deleted")
        installed = self.root / "installed"
        installed.mkdir()
        (installed / name).write_text("# path\trule\thits\twhy\nA.swift\tfade-type\t2\ttab strip\n"
                                      "B.swift\tscroll-gradient\t1\tkey row\n")

        taken = gate.lower_ratchet_baselines(self.repo, "HEAD", installed)

        self.assertEqual((installed / name).read_text(), "# path\trule\thits\twhy\nA.swift\tfade-type\t1\ttab strip\n")
        self.assertEqual(sorted(taken), [f"{name}: A.swift fade-type 2 -> 1",
                                         f"{name}: B.swift scroll-gradient 1 -> 0 (row deleted)"])

    def test_a_dev_build_state_row_the_push_lowers_or_renames_is_taken(self):
        gate = sys.modules.get("prepush_gate")
        if gate is None:
            spec = importlib.util.spec_from_file_location("prepush_gate", SOURCE / GATE)
            gate = importlib.util.module_from_spec(spec)
            sys.modules["prepush_gate"] = gate
            spec.loader.exec_module(gate)
        name = "dev-build-state-baseline.tsv"
        self.write(f"scripts/cmux-next/{name}", "# path\tcount\treason\nA.swift\t1\tper build\n")
        self.commit("pushed: A.swift lowered, B.swift deleted")
        installed = self.root / "installed"
        installed.mkdir()
        (installed / name).write_text("# path\tcount\treason\nA.swift\t2\tper build\nB.swift\t1\tper build\n")

        taken = gate.lower_ratchet_baselines(self.repo, "HEAD", installed)

        self.assertEqual((installed / name).read_text(), "# path\tcount\treason\nA.swift\t1\tper build\n")
        self.assertEqual(sorted(taken), [f"{name}: A.swift 2 -> 1", f"{name}: B.swift 1 -> 0 (row deleted)"])

    def test_classic_ids_entry_files_are_rows_of_the_baseline(self):
        # RFD 0212: a row lives in classic-ids-baseline.d/<path, / as %2F>.tsv. The installed copy's entry files fold
        # into its baseline file before the lowering, and REV's entry files are REV's rows: a row moved from the frozen
        # file into its entry file is the same row, and a deleted entry file deletes its rows.
        gate = sys.modules.get('prepush_gate')  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)
        if gate is None:
            spec = importlib.util.spec_from_file_location('prepush_gate', SOURCE / GATE)
            gate = importlib.util.module_from_spec(spec)
            sys.modules['prepush_gate'] = gate
            spec.loader.exec_module(gate)
        name = "classic-ids-baseline.tsv"
        self.write(f"scripts/cmux-next/{name}", "# header\n")
        self.write("scripts/cmux-next/classic-ids-baseline.d/a.rs.tsv", "a.rs\t.config/cmux\t1\tmove\tx\n")
        self.commit("pushed: a.rs's row in its entry file, b.rs's entry file deleted")
        installed = self.root / "installed"
        (installed / "classic-ids-baseline.d").mkdir(parents=True)
        (installed / name).write_text("# header\na.rs\t.config/cmux\t1\tmove\tx\n")
        (installed / "classic-ids-baseline.d" / "b.rs.tsv").write_text("b.rs\tjoin(\"cmux\")\t1\tmove\tx\n")

        taken = gate.lower_ratchet_baselines(self.repo, "HEAD", installed)

        self.assertEqual((installed / name).read_text(), "# header\na.rs\t.config/cmux\t1\tmove\tx\n")
        self.assertFalse((installed / "classic-ids-baseline.d").exists())
        self.assertEqual(taken, [f'{name}: b.rs join("cmux") 1 -> 0 (row deleted)'])

    def test_a_classic_ids_entry_file_added_for_an_untouched_script_puts_it_in_the_trees(self):
        gate = sys.modules.get('prepush_gate')  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)
        if gate is None:
            spec = importlib.util.spec_from_file_location('prepush_gate', SOURCE / GATE)
            gate = importlib.util.module_from_spec(spec)
            sys.modules['prepush_gate'] = gate
            spec.loader.exec_module(gate)
        script = "scripts/cmux-next/harness/daemon.py"
        self.write(script, 'p = os.path.join(home, "cmux", "harnesses")\n')
        self.commit("base: a harness naming a Classic folder, no row")
        self.write("scripts/cmux-next/classic-ids-baseline.d/scripts%2Fcmux-next%2Fharness%2Fdaemon.py.tsv",
                   f'{script}\tjoin(home, "cmux")\t1\tkeep\tharness\n')
        self.commit("adds its entry file")

        self.assertIn(script, gate.ratchet_row_files(self.repo, "HEAD~1", "HEAD"))

    def test_the_frozen_classic_ids_baseline_never_grows(self):
        # RFD 0212: every push that added a Classic read edited this one file (24 of the replay's PRs conflicted on
        # it). A new row goes in its own file under classic-ids-baseline.d/; the frozen file only shrinks.
        rows = [line for line in (SOURCE / "scripts/cmux-next/classic-ids-baseline.tsv").read_text().splitlines()
                if line.strip() and not line.startswith("#")]
        self.assertLessEqual(len(rows), CLASSIC_IDS_TSV_MAX_ROWS, "a new classic-ids row goes in its own file: "
                             "scripts/cmux-next/classic-ids-baseline.d/<its path, / as %2F>.tsv")

    def test_classic_ids_baseline_takes_a_deleted_row(self):
        # A push that moves a Classic cache root and deletes its classic-ids row was refused as "no longer has ...:
        # delete its row" (the installed copy kept the row): now each tree reads its own lower row.
        gate = sys.modules.get('prepush_gate')  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)
        if gate is None:
            spec = importlib.util.spec_from_file_location('prepush_gate', SOURCE / GATE)
            gate = importlib.util.module_from_spec(spec)
            sys.modules['prepush_gate'] = gate
            spec.loader.exec_module(gate)
        name = "classic-ids-baseline.tsv"
        self.write(f"scripts/cmux-next/{name}", "a.rs\t.config/cmux/\t1\tmove\tx\n")
        self.commit("pushed classic ids: b.rs moved off Classic's cache, a.rs kept")
        installed = self.root / "installed"
        installed.mkdir()
        (installed / name).write_text("a.rs\t.config/cmux/\t1\tmove\tx\nb.rs\tjoin(\"cmux\")\t1\tmove\tx\n")

        taken = gate.lower_ratchet_baselines(self.repo, "HEAD", installed)

        self.assertEqual((installed / name).read_text(), "a.rs\t.config/cmux/\t1\tmove\tx\n")
        self.assertEqual(taken, [f'{name}: b.rs join("cmux") 1 -> 0 (row deleted)'])

    def test_classic_ids_baseline_keys_old_and_trimmed_rows_the_same(self):
        # cmux#55211 trims each classic-ids row's text (`com.cmuxterm.app"` -> `com.cmuxterm.app`, `.config/cmux/` ->
        # `.config/cmux`, `join("cmux",` -> `join("cmux")`): the hook's installed old-form rows read the trimmed push
        # as every row deleted and every hit new (~60 refused). Both forms now key the same; two old rows that trim
        # to one share its count.
        gate = sys.modules.get('prepush_gate')  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)
        if gate is None:
            spec = importlib.util.spec_from_file_location('prepush_gate', SOURCE / GATE)
            gate = importlib.util.module_from_spec(spec)
            sys.modules['prepush_gate'] = gate
            spec.loader.exec_module(gate)
        name = "classic-ids-baseline.tsv"
        self.write(f"scripts/cmux-next/{name}", "a.swift\tcom.cmuxterm.app\t2\tmove\tx\n"
                   "b.swift\t.config/cmux\t1\tmove\tx\n"
                   "c.rs\tjoin(\"cmux\")\t1\tmove\tx\n")
        self.commit("pushed classic ids in the trimmed form: b.swift lost one of its two sites, d.rs fixed")
        installed = self.root / "installed"
        installed.mkdir()
        old = ("a.swift\tcom.cmuxterm.app\"\t2\tmove\tx\n"
               "b.swift\t.config/cmux\"\t1\tmove\tx\n"
               "b.swift\t.config/cmux/\t1\tmove\tx\n"
               "c.rs\tjoin(\"cmux\",\t1\tmove\tx\n"
               "d.rs\tjoin(\"cmux\")\t1\tmove\tx\n")
        (installed / name).write_text(old)

        taken = gate.lower_ratchet_baselines(self.repo, "HEAD", installed)

        self.assertEqual((installed / name).read_text(), "a.swift\tcom.cmuxterm.app\"\t2\tmove\tx\n"
                         "b.swift\t.config/cmux\"\t1\tmove\tx\n"
                         "c.rs\tjoin(\"cmux\",\t1\tmove\tx\n")
        self.assertEqual(taken, [f"{name}: b.swift .config/cmux 1 -> 0 (row deleted)",
                                 f'{name}: d.rs join("cmux") 1 -> 0 (row deleted)'])
        self.assertEqual(gate.classic_ids_text('com.cmuxterm.app"'), "com.cmuxterm.app")
        self.assertEqual(gate.classic_ids_text("Library/Caches/cmux/"), "Library/Caches/cmux")
        self.assertEqual(gate.classic_ids_text('appendingPathComponent("cmux",'), 'appendingPathComponent("cmux")')
        self.assertEqual(gate.classic_ids_text("/tmp/cmux-debug-$TAG.sock"), "/tmp/cmux-debug-$TAG.sock")
        for text in ("com.cmuxterm.app", ".config/cmux", 'join("cmux")'):
            self.assertEqual(gate.classic_ids_text(text), text)

    def test_a_line_baseline_takes_only_the_lines_the_push_removed(self):
        gate = sys.modules.get('prepush_gate')  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)
        if gate is None:
            spec = importlib.util.spec_from_file_location('prepush_gate', SOURCE / GATE)
            gate = importlib.util.module_from_spec(spec)
            sys.modules['prepush_gate'] = gate
            spec.loader.exec_module(gate)
        name = "concentric-containers-baseline.txt"
        self.write(f"scripts/cmux-next/{name}", "# only shrinks\nA.swift: kept\nC.swift: added\n")
        self.commit("pushed concentric baseline: one line fixed and removed, one added")
        installed = self.root / "installed"
        installed.mkdir()
        (installed / name).write_text("# only shrinks\nA.swift: kept\nB.swift: fixed\n")

        taken = gate.lower_ratchet_baselines(self.repo, "HEAD", installed)

        self.assertEqual((installed / name).read_text(), "# only shrinks\nA.swift: kept\n")
        self.assertEqual(taken, [f"{name}: B.swift: fixed (line removed)"])
        self.assertEqual(gate.LINE_BASELINES, (name,))

    def test_a_renamed_file_carries_its_baseline_rows_and_lines(self):
        # baseline_renames.py: a moved file's installed row and line follow it, capped at the old row and at the
        # pushed copy's own row; a row the pushed copy did not move stays out.
        gate = sys.modules.get('prepush_gate')  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)
        if gate is None:
            spec = importlib.util.spec_from_file_location('prepush_gate', SOURCE / GATE)
            gate = importlib.util.module_from_spec(spec)
            sys.modules['prepush_gate'] = gate
            spec.loader.exec_module(gate)
        scan, lines = "process-scan-baseline.tsv", "concentric-containers-baseline.txt"
        self.write(f"scripts/cmux-next/{scan}", "# path\tcount\nnew/a.rs\t2\tremove\tx\nnew/b.rs\t5\tremove\tx\n")
        self.write(f"scripts/cmux-next/{lines}", "# only shrinks\nnew/C.swift: kept\n")
        self.commit("pushed baselines: a.rs and C.swift moved with their rows, b.rs raised past its old row")
        installed = self.root / "installed"
        installed.mkdir()
        (installed / scan).write_text("# path\tcount\nold/a.rs\t2\tremove\tx\nold/b.rs\t3\tremove\tx\n")
        (installed / lines).write_text("# only shrinks\nold/C.swift: kept\n")
        moved = {"new/a.rs": "old/a.rs", "new/b.rs": "old/b.rs", "new/C.swift": "old/C.swift"}

        taken = gate.lower_ratchet_baselines(self.repo, "HEAD", installed, moved)

        self.assertEqual((installed / scan).read_text(), "# path\tcount\nnew/a.rs\t2\tremove\tx\nnew/b.rs\t3\tremove\tx\n")
        self.assertEqual((installed / lines).read_text(), "# only shrinks\nnew/C.swift: kept\n")
        self.assertIn(f"{scan}: new/b.rs 0 -> 3 (carried across a rename)", taken)
        self.assertIn(f"{lines}: new/C.swift: kept (carried across a rename)", taken)

    def test_push_that_touches_a_file_with_old_debt_passes(self):
        self.write(f"{PKG}/Sources/CmuxNextKit/Old.swift", OLD.replace('"old"', '"renamed"'))
        self.write(f"{PKG}/Sources/CmuxNextKit/Fresh.swift", NEW_CLEAN)
        self.commit("edits next to an old try!, adds clean code")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.remote_head(), self.git("rev-parse", "HEAD").stdout.strip())

    @NEEDS_SWIFTFORMAT
    def test_push_that_adds_a_swiftformat_violation_is_refused(self):
        self.kit("Fresh", SWIFTFORMAT_HIT)
        self.commit("adds two blank lines in a row")

        result = self.push()

        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("SwiftFormat --lint", result.stdout + result.stderr)
        self.assertRegex(result.stdout + result.stderr, r"Sources/CmuxNextKit/Fresh\.swift:\d+:\d+: error: \(consecutiveBlankLines\)")
        self.assertNotEqual(self.remote_head(), self.git("rev-parse", "HEAD").stdout.strip())

    @NEEDS_SWIFTFORMAT
    def test_push_with_swiftformat_clean_code_passes(self):
        self.kit("Fresh", SWIFTFORMAT_CLEAN)
        self.commit("adds formatted code")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("(consecutiveBlankLines)", result.stdout + result.stderr)

    @NEEDS_SWIFTFORMAT
    def test_push_that_edits_a_file_with_an_old_swiftformat_violation_passes(self):
        # The base already has the double blank line (pushed past the hook); the push edits other lines of that file.
        self.kit("Fresh", SWIFTFORMAT_HIT)
        self.commit("old formatting debt")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        self.kit("Fresh", SWIFTFORMAT_HIT.replace("    func a()", "    func c() -> Int { 3 }\n\n    func a()"))
        self.commit("adds a function above the old double blank line")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.remote_head(), self.git("rev-parse", "HEAD").stdout.strip())

    @NEEDS_SWIFTFORMAT
    def test_ci_modes_do_not_run_the_swiftformat_layer(self):
        # SwiftFormat findings are refused by the local pre-push hook only (lead 2026-10-27, the 2026-10-23 no-new-CI
        # rule, since lifted). CI and the merge-time gates run the gate as --base/--head (fast gates, car guards, pull requests)
        # or --commits (pushes); none of them may refuse a SwiftFormat finding.
        self.kit("Fresh", SWIFTFORMAT_HIT)
        self.commit("adds two blank lines in a row")
        for args in (["--base", "HEAD~1", "--head", "HEAD"], ["--commits", "HEAD~1..HEAD"]):
            with self.subTest(args=args):
                result = subprocess.run(["python3", "-I", GATE, *args], cwd=self.repo, env=self.env, text=True,
                                        capture_output=True)
                output = result.stdout + result.stderr
                self.assertEqual(result.returncode, 0, output)
                self.assertNotIn("(consecutiveBlankLines)", output)

    def test_branch_checker_changes_are_not_executed_by_the_installed_hook(self):
        marker = self.root / "branch-checker-ran"
        self.write(
            "scripts/cmux-next/check-concurrency.sh",
            f"#!/bin/bash\necho branch-controlled > {marker}\nexit 0\n",
        )
        self.write(f"{PKG}/Sources/CmuxNextKit/Fresh.swift", NEW_CLEAN)
        self.commit("branch replaces a pre-push checker")

        self.push()

        self.assertFalse(marker.exists(), "the installed trusted hook executed the branch-controlled checker")

    def test_an_installed_lexer_older_than_origin_s_is_named_as_stale(self):
        # guardrails.py loads count-swift-code-lines.py from the installed copy; an old one counts unlike CI.
        lexer = "scripts/cmux-next/count-swift-code-lines.py"
        self.write(lexer, (self.repo / lexer).read_text() + "# changed upstream\n")
        self.commit("the lexer changes on feat-cmux-next")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        self.write(f"{PKG}/Sources/CmuxNextKit/Fresh.swift", NEW_CLEAN)
        self.commit("clean")

        pushed = self.push()

        self.assertIn("count-swift-code-lines.py", pushed.stdout + pushed.stderr)
        self.assertIn("installed hook copy", pushed.stdout + pushed.stderr)

    def test_an_installed_pre_push_hook_older_than_origin_s_is_named_as_stale(self):
        # The hook passes the remote's URL to the compile trailer rule (7ea27860336): an old hook leaves it off.
        hook = "scripts/git-hooks/pre-push"
        self.write(hook, (self.repo / hook).read_text() + "# changed upstream\n")
        self.commit("the pre-push hook changes on feat-cmux-next")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        self.write(f"{PKG}/Sources/CmuxNextKit/Fresh.swift", NEW_CLEAN)
        self.commit("clean")

        pushed = self.push()

        self.assertIn("pre-push (the hook)", pushed.stdout + pushed.stderr)
        self.assertIn("run scripts/install-git-hooks.sh", pushed.stdout + pushed.stderr)

    def test_push_from_a_linked_worktree_leaves_the_repository_alone(self):
        # git runs the hook with GIT_DIR=<repo>/.git/worktrees/<name>: the gate's own temp-tree
        # git calls must not inherit it (2026-10-19: it set core.bare=true on the shared clone and
        # staged the deletion of every file in the pushing worktree's index).
        linked = self.root / "linked"
        self.git("worktree", "add", "--quiet", "-b", "linked-work", str(linked), "feat-cmux-next")
        (linked / f"{PKG}/Sources/CmuxNextKit/Fresh.swift").write_text(NEW_CLEAN)
        run = lambda *args: subprocess.run(["git", "-C", str(linked), *args], env=self.env,
                                           text=True, capture_output=True)
        run("add", "-A")
        run("commit", "--quiet", "--no-verify", "-m", "clean change from a linked worktree")

        result = run("push", "origin", "linked-work:feat-cmux-next")

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.git("config", "--get", "core.bare").stdout.strip(), "false")
        self.assertEqual(run("diff", "--cached", "--name-only").stdout, "", "the pushing worktree's index must not change")
        self.assertEqual(self.git("diff", "--cached", "--name-only").stdout, "")

    def test_skip_reason_lets_the_push_through_and_says_so(self):
        self.write(f"{PKG}/Sources/CmuxNextKit/Fresh.swift", NEW_WITH_TRY_ONLY)
        self.commit("adds a try!")

        result = self.push(CMUX_NEXT_CHECKS_SKIP_REASON="fixture: the try! is in a file this push does not touch")

        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertIn("SKIPPED", output)

    def test_ci_commits_mode_names_the_commit_pushed_with_no_verify(self):
        self.write(f"{PKG}/Sources/CmuxNextKit/Fresh.swift", NEW_CLEAN)
        self.commit("clean commit")
        self.write(f"{PKG}/Sources/CmuxNextKit/Fresh.swift", NEW_WITH_TRY)
        self.commit("sneaks in a try!")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")

        result = subprocess.run(["python3", "-I", GATE, "--commits", "HEAD~2..HEAD"], cwd=self.repo,
                                env=self.env, text=True, capture_output=True)

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn("sneaks in a try!", output)
        self.assertNotIn("clean commit adds", output)
        self.assertIn("2 commit(s) checked, 1 add violations", output)


    # Ghostty's default split keys (Lawrence 2026-10-20, after 2f3e1f95983 made Cmd-Opt-Left / Right
    # sidebar keys): the gate refuses a push whose exported keymap gives one to another action.
    RESERVED = {"reserved": [{"key": "cmd+opt+left", "command": "focusLeft", "ghostty": "goto_split:left"}],
                "scopedOwners": {"keys": ["codeEditorFocused"]}, "scopedActions": []}

    @staticmethod
    def surfaces(sidebar_alias):
        left = {"key": "\uf702", "modifiers": ["opt", "cmd"]}
        prev = {"id": "prevSidebarTab", "default_shortcut": {"key": "[", "modifiers": ["ctrl", "cmd"]},
                "default_aliases": [{"keys": [left], "when": None}] if sidebar_alias else []}
        focus = {"id": "focusLeft", "default_shortcut": left, "default_aliases": []}
        return {"version": 1, "actions": [focus, prev]}

    def reserved_base(self):
        import json
        self.write("schemas/keybindings/ghostty-reserved-keys.json", json.dumps(self.RESERVED))
        self.write("plans/cmux-next/action-surfaces.json", json.dumps(self.surfaces(False)))
        self.commit("reserved keys")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        self.write("plans/cmux-next/action-surfaces.json", json.dumps(self.surfaces(True)))

    def test_push_that_gives_a_ghostty_key_to_another_action_is_refused_even_with_a_skip_reason(self):
        self.reserved_base()
        before = self.remote_head()
        self.commit("Cmd-Opt-Left selects the previous sidebar item")

        result = self.push(CMUX_NEXT_CHECKS_SKIP_REASON="fixture: unrelated base failure")

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before)
        self.assertIn("prevSidebarTab takes Ghostty's cmd+opt+left", output)
        self.assertIn("does not skip", output)

    def test_a_ghostty_defaults_ok_trailer_lets_the_change_through(self):
        self.reserved_base()
        self.commit("Cmd-Opt-Left selects the previous sidebar item\n\nGhostty-defaults-OK: \"fixture: yes, rebind it\"")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    # What's New highlights (release-notes/next/WRITING.md). 2026-11-01: #30774, #31156 and #31140 each landed a
    # highlight with no docs link (or three sentences); only the release-notary job's test (after the merge) saw it,
    # and it was red on every pull request until a fix landed (#31032, #31252).
    HIGHLIGHT_NO_LINK = ("title: Continue a stopped reply\ncategory: improved\n\n"
                         "Continue picks up a reply you stopped, and Retry asks again.\n")
    HIGHLIGHT_WITH_DOCS = ("title: Continue a stopped reply\ncategory: improved\ndocs: https://cmux.com/docs/chief\n"
                           "gallery: agent-pane.continue/stopped\n\n"
                           "Continue picks up a reply you stopped, and Retry asks again.\n")
    HIGHLIGHTS = "release-notes/next/highlights"

    def test_a_pushed_highlight_without_a_docs_link_is_refused_by_the_hook_only(self):
        before = self.remote_head()
        self.write(f"{self.HIGHLIGHTS}/continue-retry.md", self.HIGHLIGHT_NO_LINK)
        self.commit("adds a highlight with no docs link")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before, "the highlight must not reach origin")
        self.assertIn("What's New highlights", output)
        self.assertIn(f"{self.HIGHLIGHTS}/continue-retry.md: entries[0] (continue-retry): "
                      "needs a tryIt action/deeplink or a docs link", output)
        self.assertIn("add docs: https://cmux.com/next/docs/<page> or a tryIt; at most 2 sentences, 240 characters", output)
        # The rule stays out of CI and the merge-time gates (the 2026-10-23 no-new-CI rule, since lifted): they run --base/--head
        # (pull requests, fast gates, car guards) or --commits (pushes).
        for args in (["--base", "HEAD~1", "--head", "HEAD"], ["--commits", "HEAD~1..HEAD"]):
            with self.subTest(args=args):
                ci = subprocess.run(["python3", "-I", GATE, *args], cwd=self.repo, env=self.env, text=True,
                                    capture_output=True)
                self.assertEqual(ci.returncode, 0, ci.stdout + ci.stderr)
                self.assertNotIn("What's New highlights", ci.stdout + ci.stderr)

    def test_a_pushed_highlight_with_a_docs_link_passes(self):
        self.write(f"{self.HIGHLIGHTS}/continue-retry.md", self.HIGHLIGHT_WITH_DOCS)
        self.commit("adds a highlight with a docs link")

        direct = subprocess.run(["python3", "-I", GATE, "--timings"], cwd=self.repo, env=self.env, text=True,
                                capture_output=True)
        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.remote_head(), self.git("rev-parse", "HEAD").stdout.strip())
        # The plain run judged the highlight (its timing line) and found nothing.
        self.assertIn("What's New highlights", direct.stderr, direct.stdout + direct.stderr)
        self.assertNotIn("needs a tryIt", direct.stdout + direct.stderr)

    def test_an_unchanged_bad_highlight_elsewhere_does_not_block_a_push(self):
        # Someone else's bad highlight reached the base past the hook; this push adds its own highlight next to it.
        self.write(f"{self.HIGHLIGHTS}/old-bad.md", "title: Old\n\nOne. Two. Three sentences is too many.\n")
        self.commit("someone else's bad highlight")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        self.write(f"{self.HIGHLIGHTS}/continue-retry.md", self.HIGHLIGHT_NO_LINK)
        self.commit("adds a highlight with no docs link")

        refused = self.push()

        output = refused.stdout + refused.stderr
        self.assertNotEqual(refused.returncode, 0, output)
        self.assertIn(f"{self.HIGHLIGHTS}/continue-retry.md", output)
        self.assertNotIn("old-bad.md", output, "only the highlights the push changes are judged")

        self.write(f"{self.HIGHLIGHTS}/continue-retry.md", self.HIGHLIGHT_WITH_DOCS)
        self.git("add", "-A")
        self.git("commit", "--quiet", "--no-verify", "--amend", "-m", "adds a highlight with a docs link")

        passed = self.push()

        self.assertEqual(passed.returncode, 0, passed.stdout + passed.stderr)
        self.assertEqual(self.remote_head(), self.git("rev-parse", "HEAD").stdout.strip())

    # 2026-11-11: a plain base merge on lane/workflow-jobs-parser (#40784) was refused for
    # ios-screen-sharing-paste-image.md, a highlight feat-cmux-next had (e877ee43879), because the clone's
    # origin/feat-cmux-next was older than the base it merged: the gate counted the base's commits as the push's own.
    HIGHLIGHT_BARE = "title: Paste a photo\ncategory: new\n\nTap the photo button to paste a photo.\n"

    def base_gains_a_refused_highlight_this_clone_never_fetched(self):
        """The topic is pushed once; feat-cmux-next then gains a highlight with no link and no picture (pushed past the
        hook), and this clone's origin/feat-cmux-next stays on the old base (only a stacked parent was fetched)."""
        self.pushed_topic(APP.replace("CmuxNextApp", "Earlier"))
        old = self.git("rev-parse", "origin/feat-cmux-next").stdout.strip()
        self.git("checkout", "--quiet", "feat-cmux-next")
        self.write(f"{self.HIGHLIGHTS}/base-photo.md", self.HIGHLIGHT_BARE)
        self.commit("someone else's highlight with no link and no picture")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("update-ref", "refs/remotes/origin/feat-cmux-next", old)
        self.git("checkout", "--quiet", "topic")

    def test_a_base_merge_newer_than_the_clone_s_upstream_is_not_judged_as_the_branch_s_own(self):
        self.base_gains_a_refused_highlight_this_clone_never_fetched()
        self.git("merge", "--quiet", "--no-edit", "--no-ff", "feat-cmux-next")

        result = self.push_ref("topic")

        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertNotIn("base-photo.md", output, "a highlight the base merge brought in is not the branch's")
        self.assertEqual(self.git("rev-parse", "origin/feat-cmux-next").stdout.strip(),
                         self.remote_head(), "the push fetched the shared base first")

    def test_a_branch_that_adds_a_refused_highlight_and_merges_the_base_is_still_refused(self):
        self.base_gains_a_refused_highlight_this_clone_never_fetched()
        self.write(f"{self.HIGHLIGHTS}/own-photo.md", self.HIGHLIGHT_BARE)
        self.commit("the branch's own highlight with no link and no picture")
        self.git("merge", "--quiet", "--no-edit", "--no-ff", "feat-cmux-next")
        before = self.remote_head_of("topic")

        result = self.push_ref("topic")

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head_of("topic"), before)
        self.assertIn(f"{self.HIGHLIGHTS}/own-photo.md: a new highlight with no picture source", output)
        self.assertIn(f"{self.HIGHLIGHTS}/own-photo.md: entries[0]", output)
        self.assertNotIn("base-photo.md", output, "only the branch's own highlight is named")

    def test_a_stale_local_branch_named_like_the_upstream_never_becomes_the_base(self):
        # 2026-11-20: a shared clone held a local branch literally named `origin/feat-cmux-next`
        # (refs/heads/origin/feat-cmux-next, left behind by some tool) at an old base. Git reads the short name
        # `origin/feat-cmux-next` as that local branch, so the gate judged a plain base merge (its merged parent the
        # remote tip) over the stale twin and refused it for files only the base changed.
        self.base_gains_a_refused_highlight_this_clone_never_fetched()
        old = self.git("rev-parse", "refs/remotes/origin/feat-cmux-next").stdout.strip()
        self.git("fetch", "--quiet", "origin")
        self.git("update-ref", "refs/heads/origin/feat-cmux-next", old)
        # The remote's HEAD names main there (a fetch here pointed it at feat-cmux-next, which bounded the walk alone).
        self.git("symbolic-ref", "--delete", "refs/remotes/origin/HEAD", check=False)
        self.git("merge", "--quiet", "--no-edit", "--no-ff", "feat-cmux-next")
        self.assertNotEqual(self.git("rev-parse", "refs/remotes/origin/feat-cmux-next").stdout.strip(), old)

        result = self.push_ref("topic")

        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertNotIn("base-photo.md", output, "a highlight the base merge brought in is not the branch's")
        self.assertEqual(self.remote_head_of("topic"), self.git("rev-parse", "HEAD").stdout.strip())

    def test_a_refused_push_retried_after_the_base_moved_fetches_the_base_again(self):
        # cmux#41310 review: the fetch stamp outlived its hook run, keyed only by the pushed rows, so the same push
        # tried again after feat-cmux-next moved skipped the fetch and measured from the stale copy.
        self.base_gains_a_refused_highlight_this_clone_never_fetched()
        self.write(f"{self.HIGHLIGHTS}/own-photo.md", self.HIGHLIGHT_BARE)
        self.commit("the branch's own highlight with no link and no picture")
        self.git("merge", "--quiet", "--no-edit", "--no-ff", "feat-cmux-next")
        refused = self.push_ref("topic")
        self.assertNotEqual(refused.returncode, 0, refused.stdout + refused.stderr)
        self.assertEqual(self.git("rev-parse", "origin/feat-cmux-next").stdout.strip(), self.remote_head())

        old = self.git("rev-parse", "origin/feat-cmux-next").stdout.strip()
        self.git("checkout", "--quiet", "feat-cmux-next")
        self.write("later.md", "the base moves again\n")
        self.commit("the base moves again")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("update-ref", "refs/remotes/origin/feat-cmux-next", old)
        self.git("checkout", "--quiet", "topic")

        retried = self.push_ref("topic")

        self.assertNotEqual(retried.returncode, 0, retried.stdout + retried.stderr)
        self.assertEqual(self.git("rev-parse", "origin/feat-cmux-next").stdout.strip(), self.remote_head(),
                         "the retry is its own hook run, so it fetched the shared base again")

    def test_the_hook_runs_origin_s_highlight_validator_not_the_pushed_one(self):
        # A push that also weakens the validator cannot pass its own highlight: the hook reads
        # origin/feat-cmux-next's validator, as it runs the installed checks and never the branch's.
        before = self.remote_head()
        self.write("scripts/whats-new/digest.py", (self.repo / "scripts/whats-new/digest.py").read_text()
                   + "\n\ndef entry_problems(entry):\n    return []\n")
        self.write(f"{self.HIGHLIGHTS}/continue-retry.md", self.HIGHLIGHT_NO_LINK)
        self.commit("adds a highlight and a validator that accepts it")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before)
        self.assertIn("needs a tryIt action/deeplink or a docs link", output)

    def test_a_pushed_highlight_that_is_not_utf8_is_refused_as_the_release_notary_test_fails_it(self):
        # The release-notary test opens each highlight as strict UTF-8: a Latin-1 byte is a test error there, so the
        # hook refuses it too, naming the file (review of #31260).
        before = self.remote_head()
        path = self.repo / self.HIGHLIGHTS / "continue-retry.md"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(self.HIGHLIGHT_WITH_DOCS.replace("Retry asks again", "Retry asks the caf\u00e9 again")
                         .encode("latin-1"))
        self.commit("adds a Latin-1 highlight")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before)
        self.assertIn(f"{self.HIGHLIGHTS}/continue-retry.md: is not UTF-8 text", output)

    # What's New pictures (goal whats-new-pretty): on 2026-11-08, 61 of 166 New or Improved highlights in 21 days
    # changed only Swift, got no gallery state and went out with no picture.
    HIGHLIGHT_NO_PICTURE = ("title: Side chats from the command prompt\ncategory: new\n"
                            "docs: https://cmux.com/docs/chief\n\nType /side to fork the chat into a side chat.\n")

    def test_a_pushed_new_highlight_with_no_picture_source_is_refused_by_the_hook_only(self):
        before = self.remote_head()
        self.write(f"{self.HIGHLIGHTS}/side-chat.md", self.HIGHLIGHT_NO_PICTURE)
        self.commit("adds a highlight with no picture source")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before)
        self.assertIn("What's New pictures", output)
        self.assertIn(f"{self.HIGHLIGHTS}/side-chat.md: a new highlight with no picture source", output)
        self.assertIn("release-notes/next/clips/<id>.json", output)
        for args in (["--base", "HEAD~1", "--head", "HEAD"], ["--commits", "HEAD~1..HEAD"]):
            with self.subTest(args=args):
                ci = subprocess.run(["python3", "-I", GATE, *args], cwd=self.repo, env=self.env, text=True,
                                    capture_output=True)
                self.assertNotIn("What's New pictures", ci.stdout + ci.stderr)

    def test_each_picture_source_lets_a_new_highlight_through(self):
        sources = {
            "gallery line": {f"{self.HIGHLIGHTS}/side-chat.md": self.HIGHLIGHT_NO_PICTURE.replace(
                "category: new\n", "category: new\ngallery: agent-pane.side-chat/open\n")},
            "clip spec": {f"{self.HIGHLIGHTS}/side-chat.md": self.HIGHLIGHT_NO_PICTURE,
                          "release-notes/next/clips/side-chat.json": "{}\n"},
            "gallery change": {f"{self.HIGHLIGHTS}/side-chat.md": self.HIGHLIGHT_NO_PICTURE,
                               "webviews/src/side/SideChat.gallery.ts": "export {};\n"},
            "fixed entry": {f"{self.HIGHLIGHTS}/side-chat.md": self.HIGHLIGHT_NO_PICTURE.replace(
                "category: new", "category: fixed")},
        }
        for name, files in sources.items():
            with self.subTest(source=name):
                self.git("reset", "--quiet", "--hard", "origin/feat-cmux-next")
                for path, text in files.items():
                    self.write(path, text)
                self.commit(f"adds a highlight with a {name}")

                direct = subprocess.run(["python3", "-I", GATE, "--only", "pictures"], cwd=self.repo, env=self.env,
                                        text=True, capture_output=True)

                self.assertEqual(direct.returncode, 0, direct.stdout + direct.stderr)
                self.assertNotIn("no picture source", direct.stdout + direct.stderr)

    def test_an_improvement_on_a_new_gallery_file_needs_its_old_look_marked(self):
        # agent-file-result-cards and agent-web-result-cards (2026-11-09) added their gallery files, so the state
        # rendered at the commit before had nothing to draw and the improvement shipped with no before.
        improved = self.HIGHLIGHT_NO_PICTURE.replace("category: new", "category: improved")
        new_file = "webviews/src/side/SideChat.gallery.ts"
        marked = 'id: "side.chat",\nvariants: {\n  open: {},\n  closed: {\n    note: "Before: one row.",\n  },\n}\n'
        unmarked = 'id: "side.chat",\nvariants: {\n  open: {\n    note: "Selected: open.",\n  },\n}\n'
        named = improved.replace("category: improved\n", "category: improved\ngallery: side.chat/open\n")
        cases = {
            "unmarked": (improved, {new_file: unmarked}, True),
            "a Before note": (improved, {new_file: marked}, False),
            "an old-look name": (improved, {new_file: 'variants: {\n  open: {},\n  "open-before": {},\n}\n'}, False),
            # Review of #39651: a prop or comment is not a variant, one marked file never covers another, and a
            # `gallery:` line with no `before:` renders its before at the commit before too.
            "a prop named before": (improved, {new_file: 'variants: {\n  open: { props: { before: true } },\n}\n'}, True),
            "a second new file unmarked": (improved, {new_file: marked, "webviews/src/side/Other.gallery.ts": unmarked}, True),
            "a gallery line on a new file": (named, {new_file: unmarked}, True),
            "a gallery line and a before line": (named.replace("gallery: side.chat/open\n",
                                                               "gallery: side.chat/open\nbefore: side.chat/closed\n"),
                                                 {new_file: unmarked}, False),
        }
        for name, (highlight, galleries, refused) in cases.items():
            with self.subTest(gallery=name):
                self.git("reset", "--quiet", "--hard", "origin/feat-cmux-next")
                self.write(f"{self.HIGHLIGHTS}/side-chat.md", highlight)
                for path, gallery in galleries.items():
                    self.write(path, gallery)
                self.commit(f"adds an improvement on a new gallery file, {name}")

                direct = subprocess.run(["python3", "-I", GATE, "--only", "pictures"], cwd=self.repo, env=self.env,
                                        text=True, capture_output=True)

                output = direct.stdout + direct.stderr
                self.assertEqual(direct.returncode != 0, refused, output)
                self.assertEqual("gallery file is new, with no before" in output, refused, output)
                self.assertNotIn("no picture source", output)
                if refused:
                    self.assertIn('its note opening "Before:"', output)
                    self.assertNotIn("Give each one a picture", output)

    def test_a_validator_warning_on_stderr_does_not_turn_a_refusal_into_a_pass(self):
        # The validator's result is read from its own file, never from its output: a warning it prints (a future
        # SyntaxWarning) must not make the check fail open (review of #31260).
        digest = self.repo / "scripts/whats-new/digest.py"
        digest.write_text(digest.read_text() + "\nimport sys\nprint('digest: a warning', file=sys.stderr)\n"
                          "print('digest: a note')\n")
        self.commit("the validator prints a warning when it loads")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        before = self.remote_head()
        self.write(f"{self.HIGHLIGHTS}/continue-retry.md", self.HIGHLIGHT_NO_LINK)
        self.commit("adds a highlight with no docs link")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before)
        self.assertIn(f"{self.HIGHLIGHTS}/continue-retry.md: entries[0] (continue-retry): "
                      "needs a tryIt action/deeplink or a docs link", output)
        self.assertNotIn("were not validated", output)


class AmbiguousUpstreamTests(unittest.TestCase):
    """2026-11-20: a clone with a local branch literally named `origin/feat-cmux-next` (refs/heads/origin/...) at a
    stale commit. Git reads the short name as that local branch ("refname is ambiguous"), so push_range judged a base
    merge over the stale twin (e8c36a3) instead of the remote-tracking tip it merged (7209f01). Every remote-tracking
    ref push_range hands git is its full name, refs/remotes/<remote>/<name>."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="cmux-push-range-ambiguous-")
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        self.repo, origin = root / "repository", root / "origin.git"
        config = root / "gitconfig"
        config.write_text("[user]\n\tname = Fixture\n\temail = fixture@example.com\n"
                          + git_fixture_env.CONFIG_FILE_OPT_OUT)
        self.env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
        self.env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=str(config), HOME=str(root))
        git_fixture_env.without_auto_maintenance(self.env)
        git_fixture_env.init_repo(origin, "--bare", "--initial-branch=feat-cmux-next", env=self.env)
        self.repo.mkdir()
        self.git("init", "--quiet", "--initial-branch=feat-cmux-next")
        self.git("remote", "add", "origin", str(origin))
        self.stale = self.commit("base.txt", "base\n")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("checkout", "--quiet", "-b", "topic")
        self.commit("topic.txt", "topic\n")
        self.git("push", "--quiet", "--no-verify", "origin", "topic")
        self.git("checkout", "--quiet", "feat-cmux-next")
        self.tip = self.commit("base-only.txt", "only the base changed this\n")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        # The stale local twin: what some tool's `git branch origin/feat-cmux-next ...` leaves behind.
        self.git("update-ref", "refs/heads/origin/feat-cmux-next", self.stale)
        # The remote's HEAD names main there; a fetch here may point it at feat-cmux-next, which alone would bound the
        # walk at the tip and hide the bug.
        subprocess.run(["git", "-C", str(self.repo), "symbolic-ref", "--delete", "refs/remotes/origin/HEAD"],
                       env=self.env, capture_output=True)
        self.git("checkout", "--quiet", "topic")
        self.git("merge", "--quiet", "--no-edit", "--no-ff", "feat-cmux-next")
        self.head = self.git("rev-parse", "HEAD").stdout.strip()
        spec = importlib.util.spec_from_file_location("cmux_push_range_ambiguous_test",
                                                      SOURCE / "scripts/cmux-next/push_range.py")
        self.push_range = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = self.push_range  # dataclasses resolve their module through sys.modules
        self.addCleanup(sys.modules.pop, spec.name, None)
        spec.loader.exec_module(self.push_range)

    def git(self, *args):
        return subprocess.run(["git", "-C", str(self.repo), *args], env=self.env, text=True, capture_output=True,
                              check=True)

    def commit(self, name, text):
        (self.repo / name).write_text(text)
        self.git("add", "-A")
        self.git("commit", "--quiet", "--no-verify", "-m", name)
        return self.git("rev-parse", "HEAD").stdout.strip()

    def test_the_fixture_is_ambiguous_to_git(self):
        short = subprocess.run(["git", "-C", str(self.repo), "rev-parse", "origin/feat-cmux-next"], env=self.env,
                               text=True, capture_output=True)
        self.assertEqual(short.stdout.strip(), self.stale, "git reads the short name as the local twin")
        self.assertIn("ambiguous", short.stderr)

    def test_a_push_of_a_base_merge_is_judged_over_the_remote_tracking_tip(self):
        old = self.git("rev-parse", "refs/remotes/origin/topic").stdout.strip()
        line = f"refs/heads/topic {self.head} refs/heads/topic {old}"
        with unittest.mock.patch.dict(os.environ, {"CMUX_PREPUSH_RUN": ""}):
            ranges, errors = self.push_range.pushed_ranges(self.repo, [line], "origin")
        self.assertEqual(errors, [])
        self.assertEqual(len(ranges), 1)
        self.assertEqual(ranges[0].base, self.tip, ranges[0].describe())
        self.assertNotIn("ambiguous", ranges[0].note)

    def test_a_run_by_hand_is_judged_over_the_remote_tracking_tip(self):
        own = self.push_range.own_range(self.repo, "HEAD")
        self.assertEqual(own.base, self.tip, own.describe())
        own = self.push_range.own_range(self.repo, "HEAD", [], "origin/feat-cmux-next")  # a caller's short name
        self.assertEqual(own.base, self.tip, own.describe())


class ToolDownloadFallbackTests(unittest.TestCase):
    """2026-11-08: every GitHub release download answered 504, so every PR's fast gates went red on fetching ast-grep,
    while the release-assets API served the same bytes. The gate fetches a failed release download through that API;
    the pinned sha256 still judges what it got."""

    def test_a_release_download_that_fails_is_fetched_through_the_release_assets_api(self):
        import hashlib, io, json as jsonlib, urllib.error, zipfile
        gate = load_gate_tools()
        payload = io.BytesIO()
        with zipfile.ZipFile(payload, "w") as zf:
            zf.writestr("tool-bin", "#!/bin/sh\necho ok\n")
        archive = payload.getvalue()
        url = "https://github.com/acme/tool/releases/download/1.2.3/tool-linux.zip"
        tag = "https://api.github.com/repos/acme/tool/releases/tags/1.2.3"
        asset = "https://api.github.com/repos/acme/tool/releases/assets/42"
        asked = []

        @contextlib.contextmanager
        def stream(request, seconds=None, **options):
            # The helper's one HTTP call (deadline_http.stream); an error status raises, as raise_errors does.
            self.assertTrue(options.get("raise_errors"))
            target = request.full_url if hasattr(request, "full_url") else request
            asked.append(target)
            if target == url:
                raise urllib.error.HTTPError(url, 504, "Gateway Time-out", {}, None)
            if target == tag:
                yield io.BytesIO(jsonlib.dumps({"assets": [{"name": "other.zip", "url": asset + "0"},
                                                           {"name": "tool-linux.zip", "url": asset}]}).encode())
                return
            if target == asset:
                self.assertEqual(request.get_header("Accept"), "application/octet-stream")
                yield io.BytesIO(archive)
                return
            raise AssertionError(f"unexpected fetch {target}")

        with tempfile.TemporaryDirectory() as tmp:
            lock = Path(tmp) / "lint-tools.lock"
            lock.write_text(f"tool\t1.2.3\t{gate.platform_key()}\t{url}\t{hashlib.sha256(archive).hexdigest()}\ttool-bin\n")
            old_dir = os.environ.get("CMUX_LINT_TOOLS_DIR")
            os.environ["CMUX_LINT_TOOLS_DIR"] = str(Path(tmp) / "tools")
            try:
                with unittest.mock.patch.object(gate.release_download().deadline_http, "stream", stream):
                    path = gate.ensure_tool(lock, "tool")
            finally:
                if old_dir is None:
                    os.environ.pop("CMUX_LINT_TOOLS_DIR")
                else:
                    os.environ["CMUX_LINT_TOOLS_DIR"] = old_dir
            self.assertTrue(path.is_file() and os.access(path, os.X_OK))
            self.assertEqual(asked, [url, tag, asset])

    def test_the_fast_gates_step_hands_the_fallback_a_token(self):
        # 2026-11-08 run 42471118536: the release download 504'd and the fallback's unauthenticated API call answered
        # 403 "rate limit exceeded" (runners share their IPs' 60 calls an hour). fetch() reads GH_TOKEN.
        workflow = (SOURCE / ".github/workflows/cmux-next-fast-gates.yml").read_text(encoding="utf-8")
        step = workflow.split("- name: Fast gates on the merge", 1)[1].split("\n      - name:", 1)[0]
        self.assertIn("GH_TOKEN: ${{ github.token }}", step.split("run:", 1)[0])

    def test_the_fallback_sends_the_token_to_the_api_and_never_on_a_redirect(self):
        import io, json as jsonlib, urllib.error
        gate = load_gate_tools()
        url = "https://github.com/acme/tool/releases/download/1.2.3/tool-linux.zip"
        tag = "https://api.github.com/repos/acme/tool/releases/tags/1.2.3"
        asset = "https://api.github.com/repos/acme/tool/releases/assets/42"
        requests = {}

        @contextlib.contextmanager
        def stream(request, seconds=None, **options):
            self.assertTrue(options.get("follow_redirects", True), "the asset's storage redirect is followed")
            requests[request.full_url] = request
            if request.full_url == url:
                raise urllib.error.HTTPError(url, 504, "Gateway Time-out", {}, None)
            if request.full_url == tag:
                yield io.BytesIO(jsonlib.dumps({"assets": [{"name": "tool-linux.zip", "url": asset}]}).encode())
                return
            yield io.BytesIO(b"archive")

        old_token = os.environ.get("GH_TOKEN")
        os.environ["GH_TOKEN"] = "token-for-test"
        try:
            with tempfile.TemporaryDirectory() as tmp, \
                    unittest.mock.patch.object(gate.release_download().deadline_http, "stream", stream):
                gate.download(url, Path(tmp) / "tool.zip")
        finally:
            if old_token is None:
                os.environ.pop("GH_TOKEN")
            else:
                os.environ["GH_TOKEN"] = old_token
        self.assertIsNone(requests[url].get_header("Authorization"), "the release download itself carries no token")
        for api in (tag, asset):
            self.assertEqual(requests[api].unredirected_hdrs.get("Authorization"), "Bearer token-for-test")
            self.assertNotIn("Authorization", requests[api].headers)
        # The asset answers with a redirect to a signed storage URL: urllib's redirect copies only `headers`.
        signed = urllib.request.HTTPRedirectHandler().redirect_request(
            requests[asset], None, 302, "Found", {}, "https://objects.example/signed?sig=1")
        self.assertIsNone(signed.get_header("Authorization"))


    def test_a_hook_copy_refreshed_without_the_helper_still_downloads_directly(self):
        # An install from before github_release_download.py has the old refresh_checks.py, which rewrites the hook's
        # cmux_next_prepush_gate.py from feat-cmux-next but copies nothing from scripts/ci. That gate must still fetch
        # a tool (the direct download, as before #38349), not refuse every push that has no cached tool.
        import io
        url = "https://github.com/acme/tool/releases/download/1.2.3/tool-linux.zip"
        asked = []

        def urlopen(request, timeout=None):
            asked.append(getattr(request, "full_url", request))
            return io.BytesIO(b"archive")

        with tempfile.TemporaryDirectory() as tmp:
            hook_dir = Path(tmp) / "hooks"
            hook_dir.mkdir()
            shutil.copyfile(SOURCE / GATE, hook_dir / "cmux_next_prepush_gate.py")
            shutil.copyfile(SOURCE / "scripts/cmux-next/git_batch.py", hook_dir / "git_batch.py")
            spec = importlib.util.spec_from_file_location("cmux_next_prepush_gate_refreshed",
                                                          hook_dir / "cmux_next_prepush_gate.py")
            gate = importlib.util.module_from_spec(spec)
            sys.modules[spec.name] = gate
            stashed = sys.modules.pop("cmux_github_release_download", None)
            old_open = urllib.request.urlopen
            urllib.request.urlopen = urlopen
            try:
                spec.loader.exec_module(gate)
                gate.download(url, Path(tmp) / "tool.zip")
            finally:
                urllib.request.urlopen = old_open
                sys.modules.pop(spec.name, None)
                sys.modules.pop("cmux_github_release_download", None)
                if stashed is not None:
                    sys.modules["cmux_github_release_download"] = stashed
            self.assertEqual((Path(tmp) / "tool.zip").read_bytes(), b"archive")
        self.assertEqual(asked, [url])

    def test_a_hook_copy_with_the_helper_but_not_its_transport_still_downloads_directly(self):
        # An install from before deadline_http.py has the old refresh_checks.py, which rewrites the gate and
        # github_release_download.py from feat-cmux-next but not deadline_http.py, which the helper imports. That gate
        # must still fetch a tool directly, not fail on the import.
        import io
        url = "https://github.com/acme/tool/releases/download/1.2.3/tool-linux.zip"
        asked = []

        def urlopen(request, timeout=None):
            asked.append(getattr(request, "full_url", request))
            return io.BytesIO(b"archive")

        with tempfile.TemporaryDirectory() as tmp:
            hook_dir = Path(tmp) / "hooks"
            hook_dir.mkdir()
            shutil.copyfile(SOURCE / GATE, hook_dir / "cmux_next_prepush_gate.py")
            shutil.copyfile(SOURCE / "scripts/cmux-next/git_batch.py", hook_dir / "git_batch.py")
            shutil.copyfile(SOURCE / "scripts/ci/github_release_download.py", hook_dir / "github_release_download.py")
            spec = importlib.util.spec_from_file_location("cmux_next_prepush_gate_no_transport",
                                                          hook_dir / "cmux_next_prepush_gate.py")
            gate = importlib.util.module_from_spec(spec)
            sys.modules[spec.name] = gate
            stashed = {name: sys.modules.pop(name, None) for name in ("cmux_github_release_download", "deadline_http")}
            old_path = list(sys.path)
            # Only the hook folder offers deadline_http, and it has none.
            ci = (SOURCE / "scripts/ci").resolve()
            sys.path[:] = [entry for entry in sys.path if Path(entry or ".").resolve() != ci]
            old_open = urllib.request.urlopen
            urllib.request.urlopen = urlopen
            try:
                spec.loader.exec_module(gate)
                self.assertIsNone(gate.release_download())
                gate.download(url, Path(tmp) / "tool.zip")
            finally:
                urllib.request.urlopen = old_open
                sys.path[:] = old_path
                sys.modules.pop(spec.name, None)
                for name, module in stashed.items():
                    sys.modules.pop(name, None)
                    if module is not None:
                        sys.modules[name] = module
            self.assertEqual((Path(tmp) / "tool.zip").read_bytes(), b"archive")
        self.assertEqual(asked, [url])


class SideWorkersTests(unittest.TestCase):
    def test_the_job_cpu_share_caps_the_scanner_pool(self):
        # On a CI mini the runner hook grants the checks job 5 of 14 cores (CMUX_CI_CPU_BUDGET); every gate this suite
        # runs started one scanner per core of the whole mini beside the job's other checks (job 131984422217).
        gate = load_gate_tools()
        self.assertEqual(gate.side_workers({}, cpus=14), 14)
        self.assertEqual(gate.side_workers({}, cpus=32), 16)
        self.assertEqual(gate.side_workers({"CMUX_CI_CPU_BUDGET": "5"}, cpus=14), 5)
        self.assertEqual(gate.side_workers({"CMUX_CI_CPU_BUDGET": "20"}, cpus=14), 14)
        for malformed in ("", "0", "-3", "five"):
            self.assertEqual(gate.side_workers({"CMUX_CI_CPU_BUDGET": malformed}, cpus=14), 14, malformed)


class DeferredCiLayersTests(unittest.TestCase):
    # 2026-11-22: cosmic-gray at load 163-234 on 15 cores while Leo typed, a gate starting every 7 s. On a loaded host
    # the hook leaves the layers the PR's fast-gates job runs with the same refusal to it, for a PR branch only.
    Z = "0" * 40
    A = "a" * 40

    def test_a_pr_branch_push_leaves_the_ci_layers_to_ci(self):
        gate = load_gate_tools()
        found = gate.deferred_ci_layers([f"refs/heads/x {self.A} refs/heads/lane/x {self.Z}"])
        self.assertEqual(found, gate.CI_LAYER_CHECKS)
        self.assertIn(gate.AST_GREP_JOB, found)
        self.assertIn(gate.SWIFTLINT_JOB, found)
        self.assertIn(gate.DEPS_CHECK, found)
        # Hook-only layers never leave the hook: CI's run of the gate has no such layer to catch them.
        for local in (gate.SWIFTFORMAT_JOB, gate.RUSTFMT_JOB, gate.CRASH_RATCHET_CHECK, gate.RESERVED_CHECK,
                      gate.SIDEBAR_CHECK, gate.CONFLICT_CHECK, gate.WORKFLOW_CHECK, gate.HIGHLIGHTS_CHECK):
            self.assertNotIn(local, found)

    def test_an_integration_push_keeps_every_layer(self):
        gate = load_gate_tools()
        for ref in ("refs/heads/feat-cmux-next", "refs/heads/main", "refs/heads/perf/chrome-parity", "refs/tags/v1"):
            lines = [f"refs/heads/x {self.A} refs/heads/lane/x {self.Z}", f"x {self.A} {ref} {self.Z}"]
            self.assertEqual(gate.deferred_ci_layers(lines), frozenset(), ref)
        self.assertEqual(gate.deferred_ci_layers(["not a ref line"]), frozenset())
        self.assertEqual(gate.deferred_ci_layers([f"(delete) {self.Z} refs/heads/lane/x {self.A}"]), frozenset())

    def test_a_deferred_check_is_not_run(self):
        gate = load_gate_tools()
        self.addCleanup(setattr, gate, "DEFERRED_CHECKS", frozenset())
        gate.DEFERRED_CHECKS = gate.CI_LAYER_CHECKS
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            env = {**os.environ, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull}
            subprocess.run(["git", "init", "-q", str(repo)], check=True, env=env)
            run = lambda *a: subprocess.run(["git", "-C", str(repo), "-c", "user.name=f", "-c", "user.email=f@x", *a],
                                            check=True, env=env, capture_output=True, text=True).stdout.strip()
            (repo / "a.txt").write_text("a\n")
            run("add", "a.txt")
            run("commit", "-qm", "base")
            base = run("rev-parse", "HEAD")
            (repo / PKG / "Sources/X").mkdir(parents=True)
            (repo / PKG / "Sources/X/A.swift").write_text("let x = try! f()\n")
            run("add", ".")
            run("commit", "-qm", "head")
            head = run("rev-parse", "HEAD")
            with unittest.mock.patch.object(gate, "build_trees", side_effect=AssertionError("built trees")) as built:
                found = gate.gate(repo, base, head, {"scanners", "ast-grep", "swiftlint"}, False)
            self.assertEqual(found, [])
            built.assert_not_called()  # a run whose every tree check is deferred builds no tree


class ScratchTreeIndexTests(unittest.TestCase):
    def test_the_scratch_index_reuses_blobs_from_each_requested_revision(self):
        gate = load_gate_tools()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            repo = root / "repo"
            git_fixture_env.init_repo(repo)
            env = git_fixture_env.fixture_env()

            def git(tree, *args):
                return subprocess.run(["git", "-C", str(tree), *args], env=env, check=True,
                                      capture_output=True).stdout

            (repo / ".gitignore").write_text("/ignored.txt\n")
            (repo / "check script.sh").write_text("base script\n")
            (repo / "deleted.swift").write_text("base source\n")
            git(repo, "add", "-A")
            git(repo, "-c", "user.email=fixture@example.invalid", "-c", "user.name=fixture",
                "commit", "--quiet", "-m", "base")
            base = git(repo, "rev-parse", "HEAD").decode().strip()
            (repo / "check script.sh").write_text("new script\n")
            (repo / "deleted.swift").unlink()
            (repo / "new\tsource.swift").write_text("new source\n")
            (repo / "ignored.txt").write_text("present but excluded from the scratch index\n")
            git(repo, "add", "-A")
            git(repo, "add", "-f", "ignored.txt")
            git(repo, "-c", "user.email=fixture@example.invalid", "-c", "user.name=fixture",
                "commit", "--quiet", "-m", "head")
            head = git(repo, "rev-parse", "HEAD").decode().strip()

            tree = root / "scan"
            gate.write_tree(repo, tree, {".gitignore": base, "check script.sh": base, "deleted.swift": head,
                                         "new\tsource.swift": head, "ignored.txt": head})

            self.assertEqual(git(tree, "ls-files", "-z"), b".gitignore\0check script.sh\0new\tsource.swift\0")
            self.assertEqual(git(tree, "show", ":check script.sh"), b"base script\n")
            self.assertEqual(git(tree, "show", ":new\tsource.swift"), b"new source\n")
            self.assertEqual(git(tree, "ls-files", "--stage", "--", "check script.sh").split()[0], b"100755")
            self.assertFalse((tree / "deleted.swift").exists())
            self.assertTrue((tree / "ignored.txt").is_file())
            self.assertIn(b"count: 0\n", git(tree, "count-objects", "-v"))


class StaleInstallTests(unittest.TestCase):
    """The check trees never take the pushed head's scripts/swift_source_mask.py on a hook run."""

    def test_the_trees_refuse_an_install_without_the_masker_and_never_write_the_pushed_one(self):
        gate = load_gate_tools()
        with tempfile.TemporaryDirectory(prefix="cmux-stale-install-") as temporary:
            root = Path(temporary)
            repo = root / "repo"
            env = {**os.environ, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull}
            run = lambda *args: subprocess.run(["git", "-C", str(repo), *args], env=env, check=True,
                                               capture_output=True)
            repo.mkdir()
            run("init", "--quiet")
            (repo / "scripts/cmux-next").mkdir(parents=True)
            (repo / "scripts/cmux-next/check-x.py").write_text("print('x')\n")
            (repo / "scripts/swift_source_mask.py").write_text("PUSHED = True\n")
            run("add", "-A")
            run("-c", "user.email=a@b", "-c", "user.name=n", "commit", "--quiet", "-m", "x")
            head = run("rev-parse", "HEAD").stdout.decode().strip()
            trusted = root / "trusted"
            trusted.mkdir()
            (trusted / "check-x.py").write_text("print('reviewed')\n")
            with self.assertRaises(SystemExit) as raised:
                gate.build_trees(repo, head, head, [], root / "work-stale", trusted)
            self.assertIn("the installed hook is older than the checks this push needs", str(raised.exception))
            (trusted / "swift_source_mask.py").write_text("PUSHED = False\n")
            base_tree, head_tree = gate.build_trees(repo, head, head, [], root / "work", trusted)
            for tree in (base_tree, head_tree):
                self.assertNotIn("PUSHED = True", (tree / "scripts/swift_source_mask.py").read_text()
                                 if (tree / "scripts/swift_source_mask.py").exists() else "")
                self.assertIn("PUSHED = False", (tree / "scripts/cmux-next/swift_source_mask.py").read_text())


class SwiftFormatCacheTests(unittest.TestCase):
    """The gate lints throwaway trees (base and head under a fresh temporary folder per run), and SwiftFormat keys
    its cache by absolute path, so a persistent cache can never hit: it only grows (335 MB on a busy machine, ~50 s
    to read and rewrite on every call, even for one file). The lint must keep no cache file and still report."""

    def test_linting_a_throwaway_tree_keeps_no_cache_and_still_reports(self):
        gate = sys.modules.get('prepush_gate')  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)
        if gate is None:
            spec = importlib.util.spec_from_file_location('prepush_gate', SOURCE / GATE)
            gate = importlib.util.module_from_spec(spec)
            sys.modules['prepush_gate'] = gate
            spec.loader.exec_module(gate)
        with tempfile.TemporaryDirectory() as tmp:
            tools, tree = Path(tmp) / "tools", Path(tmp) / "head"
            tools.mkdir()
            (tree / "Sources").mkdir(parents=True)
            (tree / "Sources" / "A.swift").write_text("let a = 1 \n")
            # A stand-in SwiftFormat: like the real one, it writes the cache file it is given (unless `ignore`)
            # and prints one finding per file.
            fake = Path(tmp) / "swiftformat"
            fake.write_text(
                "#!/usr/bin/env python3\n"
                "import sys\n"
                "args = sys.argv[1:]\n"
                "cache = args[args.index('--cache') + 1] if '--cache' in args else None\n"
                "if cache != 'ignore':\n"
                "    open(cache or 'default.cache', 'a').write('entry\\n')\n"
                "for path in [a for a in args if a.endswith('.swift')]:\n"
                "    print(f'{path}:1:10: error: (trailingSpace) Remove trailing space at end of a line.', file=sys.stderr)\n"
                "sys.exit(1)\n")
            fake.chmod(0o755)
            saved = os.environ.get("CMUX_LINT_TOOLS_DIR")
            os.environ["CMUX_LINT_TOOLS_DIR"] = str(tools)
            try:
                out = gate.swiftformat(fake, tree / "swiftformat.conf", tree, ["Sources/A.swift"])
            finally:
                if saved is None:
                    os.environ.pop("CMUX_LINT_TOOLS_DIR", None)
                else:
                    os.environ["CMUX_LINT_TOOLS_DIR"] = saved
            self.assertIn("Sources/A.swift:1:10", out)
            self.assertEqual(sorted(p.name for p in tools.iterdir()), [], "the lint left a cache file in the tools folder")
            self.assertFalse((tree / "default.cache").exists(), "the lint fell back to a default cache file")


def _pinned_rustfmt_runs() -> bool:
    """Whether the rustfmt that cmux-tui/rust-toolchain.toml pins runs here (never installed for a test)."""
    try:
        done = subprocess.run(["rustfmt", "--version"], cwd=SOURCE / "cmux-tui", capture_output=True, timeout=30,
                              env={**os.environ, "RUSTUP_AUTO_INSTALL": "0"})
    except (OSError, subprocess.TimeoutExpired):
        return False
    return done.returncode == 0


NEEDS_RUSTFMT = unittest.skipUnless(_pinned_rustfmt_runs(), "the pinned rustfmt is not installed here")
RUST_UNFORMATTED = "pub fn hint(a: u32,b: u32)->u32{ a+b }\n"
RUST_FORMATTED = "pub fn hint(a: u32, b: u32) -> u32 {\n    a + b\n}\n"


class RustfmtLayerTests(unittest.TestCase):
    """2026-11-05: three tip rust-fmt reds in an hour (#36358, #36524, #36260). Each PR's head left a cmux-tui file
    unformatted, its warn-only CI rustfmt said so and passed, and it merged on compile before the tip fmt check.
    The pre-push gate now judges each changed cmux-tui Rust file with the pinned rustfmt."""

    def setUp(self):
        spec = importlib.util.spec_from_file_location("cmux_next_prepush_gate_rf", SOURCE / GATE)
        self.gate = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.gate)
        self.tmp = tempfile.TemporaryDirectory()
        self.tree = Path(self.tmp.name)
        self.config = SOURCE / "cmux-tui" / "rustfmt.toml"

    def tearDown(self):
        self.tmp.cleanup()

    def judge(self, files: dict[str, str]) -> str:
        for path, text in files.items():
            (self.tree / path).parent.mkdir(parents=True, exist_ok=True)
            (self.tree / path).write_text(text)
        return self.gate.rustfmt(SOURCE, self.config, self.tree, sorted(files))

    @NEEDS_RUSTFMT
    def test_an_unformatted_changed_file_is_a_finding(self):
        out = self.judge({"cmux-tui/crates/x/src/hint.rs": RUST_UNFORMATTED})
        self.assertIn("cmux-tui/crates/x/src/hint.rs: not rustfmt-clean", out)

    @NEEDS_RUSTFMT
    def test_a_formatted_file_is_no_finding(self):
        self.assertEqual(self.judge({"cmux-tui/crates/x/src/hint.rs": RUST_FORMATTED}), "")

    @NEEDS_RUSTFMT
    def test_only_the_changed_file_is_judged_not_the_modules_it_names(self):
        # lib.rs names `mod child;`; the unformatted child is not in the push, so it is not judged.
        (self.tree / "cmux-tui/crates/x/src").mkdir(parents=True)
        (self.tree / "cmux-tui/crates/x/src/child.rs").write_text(RUST_UNFORMATTED)
        self.assertEqual(self.judge({"cmux-tui/crates/x/src/lib.rs": "mod child;\n"}), "")

    @NEEDS_RUSTFMT
    def test_a_crate_outside_the_cmux_tui_workspace_is_not_judged(self):
        # cmux-rd-host: its own [workspace] (and edition 2021), outside `cargo fmt --all` in cmux-tui.
        (self.tree / "cmux-tui/crates/own").mkdir(parents=True)
        (self.tree / "cmux-tui/crates/own/Cargo.toml").write_text(
            '[package]\nname = "own"\nedition = "2021"\n\n[workspace]\n')
        self.assertEqual(self.judge({"cmux-tui/crates/own/src/lib.rs": RUST_UNFORMATTED}), "")

    @NEEDS_RUSTFMT
    def test_a_workspace_crate_is_still_judged(self):
        (self.tree / "cmux-tui/crates/member").mkdir(parents=True)
        (self.tree / "cmux-tui/crates/member/Cargo.toml").write_text(
            '[package]\nname = "member"\nedition.workspace = true\n')
        out = self.judge({"cmux-tui/crates/member/src/lib.rs": RUST_UNFORMATTED})
        self.assertIn("cmux-tui/crates/member/src/lib.rs: not rustfmt-clean", out)

    def test_no_rustfmt_warns_and_finds_nothing(self):
        saved = os.environ.get("PATH", "")
        os.environ["PATH"] = self.tmp.name  # no rustfmt and no rustup proxy on it
        try:
            out = self.judge({"cmux-tui/crates/x/src/hint.rs": RUST_UNFORMATTED})
        finally:
            os.environ["PATH"] = saved
        self.assertEqual(out, "")


    def fake_rustfmt(self, stderr=None, code=1):
        """judge() with only a stand-in `rustfmt` on PATH that prints STDERR and exits CODE; with STDERR None, a
        `rustfmt` file that is there but cannot be run."""
        folder = Path(self.tmp.name) / "bin"
        folder.mkdir(exist_ok=True)
        fake = folder / "rustfmt"
        if stderr is None:
            fake.write_text("not a program\n")
            fake.chmod(0o644)
        else:
            (folder / "stderr.txt").write_text(stderr + "\n")
            # PATH is only this folder, so the stand-in names cat by its path.
            fake.write_text(f"#!/bin/sh\n/bin/cat '{folder / 'stderr.txt'}' >&2\nexit {code}\n")
            fake.chmod(0o755)
        saved = os.environ.get("PATH", "")
        os.environ["PATH"] = str(folder)
        try:
            return self.judge({"cmux-tui/crates/x/src/hint.rs": RUST_UNFORMATTED})
        finally:
            os.environ["PATH"] = saved

    def test_a_rustfmt_that_cannot_be_started_is_no_verdict(self):
        # #41888 review (F2): every OSError launching rustfmt warned and passed. Only "no rustfmt at all"
        # (FileNotFoundError) is "not available here"; a rustfmt that is there and will not start is no verdict.
        out = self.fake_rustfmt(None)
        self.assertTrue(out.startswith("rustfmt gave no verdict: "), out)
        self.assertIn("PermissionError", out)

    def test_a_rustfmt_diagnostic_that_names_toolchain_is_a_finding_not_a_missing_component(self):
        # #41888 review (F3): any stderr holding "toolchain" or "not installed" read as rustup's missing component and
        # passed; real rustfmt diagnostics quote the source, which can hold either.
        for line in ("error: expected item, found `toolchain`", "error: expected one of `!` or `::`, found `not`\n"
                     " --> <stdin>:1:9\n  |\n1 | fn f() { not installed }\n"):
            with self.subTest(line=line):
                out = self.fake_rustfmt(line)
                self.assertIn("cmux-tui/crates/x/src/hint.rs: rustfmt cannot parse it: ", out)

    def test_rustups_own_missing_toolchain_or_component_still_warns(self):
        for line in ("error: 'rustfmt' is not installed for the toolchain '1.90.0-x86_64-unknown-linux-gnu'.\n"
                     "help: run `rustup component add rustfmt` to install it",
                     "error: 'rustfmt' is not installed for the toolchain '1.80.0-aarch64-apple-darwin'\n"
                     "To install, run `rustup component add rustfmt --toolchain 1.80.0-aarch64-apple-darwin`",
                     "error: toolchain '1.90.0-x86_64-unknown-linux-gnu' is not installed\n"
                     "help: run `rustup toolchain install 1.90.0-x86_64-unknown-linux-gnu` to install it",
                     "error: override toolchain '1.90.0-x86_64-unknown-linux-gnu' is not installed"):
            with self.subTest(line=line):
                self.assertEqual(self.fake_rustfmt(line), "")

    def test_a_rustfmt_that_fails_with_no_diagnostic_is_no_verdict(self):
        out = self.fake_rustfmt("thread 'main' panicked at src/lib.rs:1:1", code=101)
        self.assertTrue(out.startswith("rustfmt gave no verdict: exit 101"), out)

    def test_a_rustfmt_whose_interpreter_is_missing_is_no_verdict(self):
        # #41927 review (F1): an executable rustfmt whose `#!` interpreter is gone raises FileNotFoundError, which read
        # as "no rustfmt on PATH" and passed. The file is on PATH; only a PATH with no rustfmt warns.
        folder = Path(self.tmp.name) / "bin"
        folder.mkdir(exist_ok=True)
        fake = folder / "rustfmt"
        fake.write_text("#!/nonexistent/interpreter\n")
        fake.chmod(0o755)
        saved = os.environ.get("PATH", "")
        os.environ["PATH"] = str(folder)
        try:
            out = self.judge({"cmux-tui/crates/x/src/hint.rs": RUST_UNFORMATTED})
        finally:
            os.environ["PATH"] = saved
        self.assertTrue(out.startswith("rustfmt gave no verdict: "), out)

    def test_a_dyld_loader_error_naming_the_toolchain_is_no_verdict(self):
        # #41888 review (F1): a macOS loader failure names the rustfmt binary's own path under
        # ~/.rustup/toolchains/..., so a match on "toolchain" anywhere in stderr read it as rustup's "not installed"
        # and passed. Only rustup's own answer as the whole of stderr warns (#41945); this is a crash, no verdict.
        # Self-contained (no fake_rustfmt helper) so it also runs against the gate at #41888's head.
        folder = Path(self.tmp.name) / "dyld-bin"
        folder.mkdir(exist_ok=True)
        (folder / "stderr.txt").write_text(
            "dyld[4242]: Library not loaded: @rpath/librustc_driver-5f3e0e1b6a2d.dylib\n"
            "  Referenced from: <0D1F2E3A-4B5C-6D7E-8F90-A1B2C3D4E5F6> "
            "/Users/fixture/.rustup/toolchains/1.90.0-aarch64-apple-darwin/bin/rustfmt\n"
            "  Reason: tried: '/Users/fixture/.rustup/toolchains/1.90.0-aarch64-apple-darwin/lib/"
            "librustc_driver-5f3e0e1b6a2d.dylib' (no such file)\n")
        fake = folder / "rustfmt"
        fake.write_text(f"#!/bin/sh\n/bin/cat '{folder / 'stderr.txt'}' >&2\nexit 134\n")
        fake.chmod(0o755)
        saved = os.environ.get("PATH", "")
        os.environ["PATH"] = str(folder)
        try:
            out = self.judge({"cmux-tui/crates/x/src/hint.rs": RUST_UNFORMATTED})
        finally:
            os.environ["PATH"] = saved
        self.assertTrue(out.startswith("rustfmt gave no verdict: "), out)

    def test_rustups_answer_counts_only_as_the_whole_stderr(self):
        # #41888 review (F1): a rustfmt diagnostic that quotes `toolchain` passed as rustup's missing component. Rustup
        # answers alone: its error line first, then only its own help line. A rustup-shaped line after a rustfmt
        # diagnostic is still the diagnostic's finding.
        stderr = ("error: expected expression, found `;`\n --> <stdin>:1:17\n  |\n1 | let toolchain = ;\n  |\n"
                  "error: toolchain 'stable' is not installed")
        out = self.fake_rustfmt(stderr)
        self.assertIn("cmux-tui/crates/x/src/hint.rs: rustfmt cannot parse it: error: expected expression", out)
        # A panic whose message carries a rustup-shaped line is a crash, no verdict.
        out = self.fake_rustfmt("thread 'main' panicked at src/config.rs:9:5:\nerror: toolchain 'stable' is not "
                                "installed\nnote: run with `RUST_BACKTRACE=1`", code=101)
        self.assertTrue(out.startswith("rustfmt gave no verdict: exit 101"), out)


class StopCleanlyTests(unittest.TestCase):
    """The gate stops what it started with SIGTERM first, so a `git` under it clears `.git/index.lock`.

    A `git` that refreshes a stale index holds that lock while it writes the index back, and removes it on
    SIGTERM but not on SIGKILL (measured: 3 of 3 runs left it on SIGKILL, 0 of 3 on SIGTERM). The stale lock
    then refuses the developer's next git command with no process alive to blame (live-apply-nightly, three
    times on 2026-11-04). The stand-in below holds and clears a lock the way git does.
    """

    HOLDS_A_LOCK = ("#!/usr/bin/env python3\n"
                    "import os, signal, sys, time\n"
                    "lock = sys.argv[1]\n"
                    "signal.signal(signal.SIGTERM, lambda *_: (os.remove(lock), sys.exit(143)))\n"
                    "open(lock, 'w').close()\n"
                    "open(sys.argv[2], 'w').close()\n"  # it has the lock now
                    "time.sleep(300)\n")

    def _holder(self, folder: Path) -> Path:
        script = folder / "holds-a-lock.py"
        script.write_text(self.HOLDS_A_LOCK)
        script.chmod(0o755)
        return script

    def _wait_for(self, path: Path) -> None:
        for _ in range(500):
            if path.exists():
                return
            time.sleep(0.02)
        self.fail(f"{path.name} never appeared")

    def test_stopping_a_process_lets_it_clear_its_lock(self):
        gate = load_gate_tools()
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            lock, held = folder / "index.lock", folder / "held"
            process = subprocess.Popen([sys.executable, str(self._holder(folder)), str(lock), str(held)])
            try:
                self._wait_for(held)
                gate.stop([process.pid])
                process.wait(timeout=30)
            finally:
                if process.poll() is None:
                    process.kill()
            self.assertFalse(lock.exists(), "the stopped process was killed outright and left its lock behind")

    def test_a_timed_out_check_leaves_no_lock_behind(self):
        gate = load_gate_tools()
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            lock, held = folder / "index.lock", folder / "held"
            code, out = gate.run([sys.executable, str(self._holder(folder)), str(lock), str(held)], folder, timeout=2)
            self.assertEqual(code, 124, out)
            self.assertFalse(lock.exists(), "the timed-out check's process left its lock behind")


class AdvisoryGuardrailsDiagnosticsTests(unittest.TestCase):
    """advisory_guardrails keeps check_own's own failure warnings (kind "guardrails") as diagnostics (F2, #40811)."""

    def test_a_guardrails_rule_that_raised_is_a_diagnostic_not_clean(self):
        gate = load_gate_tools()

        class Own:
            base, head, before = "b", "h", ()

        class PushRange:
            @staticmethod
            def as_own_ranges(repo, ranges):
                return ranges

        class Guardrails:
            @staticmethod
            def load_push_range():
                return PushRange

            @staticmethod
            def check_own(repo, base, head, before):
                return [], [("main-async", "a warning hit"), ("guardrails", "rule app-type failed (KeyError: x)")]

            @staticmethod
            def ghostty_pin_problem(repo, base, head, before):
                return None

        original = gate.load_guardrails
        gate.load_guardrails = lambda repo, trusted: Guardrails
        try:
            found, diagnostics = gate.advisory_guardrails(Path("."), [Own()])
        finally:
            gate.load_guardrails = original
        self.assertEqual(found, [])
        self.assertEqual(diagnostics, ["rule app-type failed (KeyError: x)"])


class AdvisoryReceiptTests(unittest.TestCase):
    """CI-only contributors read the actual advisory result without a local checkout."""

    def receipt(self, output):
        lines = [line for line in output.splitlines() if line.startswith("prepush-advisory-receipt: ")]
        self.assertEqual(len(lines), 1, output)
        return json.loads(lines[0].split(": ", 1)[1])

    def test_receipt_names_the_evaluated_range_and_each_layers_state_without_a_summary_file(self):
        gate = load_gate_tools()
        own = unittest.mock.Mock(base="b" * 40, head="a" * 40, before=(("c" * 40, "d" * 40),))
        finding = gate.AdvisoryFinding(gate.ADVISORY_GUARDRAILS, None, None, "fixture", "fixture finding")
        with contextlib.ExitStack() as stack:
            stack.enter_context(unittest.mock.patch.object(gate, "advisory_arch", return_value=([], [])))
            stack.enter_context(unittest.mock.patch.object(gate, "advisory_guardrails", return_value=([finding], [])))
            stack.enter_context(unittest.mock.patch.object(gate, "advisory_swiftformat",
                                                           return_value=([], [], "binary unavailable")))
            stack.enter_context(unittest.mock.patch.object(gate, "advisory_pictures", return_value=([], ["no verdict"])))
            stack.enter_context(unittest.mock.patch.object(gate, "advisory_port_drift", side_effect=RuntimeError("fixture")))
            output = stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
            gate.advisory_run(Path("."), [own], None)
        receipt = self.receipt(output.getvalue())
        self.assertEqual(receipt["schema"], 1)
        self.assertEqual(receipt["ranges"], [{"base": own.base, "head": own.head,
                                               "excluded": [[own.before[0][0], own.before[0][1]]]}])
        self.assertEqual({row["check"]: row["state"] for row in receipt["checks"]},
                         dict(zip(gate.ADVISORY_LAYERS, ["clean", "findings", "skipped", "incomplete", "incomplete"])))

    def test_child_start_failure_or_nonzero_exit_reports_every_layer_incomplete(self):
        gate = load_gate_tools()
        own = unittest.mock.Mock(base="b" * 40, head="a" * 40, before=())
        for child, reason in ((None, "did not start"),
                              ((unittest.mock.Mock(wait=unittest.mock.Mock(return_value=7)), time.monotonic()), "exited 7")):
            with self.subTest(reason=reason), tempfile.TemporaryDirectory() as tmp:
                summary = Path(tmp) / "summary.md"
                with contextlib.redirect_stdout(io.StringIO()) as output:
                    gate.advisory_finish(child, str(summary), 5, [own])
                receipt = self.receipt(output.getvalue())
                self.assertEqual(receipt["ranges"][0]["head"], own.head)
                self.assertEqual([row["check"] for row in receipt["checks"]], list(gate.ADVISORY_LAYERS))
                self.assertTrue(all(row["state"] == "incomplete" and reason in row["detail"]
                                    for row in receipt["checks"]))
                self.assertEqual(summary.read_text().count("| incomplete:"), len(gate.ADVISORY_LAYERS))


class MergeUpstreamRunTests(unittest.TestCase):
    """2026-11-21: a merge push's gate took 798 s on a Linux workstation (the hook's 600 s limit): gate_own's run over the range
    the merge does not own ran every check again, whole-package dependency and surface material trees among them
    (293 s), though only the checks the push's own run found something in are ever read from it."""

    @classmethod
    def setUpClass(cls):
        cls.gate = load_gate_tools()
        cls.gate.load_push_range(SOURCE, SOURCE / "scripts/cmux-next")  # gate_own reads it from sys.modules

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.repo = git_fixture_env.init_repo(Path(self.tmp.name) / "repo")

    def commit(self, relative: str, text: str) -> str:
        path = self.repo / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        git = ["git", "-C", str(self.repo), "-c", "user.name=t", "-c", "user.email=t@example.invalid",
               "-c", "commit.gpgsign=false"]
        subprocess.run([*git, "add", "-A"], check=True, capture_output=True)
        subprocess.run([*git, "commit", "-qm", relative], check=True, capture_output=True)
        return subprocess.run([*git, "rev-parse", "HEAD"], check=True, capture_output=True, text=True).stdout.strip()

    def own_range(self, **fields):
        return sys.modules[self.gate.PUSH_RANGE_MODULE].OwnRange(**fields)

    def test_the_upstream_run_runs_only_the_checks_the_own_run_found(self):
        base = self.commit(f"{PKG}/Sources/A.swift", "let a = 1\n")
        upstream = self.commit(f"{PKG}/Sources/B.swift", "let b = 1\n")
        head = self.commit(f"{PKG}/Sources/C.swift", "let c = 1\n")
        found = "Sources/C.swift:1: [fake] own finding"
        calls = []

        def fake_gate(repo, b, a, only, timings, trusted_scripts=None, **kwargs):
            calls.append((b, a, kwargs.get("checks")))
            return [("Fake check", [found])] if (b, a) == (upstream, head) else []

        own = self.own_range(head=head, base=upstream, before=((base, upstream),))
        with unittest.mock.patch.object(self.gate, "gate", side_effect=fake_gate):
            kept = self.gate.gate_own(self.repo, own, None, False)
        self.assertEqual(calls, [(upstream, head, None), (base, upstream, {"Fake check"})])
        self.assertEqual(kept, [("Fake check", [found])])

    def test_a_run_that_wants_no_tree_check_builds_no_tree(self):
        base = self.commit(f"{PKG}/Sources/A.swift", "let a = 1\n")
        head = self.commit(f"{PKG}/Sources/A.swift", "let a = 2\n")

        class Built(Exception):
            pass

        with unittest.mock.patch.object(self.gate, "build_trees", side_effect=Built):
            self.assertEqual(self.gate.gate(self.repo, base, head, {"scanners"}, False,
                                            checks={self.gate.RESERVED_CHECK}), [])
            # The control: the same run with every check wanted, or a tree check wanted, builds its trees.
            for checks in (None, {self.gate.DEPS_CHECK}):
                with self.assertRaises(Built, msg=f"checks={checks}"):
                    self.gate.gate(self.repo, base, head, {"scanners"}, False, checks=checks)

    def test_a_push_already_on_the_remote_judges_nothing(self):
        head = self.commit("a.txt", "a\n")
        own = self.own_range(head=head, base=head)
        with unittest.mock.patch.object(self.gate, "gate", side_effect=AssertionError("judged an empty range")):
            self.assertEqual(self.gate.gate_own(self.repo, own, None, False), [])


def _cargo_gate():
    module = sys.modules.get('prepush_gate')  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)
    if module is None:
        spec = importlib.util.spec_from_file_location('prepush_gate', SOURCE / "scripts/cmux-next/prepush-gate.py")
        module = importlib.util.module_from_spec(spec)
        sys.modules['prepush_gate'] = module
        spec.loader.exec_module(module)
    return module


# #60612 (2026-11-27) merged a second `url.workspace = true` into cmux-mobile-link-ffi/Cargo.toml: cargo refused it
# and every pull request's `plan (changed Cargo workspaces)` failed. These call the check on git objects, no hooks.
CARGO_GOOD = '[package]\nname = "ffi"\n\n[dependencies]\nurl.workspace = true\nuuid.workspace = true\n'
CARGO_BAD = CARGO_GOOD + "url.workspace = true\n"


class CargoManifestParseTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="cargo-manifest-parse-")
        self.addCleanup(self.tmp.cleanup)
        self.repo = Path(self.tmp.name)
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        self.env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull, GIT_AUTHOR_NAME="F",
                        GIT_AUTHOR_EMAIL="f@example.com", GIT_COMMITTER_NAME="F", GIT_COMMITTER_EMAIL="f@example.com")
        self.git("init", "--quiet", "--initial-branch=base")
        self.write("README.md", "x\n")
        self.base = self.commit("base")

    def git(self, *args):
        return subprocess.run(["git", "-C", str(self.repo), *args], env=self.env, text=True,
                              capture_output=True, check=True).stdout.strip()

    def write(self, rel, text):
        path = self.repo / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def commit(self, message):
        self.git("add", "-A")
        self.git("commit", "--quiet", "--no-verify", "-m", message)
        return self.git("rev-parse", "HEAD")

    def test_duplicate_key_is_refused(self):
        self.write("crates/ffi/Cargo.toml", CARGO_BAD)
        head = self.commit("bad")
        found = _cargo_gate().cargo_manifest_problems(self.repo, self.base, head)
        self.assertEqual(len(found), 1, found)
        self.assertTrue(found[0].startswith("crates/ffi/Cargo.toml: Cannot overwrite a value"), found)

    def test_parsable_manifest_passes(self):
        self.write("crates/ffi/Cargo.toml", CARGO_GOOD)
        head = self.commit("good")
        self.assertEqual(_cargo_gate().cargo_manifest_problems(self.repo, self.base, head), [])

    def test_broken_then_fixed_in_the_same_push_passes(self):
        self.write("crates/ffi/Cargo.toml", CARGO_BAD)
        self.commit("bad")
        self.write("crates/ffi/Cargo.toml", CARGO_GOOD)
        head = self.commit("fix")
        self.assertEqual(_cargo_gate().cargo_manifest_problems(self.repo, self.base, head), [])

    def test_unchanged_broken_manifest_is_not_read(self):
        # Constant cost: only the manifests the range changes; old debt elsewhere is not this push's.
        self.write("crates/ffi/Cargo.toml", CARGO_BAD)
        start = self.commit("old debt")
        self.write("src/lib.rs", "fn main() {}\n")
        head = self.commit("unrelated")
        self.assertEqual(_cargo_gate().cargo_manifest_problems(self.repo, start, head), [])

    def test_restrict_limits_the_files(self):
        self.write("crates/ffi/Cargo.toml", CARGO_BAD)
        head = self.commit("bad")
        self.assertEqual(_cargo_gate().cargo_manifest_problems(self.repo, self.base, head, restrict={"other/Cargo.toml"}), [])

    def test_non_manifest_toml_is_not_read(self):
        self.write("crates/ffi/NotCargo.toml", CARGO_BAD)
        head = self.commit("other toml")
        self.assertEqual(_cargo_gate().cargo_manifest_problems(self.repo, self.base, head), [])



class GodFileWarningTests(unittest.TestCase):
    """2026-11-28: Aziz's sidebar PRs (cmux#64304, cmux#64305) grew Swift files past the god-file budget; CI's full-ci
    checks job named them after the tests ran, and the move commit cost another CI round (about 1 h 20 min each). The
    hook now names such a file at the push, from git objects, and never refuses."""

    @classmethod
    def setUpClass(cls):
        cls.gate = load_gate_tools()
        cls.gate.load_push_range(SOURCE, SOURCE / "scripts/cmux-next")

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.repo = git_fixture_env.init_repo(Path(self.tmp.name) / "repo")

    commit = MergeUpstreamRunTests.commit

    def lines(self, n: int) -> str:
        return "".join(f"let v{i} = {i}\n" for i in range(n))

    def warn(self, base: str, head: str) -> tuple[list[str], str]:
        own = sys.modules[self.gate.PUSH_RANGE_MODULE].OwnRange(head=head, base=base)
        err = io.StringIO()
        with contextlib.redirect_stderr(err), contextlib.redirect_stdout(err):
            rows = self.gate.god_file_warning(self.repo, [own])
        return rows, err.getvalue()

    def test_a_swift_file_grown_past_its_budget_is_named_and_the_push_is_not_refused(self):
        path = f"{PKG}/Sources/CmuxNextSidebar/SidebarListView.swift"
        base = self.commit(path, self.lines(390))
        head = self.commit(path, self.lines(547))
        rows, said = self.warn(base, head)
        self.assertEqual(len(rows), 1, said)
        self.assertIn("SidebarListView.swift: 547 lines (390 -> 547; allowance 400, past CI's hard ceiling 480)", rows[0])
        self.assertIn("never refuses", said)

    def test_a_file_already_over_budget_that_the_push_shrinks_or_leaves_is_quiet(self):
        path = f"{PKG}/Sources/CmuxNextSidebar/GroupHeaderRowView.swift"
        base = self.commit(path, self.lines(855))
        other = self.commit(f"{PKG}/Sources/CmuxNextSidebar/Other.swift", self.lines(10))
        self.assertEqual(self.warn(base, other)[0], [])
        head = self.commit(path, self.lines(830))
        self.assertEqual(self.warn(base, head)[0], [])

    def test_a_grown_over_budget_file_and_a_new_one_are_named_with_their_tier(self):
        grown = f"{PKG}/Sources/CmuxNextSidebar/GroupHeaderRowView.swift"
        base = self.commit(grown, self.lines(830))
        self.commit(grown, self.lines(855))
        head = self.commit(f"{PKG}/Tests/CmuxNextSidebarTests/BigTests.swift", self.lines(650))
        rows, _ = self.warn(base, head)
        self.assertEqual(len(rows), 2, rows)
        self.assertIn("GroupHeaderRowView.swift: 855 lines (830 -> 855; allowance 400, past CI's hard ceiling 480)", " ".join(rows))
        self.assertIn("BigTests.swift: 650 lines (new; allowance 600, ratchet debt on CI 720)", " ".join(rows))

    def test_a_rust_file_reads_its_baseline_row_at_the_base(self):
        path = "cmux-tui/crates/big/src/lib.rs"
        self.commit("scripts/cmux-next/godfile-baseline.tsv", f"# header\nrust-file\t{path}\t1200\t50\n")
        base = self.commit(path, "fn a() {}\n" * 1100)
        within = self.commit(path, "fn a() {}\n" * 1150)
        self.assertEqual(self.warn(base, within)[0], [], "under its baseline row: not a god file yet")
        past = self.commit(path, "fn a() {}\n" * 1250)
        rows, _ = self.warn(base, past)
        self.assertEqual(rows, [f"{path}: 1250 lines (1100 -> 1250; allowance 1200, ratchet debt on CI 1400)"])

    def test_other_paths_are_never_measured(self):
        base = self.commit("scripts/other.swift", self.lines(10))
        head = self.commit("scripts/other.swift", self.lines(900))
        self.assertEqual(self.warn(base, head)[0], [])



class PrepushHotpathSpeedupTests(unittest.TestCase):
    """Per-range diff caching, unchanged-input short-circuits, and sparse surface-materials checks."""

    def setUp(self):
        self.gate = load_gate_tools()
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.repo = git_fixture_env.init_repo(Path(self.tmp.name) / "repo")

    commit = MergeUpstreamRunTests.commit

    def _copy_script(self, rel: str) -> None:
        dest = self.repo / rel
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(SOURCE / rel, dest)

    def test_diff_cache_runs_one_git_diff_across_gate(self):
        base = self.commit("README.md", "hello\n")
        head = self.commit("README.md", "hello world\n")
        diff_calls: list[tuple] = []
        orig_git = self.gate.git

        def spy_git(repo, *args, **kw):
            if args and args[0] == "diff":
                diff_calls.append(args)
            return orig_git(repo, *args, **kw)

        with unittest.mock.patch.object(self.gate, "git", side_effect=spy_git):
            found = self.gate.gate(self.repo, base, head, None, False,
                                   swiftformat_layer=True, highlights_layer=True)
        self.assertEqual(found, [])
        name_status_calls = [a for a in diff_calls if "--name-status" in a]
        name_only_calls = [a for a in diff_calls if "--name-only" in a]
        self.assertEqual(len(name_status_calls), 1, f"expected 1 cached diff --name-status call, got {diff_calls}")
        self.assertEqual(name_only_calls, [], f"unexpected uncached diff --name-only calls: {name_only_calls}")

    def test_diff_names_respects_filters_and_prefixes(self):
        self.commit("a/keep.swift", "let a = 1\n")
        base = self.commit("a/drop.swift", "let b = 2\n")
        (self.repo / "a/drop.swift").unlink()
        (self.repo / "a/keep.swift").write_text("let a = 3\n", encoding="utf-8")
        (self.repo / "b").mkdir(exist_ok=True)
        (self.repo / "b/new.txt").write_text("hi\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(self.repo), "add", "-A"], check=True, capture_output=True)
        subprocess.run(["git", "-c", "user.name=test", "-c", "user.email=test@example.com", "-C", str(self.repo), "commit", "-q", "-m", "mix"], check=True, capture_output=True)
        head = subprocess.run(["git", "-C", str(self.repo), "rev-parse", "HEAD"],
                              check=True, capture_output=True, text=True).stdout.strip()
        with self.gate._diff_cache():
            self.assertEqual(sorted(self.gate.diff_names(self.repo, base, head)),
                             ["a/drop.swift", "a/keep.swift", "b/new.txt"])
            self.assertEqual(self.gate.diff_names(self.repo, base, head, diff_filter="D"), ["a/drop.swift"])
            self.assertEqual(self.gate.diff_names(self.repo, base, head, diff_filter="A"), ["b/new.txt"])
            self.assertEqual(sorted(self.gate.diff_names(self.repo, base, head, diff_filter="d")),
                             ["a/keep.swift", "b/new.txt"])
            self.assertEqual(sorted(self.gate.diff_names(self.repo, base, head, diff_filter="ACMRT", prefixes=("a/",))),
                             ["a/keep.swift"])

    def test_reserved_keys_and_ratchet_rows_short_circuit_when_unchanged(self):
        self._copy_script("scripts/cmux-next/check-ghostty-reserved-keys.py")
        (self.repo / "schemas/keybindings").mkdir(parents=True, exist_ok=True)
        (self.repo / "schemas/keybindings/ghostty-reserved-keys.json").write_text('{"reserved": []}\n', encoding="utf-8")
        (self.repo / "plans/cmux-next").mkdir(parents=True, exist_ok=True)
        (self.repo / "plans/cmux-next/action-surfaces.json").write_text('{"actions": []}\n', encoding="utf-8")
        base = self.commit("README.md", "v1\n")
        head = self.commit("README.md", "v2\n")
        with unittest.mock.patch.object(self.gate, "reserved_keys", side_effect=AssertionError("must not run reserved_keys when unchanged")):
            self.assertEqual(self.gate.gate(self.repo, base, head, None, False, checks={self.gate.RESERVED_CHECK}), [])
        with unittest.mock.patch.object(self.gate.git_batch, "cat_file",
                                        side_effect=AssertionError("must not batch-read unchanged baselines")):
            self.assertEqual(self.gate.ratchet_row_files(self.repo, base, head), [])

    def test_surface_materials_uses_sparse_trees_on_swift_edits_and_still_catches_regressions(self):
        self._copy_script("scripts/cmux-next/check-surface-materials.py")
        manifest = {
            "kinds": {"panel": {"materials": ["real-glass"]}, "sidebar-card": {"materials": ["card-veil"]}},
            "native": {
                "Mod/Untouched.swift": "panel",
                "Mod/Tracked.swift": "panel",
            },
            "web_floating_pending": {},
        }
        (self.repo / "schemas/surface-materials").mkdir(parents=True, exist_ok=True)
        (self.repo / "schemas/surface-materials/surface-materials.json").write_text(
            json.dumps(manifest) + "\n", encoding="utf-8")
        untouched = f"{PKG}/Sources/Mod/Untouched.swift"
        tracked = f"{PKG}/Sources/Mod/Tracked.swift"
        plain = f"{PKG}/Sources/Mod/Plain.swift"
        for rel, body in (
            (untouched, "let v = GlassPanelView()\n"),
            (tracked, "let v = GlassPanelView()\n"),
            (plain, "let x = 1\n"),
        ):
            fp = self.repo / rel
            fp.parent.mkdir(parents=True, exist_ok=True)
            fp.write_text(body, encoding="utf-8")
        base = self.commit(f"{PKG}/Package.swift", "// swift-tools-version: 6.2\n")

        # 1) Plain edit adding no glass: skips full materials tree AND produces no false positives from Untouched.swift.
        clean_head = self.commit(plain, "let x = 2\n")
        build_calls: list[Path] = []
        orig_build = self.gate.build_trees

        def spy_build(*args, **kw):
            build_calls.append(Path(args[4]))
            return orig_build(*args, **kw)

        with unittest.mock.patch.object(self.gate, "build_trees", side_effect=spy_build):
            found = self.gate.gate(self.repo, base, clean_head, {"scanners"}, False,
                                   checks={self.gate.SURFACE_MATERIALS_CHECK})
        self.assertEqual(found, [])
        self.assertFalse(any(p.name == "materials" for p in build_calls),
                         f"must not build full materials tree on plain Swift edit: {build_calls}")

        # 2) Edit adding unlisted glass: still caught on the sparse tree without full materials build.
        unlisted_head = self.commit(plain, "let v = GlassPanelView()\n")
        build_calls.clear()
        with unittest.mock.patch.object(self.gate, "build_trees", side_effect=spy_build):
            found = self.gate.gate(self.repo, clean_head, unlisted_head, {"scanners"}, False,
                                   checks={self.gate.SURFACE_MATERIALS_CHECK})
        self.assertEqual(len(found), 1, found)
        self.assertIn("[native-unlisted]", "\n".join(found[0][1]))
        self.assertFalse(any(p.name == "materials" for p in build_calls))

        # 3) Removing glass from a manifest-listed file: still caught as [native-stale] on the sparse tree.
        stale_head = self.commit(tracked, "let v = 0\n")
        build_calls.clear()
        with unittest.mock.patch.object(self.gate, "build_trees", side_effect=spy_build):
            found = self.gate.gate(self.repo, unlisted_head, stale_head, {"scanners"}, False,
                                   checks={self.gate.SURFACE_MATERIALS_CHECK})
        self.assertEqual(len(found), 1, found)
        self.assertIn("[native-stale]", "\n".join(found[0][1]))
        self.assertFalse(any(p.name == "materials" for p in build_calls))

        # 4) Manifest edit: DOES build the full materials tree so stale/new entries are judged against all files.
        manifest["native"]["Mod/Untouched.swift"] = "sidebar-card"
        manifest_head = self.commit("schemas/surface-materials/surface-materials.json", json.dumps(manifest) + "\n")
        build_calls.clear()
        with unittest.mock.patch.object(self.gate, "build_trees", side_effect=spy_build):
            found = self.gate.gate(self.repo, stale_head, manifest_head, {"scanners"}, False,
                                   checks={self.gate.SURFACE_MATERIALS_CHECK})
        self.assertTrue(any(p.name == "materials" for p in build_calls),
                        f"manifest edit must build full materials tree: {build_calls}")
        self.assertEqual(len(found), 1, found)
        self.assertIn("[native-material]", "\n".join(found[0][1]))


class FedInputNeverPipedTests(unittest.TestCase):
    """2026-12-19: a Mac whose kernel pipe memory was used up gave every new pipe 512 bytes that could not grow, and
    select() still called a full one writable. subprocess.run(input=..., capture_output=True) then sat in a write to
    the child's stdin while the child sat writing its full stdout: generated_files_guard.py's `git cat-file --batch`
    hung for its 120 s limit on every push from that Mac, 2+ hours of refusals, while the same command took 4 s at a
    moment the pipes were whole. The gate feeds a child only through a file (run_fed), so no check writes to a pipe."""

    def setUp(self):
        self.gate = load_gate_tools()
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.repo = git_fixture_env.init_repo(Path(tmp.name) / "repo")
        # A `git` first on PATH that refuses to be fed through a pipe: the only stdin no kernel can wedge is a file.
        real = shutil.which("git")
        stub = Path(tmp.name) / "bin" / "git"
        stub.parent.mkdir()
        stub.write_text(f"#!{sys.executable}\nimport os, stat, sys\n"
                        "if 'cat-file' in sys.argv[1:] and stat.S_ISFIFO(os.fstat(0).st_mode):\n"
                        "    sys.exit('fed through a pipe')\n"
                        f"os.execv({real!r}, [{real!r}, *sys.argv[1:]])\n")
        stub.chmod(0o755)
        patcher = unittest.mock.patch.dict(os.environ, {"PATH": f"{stub.parent}{os.pathsep}{os.environ['PATH']}"})
        patcher.start()
        self.addCleanup(patcher.stop)

    commit = MergeUpstreamRunTests.commit

    def test_blob_lines_feeds_cat_file_from_a_file(self):
        self.commit("a.txt", "one\ntwo\n")
        head = self.commit("b.txt", "one\n" * 3000)
        self.assertEqual(self.gate._blob_lines(self.repo, head, ["a.txt", "b.txt", "gone.txt"]),
                         {"a.txt": 2, "b.txt": 3000, "gone.txt": None})

    def test_run_fed_hands_text_and_bytes_through_a_file(self):
        data = "x" * 200_000  # far past any pipe's buffer
        script = "import os, stat, sys; assert not stat.S_ISFIFO(os.fstat(0).st_mode); sys.stdout.write(sys.stdin.read())"
        for fed in (data, data.encode()):
            done = self.gate.run_fed([sys.executable, "-c", script], fed, capture_output=True, timeout=60)
            self.assertEqual((done.returncode, len(done.stdout)), (0, len(data)), done.stderr)

    def test_the_gate_feeds_no_child_through_a_pipe_it_also_reads(self):
        import ast
        tree = ast.parse((SOURCE / GATE).read_text(encoding="utf-8"))
        fed = []
        for node in ast.walk(tree):
            if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and node.func.attr in ("run", "Popen"):
                names = {k.arg for k in node.keywords}
                if "input" in names and names & {"capture_output", "stdout"}:
                    fed.append(node.lineno)
        self.assertEqual(fed, [], f"{GATE} lines {fed}: feed the child through run_fed, never input= with a read pipe")

def _available_cpus() -> int:
    if hasattr(os, "sched_getaffinity"):
        try:
            n = len(os.sched_getaffinity(0))
            if n > 0:
                return n
        except OSError:
            pass
    return os.cpu_count() or 1


def _run_one_prepush_test(item: tuple[str, str]):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    stream = io.StringIO()
    runner = unittest.TextTestRunner(stream=stream, verbosity=0)
    result = runner.run(suite)
    failures = [(result.getDescription(test), err) for test, err in result.failures]
    errors = [(result.getDescription(test), err) for test, err in result.errors]
    return (
        result.testsRun,
        failures,
        errors,
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _prewarm_default_base_fixture(method_name: str) -> None:
    if PrePushGateTests.copy_sources in _BASE_FIXTURES:
        return
    probe = PrePushGateTests(method_name)
    try:
        probe.setUp()
    finally:
        probe.doCleanups()


def _run_parallel_prepush(unittest_shard, shard: tuple[int, int] | None) -> int:
    t0 = time.perf_counter()
    mod = sys.modules[__name__]
    loader = unittest.defaultTestLoader
    all_tests: dict[str, tuple[str, str]] = {}
    for name in dir(mod):
        obj = getattr(mod, name)
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
        ):
            for method in loader.getTestCaseNames(obj):
                tid = f"{__name__}.{obj.__name__}.{method}"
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
        # Keep total cores bounded when CI runs all N shards concurrently on one VM.
        workers = min(len(work), max(2, min(cpus // max(count, 1), 4)))
    else:
        workers = min(len(work), min(cpus, 8))

    _first_pg = next((m for c, m in work if c == "PrePushGateTests"), None)
    if _first_pg is not None:
        _prewarm_default_base_fixture(_first_pg)

    total_run = 0
    all_failures: list[tuple[str, str]] = []
    all_errors: list[tuple[str, str]] = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_prepush_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    finally:
        pool.close()
        pool.join()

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
    # `--shard I/N`: the checks job runs this file as four pool commands (tests/unittest_shard.py).
    _shard_spec = importlib.util.spec_from_file_location("unittest_shard", Path(__file__).resolve().parent / "unittest_shard.py")
    unittest_shard = importlib.util.module_from_spec(_shard_spec)
    _shard_spec.loader.exec_module(unittest_shard)
    _rest_argv, _shard = unittest_shard.parse_shard(sys.argv)
    if (
        len(_rest_argv) == 1
        and os.environ.get("TEST_PREPUSH_GATE_SERIAL") != "1"
        and _available_cpus() > 1
        and len(threading.enumerate()) == 1
        and hasattr(os, "fork")
    ):
        sys.exit(_run_parallel_prepush(unittest_shard, _shard))
    unittest_shard.main()
