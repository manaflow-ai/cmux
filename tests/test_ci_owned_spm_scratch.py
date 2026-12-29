#!/usr/bin/env python3
"""Tests for scripts/ci/owned_spm_scratch.py (no network, no SwiftPM)."""

from __future__ import annotations

import fcntl
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
import multiprocessing
import threading
import time
import unittest.mock
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))

import owned_spm_scratch as scratch  # noqa: E402
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

WORKFLOW = ROOT / ".github/workflows/ci-macos.yml"
import sys as _step_sys  # noqa: E402
from pathlib import Path as _StepPath  # noqa: E402
_step_sys.path.insert(0, str(_StepPath(__file__).resolve().parent))  # tests/cmux_next_step_text.py
from cmux_next_step_text import inline_steps, step_run  # noqa: E402
NEXT_WORKFLOW = ROOT / ".github/workflows/cmux-next.yml"
RUNNER = "mini-glaeda-2"


def make_entry(root: Path, name: str, size: int, built: float) -> Path:
    entry = root / name
    (entry / "pkg").mkdir(parents=True)
    (entry / "pkg" / "blob").write_bytes(b"x" * size)
    os.utime(entry / "pkg" / "blob", (built, built))
    scratch.lock_path(entry).touch()
    os.utime(scratch.lock_path(entry), (built, built))  # its last use
    return entry


def git(workspace: Path, *args: str) -> None:
    subprocess.run(["git", "-C", str(workspace), *args], check=True, capture_output=True,
                   env={**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
                        "GIT_COMMITTER_EMAIL": "t@t"})


class OwnedRunner(unittest.TestCase):
    def test_a_scheduler_runner_is_owned_and_a_hosted_one_is_not(self):
        # Runs 46228845392 / 46233165323: a scheduler job built CmuxNext from nothing for want of this.
        self.assertTrue(scratch.owned_runner("cmuxs-mac-mini-6-cv2-261129062600-0275"))
        self.assertTrue(scratch.owned_runner(RUNNER))
        for hosted in ("", "GitHub Actions 12", "blacksmith-6vcpu-macos-26-abc", "mini-cv2-x"):
            self.assertFalse(scratch.owned_runner(hosted), hosted)

    def test_the_swift_link_steps_take_scheduler_runners(self):
        lines = NEXT_WORKFLOW.read_text().splitlines()
        # The link runs inline or from a scripts/ci/cmux-next-steps/*.sh step script the workflow runs.
        steps = ROOT / "scripts/ci/cmux-next-steps"
        linkers = {p.name for p in steps.glob("*.sh") if "owned_spm_scratch.py link " in p.read_text(encoding="utf-8")}
        link_ifs = []
        for i, line in enumerate(lines):
            if "owned_spm_scratch.py link " in line or any(f"cmux-next-steps/{name}" in line for name in linkers):
                link_ifs.append(next(l for l in reversed(lines[max(0, i - 12):i]) if l.strip().startswith("if:")))
        self.assertGreaterEqual(len(link_ifs), 2)
        for cond in link_ifs:
            self.assertIn("contains(runner.name, '-cv2-')", cond)


class Scratch(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        base = Path(self.tmp.name)
        self.workspace, self.store = base / "ws", base / "store"
        self.store.mkdir()
        self.scratch = self.store / scratch.SCRATCH
        # A manifest outside Packages/*/* (a vendored package) gets no scratch.
        for package in ("Packages/Shared/A", "Packages/macOS/B", "vendor/vendored"):
            (self.workspace / package).mkdir(parents=True)
            (self.workspace / package / "Package.swift").write_text("// swift-tools-version:5.9\n")

        # Plenty of disk unless a test says otherwise.
        self.reserve = unittest.mock.patch.object(scratch, "disk_reserve_bytes", return_value=0)
        self.reserve.start()
        # A new root's size before any is measured: small, so the tests' disk always has room unless one says not.
        self.floor = unittest.mock.patch.object(scratch, "ROOT_BYTES_UNMEASURED", 1024)
        self.floor.start()
        # No job growth unless a test says: the reserve a test sets is then the whole of a new root's admission.
        self.growth = unittest.mock.patch.object(scratch, "job_growth_bytes", return_value=0)
        self.growth.start()

    def tearDown(self):
        self.reserve.stop()
        self.floor.stop()
        self.growth.stop()
        for holder in scratch.HOLDERS:
            holder.kill()
            holder.wait()
        scratch.HOLDERS.clear()
        self.tmp.cleanup()

    def test_each_package_build_lives_outside_the_workspace_and_survives_a_clean(self):
        stale = self.workspace / "Packages/Shared/A/.build"
        stale.mkdir()
        (stale / "old").write_text("x")
        linked = scratch.link(self.workspace, self.store, RUNNER, fingerprint="xcode-a")
        self.assertEqual(linked, ["Packages/Shared/A", "Packages/macOS/B"])
        build = self.workspace / "Packages/Shared/A/.build"
        self.assertTrue(build.is_symlink())
        (build / "product").write_text("built")
        build.unlink()  # checkout's `git clean -ffdx` removes the link, not its target
        scratch.link(self.workspace, self.store, RUNNER, fingerprint="xcode-a")
        self.assertEqual((build / "product").read_text(), "built")
        self.assertEqual(build.resolve(), (self.scratch / "xcode-a/Packages__Shared__A").resolve())

    def test_a_kept_build_drops_its_resource_bundles_and_keeps_its_modules(self):
        # SwiftPM never deletes a resource the tree no longer has from a kept bundle: cmux#26961's
        # job compiled a MiscHandlers.xcstrings another branch's job on that runner had copied there.
        scratch.link(self.workspace, self.store, RUNNER, fingerprint="xcode-a")
        products = self.workspace / "Packages/macOS/B/.build/arm64-apple-macosx/debug"
        bundle = products / "B_Pane.bundle"
        bundle.mkdir(parents=True)
        (bundle / "MiscHandlers.xcstrings").write_text("{}")
        (products / "description.json").write_text("{}")
        (products / "Pane.build").mkdir()
        (products / "Pane.build" / "Pane.swift.o").write_text("object")
        # A dependency checkout that ships a .bundle is not a build product.
        shipped = self.workspace / "Packages/macOS/B/.build/checkouts/dep/Shipped.bundle"
        shipped.mkdir(parents=True)
        (self.workspace / "Packages/macOS/B/.build").unlink()  # the next job's checkout clean
        scratch.link(self.workspace, self.store, RUNNER, fingerprint="xcode-a")
        self.assertFalse(bundle.exists())
        self.assertEqual((products / "Pane.build" / "Pane.swift.o").read_text(), "object")
        self.assertTrue(shipped.is_dir())

    def test_another_toolchain_never_reuses_the_build(self):
        scratch.link(self.workspace, self.store, RUNNER, fingerprint="xcode-a")
        (self.workspace / "Packages/Shared/A/.build/product").write_text("built by a")
        scratch.link(self.workspace, self.store, RUNNER, fingerprint="xcode-b")
        self.assertFalse((self.workspace / "Packages/Shared/A/.build/product").exists())

    def test_the_fingerprint_covers_the_toolchain_and_the_workspace_path(self):
        with unittest.mock.patch.object(scratch, "run_bounded") as run:
            run.return_value = unittest.mock.Mock(stdout="Xcode 26.6\n", stderr="")
            old = scratch.toolchain_fingerprint(Path("/a"))
            self.assertNotEqual(old, scratch.toolchain_fingerprint(Path("/b")))
            run.return_value = unittest.mock.Mock(stdout="Xcode 26.7\n", stderr="")
            self.assertNotEqual(old, scratch.toolchain_fingerprint(Path("/a")))

    def test_the_fingerprint_covers_the_vendored_bonsplit_commit(self):
        # A package test object compiled against one bonsplit must never link
        # against another: SwiftPM's mtime check does not see a submodule that
        # moved back to older sources, and a stale object then fails to link.
        bonsplit = {"commit": "a" * 40}

        def run(command, **kwargs):
            if "rev-parse" in command:
                return unittest.mock.Mock(stdout=bonsplit["commit"] + "\n", stderr="")
            return unittest.mock.Mock(stdout="Xcode 26.6\n", stderr="")

        with unittest.mock.patch.object(scratch, "run_bounded", side_effect=run):
            old = scratch.toolchain_fingerprint(Path("/a"))
            bonsplit["commit"] = "b" * 40
            self.assertNotEqual(old, scratch.toolchain_fingerprint(Path("/a")))

    def test_toolchain_parts_and_prune_and_mirror_parallel_paths(self):
        # 1. toolchain_parts probes xcodebuild, swift, and bonsplit concurrently.
        tc_barrier = threading.Barrier(3, timeout=5)

        def fake_run(command, **kwargs):
            tc_barrier.wait()
            if command[0] == "xcodebuild":
                return unittest.mock.Mock(stdout="Xcode 27.2\n", stderr="")
            if command[0] == "swift":
                return unittest.mock.Mock(stdout="swift 6.2\n", stderr="")
            return unittest.mock.Mock(stdout="a" * 40 + "\n", stderr="")

        with unittest.mock.patch.object(scratch, "run_bounded", side_effect=fake_run):
            self.assertEqual(scratch.toolchain_parts(Path("/a")), ("Xcode 27.2\n", "swift 6.2\n", "a" * 40))

        # 2. prune measures multiple scratch directories concurrently.
        make_entry(self.scratch, "dir-a", 100, 1)
        make_entry(self.scratch, "dir-b", 100, 2)
        prune_barrier = threading.Barrier(2, timeout=5)
        orig_stats = scratch.tree_stats

        def barrier_stats(entry):
            prune_barrier.wait()
            return orig_stats(entry)

        with unittest.mock.patch.object(scratch, "tree_stats", side_effect=barrier_stats):
            self.assertEqual(scratch.prune(self.scratch, max_bytes=150), ["dir-a"])

        # 3. mirror syncs >= _MIRROR_PARALLEL_MIN_FILES regular files concurrently and keeps unchanged mtimes.
        ws = Path(self.tmp.name) / "ws-par"
        src = Path(self.tmp.name) / "src-par"
        ws.mkdir()
        git(ws, "-c", "core.hooksPath=/dev/null", "init", "-q")
        for idx in range(scratch._MIRROR_PARALLEL_MIN_FILES + 4):
            f = ws / f"sub/file_{idx:03d}.txt"
            f.parent.mkdir(parents=True, exist_ok=True)
            f.write_text(f"payload-{idx}\n", encoding="utf-8")
        git(ws, "add", "-A")
        first = scratch.mirror(ws, src)
        self.assertGreaterEqual(first["copied"], scratch._MIRROR_PARALLEL_MIN_FILES + 4)
        self.assertEqual(first["kept"], 0)
        # Re-mirror unchanged tree: all files kept in parallel without copying.
        mirror_barrier = threading.Barrier(2, timeout=5)
        hit_count = {"n": 0}
        lock = threading.Lock()
        orig_same = scratch.same_file

        def barrier_same(origin, target, size, target_st=None):
            wait = False
            with lock:
                if hit_count["n"] < 2:
                    hit_count["n"] += 1
                    wait = True
            if wait:
                mirror_barrier.wait()
            return orig_same(origin, target, size, target_st=target_st)

        with unittest.mock.patch.object(scratch, "same_file", side_effect=barrier_same):
            second = scratch.mirror(ws, src)
        self.assertEqual(second["copied"], 0)
        self.assertGreaterEqual(second["kept"], scratch._MIRROR_PARALLEL_MIN_FILES + 4)

    def test_only_owned_runners_and_an_existing_store(self):
        self.assertEqual(scratch.link(self.workspace, self.store, "blacksmith-6vcpu-1", fingerprint="x"), [])
        self.assertEqual(scratch.link(self.workspace, self.store / "missing", RUNNER, fingerprint="x"), [])
        self.assertFalse((self.workspace / "Packages/Shared/A/.build").exists())

    def test_prune_caps_the_mini_oldest_build_first_across_runners(self):
        make_entry(self.scratch, "retired-runner", 100, 1)
        make_entry(self.scratch, "current", 100, 5)
        scratch.prune(self.scratch, max_bytes=150)
        self.assertEqual([path.name for path in scratch.entries(self.scratch)], ["current"])

    def test_prune_skips_a_directory_another_job_holds(self):
        held = make_entry(self.scratch, "busy", 100, 1)
        make_entry(self.scratch, "idle", 100, 5)
        with open(scratch.lock_path(held), "a") as handle:
            fcntl.flock(handle, fcntl.LOCK_SH)
            scratch.prune(self.scratch, max_bytes=150)
        self.assertEqual([path.name for path in scratch.entries(self.scratch)], ["busy"])

    def test_the_link_holds_its_directory_for_the_job(self):
        scratch.link(self.workspace, self.store, RUNNER, fingerprint="xcode-a")
        self.assertEqual(scratch.evict(self.store), [])
        for holder in scratch.HOLDERS:
            holder.kill()
            holder.wait()
        self.assertEqual(scratch.evict(self.store), [str(self.scratch / "xcode-a")])

    def test_a_half_deleted_directory_is_never_reused_and_is_swept(self):
        make_entry(self.scratch, f"{scratch.TRASH}old-123", 10, 1)
        self.assertEqual(scratch.entries(self.scratch), [])
        scratch.prune(self.scratch)
        self.assertEqual([path for path in self.scratch.glob(f"{scratch.TRASH}*") if path.is_dir()], [])

    def test_link_with_headroom_measures_only_the_selected_plan(self):
        self.built("other")
        self.built("selected")
        with unittest.mock.patch.object(scratch, "tree_bytes", wraps=scratch.tree_bytes) as walk:
            verdict = self.verdict("selected")
            self.assertEqual(verdict["state"], "warm")
            self.assertGreater(verdict["bytes"], 0)
            walk.assert_called_once_with(self.scratch / "selected")

    def test_reserve_and_room_boundary_and_explicit_cap(self):
        entry = make_entry(self.scratch, "a", 100, 1)
        with unittest.mock.patch.object(scratch, "disk_reserve_bytes", return_value=30), \
                unittest.mock.patch.object(scratch, "free_bytes", return_value=40):
            with unittest.mock.patch.object(scratch, "tree_stats", side_effect=AssertionError("walked")):
                self.assertEqual(scratch.prune(self.scratch, room=10), [])
            self.assertEqual(scratch.prune(self.scratch, room=11), ["a"])
            self.assertFalse(entry.exists())
            make_entry(self.scratch, "b", 100, 2)
            self.assertEqual(scratch.prune(self.scratch, max_bytes=99), ["b"])

    def test_a_size_is_measured_once_until_the_directory_is_used_again(self):
        entry = make_entry(self.scratch, "a", 100, 1)
        self.assertEqual(scratch.tree_stats(entry), (100, 1))
        with unittest.mock.patch.object(scratch, "tree_bytes", side_effect=AssertionError("walked")):
            self.assertEqual(scratch.tree_stats(entry), (100, 1))
        (entry / "pkg" / "more").write_bytes(b"x" * 50)
        os.utime(scratch.lock_path(entry))  # a later link
        self.assertEqual(scratch.tree_stats(entry)[0], 150)

    def test_a_held_directory_is_measured_but_its_size_not_recorded(self):
        entry = make_entry(self.scratch, "busy", 100, 1)
        with open(scratch.lock_path(entry), "a") as handle:
            fcntl.flock(handle, fcntl.LOCK_SH)
            self.assertEqual(scratch.tree_stats(entry)[0], 100)
        self.assertFalse(scratch.size_path(entry).exists())

    def test_the_holder_gives_up_its_lock_after_its_bound(self):
        lock = self.scratch / "x.lock"
        self.scratch.mkdir()
        code = ("import sys; sys.path.insert(0, sys.argv[1]); import owned_spm_scratch as s; "
                "s.HOLD_SECONDS = 1; s.main(['x', 'hold', sys.argv[2]])")
        holder = subprocess.Popen([sys.executable, "-c", code, str(ROOT / "scripts/ci"), str(lock)],
                                  stdout=subprocess.PIPE, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual(holder.stdout.readline().strip(), scratch.HELD)
        holder.wait(timeout=30)
        with open(lock, "a") as handle:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)  # free again
        holder.stdout.close()

    def built(self, fingerprint: str) -> None:
        products = self.scratch / fingerprint / "Packages__macOS__B/arm64-apple-macosx/debug"
        products.mkdir(parents=True, exist_ok=True)
        (products / "description.json").write_text("{}")
        (products / "B.swiftmodule").write_bytes(b"m" * 64)

    def verdict(self, fingerprint: str) -> dict:
        verdict: dict = {}
        scratch.link(self.workspace, self.store, RUNNER, fingerprint=fingerprint, verdict=verdict)
        return verdict

    def test_the_first_link_on_a_mini_starts_cold_first_on_host(self):
        self.assertEqual(self.verdict("xcode-a"), {"state": "cold", "reason": "first on host", "bytes": 0})

    def test_a_link_that_finds_its_build_starts_warm_with_its_bytes(self):
        self.verdict("xcode-a")
        self.built("xcode-a")
        verdict = self.verdict("xcode-a")
        self.assertEqual((verdict["state"], verdict["reason"]), ("warm", "kept"))
        self.assertGreaterEqual(verdict["bytes"], 66)

    def test_a_linked_directory_that_never_built_is_cold(self):
        self.verdict("xcode-a")
        self.assertEqual(self.verdict("xcode-a")["reason"], "never built")

    def test_a_new_fingerprint_and_an_evicted_one_are_told_apart(self):
        self.verdict("xcode-a")
        self.built("xcode-a")
        self.assertEqual(self.verdict("xcode-b")["reason"], "new fingerprint")
        for holder in scratch.HOLDERS:
            holder.kill()
            holder.wait()
        scratch.HOLDERS.clear()
        scratch.evict(self.store)
        self.assertEqual(self.verdict("xcode-a"), {"state": "cold", "reason": "evicted", "bytes": 0})

    def test_the_verdict_file_is_this_jobs_for_the_runner_hook(self):
        temp = Path(self.tmp.name) / "runner-temp"
        temp.mkdir()
        environ = {"RUNNER_TEMP": str(temp), "GITHUB_RUN_ID": "41121262424", "GITHUB_RUN_ATTEMPT": "2"}
        path = scratch.write_warm_start("warm", 12 * 1024**3, "kept", environ)
        self.assertEqual(path, temp / scratch.WARM_START_FILE)
        self.assertEqual(json.loads(path.read_text()), {
            "schema": "cmux-warm-start/v1", "run_id": "41121262424", "run_attempt": "2",
            "source": "spm_scratch", "state": "warm", "bytes": 12 * 1024**3, "reason": "kept"})
        self.assertLess(path.stat().st_size, 4096)
        self.assertEqual(list(temp.iterdir()), [path])  # no staged leftovers
        self.assertIsNone(scratch.write_warm_start("cold", 0, "x", {}))

    def test_the_command_writes_the_verdict(self):
        temp = Path(self.tmp.name) / "runner-temp"
        temp.mkdir()
        env = {**os.environ, "RUNNER_TEMP": str(temp), "RUNNER_NAME": RUNNER, "GITHUB_RUN_ID": "7",
               "GITHUB_RUN_ATTEMPT": "1", "PATH": os.environ.get("PATH", "")}
        code = ("import sys; sys.path.insert(0, sys.argv[1]); import owned_spm_scratch as s; "
                "s.toolchain_parts = lambda w: ('private-tool', 'private-version', 'private-pin'); "
                "code = s.main(['x', 'link', sys.argv[2], sys.argv[3]]); "
                "[(h.kill(), h.wait()) for h in s.HOLDERS]; sys.exit(code)")
        result = subprocess.run([sys.executable, "-c", code, str(ROOT / "scripts/ci"), str(self.workspace),
                                 str(self.store)], env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("starts cold (first on host, 0.0 GiB kept)", result.stdout)
        payload = json.loads((temp / scratch.WARM_START_FILE).read_text())
        self.assertEqual((payload["state"], payload["reason"], payload["run_id"]), ("cold", "first on host", "7"))

        record = next(line for line in result.stdout.splitlines() if line.startswith("swiftpm-scratch-v1 "))
        identity = json.loads(record.split(" ", 1)[1])["spm_identity"]
        self.assertEqual(identity, payload["spm_identity"])
        self.assertEqual(identity["mode"], "workspace")
        self.assertIn(identity["key"], [p.name for p in self.scratch.iterdir()])
        self.assertLess(len(json.dumps(payload)), 4096)
        for raw in ("private-tool", "private-version", "private-pin", str(self.workspace)):
            self.assertNotIn(raw, record)

    def test_pruning_reports_the_same_key_as_the_next_cold_start(self):
        parts = ("Xcode", "Swift", "revision")
        with unittest.mock.patch.object(scratch, "toolchain_parts", return_value=parts):
            before, after = {}, {}
            scratch.link(self.workspace, self.store, RUNNER, verdict=before)
            key = before["spm_identity"]["key"]
            self.built(key)
            scratch.release_holders()
            with unittest.mock.patch("builtins.print") as log:
                self.assertEqual(scratch.prune(self.scratch, max_bytes=0), [key])
            event = log.call_args.args[0]
            self.assertTrue(event.startswith("swiftpm-prune-v1 "))
            scratch.link(self.workspace, self.store, RUNNER, verdict=after)
            self.assertEqual(after["reason"], "evicted")
            self.assertEqual(json.loads(event.split(" ", 1)[1])["key"], after["spm_identity"]["key"])

    def test_scratch_key_evidence_tracks_only_the_changed_dimension(self):
        values = ["Xcode", "Swift", "revision", "/workspace"]
        before = scratch.scratch_identity(tuple(values[:3]), values[3])
        self.assertEqual(before["key"], scratch.fingerprint(tuple(values[:3]), values[3]))
        for i, name in enumerate(("xcode", "swift", "bonsplit", "place")):
            changed = values.copy()
            changed[i] += "-changed"
            after = scratch.scratch_identity(tuple(changed[:3]), changed[3])
            self.assertNotEqual(before["key"], after["key"])
            self.assertEqual([k for k in before["inputs"] if before["inputs"][k] != after["inputs"][k]], [name])

    def test_concurrent_root_reports_placement_with_the_same_compiler(self):
        self.checkout()
        parts = ("Xcode", "Swift", "revision")
        first, second = {}, {}
        with unittest.mock.patch.object(scratch, "toolchain_parts", return_value=parts) as probe:
            for verdict in (first, second):
                source = scratch.lease(self.workspace, self.store, RUNNER, verdict=verdict)
                self.assertEqual(source.parent.name, verdict["spm_identity"]["key"])
                self.built(source.parent.name)
            self.assertEqual(probe.call_count, 2)
        a, b = first["spm_identity"], second["spm_identity"]
        self.assertEqual((a["slot"], b["slot"], b["busy_roots"], b["existing_roots"]), (0, 1, 1, 1))
        self.assertEqual(b["key"], scratch.shared_fingerprint(parts, 1))
        self.assertEqual([k for k in a["inputs"] if a["inputs"][k] != b["inputs"][k]], ["place"])
        self.assertEqual(second["reason"], "new fingerprint")

    def checkout(self) -> Path:
        git(self.workspace, "init", "-q")
        (self.workspace / "Packages/macOS/B/Sources").mkdir(parents=True)
        (self.workspace / "Packages/macOS/B/Sources/b.swift").write_text("let b = 1\n")
        (self.workspace / "tool.sh").write_text("#!/bin/sh\n")
        os.chmod(self.workspace / "tool.sh", 0o755)
        os.symlink("Packages/macOS/B", self.workspace / "b-link")
        (self.workspace / ".gitignore").write_text(".build\nignored/\n")
        (self.workspace / "ignored").mkdir()
        (self.workspace / "ignored/huge").write_text("not mirrored")
        git(self.workspace, "add", "-A")
        git(self.workspace, "commit", "-qm", "one")
        return self.workspace

    def lease(self, fingerprints=("root-0", "root-1"), verdict=None):
        return scratch.lease(self.workspace, self.store, RUNNER, verdict=verdict, fingerprints=list(fingerprints))

    def test_a_lease_mirrors_the_checkout_and_links_the_roots_packages(self):
        self.checkout()
        verdict = {}
        source = self.lease(verdict=verdict)
        self.assertEqual(source, self.scratch / "root-0" / scratch.SHARED_SOURCE)
        self.assertEqual((source / "Packages/macOS/B/Sources/b.swift").read_text(), "let b = 1\n")
        self.assertTrue(os.access(source / "tool.sh", os.X_OK))
        self.assertEqual(os.readlink(source / "b-link"), "Packages/macOS/B")
        self.assertTrue((source / ".git/HEAD").is_file())
        self.assertFalse((source / "ignored").exists())  # ignored outputs of other jobs stay in the workspace
        self.assertEqual((source / "Packages/macOS/B/.build").resolve(),
                         (self.scratch / "root-0/Packages__macOS__B").resolve())
        self.assertEqual(verdict, {"state": "cold", "reason": "first on host", "bytes": 0})

    def test_an_unchanged_file_keeps_its_time_in_the_root_and_a_changed_one_is_newer(self):
        self.checkout()
        source = self.lease()
        old = source / "Packages/Shared/A/Package.swift"
        changed = source / "Packages/macOS/B/Sources/b.swift"
        for path in (old, changed):
            os.utime(path, (1000, 1000))
        scratch.release_holders()
        (self.workspace / "Packages/macOS/B/Sources/b.swift").write_text("let b = 2\n")
        os.utime(self.workspace / "Packages/Shared/A/Package.swift", (5_000_000, 5_000_000))  # another slot's checkout time
        self.assertEqual(self.lease(), source)
        self.assertEqual(old.stat().st_mtime, 1000)
        self.assertEqual(changed.read_text(), "let b = 2\n")
        self.assertGreater(changed.stat().st_mtime, 1000)

    def test_a_file_gone_from_the_checkout_goes_from_the_root_but_the_kept_build_stays(self):
        self.checkout()
        source = self.lease()
        built = source / "Packages/macOS/B/.build/product"
        built.write_text("built")
        (source / "stray").mkdir()
        (source / "stray/file").write_text("x")
        scratch.release_holders()
        git(self.workspace, "rm", "-q", "tool.sh")
        self.lease()
        self.assertFalse((source / "tool.sh").exists())
        self.assertFalse((source / "stray").exists())
        self.assertEqual(built.read_text(), "built")

    def replace_in_checkout(self, name: str, make) -> None:
        path = self.workspace / name
        if path.is_symlink() or path.is_file():
            path.unlink()
        elif path.is_dir():
            import shutil
            shutil.rmtree(path)
        make(path)
        git(self.workspace, "add", "-A")
        git(self.workspace, "commit", "-qm", "replace")

    def test_a_link_to_a_directory_replaced_by_a_real_directory_is_never_followed(self):
        # The root's b-link -> Packages/macOS/B; the next checkout makes b-link a real directory. The mirror must
        # write b-link/new into a real b-link, never through the old link into Packages/macOS/B.
        self.checkout()
        source = self.lease()
        scratch.release_holders()

        def real_dir(path):
            path.mkdir()
            (path / "new.swift").write_text("let n = 1\n")
        self.replace_in_checkout("b-link", real_dir)
        self.lease()
        self.assertFalse((source / "b-link").is_symlink())
        self.assertEqual((source / "b-link/new.swift").read_text(), "let n = 1\n")
        self.assertFalse((source / "Packages/macOS/B/new.swift").exists())
        self.assertEqual((source / "Packages/macOS/B/Sources/b.swift").read_text(), "let b = 1\n")

    def test_a_link_outside_the_root_is_never_written_through(self):
        # A root whose link points outside it (an absolute link the last checkout had) must never take writes
        # meant for a real directory of the same name.
        self.checkout()
        outside = Path(self.tmp.name) / "outside"
        outside.mkdir()
        (outside / "keep.swift").write_text("outside\n")
        os.symlink(str(outside), self.workspace / "ext")
        git(self.workspace, "add", "-A")
        git(self.workspace, "commit", "-qm", "ext")
        source = self.lease()
        scratch.release_holders()

        def real_dir(path):
            path.mkdir()
            (path / "keep.swift").write_text("inside\n")
            (path / "deeper").mkdir()
            (path / "deeper/x.swift").write_text("x\n")
        self.replace_in_checkout("ext", real_dir)
        self.lease()
        self.assertEqual((outside / "keep.swift").read_text(), "outside\n")
        self.assertEqual(sorted(p.name for p in outside.iterdir()), ["keep.swift"])
        self.assertFalse((source / "ext").is_symlink())
        self.assertEqual((source / "ext/keep.swift").read_text(), "inside\n")
        self.assertEqual((source / "ext/deeper/x.swift").read_text(), "x\n")

    def test_a_link_ancestor_of_an_unchanged_file_is_replaced_not_trusted(self):
        # The file's content matches through the old link, so it would be "kept"; the link must still become a
        # real directory holding the file.
        self.checkout()
        source = self.lease()
        scratch.release_holders()

        def real_dir(path):
            path.mkdir()
            (path / "Sources").mkdir()
            (path / "Sources/b.swift").write_text("let b = 1\n")
        self.replace_in_checkout("b-link", real_dir)
        self.lease()
        self.assertFalse((source / "b-link").is_symlink())
        self.assertEqual((source / "b-link/Sources/b.swift").read_text(), "let b = 1\n")
        self.assertEqual((source / "Packages/macOS/B/Sources/b.swift").read_text(), "let b = 1\n")

    def test_a_file_replaced_by_a_directory_and_back(self):
        self.checkout()
        source = self.lease()
        scratch.release_holders()

        def real_dir(path):
            path.mkdir()
            (path / "inner.sh").write_text("inner\n")
        self.replace_in_checkout("tool.sh", real_dir)
        self.assertEqual(self.lease(), source)
        self.assertEqual((source / "tool.sh/inner.sh").read_text(), "inner\n")
        scratch.release_holders()
        self.replace_in_checkout("tool.sh", lambda path: path.write_text("file again\n"))
        self.lease()
        self.assertEqual((source / "tool.sh").read_text(), "file again\n")

    def test_a_tracked_link_at_the_old_staging_name_never_takes_the_copy(self):
        # The mirror used to stage a copy at .<name>.mirror-<pid>; a checkout that tracks a link of that name
        # (mirrored first: it sorts before <name>) pointing outside the root must not receive the copy.
        self.checkout()
        victim = Path(self.tmp.name) / "victim"
        victim.write_text("outside\n")
        os.chmod(victim, 0o600)
        os.symlink(str(victim), self.workspace / f".a.swift.mirror-{os.getpid()}")
        (self.workspace / "a.swift").write_text("let a = 1\n")
        os.chmod(self.workspace / "a.swift", 0o755)
        git(self.workspace, "add", "-A")
        git(self.workspace, "commit", "-qm", "staging name")
        source = self.lease()
        self.assertEqual(victim.read_text(), "outside\n")
        self.assertEqual(victim.stat().st_mode & 0o777, 0o600)
        self.assertEqual((source / "a.swift").read_text(), "let a = 1\n")
        self.assertFalse((source / "a.swift").is_symlink())
        self.assertTrue(os.access(source / "a.swift", os.X_OK))
        self.assertEqual(os.readlink(source / f".a.swift.mirror-{os.getpid()}"), str(victim))
        self.assertEqual([p.name for p in source.iterdir() if ".mirror" in p.name and not p.is_symlink()], [])

    def test_a_package_under_a_linked_directory_is_never_linked(self):
        # A tracked Packages/Linked -> outside: its packages' .build lives outside the tree, never replaced.
        self.checkout()
        outside = Path(self.tmp.name) / "outside-pkgs"
        (outside / "C/.build").mkdir(parents=True)
        (outside / "C/Package.swift").write_text("// swift-tools-version:5.9\n")
        (outside / "C/.build/keep").write_text("outside build\n")
        os.symlink(str(outside), self.workspace / "Packages/Linked")
        git(self.workspace, "add", "-A")
        git(self.workspace, "commit", "-qm", "linked packages")
        source = self.lease()
        self.assertEqual((outside / "C/.build/keep").read_text(), "outside build\n")
        self.assertFalse((outside / "C/.build").is_symlink())
        self.assertNotIn(source / "Packages/Linked/C", scratch.packages(source))
        self.assertEqual(scratch.link(self.workspace, self.store, RUNNER, fingerprint="xcode-a"),
                         ["Packages/Shared/A", "Packages/macOS/B"])
        self.assertFalse((outside / "C/.build").is_symlink())

    def test_a_root_entry_that_is_a_link_is_never_built_in(self):
        self.checkout()
        outside = Path(self.tmp.name) / "outside-root"
        outside.mkdir()
        self.scratch.mkdir()
        os.symlink(str(outside), self.scratch / "root-0")
        source = self.lease()
        self.assertEqual(list(outside.iterdir()), [])
        self.assertTrue(source.is_relative_to(self.scratch))
        self.assertFalse(any(part.is_symlink() for part in [source, *source.parents] if part.is_relative_to(self.scratch)))

    def test_a_package_that_cannot_be_linked_fails_the_lease(self):
        self.checkout()
        real = scratch.Path.symlink_to

        def refuse(self_, target, target_is_directory=False):
            if self_.name == ".build" and "macOS" in str(self_):
                raise PermissionError(13, "denied")
            return real(self_, target, target_is_directory)
        with unittest.mock.patch.object(scratch.Path, "symlink_to", refuse):
            with self.assertRaises(OSError):
                self.lease()

    def test_a_submodule_gitlinks_empty_directory_stays_in_the_root(self):
        # The daemon tests' same-tree fetch runs `git status` in the root: a missing gitlink directory
        # reads ` D ghostty-next` and pin-cmux-tui.sh refuses the tree as dirty.
        self.checkout()
        git(self.workspace, "update-index", "--add", "--cacheinfo",
            "160000,1111111111111111111111111111111111111111,ghostty-next")
        git(self.workspace, "commit", "-qm", "gitlink")
        (self.workspace / "ghostty-next").mkdir()
        source = self.lease()
        self.assertTrue((source / "ghostty-next").is_dir())
        self.assertEqual(list((source / "ghostty-next").iterdir()), [])
        status = subprocess.run(["git", "-C", str(source), "status", "--porcelain", "--ignore-submodules=dirty",
                                 "--", "ghostty-next"], capture_output=True, text=True, check=True).stdout
        self.assertEqual(status, "")
        scratch.release_holders()
        (source / "ghostty-next/stale.c").write_text("a deinit leaves nothing here")
        source = self.lease()
        self.assertEqual(list((source / "ghostty-next").iterdir()), [])

    def test_a_packed_refs_checkouts_empty_git_directories_stay_in_the_root(self):
        # After pack-refs .git/refs/heads and refs/tags hold no file: dropping them leaves a .git git
        # refuses ("not a git repository"), and build-web-bundles.sh's `git clean` fails (hosted#1705).
        self.checkout()
        git(self.workspace, "pack-refs", "--all")
        self.assertEqual(list((self.workspace / ".git/refs/heads").iterdir()), [])
        source = self.lease()
        self.assertTrue((source / ".git/refs/heads").is_dir())
        inside = subprocess.run(["git", "-C", str(source), "rev-parse", "--is-inside-work-tree"],
                                capture_output=True, text=True)
        self.assertEqual((inside.returncode, inside.stdout.strip()), (0, "true"), inside.stderr)

    def test_a_directory_the_cleanup_walk_cannot_read_fails_the_mirror(self):
        # os.walk skips a directory it cannot list unless told otherwise: its stale files would stay in the root.
        self.checkout()
        self.lease()
        scratch.release_holders()
        real_walk = os.walk

        def walk_that_cannot_read(top, topdown=True, onerror=None, followlinks=False):
            if onerror is not None:
                onerror(PermissionError(13, "Permission denied", str(Path(top) / "stale")))
            return real_walk(top, topdown, onerror, followlinks)
        with unittest.mock.patch.object(scratch.os, "walk", walk_that_cannot_read):
            with self.assertRaises(OSError):
                self.lease()

    def test_a_scratch_entry_that_is_a_link_is_never_linked_pruned_or_built_in(self):
        outside = Path(self.tmp.name) / "outside-scratch"
        bundle = outside / "Packages__macOS__B/arm64-apple-macosx/debug/B_Pane.bundle"
        bundle.mkdir(parents=True)
        (bundle.parent / "description.json").write_text("{}")
        (bundle / "keep").write_text("outside\n")
        self.scratch.mkdir()
        os.symlink(str(outside), self.scratch / "xcode-a")
        self.assertEqual(scratch.entries(self.scratch), [])
        scratch.link(self.workspace, self.store, RUNNER, fingerprint="xcode-a")
        self.assertEqual((bundle / "keep").read_text(), "outside\n")
        self.assertEqual(sorted(p.name for p in outside.iterdir()), ["Packages__macOS__B"])
        self.assertFalse((self.scratch / "xcode-a").is_symlink())
        self.assertTrue((self.workspace / "Packages/macOS/B/.build").resolve().is_relative_to(self.scratch.resolve()))

    def test_a_package_directory_in_the_scratch_that_is_a_link_is_replaced(self):
        outside = Path(self.tmp.name) / "outside-package"
        (outside / "arm64-apple-macosx/debug/B.bundle").mkdir(parents=True)
        (outside / "arm64-apple-macosx/debug/description.json").write_text("{}")
        (self.scratch / "xcode-a").mkdir(parents=True)
        os.symlink(str(outside), self.scratch / "xcode-a/Packages__macOS__B")
        scratch.link(self.workspace, self.store, RUNNER, fingerprint="xcode-a")
        self.assertTrue((outside / "arm64-apple-macosx/debug/B.bundle").is_dir())
        self.assertFalse((self.scratch / "xcode-a/Packages__macOS__B").is_symlink())

    def test_jobs_starting_together_never_make_more_roots_than_the_disk_holds(self):
        # Root 0 is built (100 bytes) and held; root 1 was just made by another job and is held, unbuilt.
        # The disk has room above the reserve for one more root's worth, which root 1 will take: no root 2.
        self.checkout()
        names = ("root-0", "root-1", "root-2", "root-3")
        self.lease(names)
        self.built("root-0")
        (self.scratch / "root-0/blob").write_bytes(b"x" * 100)
        self.lease(names)
        self.assertTrue((self.scratch / "root-1").is_dir())
        with unittest.mock.patch.object(scratch, "free_bytes", return_value=1000 + 150), \
                unittest.mock.patch.object(scratch, "disk_reserve_bytes", return_value=1000), \
                unittest.mock.patch.object(scratch, "tree_stats", return_value=(100, 1.0)):
            self.assertIsNone(self.lease(names))
        self.assertFalse((self.scratch / "root-2").exists())

    def test_every_new_root_is_admitted_against_the_disk_not_only_the_first(self):
        # Root 0 is held and unbuilt (pending); the job loses root 1 to another job after the first check:
        # root 2 is checked again, and with room for only one pending root it is not made.
        self.checkout()
        self.lease(("root-0", "root-1", "root-2"))
        self.scratch.mkdir(exist_ok=True)
        with open(scratch.lock_path(self.scratch / "root-1"), "a") as other:
            fcntl.flock(other, fcntl.LOCK_EX)
            with unittest.mock.patch.object(scratch, "free_bytes", return_value=1000 + 150), \
                    unittest.mock.patch.object(scratch, "disk_reserve_bytes", return_value=1000), \
                    unittest.mock.patch.object(scratch, "tree_stats", return_value=(100, 1.0)):
                self.assertIsNone(self.lease(("root-0", "root-1", "root-2")))
        self.assertFalse((self.scratch / "root-2").exists())

    def test_a_root_that_is_a_link_is_admitted_against_the_disk(self):
        self.checkout()
        self.lease(("root-0", "root-1"))
        self.built("root-0")
        outside = Path(self.tmp.name) / "outside-root-1"
        outside.mkdir()
        os.symlink(str(outside), self.scratch / "root-1")
        with unittest.mock.patch.object(scratch, "free_bytes", return_value=10), \
                unittest.mock.patch.object(scratch, "disk_reserve_bytes", return_value=10):
            self.assertIsNone(self.lease(("root-0", "root-1")))
        self.assertTrue((self.scratch / "root-1").is_symlink())  # not replaced: no room for a root

    def test_a_case_only_rename_respells_the_entry_on_a_case_insensitive_disk(self):
        # On case-insensitive APFS, Foo.swift renamed to foo.swift finds the old entry under the new name; the
        # cleanup walk, which lists Foo.swift, must not then delete the file. Simulated: the parent lists only
        # Foo.swift and both spellings are one file.
        parent = Path(self.tmp.name) / "ci"
        parent.mkdir()
        (parent / "Foo.swift").write_text("x")
        same = os.lstat(parent / "Foo.swift")
        renamed = []
        real_lstat = os.lstat

        def lstat(path, *args, **kwargs):
            if os.path.basename(path) in ("Foo.swift", "foo.swift"):
                return same
            return real_lstat(path, *args, **kwargs)
        with unittest.mock.patch.object(scratch.os, "lstat", lstat), \
                unittest.mock.patch.object(scratch.os, "rename", lambda a, b: renamed.append((str(a), str(b)))):
            listings: dict = {}
            scratch.respell(parent / "foo.swift", listings)
        self.assertEqual(renamed, [(str(parent / "Foo.swift"), str(parent / "foo.swift"))])
        self.assertIn("foo.swift", listings[str(parent)])
        self.assertNotIn("Foo.swift", listings[str(parent)])

    def test_two_files_that_differ_in_case_on_a_case_sensitive_disk_are_both_kept(self):
        parent = Path(self.tmp.name) / "cs"
        parent.mkdir()
        (parent / "Foo.swift").write_text("a")
        (parent / "foo.swift").write_text("b")
        with unittest.mock.patch.object(scratch.os, "rename", side_effect=AssertionError("renamed")):
            scratch.respell(parent / "foo.swift", {})
            scratch.respell(parent / "Bar.swift", {})  # absent: nothing to respell

    def test_case_only_renames_keep_every_file_in_the_root(self):
        probe = Path(self.tmp.name) / "CaseProbe"
        probe.write_text("x")
        if not (Path(self.tmp.name) / "caseprobe").exists():
            self.skipTest("the disk is case-sensitive (macOS minis are not)")
        self.checkout()
        source = self.lease()
        scratch.release_holders()
        git(self.workspace, "mv", "tool.sh", "Tool.sh")
        git(self.workspace, "mv", "Packages/macOS/B/Sources", "Packages/macOS/B/sources")
        git(self.workspace, "commit", "-qm", "case")
        self.lease()
        self.assertIn("Tool.sh", os.listdir(source))
        self.assertIn("sources", os.listdir(source / "Packages/macOS/B"))
        self.assertEqual((source / "Packages/macOS/B/sources/b.swift").read_text(), "let b = 1\n")

    def test_resource_bundles_are_never_dropped_through_a_link(self):
        # A kept build whose <triple> or <config> folder is a link outside the scratch: its bundles are not ours.
        outside = Path(self.tmp.name) / "outside-build"
        (outside / "debug/Other.bundle").mkdir(parents=True)
        (outside / "debug/description.json").write_text("{}")
        (outside / "triple/debug/Deep.bundle").mkdir(parents=True)
        (outside / "triple/debug/description.json").write_text("{}")
        build = self.scratch / "xcode-a/Packages__macOS__B"
        (build / "arm64-apple-macosx").mkdir(parents=True)
        os.symlink(str(outside / "debug"), build / "arm64-apple-macosx/debug")
        os.symlink(str(outside / "triple"), build / "x86_64-apple-macosx")
        own = build / "arm64-apple-macosx/release"
        (own / "Own.bundle").mkdir(parents=True)
        (own / "description.json").write_text("{}")
        self.assertEqual(scratch.drop_resource_bundles(build), [own / "Own.bundle"])
        self.assertTrue((outside / "debug/Other.bundle").is_dir())
        self.assertTrue((outside / "triple/debug/Deep.bundle").is_dir())

    def test_drop_bundles_clears_a_restored_build(self):
        # A seed restored into the workspace (not a scratch link) loses its bundles the same way.
        build = Path(self.tmp.name) / "restored/.build"
        (build / "arm64-apple-macosx/debug/Stale.bundle").mkdir(parents=True)
        (build / "arm64-apple-macosx/debug/description.json").write_text("{}")
        (build / "arm64-apple-macosx/debug/Module.swiftmodule").mkdir()
        self.assertEqual(scratch.main(["x", "drop-bundles", str(build)]), 0)
        self.assertFalse((build / "arm64-apple-macosx/debug/Stale.bundle").exists())
        self.assertTrue((build / "arm64-apple-macosx/debug/Module.swiftmodule").is_dir())
        self.assertEqual(scratch.main(["x", "drop-bundles", str(build.parent / "absent")]), 0)

    def test_an_empty_store_with_no_room_above_the_reserve_makes_no_root(self):
        # No root measured yet: a new root still needs room for a whole build, not zero bytes.
        self.checkout()
        with unittest.mock.patch.object(scratch, "ROOT_BYTES_UNMEASURED", 10**9), \
                unittest.mock.patch.object(scratch, "free_bytes", return_value=10**9 + 10), \
                unittest.mock.patch.object(scratch, "disk_reserve_bytes", return_value=10**9):
            self.assertIsNone(self.lease())
        self.assertFalse((self.scratch / "root-0").exists())

    def test_jobs_starting_on_an_empty_store_reserve_room_for_each_pending_root(self):
        # Another job just made root 0 (held, unbuilt) on an empty store: with room for one root, no second.
        self.checkout()
        self.lease(("root-0", "root-1"))
        with unittest.mock.patch.object(scratch, "ROOT_BYTES_UNMEASURED", 10**6), \
                unittest.mock.patch.object(scratch, "free_bytes", return_value=10**6 + 10**6 // 2), \
                unittest.mock.patch.object(scratch, "disk_reserve_bytes", return_value=0):
            self.assertIsNone(self.lease(("root-0", "root-1")))
        self.assertFalse((self.scratch / "root-1").exists())

    def test_a_root_evicted_before_its_lock_is_taken_goes_through_admission(self):
        self.checkout()
        self.lease(("root-0",))
        scratch.release_holders()
        real_open = os.open

        def evict_then_open(path, *args, **kwargs):
            if str(path) == str(scratch.lock_path(self.scratch / "root-0")) and (self.scratch / "root-0").is_dir():
                scratch.drop(self.scratch / "root-0")  # prune on another slot, after the scan
            return real_open(path, *args, **kwargs)
        with unittest.mock.patch.object(scratch.os, "open", evict_then_open), \
                unittest.mock.patch.object(scratch, "free_bytes", return_value=10), \
                unittest.mock.patch.object(scratch, "disk_reserve_bytes", return_value=10):
            self.assertIsNone(self.lease(("root-0",)))  # no room: not remade without admission
        self.assertFalse((self.scratch / "root-0").exists())

    def test_a_directory_replaced_by_a_link(self):
        self.checkout()
        source = self.lease()
        scratch.release_holders()
        self.replace_in_checkout("Packages/macOS/B/Sources", lambda path: os.symlink("../../Shared/A", path))
        self.lease()
        self.assertEqual(os.readlink(source / "Packages/macOS/B/Sources"), "../../Shared/A")
        self.assertTrue((source / "Packages/Shared/A/Package.swift").is_file())

    def test_a_root_another_job_holds_is_never_shared_and_a_second_root_is_made(self):
        self.checkout()
        first = self.lease()
        second = self.lease()
        self.assertEqual(first.parent.name, "root-0")
        self.assertEqual(second.parent.name, "root-1")
        self.assertIsNone(self.lease())  # both held: the caller links its own workspace
        scratch.release_holders()
        self.assertEqual(self.lease().parent.name, "root-0")  # the lowest free root, the warmest

    def test_a_kept_build_beats_an_empty_lower_root_unless_busy(self):
        self.checkout()
        empty = self.lease()
        built = self.lease()
        plan = built / "Packages/macOS/B/.build/arm64-apple-macosx/debug/description.json"
        plan.parent.mkdir(parents=True)
        plan.write_text("{}")
        scratch.release_holders()
        verdict = {}
        self.assertEqual(self.lease(verdict=verdict), built)
        self.assertEqual(verdict["state"], "warm")
        self.assertEqual(self.lease(), empty)  # the warm root is held now
        self.assertIsNone(self.lease())

    def test_two_jobs_that_both_find_no_root_make_two(self):
        # Both saw an empty scratch: the one that loses root 0's lock goes on to root 1.
        self.checkout()
        self.scratch.mkdir()
        with open(scratch.lock_path(self.scratch / "root-0"), "a") as handle:
            fcntl.flock(handle, fcntl.LOCK_EX)  # another job is making root 0 right now
            self.assertEqual(self.lease(("root-0", "root-1", "root-2")).parent.name, "root-1")

    def test_a_job_that_takes_root_0_after_the_scan_sends_the_other_to_root_1(self):
        # The production numbering, not test fingerprints: both jobs scanned an empty scratch (no
        # directory, no lock file), then the other job locked root 0 before this one tried it.
        self.checkout()
        parts = ("x", "s", "b")
        self.scratch.mkdir()
        other = []

        def parts_then_the_other_job_locks_root_0(workspace):
            handle = open(scratch.lock_path(self.scratch / scratch.shared_fingerprint(parts, 0)), "a")
            fcntl.flock(handle, fcntl.LOCK_EX)
            other.append(handle)
            return parts

        with unittest.mock.patch.object(scratch, "toolchain_parts", side_effect=parts_then_the_other_job_locks_root_0):
            source = scratch.lease(self.workspace, self.store, RUNNER)
        other[0].close()
        self.assertEqual(source, self.scratch / scratch.shared_fingerprint(parts, 1) / scratch.SHARED_SOURCE)

    def test_a_lock_error_that_is_not_contention_is_raised_not_skipped(self):
        self.checkout()
        with unittest.mock.patch.object(scratch.fcntl, "flock", side_effect=OSError(37, "No locks available")):
            with self.assertRaises(OSError):
                self.lease()

    def test_a_root_above_a_pruned_one_is_still_found_and_reused(self):
        self.checkout()
        self.lease(("root-0", "root-1", "root-2"))
        self.lease(("root-0", "root-1", "root-2"))
        third = self.lease(("root-0", "root-1", "root-2"))
        self.assertEqual(third.parent.name, "root-2")
        self.built("root-2")
        scratch.release_holders()
        for name in ("root-0", "root-1"):
            scratch.drop(self.scratch / name)
        with unittest.mock.patch.object(scratch, "free_bytes", return_value=10), \
                unittest.mock.patch.object(scratch, "disk_reserve_bytes", return_value=10):
            verdict = {}
            self.assertEqual(self.lease(("root-0", "root-1", "root-2"), verdict=verdict), third)
        self.assertEqual(verdict["state"], "warm")

    def test_the_scan_covers_every_root_a_lock_file_names(self):
        self.checkout()
        parts = ("x", "s", "b")
        with unittest.mock.patch.object(scratch, "toolchain_parts", return_value=parts):
            self.scratch.mkdir()
            for k in range(3):
                scratch.lock_path(self.scratch / scratch.shared_fingerprint(parts, k)).touch()
            high = self.scratch / scratch.shared_fingerprint(parts, 2)
            (high / "Packages__macOS__B/arm64-apple-macosx/debug").mkdir(parents=True)
            (high / "Packages__macOS__B/arm64-apple-macosx/debug/description.json").write_text("{}")
            with unittest.mock.patch.object(scratch, "free_bytes", return_value=0):
                self.assertEqual(scratch.lease(self.workspace, self.store, RUNNER), high / scratch.SHARED_SOURCE)

    def test_new_root_pruning_counts_the_jobs_growth_once(self):
        self.checkout()
        gib = 1024**3
        self.built("other-toolchain")
        with unittest.mock.patch.object(scratch, "tree_stats", return_value=(26 * gib, 0.0)), \
                unittest.mock.patch.object(scratch, "disk_reserve_bytes", return_value=50 * gib), \
                unittest.mock.patch.object(scratch, "job_growth_bytes", return_value=20 * gib):
            # Floor 30 plus max(20 growth, 26 root) leaves the old plan intact.
            with unittest.mock.patch.object(scratch, "free_bytes", return_value=56 * gib):
                self.assertEqual(self.lease().parent.name, "root-0")
            self.assertTrue(scratch.kept_build(self.scratch / "other-toolchain"))
            self.built("root-0")  # still held, so the next job needs another root
            with unittest.mock.patch.object(scratch, "free_bytes", return_value=55 * gib):
                self.assertEqual(self.lease().parent.name, "root-1")
            self.assertFalse((self.scratch / "other-toolchain").exists())

    def test_a_kept_root_starts_warm(self):
        self.checkout()
        self.lease()
        self.built("root-0")
        scratch.release_holders()
        verdict = {}
        self.lease(verdict=verdict)
        self.assertEqual((verdict["state"], verdict["reason"]), ("warm", "kept"))

    def test_a_new_root_needs_no_room_twice_for_the_growth_glaeda_reserved(self):
        # SHARED_ROOT_DOUBLE_RESERVE: floor 30 + growth 20 GiB, a measured 26 GiB root. The job's root is its
        # own build, inside the growth glaeda admitted it for: 36 GiB free makes it (floor + the 6 past the
        # growth), not 76 (floor + growth + root). 35 GiB still refuses.
        gib = 1024**3
        self.checkout()
        self.lease()
        self.built("root-0")
        with unittest.mock.patch.object(scratch, "tree_stats", return_value=(26 * gib, 0.0)), \
                unittest.mock.patch.object(scratch, "prune", return_value=[]), \
                unittest.mock.patch.object(scratch, "disk_reserve_bytes", return_value=50 * gib), \
                unittest.mock.patch.object(scratch, "job_growth_bytes", return_value=20 * gib):
            with unittest.mock.patch.object(scratch, "free_bytes", return_value=35 * gib):
                self.assertIsNone(self.lease())
            self.assertFalse((self.scratch / "root-1").exists())
            with unittest.mock.patch.object(scratch, "free_bytes", return_value=36 * gib):
                self.assertEqual(self.lease().parent.name, "root-1")

    def test_a_mirrored_file_is_a_clone_newer_than_any_build_with_the_checkouts_mode(self):
        self.checkout()
        origin = self.workspace / "Packages/Shared/A/Package.swift"
        os.chmod(origin, 0o640)
        os.utime(origin, (1, 1))
        target = Path(self.tmp.name) / "target"
        target.write_text("old")
        cloned = scratch.clone_into(origin, target, 0o600)
        if sys.platform == "darwin":
            self.assertTrue(cloned)  # macOS tmp is APFS
        if cloned:
            self.assertEqual(target.read_text(), origin.read_text())
            self.assertEqual(scratch.stat.S_IMODE(target.stat().st_mode), 0o600)
            self.assertGreater(target.stat().st_mtime, 1000)
        self.assertEqual([p.name for p in target.parent.iterdir() if p.name.endswith(".mirror")], [])
        scratch.copy_into(origin, target, 0o644)
        self.assertEqual(target.read_text(), origin.read_text())

    def test_no_new_root_without_room_above_the_reserve(self):
        self.checkout()
        self.lease()
        self.built("root-0")
        with unittest.mock.patch.object(scratch, "free_bytes", return_value=10), \
                unittest.mock.patch.object(scratch, "disk_reserve_bytes", return_value=10):
            self.assertIsNone(self.lease())
        self.assertFalse((self.scratch / "root-1").exists())

    def test_a_leased_root_is_held_against_prune_and_glaeda_disk(self):
        self.checkout()
        self.lease()
        self.assertEqual(scratch.evict(self.store), [])
        with open(scratch.lock_path(self.scratch / "root-0"), "a") as handle:
            with self.assertRaises(OSError):
                fcntl.flock(handle, fcntl.LOCK_SH | fcntl.LOCK_NB)  # exclusive: not even a link shares it
        scratch.release_holders()
        self.assertEqual(scratch.evict(self.store), [str(self.scratch / "root-0")])

    def test_the_cap_is_the_free_space_above_the_reserve(self):
        make_entry(self.scratch, "old", 100, 1)
        make_entry(self.scratch, "new", 100, 5)
        with unittest.mock.patch.object(scratch, "free_bytes", return_value=1000), \
                unittest.mock.patch.object(scratch, "disk_reserve_bytes", return_value=1050):
            scratch.prune(self.scratch)  # 50 bytes short: the older one goes
        self.assertEqual([path.name for path in scratch.entries(self.scratch)], ["new"])
        with unittest.mock.patch.object(scratch, "free_bytes", return_value=10**12):
            make_entry(self.scratch, "again", 100, 1)
            scratch.prune(self.scratch)
        self.assertEqual(len(scratch.entries(self.scratch)), 2)

    def test_the_reserve_is_glaedas_floor_plus_one_jobs_growth_from_the_host_manifest(self):
        self.reserve.stop()
        try:
            manifest = Path(self.tmp.name) / "mini-fleet.json"
            manifest.write_text(json.dumps({"defaults": {"disk": {"min_free_gib": 30, "job_growth_gib": 20,
                                                                   "cleanup_start_gib": 120}},
                                            "hosts": {"m": {"overrides": {"disk": {"min_free_gib": 40}}}}}))
            self.assertEqual(scratch.disk_reserve_bytes((manifest,)), 60 * 1024**3)
            self.assertEqual(scratch.disk_reserve_bytes((Path(self.tmp.name) / "missing.json",)), 50 * 1024**3)
        finally:
            self.reserve.start()

    def test_the_fast_tier_builds_in_the_leased_root(self):
        text = inline_steps(NEXT_WORKFLOW.read_text())
        job = text[text.index("\n  fast-tier:\n"):text.index("\n  fast-tier-cargo:\n")]
        self.assertIn("owned_spm_scratch.py lease", job)
        self.assertNotIn("owned_spm_scratch.py link", job)
        self.assertIn('--root "${{ steps.spm-root.outputs.root || github.workspace }}"', job)
        self.assertLess(job.index("owned_spm_scratch.py lease"), job.index("scripts/cmux-next/fast-tier.py"))

    def test_the_workflow_links_before_the_package_tests(self):
        text = WORKFLOW.read_text()
        self.assertLess(text.index("owned_spm_scratch.py link"), text.index("run: ./scripts/ci/package-test-lane.sh run"))


GIB = 1024**3

# What provisioning writes in the seed root's parent (owned_spm_scratch.SEED_MARKER).
SEED_MARKER = ".cmux-seed-root"


class SeedRoot(unittest.TestCase):
    """The fast tier's base-seed root on an owned mini (owned_spm_scratch.seed_lease): the Blacksmith seed's
    workspace path, where the R2 seed the fast tier restores was built, so the seed is warm here too."""

    # Scratch's fixture without its tests: a subclass would run every Scratch test a second time.
    checkout = Scratch.checkout

    def setUp(self):
        Scratch.setUp(self)
        self.checkout()
        self.seed = Path(self.tmp.name) / "runner/_work/cmux/cmux"
        self.seed.parent.mkdir(parents=True)  # provisioned: the mini's cmux user owns the parent
        (self.seed.parent / SEED_MARKER).touch()  # and marks it the seed root's
        self.free = unittest.mock.patch.object(scratch, "free_bytes", return_value=40 * GIB)
        self.free.start()
        self.limits = unittest.mock.patch.object(scratch, "disk_limits_gib", return_value=(30.0, 20.0))
        self.limits.start()

    def tearDown(self):
        self.limits.stop()
        self.free.stop()
        scratch.release_holders()
        Scratch.tearDown(self)

    def seed_lease(self, verdict=None):
        return scratch.seed_lease(self.workspace, self.seed, RUNNER, verdict=verdict)

    def test_a_light_mini_with_32_to_48_gib_free_qualifies(self):
        # The lease's reserve (floor 30 + growth 20 + a 16.8 GiB root, ~67 GiB) never admits a root there.
        for free in (32, 40, 48):
            with self.subTest(free=free), unittest.mock.patch.object(scratch, "free_bytes", return_value=free * GIB):
                self.assertEqual(self.seed_lease(), self.seed)
                scratch.release_holders()

    def test_under_glaedas_floor_it_does_not_qualify(self):
        with unittest.mock.patch.object(scratch, "free_bytes", return_value=25 * GIB):
            self.assertIsNone(self.seed_lease())

    def test_a_seed_bigger_than_one_jobs_growth_needs_the_difference_above_the_floor(self):
        self.assertTrue(scratch.seed_fits(free=31 * GIB, kept=0, floor_gib=30, growth_gib=20, footprint=16 * GIB))
        self.assertFalse(scratch.seed_fits(free=32 * GIB, kept=0, floor_gib=30, growth_gib=20, footprint=25 * GIB))
        self.assertTrue(scratch.seed_fits(free=36 * GIB, kept=0, floor_gib=30, growth_gib=20, footprint=25 * GIB))
        # The last seed job's kept build is replaced, so its bytes count as room.
        self.assertTrue(scratch.seed_fits(free=20 * GIB, kept=15 * GIB, floor_gib=30, growth_gib=20,
                                          footprint=16 * GIB))

    def test_one_job_at_a_time_holds_the_seed_root(self):
        self.assertEqual(self.seed_lease(), self.seed)
        self.assertIsNone(self.seed_lease())  # the second job takes the shared roots instead
        scratch.release_holders()
        self.assertEqual(self.seed_lease(), self.seed)

    def test_the_seed_job_builds_in_a_provisioned_root_not_beside_its_checkout(self):
        # 2026-11-30: the seed jobs moved to owned Macs, whose checkout is under the runner's own _work, and the
        # seed job's mirror refused every pool ("not beside"). seed-build holds the root as the fast tier does.
        env = {"CMUX_FAST_TIER_SEED_WORKSPACE": str(self.seed), "RUNNER_NAME": RUNNER}
        self.assertEqual(scratch.seed_build(self.workspace, self.seed, env, store=self.store), self.seed)
        self.assertEqual((self.seed / "Packages/macOS/B/Sources/b.swift").read_text(), "let b = 1\n")
        # Held: a fast-tier job (or a second seed job) on this mini takes no root, and the seed job seeds nothing.
        self.assertIsNone(scratch.seed_build(self.workspace, self.seed, env, store=self.store))

    def test_the_seed_job_seeds_nothing_in_an_unknown_or_unprovisioned_root(self):
        env = {"CMUX_FAST_TIER_SEED_WORKSPACE": str(self.seed), "RUNNER_NAME": RUNNER}
        other = Path(self.tmp.name) / "runner/_work/elsewhere/cmux"
        self.assertIsNone(scratch.seed_build(self.workspace, other, env, store=self.store))
        (self.seed.parent / SEED_MARKER).unlink()
        self.assertIsNone(scratch.seed_build(self.workspace, self.seed, env, store=self.store))

    def test_the_seed_workflow_takes_the_root_and_gates_its_build_on_it(self):
        text = (ROOT / ".github/workflows/cmux-next-fast-tier-seed.yml").read_text()
        self.assertIn('owned_spm_scratch.py seed-build "$POOL_WORKSPACE"', text)
        self.assertNotIn("exit 1\n          fi\n          rm -rf \"$POOL_WORKSPACE\"", text)
        for step in ("Compute fast-tier cache keys", "Record the build's input times", "Run the fast tier",
                     "Check that every build passed"):
            block = text.split(f"- name: {step}\n", 1)[1].split("- name:", 1)[0]
            self.assertIn("steps.root.outputs.root != ''", block, step)

    PREFIX = "cmux-next-fast-v3-swift-macOS-ARM64-aaaa-bbbb-cccc-"

    def build_seed_root(self):
        """A seed root a seeded job built in: both seed builds hold a planned build."""
        if not (self.workspace / "Packages/macOS/CmuxNext/Package.swift").exists():
            for build in scratch.SEED_BUILDS:
                package = self.workspace / Path(build).parent
                package.mkdir(parents=True, exist_ok=True)
                (package / "Package.swift").write_text("// swift-tools-version:6.0\n")
            git(self.workspace, "add", "-A")
            git(self.workspace, "commit", "-qm", "seed packages")
            scratch.mirror(self.workspace, self.seed)
        for build in scratch.SEED_BUILDS:
            planned = self.seed / build / "arm64-apple-macosx/debug"
            planned.mkdir(parents=True, exist_ok=True)
            (planned / "description.json").write_text("{}")

    def lease_and_take(self, prefix=PREFIX, now=None, environ=None):
        self.assertEqual(self.seed_lease(), self.seed)
        try:
            return scratch.take_kept_seed(self.seed, prefix, now=now, environ=environ or {})
        finally:
            scratch.release_holders()

    def test_a_kept_seed_of_the_same_prefix_skips_the_restore(self):
        self.assertEqual(self.seed_lease(), self.seed)
        self.build_seed_root()
        scratch.write_seed_marker(self.seed, self.PREFIX + "c0ffee", at=1000.0)
        scratch.release_holders()
        self.assertEqual(self.lease_and_take(now=1000.0 + 60), self.PREFIX + "c0ffee")
        # Put back with the seed's own time: the age bound counts from the restore, not from the last reuse.
        self.assertEqual(json.loads(scratch.seed_marker(self.seed).read_text())["at"], 1000.0)
        self.assertEqual(self.lease_and_take(now=1000.0 + 120), self.PREFIX + "c0ffee")

    def test_another_prefix_restores_and_drops_the_marker(self):
        self.assertEqual(self.seed_lease(), self.seed)
        self.build_seed_root()
        scratch.write_seed_marker(self.seed, self.PREFIX + "c0ffee", at=1000.0)
        scratch.release_holders()
        # Changed manifests (another prefix): this job builds on other inputs, so no later job trusts the marker.
        self.assertIsNone(self.lease_and_take(prefix="cmux-next-fast-v3-swift-macOS-ARM64-aaaa-dddd-cccc-",
                                              now=1060.0))
        self.assertIsNone(self.lease_and_take(now=1060.0))
        self.assertFalse(scratch.seed_marker(self.seed).exists())

    def test_an_old_kept_seed_restores(self):
        self.assertEqual(self.seed_lease(), self.seed)
        self.build_seed_root()
        scratch.write_seed_marker(self.seed, self.PREFIX + "c0ffee", at=1000.0)
        scratch.release_holders()
        self.assertIsNone(self.lease_and_take(now=1000.0 + 121 * 60))

    def test_the_keep_window_is_a_setting_and_zero_turns_it_off(self):
        for minutes, kept in (("0", False), ("300", True)):
            with self.subTest(minutes=minutes):
                self.assertEqual(self.seed_lease(), self.seed)
                self.build_seed_root()
                scratch.write_seed_marker(self.seed, self.PREFIX + "c0ffee", at=1000.0)
                scratch.release_holders()
                taken = self.lease_and_take(now=1000.0 + 200 * 60,
                                            environ={"CMUX_FAST_TIER_SEED_KEEP_MINUTES": minutes})
                self.assertEqual(taken is not None, kept)

    def test_a_job_that_never_judges_the_marker_leaves_none(self):
        # A job whose key step failed builds with unknown inputs: the next job restores the seed.
        self.assertEqual(self.seed_lease(), self.seed)
        self.build_seed_root()
        scratch.write_seed_marker(self.seed, self.PREFIX + "c0ffee", at=1000.0)
        scratch.release_holders()
        self.assertEqual(self.seed_lease(), self.seed)
        scratch.release_holders()
        self.assertIsNone(self.lease_and_take(now=1060.0))

    def test_a_missing_build_restores(self):
        self.assertEqual(self.seed_lease(), self.seed)
        self.build_seed_root()
        scratch.write_seed_marker(self.seed, self.PREFIX + "c0ffee", at=1000.0)
        (self.seed / scratch.SEED_BUILDS[1] / "arm64-apple-macosx/debug/description.json").unlink()
        scratch.release_holders()
        self.assertIsNone(self.lease_and_take(now=1060.0))

    def test_seed_lease_reports_the_bytes_the_root_kept(self):
        self.assertEqual(self.seed_lease(), self.seed)
        self.build_seed_root()
        scratch.release_holders()
        verdict = {}
        self.assertEqual(self.seed_lease(verdict), self.seed)
        self.assertGreater(verdict["bytes"], 0)

    def test_an_unprovisioned_mini_falls_back(self):
        (self.seed.parent / SEED_MARKER).unlink()
        self.seed.parent.rmdir()
        self.assertIsNone(self.seed_lease())

    def test_a_runner_workspace_at_that_path_is_never_taken(self):
        # The nightly-next builder runs its jobs in /Users/runner/_work/cmux/cmux too: without the marker that
        # provisioning writes, the directory is a runner's checkout, and a fast-tier job must not mirror over it.
        (self.seed.parent / SEED_MARKER).unlink()
        (self.seed / "nightly").mkdir(parents=True)
        self.assertIsNone(self.seed_lease())
        self.assertEqual(sorted(p.name for p in self.seed.iterdir()), ["nightly"])
        self.assertFalse((self.seed.parent / scratch.SEED_LOCK).exists())

    def test_a_kept_build_loses_the_last_jobs_resource_bundles(self):
        # The last job on the seed root may have built another branch, and a package the seed does not restore keeps
        # its .build: its String Catalog bundles must not reach this job (cmux#26961, as link and lease do).
        config = self.seed / "Packages/macOS/B/.build/arm64-apple-macosx/debug"
        (config / "Other.bundle").mkdir(parents=True)
        (config / "description.json").write_text("{}")
        self.assertEqual(self.seed_lease(), self.seed)
        self.assertFalse((config / "Other.bundle").exists())
        self.assertTrue((config / "description.json").is_file())

    def scratch_of(self, **gib_by_age):
        """Scratch directories NAME=GiB, oldest first; free space grows by what is dropped, from 25 GiB."""
        self.scratch.mkdir(parents=True, exist_ok=True)
        sizes = {}
        for age, (name, gib) in enumerate(gib_by_age.items(), start=1):
            make_entry(self.scratch, name, 1, age)
            sizes[name] = gib * GIB
        base = 25 * GIB
        def free(_path):
            present = {entry.name for entry in scratch.entries(self.scratch)}
            return base + sum(size for name, size in sizes.items() if name not in present)
        def stats(entry):
            return sizes[entry.name], scratch.mtime(scratch.lock_path(entry)) or 0.0
        return (unittest.mock.patch.object(scratch, "free_bytes", side_effect=free),
                unittest.mock.patch.object(scratch, "tree_stats", side_effect=stats))

    def names(self):
        return sorted(entry.name for entry in scratch.entries(self.scratch))

    def test_short_of_room_it_drops_the_least_recently_used_scratch_until_the_seed_fits_and_no_more(self):
        # 25 GiB free under glaeda's 30 GiB floor: 5 GiB short, so the oldest 10 GiB directory goes, and only it.
        free, stats = self.scratch_of(old=10, mid=10, new=10)
        with free, stats:
            self.assertEqual(scratch.seed_lease(self.workspace, self.seed, RUNNER, store=self.store), self.seed)
        self.assertEqual(self.names(), ["mid", "new"])

    def test_a_scratch_directory_a_job_holds_is_never_dropped(self):
        free, stats = self.scratch_of(old=10, mid=10, new=10)
        with free, stats, open(scratch.lock_path(self.scratch / "old"), "a") as handle:
            fcntl.flock(handle, fcntl.LOCK_SH)
            self.assertEqual(scratch.seed_lease(self.workspace, self.seed, RUNNER, store=self.store), self.seed)
        self.assertEqual(self.names(), ["new", "old"])

    def test_with_room_nothing_is_dropped(self):
        self.scratch.mkdir(parents=True)
        make_entry(self.scratch, "old", 1, 1)
        self.assertEqual(scratch.seed_lease(self.workspace, self.seed, RUNNER, store=self.store), self.seed)
        self.assertEqual(self.names(), ["old"])

    def test_scratch_too_small_to_make_room_is_kept_warm(self):
        free, stats = self.scratch_of(old=2, new=2)
        with free, stats:
            self.assertIsNone(scratch.seed_lease(self.workspace, self.seed, RUNNER, store=self.store))
        self.assertEqual(self.names(), ["new", "old"])

    def test_the_off_switch_leaves_the_scratch_alone(self):
        free, stats = self.scratch_of(old=10, new=10)
        with free, stats, unittest.mock.patch.dict(os.environ, {scratch.SEED_EVICT_SETTING: "0"}):
            self.assertIsNone(scratch.seed_lease(self.workspace, self.seed, RUNNER, store=self.store))
        self.assertEqual(self.names(), ["new", "old"])

    def test_the_workflow_names_the_off_switch_on_every_seed_lease(self):
        text = inline_steps(NEXT_WORKFLOW.read_text())
        self.assertEqual(text.count("CMUX_FAST_TIER_OWNED_SEED:"), text.count("CMUX_SPM_SCRATCH_SEED_EVICT: ${{ vars.CI_SPM_SCRATCH_SEED_EVICT || '1' }}"))

    def test_the_jobs_own_workspace_is_never_the_seed_root(self):
        self.assertIsNone(scratch.seed_lease(self.seed, self.seed, RUNNER))

    def test_only_owned_runners(self):
        self.assertIsNone(scratch.seed_lease(self.workspace, self.seed, "blacksmith-6vcpu-macos-26-x"))

    def test_the_root_mirrors_the_checkout_and_keeps_real_build_directories(self):
        (self.seed / "Packages/macOS/B/.build").mkdir(parents=True)  # the last seed job's build
        verdict = {}
        self.assertEqual(self.seed_lease(verdict=verdict), self.seed)
        self.assertEqual((self.seed / "Packages/macOS/B/Sources/b.swift").read_text(), "let b = 1\n")
        self.assertTrue((self.seed / ".git/HEAD").is_file())
        build = self.seed / "Packages/macOS/B/.build"
        self.assertTrue(build.is_dir() and not build.is_symlink())  # the seed restores a real one here
        self.assertEqual((verdict["state"], verdict["reason"]), ("cold", "seed root"))

    def test_the_command_takes_the_seed_root_only_when_the_setting_is_on(self):
        temp = Path(self.tmp.name) / "runner-temp"
        temp.mkdir()
        output = temp / "output"
        code = ("import sys; sys.path.insert(0, sys.argv[1]); import owned_spm_scratch as s; "
                "s.free_bytes = lambda p: 40 * 1024**3; s.disk_limits_gib = lambda *a: (30.0, 20.0); "
                "s.ROOT_BYTES_UNMEASURED = 1024; s.disk_reserve_bytes = lambda *a: 0; "
                "s.toolchain_parts = lambda w: ('x', 'y', 'z'); "
                "code = s.main(['x', 'lease', sys.argv[2], sys.argv[3]]); "
                "[(h.kill(), h.wait()) for h in s.HOLDERS]; sys.exit(code)")
        for setting, seeded in (("", False), ("1", True)):
            output.write_text("")
            env = {**os.environ, "RUNNER_TEMP": str(temp), "RUNNER_NAME": RUNNER, "GITHUB_OUTPUT": str(output),
                   "CMUX_FAST_TIER_OWNED_SEED": setting, "CMUX_FAST_TIER_SEED_WORKSPACE": str(self.seed),
                   "PATH": os.environ.get("PATH", "")}
            result = subprocess.run([sys.executable, "-c", code, str(ROOT / "scripts/ci"), str(self.workspace),
                                     str(self.store)], env=env, capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 0, result.stderr)
            lines = dict(line.split("=", 1) for line in output.read_text().splitlines() if "=" in line)
            with self.subTest(setting=setting):
                if seeded:
                    self.assertEqual((lines.get("root"), lines.get("seed")), (str(self.seed), "1"))
                else:
                    self.assertNotEqual(lines.get("root"), str(self.seed))
                    self.assertNotIn("seed", lines)

    def second_root(self):
        second = Path(self.tmp.name) / "runner/_work/cmux-2/cmux"
        second.parent.mkdir(parents=True)
        (second.parent / SEED_MARKER).touch()
        return second

    def test_a_job_that_finds_the_seed_root_held_takes_the_second_on_a_mini_with_the_disk(self):
        second = self.second_root()
        roots = [(self.seed, scratch.seed_fits), (second, scratch.second_seed_fits)]
        with unittest.mock.patch.object(scratch, "seed_roots", return_value=roots), \
                unittest.mock.patch.object(scratch, "free_bytes", return_value=70 * GIB):
            taken = [next(r for root, fits in roots
                          if (r := scratch.seed_lease(self.workspace, root, RUNNER, fits=fits)) is not None)
                     for _ in range(2)]
        self.assertEqual(taken, [self.seed, second])
        self.assertTrue((second / "Packages/macOS/B/Sources/b.swift").is_file())

    def test_the_second_root_needs_room_to_stay_beside_the_first(self):
        # Its build is kept after the job, so it needs the floor, the next job's growth and itself.
        self.assertFalse(scratch.second_seed_fits(free=48 * GIB, kept=0, floor_gib=30, growth_gib=20,
                                                  footprint=16 * GIB))
        self.assertTrue(scratch.second_seed_fits(free=66 * GIB, kept=0, floor_gib=30, growth_gib=20,
                                                 footprint=16 * GIB))
        self.assertTrue(scratch.second_seed_fits(free=50 * GIB, kept=16 * GIB, floor_gib=30, growth_gib=20,
                                                 footprint=16 * GIB))
        second = self.second_root()
        self.assertIsNone(scratch.seed_lease(self.workspace, second, RUNNER, fits=scratch.second_seed_fits))

    def test_the_second_root_is_tried_after_the_first_and_turns_off(self):
        self.assertEqual([root for root, _ in scratch.seed_roots({})],
                         [scratch.SEED_WORKSPACE, scratch.SECOND_SEED_WORKSPACE, scratch.THIRD_SEED_WORKSPACE])
        self.assertEqual([root for root, _ in scratch.seed_roots({"CMUX_FAST_TIER_SECOND_SEED_ROOT": "0"})],
                         [scratch.SEED_WORKSPACE, scratch.THIRD_SEED_WORKSPACE])
        self.assertEqual([root for root, _ in scratch.seed_roots({"CMUX_FAST_TIER_SECOND_SEED_ROOT": "0",
                                                                  "CMUX_FAST_TIER_THIRD_SEED_ROOT": "0"})],
                         [scratch.SEED_WORKSPACE])
        self.assertEqual(scratch.SECOND_SEED_WORKSPACE.parent.parent, scratch.SEED_WORKSPACE.parent.parent)
        self.assertEqual(scratch.THIRD_SEED_WORKSPACE.parent.parent, scratch.SEED_WORKSPACE.parent.parent)
        self.assertIs(dict(scratch.seed_roots({}))[scratch.THIRD_SEED_WORKSPACE], scratch.second_seed_fits)

    def test_an_unmarked_third_root_is_never_taken(self):
        """A mini takes the third root only where provisioning marked its parent (hq mini-fleet.json seedRoots)."""
        third = Path(self.tmp.name) / "runner/_work/cmux-3/cmux"
        third.parent.mkdir(parents=True)
        self.assertIsNone(scratch.seed_lease(self.workspace, third, RUNNER, fits=scratch.second_seed_fits))

    def test_the_seed_workflow_builds_a_seed_at_the_second_root_behind_the_variable(self):
        text = (ROOT / ".github/workflows/cmux-next-fast-tier-seed.yml").read_text()
        self.assertIn(f'"workspace": "{scratch.SECOND_SEED_WORKSPACE}"', text)
        self.assertIn("SECOND_SEED_ROOT: ${{ vars.CI_FAST_TIER_SECOND_SEED_ROOT }}", text)
        self.assertIn('if p["pool"] != "blacksmith-root2"', text)
        self.assertIn(f'"workspace": "{scratch.THIRD_SEED_WORKSPACE}"', text)
        self.assertIn("THIRD_SEED_ROOT: ${{ vars.CI_FAST_TIER_THIRD_SEED_ROOT }}", text)
        self.assertIn('if p["pool"] != "blacksmith-root3"', text)
        self.assertIn("CMUX_FAST_CACHE_WORKSPACE: ${{ matrix.workspace }}", text)
        for name in ("Compute fast-tier cache keys", "Record the build's input times", "Run the fast tier",
                     "Check that every build passed"):
            block = text[text.index(f"- name: {name}\n"):]
            block = block[:block.index("\n      - name:", 10)]
            self.assertIn("working-directory: ${{ matrix.workspace }}", block, name)
        self.assertEqual(inline_steps(NEXT_WORKFLOW.read_text()).count(
            "CMUX_FAST_TIER_SECOND_SEED_ROOT: ${{ vars.CI_FAST_TIER_SECOND_SEED_ROOT }}  #"), 2)
        self.assertEqual(inline_steps(NEXT_WORKFLOW.read_text()).count(
            "CMUX_FAST_TIER_THIRD_SEED_ROOT: ${{ vars.CI_FAST_TIER_THIRD_SEED_ROOT }}  #"), 2)

    def test_a_restored_seed_is_reported_seeded(self):
        temp = Path(self.tmp.name) / "runner-temp"
        temp.mkdir()
        scratch.write_seeded({"RUNNER_TEMP": str(temp), "GITHUB_RUN_ID": "9"})
        payload = json.loads((temp / scratch.WARM_START_FILE).read_text())
        self.assertEqual((payload["state"], payload["reason"]), ("seeded", "base seed"))

    def test_the_workflow_restores_the_seed_on_an_owned_mini_behind_the_setting(self):
        text = inline_steps(NEXT_WORKFLOW.read_text())
        job = text[text.index("\n  fast-tier:\n"):text.index("\n  fast-tier-cargo:\n")]
        self.assertIn("CMUX_FAST_TIER_OWNED_SEED: ${{ (vars.CI_FAST_TIER_OWNED_SEED || '1') != '0' && '1' || '' }}", job)
        for step in ("Compute fast-tier cache keys", "Restore the CmuxNext build"):
            block = job[job.index(f"- name: {step}"):]
            block = block[:block.index("\n      - name:", 10)]
            self.assertIn("steps.spm-root.outputs.seed == '1'", block, step)
        self.assertIn("format('{0}/Packages/macOS/CmuxNext/.build', steps.spm-root.outputs.root || github.workspace)",
                      job)
        self.assertIn("owned_spm_scratch.py seeded", job)


    def test_generated_files_builds_and_checks_in_the_seed_root(self):
        """note-410: generated files takes the seed root like the fast tier, restores the seed there, and
        every step that reads the build or writes the checkout runs in that root, not the slot's workspace."""
        steps = yaml.safe_load(NEXT_WORKFLOW.read_text())["jobs"]["generated-files"]["steps"]

        def block(name):
            # The step as the workflow resolves it, one `key: value` line per field (env: and with: by their keys):
            # #72844 made several of this job's blocks YAML aliases of the fast tier's (`run:
            # *owned-spm-scratch-prefetch`, `with: *restore-the-cmuxnext-build-the-base-seed-with`) to keep the
            # workflow under its size budget, and a moved step's run is its script (step_run).
            step = next(step for step in steps if step.get("name") == name)
            lines = []
            for key, value in step.items():
                value = step_run(step) if key == "run" else value
                pairs = value.items() if isinstance(value, dict) else [(key, value)]
                lines += [f"{inner}: {each}" for inner, each in pairs]
            return "\n".join(lines)

        lease = block("Keep Swift package builds on this owned Mac")
        self.assertIn('owned_spm_scratch.py lease "$GITHUB_WORKSPACE"', lease)
        self.assertIn("CMUX_FAST_TIER_OWNED_SEED: ${{ (vars.CI_FAST_TIER_OWNED_SEED || '1') != '0' && '1' || '' }}", lease)
        self.assertIn("steps.spm-root.outputs.seed == '1'", block("Compute the fast-tier seed keys"))
        self.assertIn("format('{0}/Packages/macOS/CmuxNext/.build', steps.spm-root.outputs.root || github.workspace)",
                      block("Restore the CmuxNext build the base seeded"))
        self.assertIn("owned_spm_scratch.py seeded", block("Replay the seed's input times"))
        for name in ("Give this job its own bun", "Install the restored web bundles", "Build the web bundles",
                     "Build package and tests", "Check generated action catalog, surfaces and inventory",
                     "Check the settings exports", "Pack the exports for the base autofix",
                     "Pack the exports for the PR autofix", "Regenerate stale files"):
            self.assertIn("steps.spm-root.outputs.root || github.workspace", block(name).split("working-directory:", 1)[-1].split("\n", 1)[0], name)

    def test_pr_autofix_mac_exports_build_in_a_shared_root(self):
        """note-412: the PR autofix's Mac exports job takes a shared root (no seed) after Select Xcode, and
        bun, the web bundles and both regenerators run there, building plain only when a root was taken.
        The workspace's .git is still discarded at the end."""
        text = (ROOT / ".github/workflows/cmux-next-pr-autofix.yml").read_text()
        start = text.index("\n  action-exports:\n")
        job = text[start:text.index("\n  repair:\n", start)]

        def block(name):
            found = job[job.index(f"- name: {name}\n"):]
            end = found.find("\n      - ", 10)
            return found if end < 0 else found[:end]

        lease = block("Keep Swift package builds on this owned Mac")
        self.assertIn("id: spm-root", lease)
        self.assertTrue(
            "contains(runner.name, '-glaeda')" in lease or "runner.environment == 'self-hosted'" in lease,
            lease,
        )
        self.assertIn("continue-on-error: true", lease)
        self.assertIn('owned_spm_scratch.py lease "$GITHUB_WORKSPACE"', lease)
        self.assertNotIn("CMUX_FAST_TIER_OWNED_SEED", lease)
        self.assertLess(job.index("- name: Select Xcode\n"), job.index("- name: Keep Swift package builds"))
        for name in ("Give this job its own bun", "Install the restored web bundles", "Build the web bundles",
                     "Regenerate the action exports", "Regenerate the settings exports"):
            self.assertIn("${{ steps.spm-root.outputs.root || github.workspace }}",
                          block(name).split("working-directory:", 1)[-1].split("\n", 1)[0], name)
        self.assertIn('--from "$GITHUB_WORKSPACE/web-bundles-out"', block("Install the restored web bundles"))
        for name in ("Regenerate the action exports", "Regenerate the settings exports"):
            self.assertIn("CMUX_NEXT_JOB_BUILT: ${{ steps.spm-root.outputs.root && 'plain' || '' }}", block(name), name)
        self.assertIn('rm -rf "$GITHUB_WORKSPACE/.git"',
                      block("Discard the workspace repository (self-hosted reused workspace)"))

def _available_cpus():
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


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main(priority_classes=()):
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    prio = set(priority_classes)
    work.sort(key=lambda item: (0 if item[0] in prio else 1, item[0], item[1]))
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    elapsed = time.monotonic() - t0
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
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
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
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get("TEST_CI_OWNED_SPM_SCRATCH_SERIAL") != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main(('Scratch', 'SeedRoot')))
    unittest.main()
