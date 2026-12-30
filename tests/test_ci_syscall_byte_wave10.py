#!/usr/bin/env python3
"""Unit tests for Wave 10 syscall & byte-level optimizations across cmux/scripts/ci/ and tools/."""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "cmux" / "scripts" / "ci"))
sys.path.insert(0, str(ROOT / "tools"))

import cmux_next_screen_sharing_host as screen_host  # noqa: E402
import fresh_home_launch_smoke as launch_smoke  # noqa: E402
import kill_liveness_guard as klg  # noqa: E402
import owned_build_state  # noqa: E402
import swift_linux_targets  # noqa: E402
import swift_suite_names_precheck as precheck  # noqa: E402


class ScreenSharingHostStopTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux /proc test")
    def test_live_pgid_exists_tracks_session_group_without_ps(self):
        proc = subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(30)"],
            start_new_session=True,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            self.assertIs(screen_host._live_pgid_exists(proc.pid), True)
            with mock.patch("ci_process_tree.subprocess.Popen", side_effect=AssertionError("ps must not run on Linux")):
                screen_host.stop(proc)
            self.assertIs(screen_host._live_pgid_exists(proc.pid), False)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()

    def test_live_pgid_exists_defers_when_run_bounded_is_patched_or_off_linux(self):
        with mock.patch.object(screen_host.sys, "platform", "darwin"):
            self.assertIsNone(screen_host._live_pgid_exists(os.getpid()))
        with mock.patch.object(screen_host, "run_bounded", return_value=mock.Mock(returncode=1, stdout="")):
            self.assertIsNone(screen_host._live_pgid_exists(os.getpid()))
        with mock.patch.object(screen_host.subprocess, "run", return_value=mock.Mock(returncode=1, stdout="")):
            self.assertIsNone(screen_host._live_pgid_exists(os.getpid()))


class FreshHomeLaunchSmokeProcTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux /proc test")
    def test_user_processes_and_terminal_host_pids_zero_fork_on_linux(self):
        host = subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(30)", "__terminal-host", "--tag", "wave10"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        other = subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(30)", "--not-a-host"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            with tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                rec_dir = root / "h/Library/Application Support/cmux-next/tags/t1/tui/terminal-hosts-0"
                rec_dir.mkdir(parents=True)
                (rec_dir / "01.json").write_text(json.dumps({"host_pid": other.pid}))
                (rec_dir / "02.json").write_text(json.dumps({"host_pid": host.pid}))
                (rec_dir / "03.json").write_text(json.dumps({"host_pid": host.pid}))  # duplicate
                (rec_dir / "04.json").write_text(json.dumps({"host_pid": 99999999}))  # dead

                with mock.patch("ci_process_tree.subprocess.Popen", side_effect=AssertionError("ps must not run")):
                    procs = dict(launch_smoke.user_processes())
                    self.assertIn(host.pid, procs)
                    self.assertIn("__terminal-host", procs[host.pid])
                    self.assertNotIn(os.getpid(), procs)
                    self.assertEqual(launch_smoke.terminal_host_pids(root), [host.pid])
        finally:
            for p in (host, other):
                p.kill()
                p.wait()

    def test_terminal_host_pids_batches_single_ps_call_off_linux(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            rec_dir = root / "h/Library/Application Support/cmux-next/tags/t1/tui/terminal-hosts-0"
            rec_dir.mkdir(parents=True)
            (rec_dir / "a.json").write_text(json.dumps({"host_pid": 4001}))
            (rec_dir / "b.json").write_text(json.dumps({"host_pid": 4002}))
            (rec_dir / "c.json").write_text(json.dumps({"host_pid": 4003}))
            uid = os.getuid()
            fake_out = (
                f"4001 {uid} /bin/cmux-tui __terminal-host --id 1\n"
                f"4002 {uid} /bin/sleep 60\n"
                f"4003 {uid + 1} /bin/cmux-tui __terminal-host --id 3\n"
            )
            fake_res = mock.Mock(stdout=fake_out)
            with mock.patch.object(launch_smoke.sys, "platform", "darwin"), \
                    mock.patch.object(launch_smoke, "run_bounded", return_value=fake_res) as ran:
                self.assertEqual(launch_smoke.terminal_host_pids(root), [4001])
                self.assertEqual(ran.call_count, 1)
                self.assertEqual(ran.call_args[0][0], ["ps", "-ww", "-o", "pid=,uid=,args=", "-p", "4001,4002,4003"])


class SwiftSuiteNamesPrecheckTests(unittest.TestCase):
    def test_prunes_skip_dirs_and_matches_hidden_dot_swift_edge_case(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            pkg_a = repo / "Packages" / "Shared" / "PkgA"
            pkg_b = repo / "Packages" / "Shared" / "PkgB"
            (pkg_a / "Tests" / "PkgATests").mkdir(parents=True)
            (pkg_a / "Tests" / ".build" / "ignored").mkdir(parents=True)
            (pkg_b / "Tests" / "PkgBTests").mkdir(parents=True)
            (pkg_b / ".build" / "checkouts" / "Ghost").mkdir(parents=True)
            (pkg_a / "Package.swift").write_text("// manifest A\n")
            (pkg_b / "Package.swift").write_text("// manifest B\n")
            (pkg_b / ".build" / "checkouts" / "Ghost" / "Package.swift").write_text("// must skip\n")
            (pkg_a / "Tests" / "PkgATests" / "AlphaTests.swift").write_text("struct AlphaTests {}\n")
            (pkg_a / "Tests" / "PkgATests" / ".swift").write_text("struct DotSwiftIgnored {}\n")
            (pkg_a / "Tests" / ".build" / "ignored" / "BuildTests.swift").write_text("struct BuildTests {}\n")
            (pkg_b / "Tests" / "PkgBTests" / "BetaTests.swift").write_text("struct BetaTests {}\n")

            found_files = sorted(p.name for p in precheck.swift_files(pkg_a / "Tests"))
            self.assertEqual(found_files, ["AlphaTests.swift"])
            self.assertEqual(precheck.missing_names(pkg_a, ["PkgATests.AlphaTests"]), [])
            self.assertEqual(precheck.missing_names(pkg_a, ["DotSwiftIgnored", "BuildTests"]),
                             ["DotSwiftIgnored", "BuildTests"])
            self.assertEqual(precheck.owning_packages(pkg_a, "BetaTests"), ["Packages/Shared/PkgB"])


class SwiftLinuxTargetsTests(unittest.TestCase):
    def test_manifests_parse_and_scan_imports_exact(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pkg = root / "Packages" / "Shared" / "Demo"
            src = pkg / "Sources" / "DemoCore"
            src.mkdir(parents=True)
            (root / ".build" / "SkipPkg").mkdir(parents=True)
            (root / ".build" / "SkipPkg" / "Package.swift").write_text("// skipped\n")
            (root / ".hidden" / "SkipHidden").mkdir(parents=True)
            (root / ".hidden" / "SkipHidden" / "Package.swift").write_text("// skipped\n")
            manifest = pkg / "Package.swift"
            manifest.write_text(
                'let package = Package(\n'
                '  name: "Demo",\n'
                '  products: [.library(name: "DemoLib", targets: ["DemoCore"])],\n'
                '  targets: [\n'
                '    .target(name: "DemoCore", dependencies: [\n'
                '      "Other",\n'
                '      .target(name: "OnlyIOS", condition: .when(platforms: (.iOS))),\n'
                '    ]),\n'
                '  ]\n'
                ')\n'
            )
            (src / "File.swift").write_text(
                "import Foundation\n"
                "#if os(macOS)\n"
                "import AppKit\n"
                "#elseif os(Linux)\n"
                "  @preconcurrency public import Glibc\n"
                "#else\n"
                "import UIKit\n"
                "#endif\n"
                "let note = \"import FakeInString\"\n"
                "import Darwin\n"
            )
            with mock.patch.object(swift_linux_targets, "ROOT", root):
                found = swift_linux_targets.manifests()
                self.assertEqual(found, [manifest])
                targets, products, local = swift_linux_targets.parse_manifest(manifest)
                self.assertEqual(products, {"DemoLib": ["DemoCore"]})
                self.assertEqual(local, {})
                self.assertEqual(len(targets), 1)
                self.assertEqual(targets[0].deps, ["Other"])
                swift_linux_targets.scan_imports(targets[0])
                self.assertEqual(
                    targets[0].imports,
                    {
                        "Foundation": "Packages/Shared/Demo/Sources/DemoCore/File.swift",
                        "Glibc": "Packages/Shared/Demo/Sources/DemoCore/File.swift",
                        "Darwin": "Packages/Shared/Demo/Sources/DemoCore/File.swift",
                    },
                )


class OwnedBuildStateTreeBytesTests(unittest.TestCase):
    def test_tree_bytes_matches_regular_files_and_skips_symlinks(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            sub = root / "a" / "b"
            sub.mkdir(parents=True)
            (root / "f1.bin").write_bytes(b"x" * 123)
            (sub / "f2.bin").write_bytes(b"y" * 456)
            os.symlink(root / "f1.bin", root / "link_file")
            os.symlink(sub, root / "link_dir")
            os.symlink(root / "does-not-exist", root / "broken_link")
            self.assertEqual(owned_build_state.tree_bytes(root), 123 + 456)
            self.assertEqual(owned_build_state.tree_bytes(root / "missing"), 0)


class KillLivenessGuardProcTests(unittest.TestCase):
    def test_read_linux_scandir_exact_edges(self):
        with tempfile.TemporaryDirectory() as tmp:
            proc = Path(tmp)
            for pid, links in {
                10: ["pipe:[55]", "socket:[100]", "pipe:[bad]", "socket:[]", "/dev/null", "anon_inode:[eventfd]"],
                20: ["pipe:[55]", "socket:[101]"],
            }.items():
                fd = proc / str(pid) / "fd"
                fd.mkdir(parents=True)
                for idx, target in enumerate(links):
                    os.symlink(target, fd / str(idx))
            (proc / "self").mkdir()
            (proc / "99").mkdir()  # missing fd/ -> unreadable
            ss = (
                "Netid State  Recv-Q Send-Q Local Address:Port Peer Address:Port Process\n"
                "u_str ESTAB  0      0      * 100 * 101\n"
                "u_str ESTAB  0      0      * 101 * 100\n"
            )
            snap = klg.Snapshot.read_linux(proc, ss)
            self.assertEqual(snap.unreadable, {99})
            self.assertEqual(sorted(snap.ends[10]), sorted([("pipe", "p55", "p55", ""), ("unix", "s100", "s101", "")]))
            self.assertEqual(sorted(snap.ends[20]), sorted([("pipe", "p55", "p55", ""), ("unix", "s101", "s100", "")]))
            self.assertEqual(snap.holders, {"p55": {10, 20}, "s100": {10}, "s101": {20}})


class Wave149PrFastPathParallelTests(unittest.TestCase):
    def test_ios_fast_verdict_reuse_overlaps_inputs_digest_and_status_fetch(self):
        import threading
        import ios_fast_verdict as ifv

        barrier = threading.Barrier(2, timeout=3.0)
        digest_hex = "a1b2c3d4e5f6"
        head_oid = "f" * 40

        def fake_digest(result):
            barrier.wait()
            return digest_hex

        def fake_fetch_statuses(repo, sha, token):
            barrier.wait()
            return [{"context": ifv.STATUS_CONTEXT, "state": "success",
                     "description": f"Passed: [inputs {digest_hex}] ok"}]

        base_plan = {"run": True, "tests": ["DemoTests"], "build": False, "app": True, "proof": True, "why": ["x"]}
        with mock.patch.object(ifv, "inputs_digest", side_effect=fake_digest), \
                mock.patch.object(ifv, "head_sha", return_value=head_oid), \
                mock.patch.object(ifv, "_fetch_statuses", side_effect=fake_fetch_statuses):
            out = ifv.reuse(base_plan, env={"REPO": "manaflow-ai/cmux", "GH_TOKEN": "tok"})
        self.assertFalse(out["run"])
        self.assertTrue(out["reused"])
        self.assertEqual(out["inputs"], digest_hex)

    def test_same_head_compile_wait_overlaps_run_job_lists_and_job_polls(self):
        import io
        import threading
        import same_head_compile_wait as shcw

        list_barrier = threading.Barrier(2, timeout=3.0)
        poll_barrier = threading.Barrier(2, timeout=3.0)

        def fake_get(path):
            if "/actions/runs?" in path:
                return {"workflow_runs": [
                    {"id": 10, "event": "pull_request"},
                    {"id": 11, "event": "pull_request"},
                    {"id": 99, "event": "pull_request"},
                ]}
            if "/jobs?filter=latest" in path:
                list_barrier.wait()
                rid = int(path.split("/runs/")[1].split("/")[0])
                return {"jobs": [{"id": rid * 10, "name": f"gate / {shcw.JOB}", "status": "in_progress"}]}
            if "/actions/jobs/" in path:
                poll_barrier.wait()
                return {"status": "completed", "conclusion": "success"}
            raise AssertionError(path)

        found = shcw.in_flight("manaflow-ai/cmux", "a" * 40, 50, shcw.JOB, get=fake_get)
        self.assertEqual([j["id"] for j in found], [100, 110])
        with mock.patch("sys.stdout", io.StringIO()):
            self.assertEqual(shcw.wait("manaflow-ai/cmux", found, 300, 10, get=fake_get,
                                       sleep=lambda _s: None, clock=lambda: 0.0), "finished")

    def test_cmux_machine_channel_pr_head_earlier_head_keys_run_concurrently(self):
        import io
        import threading
        import cmux_machine_channel_pr_head as prh

        key_barrier = threading.Barrier(2, timeout=3.0)
        sha1, sha2 = "1" * 40, "2" * 40

        def fake_api(path):
            if "/runs?branch=" in path:
                return {"workflow_runs": [
                    {"id": 200, "head_sha": sha1},
                    {"id": 199, "head_sha": sha2},
                ]}
            if "/artifacts?" in path:
                return {"artifacts": [{"name": f"p-cmux-tui-{t}", "expired": False} for t in prh.TARGETS]}
            raise AssertionError(path)

        def fake_key(rev):
            key_barrier.wait()
            return "match-key" if rev == sha2 else "other-key"

        with mock.patch("sys.stderr", io.StringIO()):
            hit = prh.earlier_head_run(fake_api, "lane/x", "0" * 40, "match-key", "p-", fake_key)
        self.assertEqual(hit, 199)

    def test_cmux_machine_channel_latency_workflow_ids_pages_concurrently(self):
        import threading
        import cmux_machine_channel_latency as mcl

        page_barrier = threading.Barrier(2, timeout=3.0)
        pad = [{"id": i, "path": f".git" + f"hub/workflows/other-{i}.yml"} for i in range(100)]

        def fake_api(path):
            if "&page=1" in path:
                return {"total_count": 250, "workflows": pad}
            if "&page=2" in path:
                page_barrier.wait()
                return {"total_count": 250, "workflows": [
                    {"id": 1001, "path": ".git" + "hub/workflows/cmux-machine-channel.yml"},
                    *pad[1:],
                ]}
            if "&page=3" in path:
                page_barrier.wait()
                return {"total_count": 250, "workflows": [{"id": 1002, "path": ".git" + "hub/workflows/cmux-tui-artifacts.yml"}]}
            raise AssertionError(path)

        with mock.patch.object(mcl, "api", side_effect=fake_api):
            ids = mcl.workflow_ids()
        self.assertEqual(ids, {1001: "cmux-machine-channel.yml", 1002: "cmux-tui-artifacts.yml"})


if __name__ == "__main__":
    unittest.main(verbosity=2)
