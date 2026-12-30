#!/usr/bin/env python3
"""Unit tests for Wave 14 syscall and byte-level CI optimizations."""
from __future__ import annotations

import hashlib
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import affected_tests  # noqa: E402
import background_build  # noqa: E402
import build_result  # noqa: E402
import fast_tier_cargo_route  # noqa: E402
import nightly_release_product_reuse  # noqa: E402
import swift_linux_reach  # noqa: E402
import xcodebuild_noninteractive  # noqa: E402


class BackgroundBuildProcTests(unittest.TestCase):
    def test_group_has_live_members_self_and_mock_fallback(self):
        self.assertTrue(background_build.group_has_live_members(os.getpgrp()))
        # Ensure patched subprocess.run disables the /proc shortcut.
        with mock.patch.object(background_build.subprocess, "run") as m_run:
            self.assertIsNone(background_build._group_has_live_members_proc(os.getpgrp()))
            m_run.assert_not_called()


class BuildResultSinglePassTests(unittest.TestCase):
    def test_pack_check_unpack_single_pass_and_walk_symlink_guard(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "src"
            store = Path(tmp) / "store"
            dest = Path(tmp) / "dst"
            (root / "out" / "nested").mkdir(parents=True)
            bin_file = root / "out" / "nested" / "tool"
            payload = b"cmux-wave14-binary" * 1024
            bin_file.write_bytes(payload)
            bin_file.chmod(0o755)
            expected_sha = hashlib.sha256(payload).hexdigest()

            env = {
                "BUILD_RESULT_COMMIT": "a" * 40,
                "BUILD_RESULT_TREE_KEY": "t" * 40,
                "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                "GITHUB_RUN_ID": "123",
            }
            manifest = build_result.pack(store, "k" * 64, ["out"], root, env)
            self.assertEqual(manifest["files"]["out/nested/tool"]["sha256"], expected_sha)
            self.assertTrue(manifest["files"]["out/nested/tool"]["executable"])
            self.assertEqual(build_result._sha256(bin_file), expected_sha)

            hit, _, commit = build_result.unpack(store, "k" * 64, dest)
            self.assertTrue(hit)
            self.assertEqual(commit, "a" * 40)
            self.assertEqual((dest / "out" / "nested" / "tool").read_bytes(), payload)

            # Symlinks inside a walked directory are still refused with exact message.
            os.symlink(bin_file, root / "out" / "nested" / "badlink")
            with self.assertRaisesRegex(ValueError, "out/nested/badlink is a symlink"):
                build_result._walk(root, ["out"])


class AffectedTestsScandirTests(unittest.TestCase):
    def test_swift_packages_prunes_build_sources_tests_and_native_locks(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pkg = root / "Packages" / "DemoPkg"
            (pkg / "Tests" / "DemoTests").mkdir(parents=True)
            (pkg / "Sources" / "Demo").mkdir(parents=True)
            (pkg / ".build" / "checkouts" / "Dep").mkdir(parents=True)
            (pkg / "Package.swift").write_text("// swift-tools-version: 6.0\n")
            (pkg / ".build" / "checkouts" / "Dep" / "Package.swift").write_text("// ignored\n")
            (pkg / "Sources" / "Demo" / "Package.swift").write_text("// ignored\n")
            (pkg / "Tests" / "DemoTests" / "Package.swift").write_text("// ignored\n")

            (root / "Native" / "Ghostty" / "target" / "debug").mkdir(parents=True)
            (root / "Native" / "Ghostty" / "Cargo.lock").write_text("version = 3\n")
            (root / "Native" / "Ghostty" / "target" / "debug" / "Cargo.lock").write_text("ignored\n")

            self.assertEqual(affected_tests.swift_packages(root), ["Packages/DemoPkg"])
            self.assertEqual(affected_tests.swift_test_targets(root, "Packages/DemoPkg"), ["DemoTests"])
            self.assertEqual(affected_tests._native_cargo_locks(root), ["Native/Ghostty/Cargo.lock"])


class NightlyProductMembersAndSwiftLinuxReachTests(unittest.TestCase):
    def test_product_members_and_swift_linux_reach_scandir(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            products = root / "products"
            (products / "cmux.app" / "Contents" / "ignored.dSYM").mkdir(parents=True)
            (products / "cmux.app.dSYM" / "nested.dSYM").mkdir(parents=True)
            (products / "PackageFrameworks" / "A.framework.dSYM" / "inner.dSYM").mkdir(parents=True)
            (products / "z.dSYM").write_text("sym\n")
            self.assertEqual(
                nightly_release_product_reuse.product_members(products),
                ["cmux.app", "PackageFrameworks/A.framework.dSYM", "cmux.app.dSYM", "z.dSYM"],
            )

            pkg_a = root / "Packages" / "Alpha"
            pkg_b = root / "Packages" / "Beta"
            (pkg_a / ".build" / "Sub").mkdir(parents=True)
            pkg_b.mkdir(parents=True)
            (pkg_a / "Package.swift").write_text('.package(path: "../Beta")\n')
            (pkg_a / ".build" / "Sub" / "Package.swift").write_text("// pruned\n")
            (pkg_b / "Package.swift").write_text("// leaf\n")
            found = swift_linux_reach.packages(root)
            self.assertEqual(found, {"Packages/Alpha": {"Packages/Beta"}, "Packages/Beta": set()})


class FastTierCargoRouteAndXcodebuildProcTests(unittest.TestCase):
    def test_fast_tier_cargo_route_and_xcodebuild_app_host_pids(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scripts" / "cmux-next").mkdir(parents=True)
            (root / "scripts" / "cmux-next" / "fast-tier.json").write_text(
                '{"entries": [{"kind": "cargo", "path": "ws", "package": "alpha"}]}\n'
            )
            (root / "ws" / "crates" / "alpha" / "src").mkdir(parents=True)
            (root / "ws" / "crates" / "alpha" / "target").mkdir(parents=True)
            (root / "ws" / "Cargo.toml").write_text('[workspace]\nmembers = ["crates/alpha"]\n')
            (root / "ws" / "crates" / "alpha" / "Cargo.toml").write_text('[package]\nname = "alpha"\nversion = "0.1.0"\n')
            (root / "ws" / "crates" / "alpha" / "src" / "lib.rs").write_text(
                'const X: &str = include_str!("../../../shared.txt");\n'
            )
            (root / "ws" / "crates" / "alpha" / "target" / "ignored.rs").write_text(
                'const Y: &str = include_str!("../../../nope.txt");\n'
            )
            (root / "shared.txt").write_text("hi\n")
            ti = root / 'scripts/cmux-next/cmux-tui-tree-inputs.txt'
            ti.parent.mkdir(parents=True, exist_ok=True)
            ti.write_text("# test inputs\n")
            if sys.version_info >= (3, 11):
                got = fast_tier_cargo_route.graph_inputs(root)
                self.assertIsNotNone(got)
                self.assertIn("shared.txt", got)
                self.assertIn("ws/crates/alpha/", got)

        with mock.patch.object(xcodebuild_noninteractive, "run_bounded") as m_rb:
            self.assertIsNone(xcodebuild_noninteractive._app_host_pids_proc("cmux"))
            m_rb.assert_not_called()
        if sys.platform.startswith("linux"):
            # Spawn a benign sleeper with a unique derived_data marker in argv to verify /proc matching.
            marker = f"/tmp/cmux-wave14-dd-{os.getpid()}"
            arg = f"{marker}/Build/Products/Debug/cmux.app/Contents/MacOS/cmux"
            proc = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(10)", arg])
            try:
                pids = xcodebuild_noninteractive.app_host_pids(marker)
                self.assertIn(proc.pid, pids)
            finally:
                proc.terminate()
                proc.wait(timeout=5)


class Wave145ReleasePipelineParallelTests(unittest.TestCase):
    def test_cmux_tui_team_sign_pools_http_and_overlaps_plan_unsigned_fetch_and_hashing(self):
        import argparse
        import io
        import json
        import threading
        import cmux_tui_team_sign as ts

        key = "a" * 40
        owner = "b" * 40
        cmux_bytes = b"cmux-unsigned-binary"
        comp1_bytes = b"app-host-unsigned"
        comp2_bytes = b"holder-unsigned"
        cmux_sha = hashlib.sha256(cmux_bytes).hexdigest()
        comp1_sha = hashlib.sha256(comp1_bytes).hexdigest()
        comp2_sha = hashlib.sha256(comp2_bytes).hexdigest()

        # 1. Verify fetch() routes through keep-alive _HTTP_POOL.request.
        pool_calls = []

        def fake_pool_request(req, timeout, raise_errors=False):
            pool_calls.append(req.full_url)
            return 200, b"ok", {}

        with mock.patch.object(ts._HTTP_POOL, "request", side_effect=fake_pool_request):
            self.assertEqual(ts.fetch("https://files.cmux.com/test"), b"ok")
        self.assertEqual(pool_calls, ["https://files.cmux.com/test"])

        # 2. Verify plan() overlaps both absent() checks concurrently.
        plan_barrier = threading.Barrier(2, timeout=3.0)

        def fake_absent(url):
            plan_barrier.wait()
            return url.endswith("team-signed/completion.json")

        buf = io.StringIO()
        with mock.patch.object(ts, "absent", side_effect=fake_absent), \
                mock.patch("sys.stdout", buf):
            self.assertEqual(ts.plan(argparse.Namespace(key=key)), 0)
        self.assertIn("needed=true", buf.getvalue())

        # 3. Verify unsigned_set() overlaps completion.json, .sha256, and source.json (3-way barrier),
        #    and fetch_set() overlaps binary downloads (3-way barrier).
        meta_barrier = threading.Barrier(3, timeout=3.0)
        dl_barrier = threading.Barrier(3, timeout=3.0)
        name = f"cmux-tui-{ts.TARGET}"
        meta_urls = {
            f"{ts.TUI_BASE}/{key}/completion.json": json.dumps({"key": key, "binaries": {name: cmux_sha}}).encode(),
            f"{ts.TUI_BASE}/{key}/{name}.sha256": f"{cmux_sha}  {name}\n".encode(),
            f"{ts.TUI_BASE}/{key}/source.json": json.dumps({"commit": owner}).encode(),
        }
        manifest_url = f"{ts.COMMIT_BASE}/{owner}/manifest.json"
        manifest_body = json.dumps({
            "binaries": {
                f"cmux-tui-app-host-{ts.TARGET}": comp1_sha,
                f"cmux-tui-holder-{ts.TARGET}": comp2_sha,
            }
        }).encode()
        bin_urls = {
            f"{ts.TUI_BASE}/{key}/{name}": cmux_bytes,
            f"{ts.COMMIT_BASE}/{owner}/cmux-tui-app-host-{ts.TARGET}": comp1_bytes,
            f"{ts.COMMIT_BASE}/{owner}/cmux-tui-holder-{ts.TARGET}": comp2_bytes,
        }

        def fake_fetch(url, timeout=300):
            if url in meta_urls:
                meta_barrier.wait()
                return meta_urls[url]
            if url == manifest_url:
                return manifest_body
            if url in bin_urls:
                dl_barrier.wait()
                return bin_urls[url]
            raise AssertionError(f"unexpected url: {url}")

        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            with mock.patch.object(ts, "fetch", side_effect=fake_fetch), \
                    mock.patch("sys.stdout", io.StringIO()):
                self.assertEqual(ts.fetch_set(argparse.Namespace(key=key, out=str(out))), 0)
            # "Sign" the binaries and run manifest() + verify() concurrently.
            for fname, payload in (("cmux", b"cmux-signed"), ("cmux-app-host", b"app-host-signed"),
                                   ("cmux-holder", b"holder-signed")):
                (out / fname).write_bytes(payload)
            with mock.patch("sys.stdout", io.StringIO()):
                self.assertEqual(
                    ts.manifest(argparse.Namespace(
                        key=key, out=str(out), team="ABCDE12345", commit="c" * 40, run_url="https://example.invalid/1"
                    )),
                    0,
                )
                self.assertEqual(ts.verify(argparse.Namespace(out=str(out))), 0)

    def test_find_nightly_next_recovery_overlaps_feeds_runs_and_artifacts_and_streams_dmg(self):
        import importlib.util
        import io
        import json
        import threading
        import xml.etree.ElementTree as ET

        spec = importlib.util.spec_from_file_location(
            "find_nightly_next_recovery", ROOT / "scripts" / "ci" / "find-nightly-next-recovery.py"
        )
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        # 1. Overlap 2 feed reads + nightly.yml/runs fetch (3-way barrier) and 2 qualifying artifact fetches (2-way barrier).
        init_barrier = threading.Barrier(3, timeout=3.0)
        art_barrier = threading.Barrier(2, timeout=3.0)

        class FakeNightlyVersion:
            class Refused(Exception):
                pass

            class Missing(Refused):
                pass

            def read_feed(self, source):
                init_barrier.wait()
                build = 49601 if source == "feed-a" else 49401
                return ET.fromstring(
                    f'<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
                    f'<channel><item><enclosure sparkle:version="{build}"/></item></channel></rss>'
                )

            def feed_builds(self, root):
                ns = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
                return [int(el.attrib[f"{ns}version"]) for el in root.iter("enclosure")]

        def fake_run(rid):
            return {
                "id": rid,
                "run_attempt": 1,
                "head_branch": "nightly-next",
                "head_sha": f"{rid:040x}",
                "event": "push",
                "status": "completed",
                "path": ".git" + "hub/workflows/nightly.yml",
                "head_repository": {"full_name": "manaflow-ai/cmux"},
            }

        def fake_gh_api(path):
            if "workflows/nightly.yml/runs" in path:
                init_barrier.wait()
                return {"workflow_runs": [fake_run(499), fake_run(498), fake_run(496)]}
            if "/runs/499/artifacts" in path:
                art_barrier.wait()
                return {"artifacts": [{"name": mod.RECOVERY_PREFIX + "aaaaaaa", "expired": False}]}
            if "/runs/498/artifacts" in path:
                art_barrier.wait()
                return {"artifacts": [{"name": mod.RECOVERY_PREFIX + "bbbbbbb", "expired": False}]}
            raise AssertionError(f"unexpected path: {path}")

        buf = io.StringIO()
        with mock.patch.object(mod, "load_nightly_version", return_value=FakeNightlyVersion()), \
                mock.patch.object(mod, "gh_api", side_effect=fake_gh_api), \
                mock.patch("sys.stdout", buf), \
                mock.patch("sys.stderr", io.StringIO()):
            rc = mod.main([
                "--repo", "manaflow-ai/cmux", "--current-run-id", "500",
                "--feed", "feed-a", "--feed", "feed-b", "--limit", "2",
            ])
        self.assertEqual(rc, 0)
        found = json.loads(buf.getvalue())
        self.assertEqual([item["run_id"] for item in found], [499, 498])

        # 2. Verify check_manifest hashes DMG streamingly without calling Path.read_bytes().
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            dmg = d / "cmux-nightly-next-macos-arm64.dmg"
            dmg.write_bytes(b"streaming-dmg-payload")
            manifest = d / "manifest.json"
            manifest.write_text(json.dumps({
                "schema": 1,
                "track": "nightly-next",
                "variant": "arm64",
                "should_publish": True,
                "source_run_id": "498",
                "channel": "nightly",
                "release_tag": "nightly-next",
                "build": "49801",
                "build_sha": "c" * 40,
                "tip_sha": "d" * 40,
                "behind": "1",
                "behind_hours": "2",
                "submission_id": "sub-1",
                "dmg_path": dmg.name,
                "state_path": "s.state",
                "app_path": "app/cmux NEXT.app",
                "immutable_path": "/tmp/cmux-nightly-next-macos-arm64-49801.dmg",
                "dmg_sha256": hashlib.sha256(b"streaming-dmg-payload").hexdigest(),
            }))
            out = io.StringIO()
            with mock.patch.object(Path, "read_bytes", side_effect=AssertionError("must stream DMG")), \
                    mock.patch("sys.stdout", out):
                self.assertEqual(
                    mod.check_manifest([
                        str(manifest), "--run-id", "498", "--channel", "nightly",
                        "--release-tag", "nightly-next", "--dmg-dir", str(d),
                    ]),
                    0,
                )
            self.assertIn("BUILD=49801", out.getvalue())


class PeerProductGitTreeLangBoundariesWave165Tests(unittest.TestCase):
    """Wave 165 (#150): peer_product_source inline SHA-256 & parallel probe, git_tree OID cache, language_boundaries single TOML parse."""

    @staticmethod
    def _load(mod_name: str, filename: str):
        import importlib.util  # noqa: PLC0415
        path = Path(__file__).resolve().parents[1] / "scripts/ci" / filename
        spec = importlib.util.spec_from_file_location(mod_name, path)
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        sys.modules[mod_name] = mod
        spec.loader.exec_module(mod)
        return mod

    def test_peer_product_source_parallel_probe_deterministic_order_and_inline_sha256(self) -> None:
        import threading  # noqa: PLC0415

        pps = self._load("peer_product_source_w165", "peer_product_source.py")
        payload = b"compiled-product-archive-bytes" * 64
        digest = hashlib.sha256(payload).hexdigest()
        ident = pps.cache.Identity(
            repository="manaflow-ai/cmux",
            producer_run_id=1,
            producer_run_attempt=1,
            artifact_id=2,
            source_revision="a" * 40,
            product_contract="b" * 64,
            provider_digest=digest,
            archive_digest=digest,
        )
        offer = pps.PeerAvailability(
            object_key=ident.key(),
            schema_generation=pps.cache.SCHEMA_GENERATION,
            size_bytes=len(payload),
            content_digest=digest,
        )
        # 1. Multiple peers are probed concurrently via Barrier(2) and selected in preference order.
        barrier = threading.Barrier(2, timeout=5.0)

        def fake_probe(source, _key, _tok):
            barrier.wait()
            return offer if source.url.endswith("peer-b.example") else None

        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp) / "dest"
            sha_calls = 0

            def spy_sha(p: Path) -> str:
                nonlocal sha_calls
                sha_calls += 1
                return hashlib.sha256(p.read_bytes()).hexdigest()

            def fake_inline_transfer(_src, _key, _tok, target: Path, _size: int) -> str:
                target.write_bytes(payload)
                return digest

            with mock.patch.object(pps, "_transfer_http_with_digest", new=fake_inline_transfer), \
                    mock.patch.object(pps, "_sha256", new=spy_sha):
                res = pps.fetch_exact(
                    ident,
                    dest,
                    [pps.PeerSource("https://peer-a.example"), pps.PeerSource("https://peer-b.example")],
                    probe=fake_probe,
                    token_loader=lambda _: "x" * 32,
                )
            self.assertTrue(res["hit"])
            self.assertEqual(res["source_index"], 1)
            # Inline SHA-256 during streaming transfer -> 0 second-pass _sha256 disk reads!
            self.assertEqual(sha_calls, 0)
            self.assertEqual((dest / pps.cache.ARCHIVE_NAME).read_bytes(), payload)
            # Default SSLContext is cached across calls.
            self.assertIs(pps._default_ssl_context(), pps._default_ssl_context())

    def test_git_tree_overlaps_promisor_checks_and_reuses_present_oids_in_missing(self) -> None:
        import subprocess  # noqa: PLC0415
        import threading  # noqa: PLC0415

        gt = self._load("git_tree_w165", "git_tree.py")
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
            subprocess.run(["git", "-C", tmp, "init", "-q", "-b", "main"], env=env, check=True)
            (repo / "a.txt").write_text("hello\n", encoding="utf-8")
            subprocess.run(["git", "-C", tmp, "add", "-A"], env=env, check=True)
            subprocess.run(
                ["git", "-C", tmp, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "init"],
                env=env, check=True,
            )

            # 1. _has_promisor overlaps git config with _repo_common_dir via Barrier(2).
            barrier = threading.Barrier(2, timeout=5.0)
            real_run = gt.run_bounded

            def spy_run(cmd, *a, **kw):
                if "config" in cmd:
                    barrier.wait()
                return real_run(cmd, *a, **kw)

            with gt.GitTree(repo, "HEAD") as tree:
                real_common = tree._repo_common_dir

                def spy_common():
                    barrier.wait()
                    return real_common()

                with mock.patch.object(gt, "run_bounded", new=spy_run), \
                        mock.patch.object(tree, "_repo_common_dir", new=spy_common):
                    self.assertFalse(tree._has_promisor())
                self.assertEqual(tree.text("a.txt"), "hello\n")

            # 2. missing() skips rev-list when all OIDs are already in _PRESENT_OIDS for common_dir.
            with gt.GitTree(repo, "HEAD") as tree2:
                entries = tree2.entries()
                oid = entries["a.txt"][1]
                cdir = tree2._repo_common_dir()
                assert cdir is not None
                gt._PRESENT_OIDS.setdefault(cdir, set()).add(oid)
                tree2._promisor = True
                with mock.patch.object(gt.subprocess, "Popen", side_effect=AssertionError("must not spawn rev-list")):
                    self.assertEqual(tree2.missing(), set())

    def test_language_boundaries_single_toml_parse_and_fast_language_lookup(self) -> None:
        lb = self._load("language_boundaries_w165", "language_boundaries.py")
        manifest = (
            '[[area]]\nname = "chat"\nlanguage = "web"\npolicy = "keep"\npaths = ["webviews/chat/**", "web/chat/**"]\n'
            '[[react_port]]\nlabel = "react-port-ok"\napprovers = ["alice"]\nweb = ["webviews/**"]\n'
        )
        loads_calls = 0
        real_loads = lb.tomllib.loads

        def spy_loads(s: str):
            nonlocal loads_calls
            loads_calls += 1
            return real_loads(s)

        with mock.patch.object(lb.tomllib, "loads", new=spy_loads):
            areas, port = lb._parse_all(manifest)
        self.assertEqual(loads_calls, 1)
        self.assertEqual(len(areas), 1)
        self.assertTrue(areas[0].covers("webviews/chat/App.tsx"))
        self.assertTrue(areas[0].covers("web/chat/index.ts"))
        self.assertFalse(areas[0].covers("Packages/Foo.swift"))
        assert port is not None
        self.assertTrue(port.covers("webviews/a.tsx"))
        self.assertEqual(lb.language_of("a/b/Foo.SWIFT"), "swift")
        self.assertEqual(lb.language_of("a/b/lib.rs"), "rust")
        self.assertEqual(lb.language_of("a/b/App.tsx"), "web")
        self.assertIsNone(lb.language_of(".gitignore"))
        self.assertIsNone(lb.language_of("Makefile"))


if __name__ == "__main__":
    unittest.main()
