#!/usr/bin/env python3
"""Unit tests for scripts/cmux-next/classic-upgrade-local-lab.py."""

from __future__ import annotations

import importlib.util
import json
import tempfile
import unittest
import xml.etree.ElementTree as ET
from argparse import Namespace
from pathlib import Path
from unittest.mock import Mock

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "cmux-next" / "classic-upgrade-local-lab.py"
SPARKLE_NS = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"


def load_module():
    spec = importlib.util.spec_from_file_location("classic_upgrade_local_test", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


class LocalAppcastTests(unittest.TestCase):
    def test_loopback_appcast_has_required_sparkle_fields_and_no_channel(self):
        mod = load_module()
        xml_text = mod.build_local_appcast_xml(
            archive_url="http://127.0.0.1:45678/cmux-next-2.0.0-b117.zip",
            archive_size=123456,
            ed_signature="TESTSIG==",
            short_version="2.0.0",
            build_version="117",
        )
        root = ET.fromstring(xml_text)
        item = root.find("channel/item")
        self.assertIsNotNone(item)
        self.assertIsNone(item.find(f"{SPARKLE_NS}channel"))
        self.assertEqual(item.findtext(f"{SPARKLE_NS}version"), "117")
        self.assertEqual(item.findtext(f"{SPARKLE_NS}shortVersionString"), "2.0.0")
        self.assertEqual(item.findtext(f"{SPARKLE_NS}hardwareRequirements"), "arm64")
        enc = item.find("enclosure")
        self.assertEqual(enc.get("url"), "http://127.0.0.1:45678/cmux-next-2.0.0-b117.zip")
        self.assertEqual(enc.get(f"{SPARKLE_NS}edSignature"), "TESTSIG==")

    def test_refuses_non_loopback_and_production_urls(self):
        mod = load_module()
        for bad in (
            "https://files.cmux.com/stable/cmux-macos.dmg",
            "https://github.com/manaflow-ai/cmux/releases/download/v2.0.0/cmux-macos.dmg",
            "http://example.com/cmux.zip",
        ):
            with self.assertRaises(ValueError):
                mod.build_local_appcast_xml(
                    archive_url=bad,
                    archive_size=10,
                    ed_signature="SIG==",
                    short_version="2.0.0",
                    build_version="117",
                )


class MigrationVerificationTests(unittest.TestCase):
    def _fixture_and_matching_daemon(self, mod, tmp_dir: Path):
        session = mod.build_seed_session(tmp_dir, now=1891000000.0)
        expected = mod.extract_expected_from_classic_session(session)
        self.assertEqual(len(expected), 3)
        self.assertEqual(sum(len(w["terminals"]) for w in expected), 4)
        self.assertEqual(sum(len(w["browsers"]) for w in expected), 3)

        ledger = {
            "schema": 1,
            "state": "completed",
            "runs": 1,
            "appVersion": "2.0.0",
            "workspaces": {
                "classic-lab-ws-terminals": {"stage": "done", "nextWorkspace": "ws-1"},
                "classic-lab-ws-browsers": {"stage": "done", "nextWorkspace": "ws-2"},
                "classic-lab-ws-mixed": {"stage": "done", "nextWorkspace": "ws-3"},
            },
        }
        daemon = {
            "ok": True,
            "data": {
                "workspaces": [
                    {
                        "id": "ws-1",
                        "title": "Terminals & Splits",
                        "screens": [
                            {
                                "panes": [
                                    {
                                        "tabs": [
                                            {"surface": 1, "cwd": str(tmp_dir / "api")},
                                            {"surface": 2, "cwd": str(tmp_dir / "worker")},
                                        ]
                                    },
                                    {
                                        "tabs": [
                                            {"surface": 3, "cwd": str(tmp_dir / "scripts")},
                                        ]
                                    },
                                ]
                            }
                        ],
                    },
                    {
                        "id": "ws-2",
                        "title": "Browsers Only",
                        "screens": [
                            {
                                "panes": [
                                    {
                                        "tabs": [
                                            {"surface": 4, "url": "https://example.com"},
                                            {"surface": 5, "url": "https://cmux.com/"},
                                        ]
                                    }
                                ]
                            }
                        ],
                    },
                    {
                        "id": "ws-3",
                        "title": "Mixed Terminal + Browser",
                        "screens": [
                            {
                                "panes": [
                                    {"tabs": [{"surface": 6, "cwd": str(tmp_dir / "web")}]},
                                    {"tabs": [{"surface": 7, "url": "https://docs.github.com/"}]},
                                ]
                            }
                        ],
                    },
                ]
            },
        }
        info = {
            "CFBundleIdentifier": "com.cmuxterm.app",
            "CFBundleShortVersionString": "2.0.0",
            "CFBundleVersion": "117",
        }
        return expected, ledger, daemon, info

    def test_full_terminal_and_browser_migration_passes(self):
        mod = load_module()
        with tempfile.TemporaryDirectory() as tmp:
            expected, ledger, daemon, info = self._fixture_and_matching_daemon(mod, Path(tmp))
            report = mod.evaluate_migration(
                expected_workspaces=expected,
                ledger_data=ledger,
                daemon_tree=daemon,
                installed_info=info,
                expected_min_build=117,
                expected_short_version="2.0.0",
                classic_sha_before="abc123",
                classic_sha_after="abc123",
            )
            self.assertTrue(report["ok"], report)
            self.assertEqual(report["warnings"], [])

    def test_missing_browser_url_fails(self):
        mod = load_module()
        with tempfile.TemporaryDirectory() as tmp:
            expected, ledger, daemon, info = self._fixture_and_matching_daemon(mod, Path(tmp))
            daemon["data"]["workspaces"][1]["screens"][0]["panes"][0]["tabs"].pop()
            report = mod.evaluate_migration(
                expected_workspaces=expected,
                ledger_data=ledger,
                daemon_tree=daemon,
                installed_info=info,
                expected_min_build=117,
                expected_short_version="2.0.0",
            )
            self.assertFalse(report["ok"])
            failed = [c["check"] for c in report["checks"] if not c["ok"]]
            self.assertIn("browsers_count:Browsers Only", failed)
            self.assertIn("browsers_url:Browsers Only", failed)

    def test_wrong_terminal_cwd_fails(self):
        mod = load_module()
        with tempfile.TemporaryDirectory() as tmp:
            expected, ledger, daemon, info = self._fixture_and_matching_daemon(mod, Path(tmp))
            daemon["data"]["workspaces"][0]["screens"][0]["panes"][1]["tabs"][0]["cwd"] = "/tmp"
            report = mod.evaluate_migration(
                expected_workspaces=expected,
                ledger_data=ledger,
                daemon_tree=daemon,
                installed_info=info,
                expected_min_build=117,
                expected_short_version="2.0.0",
            )
            self.assertFalse(report["ok"])
            failed = [c["check"] for c in report["checks"] if not c["ok"]]
            self.assertIn("terminals_cwd:Terminals & Splits", failed)

    def test_modified_classic_session_or_incomplete_ledger_fails_and_b14_warns(self):
        mod = load_module()
        with tempfile.TemporaryDirectory() as tmp:
            expected, ledger, daemon, info = self._fixture_and_matching_daemon(mod, Path(tmp))
            ledger["state"] = "inProgress"
            report = mod.evaluate_migration(
                expected_workspaces=expected,
                ledger_data=ledger,
                daemon_tree=daemon,
                installed_info=info,
                expected_min_build=117,
                expected_short_version="2.0.0",
                classic_sha_before="aaa",
                classic_sha_after="bbb",
                next_config={"sidebar": {"showProjects": False}},
            )
            self.assertFalse(report["ok"])
            failed = [c["check"] for c in report["checks"] if not c["ok"]]
            self.assertIn("classic_session_unchanged", failed)
            self.assertIn("migration_ledger_completed", failed)
            self.assertEqual(len(report["warnings"]), 1)
            self.assertIn("showProjects", report["warnings"][0])

    def test_clear_v2_onboarding_defaults_deletes_present_keys_only(self):
        mod = load_module()
        calls = []

        class _Res:
            def __init__(self, rc: int):
                self.returncode = rc

        def fake_run(cmd, **_kw):
            calls.append(cmd)
            if cmd[:2] == ["defaults", "read"]:
                return _Res(0 if cmd[3] == "onboarding.v2.finished" else 1)
            return _Res(0)

        orig = mod.subprocess.run
        mod.subprocess.run = fake_run
        try:
            prior = mod.clear_v2_onboarding_defaults("com.example.test")
        finally:
            mod.subprocess.run = orig

        self.assertEqual(
            prior,
            {"onboarding.v2.finished": True, "onboarding.immersive.demoWorkspaceIDs": False},
        )
        self.assertIn(["defaults", "delete", "com.example.test", "onboarding.v2.finished"], calls)
        self.assertNotIn(
            ["defaults", "delete", "com.example.test", "onboarding.immersive.demoWorkspaceIDs"], calls
        )

    def test_sanitize_next_info_plist_strips_dev_env_and_normalizes_auth_scheme(self):
        mod = load_module()
        raw = {
            "CFBundleIdentifier": "com.cmuxterm.app.debug.cmux.v2.upgrade.test",
            "CFBundleName": "cmux DEV cmux-v2-upgrade-test",
            "CFBundleShortVersionString": "0.1.0",
            "CFBundleVersion": "1",
            "LSEnvironment": {
                "CMUX_TAG": "cmux-v2-upgrade-test",
                "CMUX_BUNDLE_ID": "com.cmuxterm.app.debug.cmux.v2.upgrade.test",
                "CMUX_SOCKET_PATH": "/tmp/cmux-debug-cmux-v2-upgrade-test.sock",
                "CMUX_AUTH_CALLBACK_SCHEME": "cmux-dev-cmux-v2-upgrade-test",
                "CMUX_DEBUG_LOG": "/tmp/cmux-debug.log",
                "CMUX_PORT": "3935",
                "CMUX_DEV_BACKEND_MODE": "prod",
                "MallocNanoZone": "0",
            },
            "CFBundleURLTypes": [
                {
                    "CFBundleURLName": "com.cmuxterm.app.debug.cmux.v2.upgrade.test.auth",
                    "CFBundleURLSchemes": ["cmux-dev-cmux-v2-upgrade-test"],
                }
            ],
        }
        cleaned = mod.sanitize_next_info_plist(
            raw,
            next_version="2.0.0",
            next_build=117,
            feed_url="http://127.0.0.1:54321/appcast.xml",
            public_key="PUBKEY==",
        )
        self.assertEqual(cleaned["CFBundleIdentifier"], "com.cmuxterm.app")
        self.assertEqual(cleaned["CrProductDirName"], "com.cmuxterm.app/Chromium")
        self.assertEqual(cleaned["CFBundleShortVersionString"], "2.0.0")
        self.assertEqual(cleaned["CFBundleVersion"], "117")
        self.assertEqual(
            cleaned["LSEnvironment"],
            {"MallocNanoZone": "0", "CMUX_AUTH_CALLBACK_SCHEME": "cmux"},
        )
        self.assertEqual(
            cleaned["CFBundleURLTypes"],
            [{"CFBundleURLName": "com.cmuxterm.app.auth", "CFBundleURLSchemes": ["cmux"]}],
        )

    def test_rewrite_appcast_port_keeps_enclosure_aligned_with_server_port(self):
        mod = load_module()
        xml_text = mod.build_local_appcast_xml(
            archive_url="http://127.0.0.1:59379/cmux-next-2.0.0-b117.zip",
            archive_size=123456,
            ed_signature="TESTSIG==",
            short_version="2.0.0",
            build_version="117",
        )
        rewritten = mod.rewrite_appcast_port(xml_text, 17412)
        root = ET.fromstring(rewritten)
        enc = root.find("channel/item/enclosure")
        self.assertIsNotNone(enc)
        self.assertEqual(enc.get("url"), "http://127.0.0.1:17412/cmux-next-2.0.0-b117.zip")

    def test_local_feed_server_serves_rewritten_appcast_port(self):
        import urllib.request

        mod = load_module()
        with tempfile.TemporaryDirectory() as tmp:
            feed_dir = Path(tmp)
            xml_text = mod.build_local_appcast_xml(
                archive_url="http://127.0.0.1:59379/cmux-next-2.0.0-b117.zip",
                archive_size=12,
                ed_signature="TESTSIG==",
                short_version="2.0.0",
                build_version="117",
            )
            (feed_dir / "appcast.xml").write_text(xml_text, encoding="utf-8")
            server = mod.start_local_feed_server(feed_dir, 0)
            try:
                bound_port = int(server.server_address[1])
                with urllib.request.urlopen(f"http://127.0.0.1:{bound_port}/appcast.xml", timeout=5) as resp:
                    self.assertEqual(resp.status, 200)
                    body = resp.read().decode("utf-8")
                root = ET.fromstring(body)
                enc = root.find("channel/item/enclosure")
                self.assertEqual(enc.get("url"), f"http://127.0.0.1:{bound_port}/cmux-next-2.0.0-b117.zip")
            finally:
                server.shutdown()
                server.server_close()

    def test_stable_tui_session_dirs_matches_only_stable_cmux_app_session(self):
        mod = load_module()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "Library" / "Application Support" / "cmux-tui" / "sessions"
            for name in (
                "cmux-app-b8bbe2ca34de19a2",
                "cmux-app-nightly-1234567890abcdef",
                "cmux-1e154c912400a9d0",
                "main-1f5962a2ce9803c8",
            ):
                (root / name).mkdir(parents=True)
            found = [p.name for p in mod.stable_tui_session_dirs(Path(tmp))]
            self.assertEqual(found, ["cmux-app-b8bbe2ca34de19a2"])


class StaleBackupTests(unittest.TestCase):
    """A lab backup from days ago must never be restored over newer real Classic state."""

    def _session(self, mod, tmp: Path, title: str) -> str:
        seed = mod.build_seed_session(tmp / "fixture")
        ws = seed["windows"][0]["tabManager"]["workspaces"][0]
        ws["stableId"] = f"real-{title}"
        ws["customTitle"] = title
        return json.dumps(seed)

    def test_existing_manifest_is_refreshed_when_real_session_changed(self):
        mod = load_module()
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            lab = tmp_path / "lab"
            sess = tmp_path / "session-com.cmuxterm.app.json"
            mod.classic_session_path = lambda *a, **k: sess
            mod.next_migration_dir = lambda *a, **k: tmp_path / "no-migration"
            mod.stable_tui_session_dirs = lambda *a, **k: []

            sess.write_text(self._session(mod, tmp_path, "old"), encoding="utf-8")
            first = mod.backup_real_state(lab, backup_session=True, backup_migration=True)
            backup = Path(first["classic_session_backup"])
            self.assertIn("real-old", backup.read_text(encoding="utf-8"))

            sess.write_text(self._session(mod, tmp_path, "new"), encoding="utf-8")
            second = mod.backup_real_state(lab, backup_session=True, backup_migration=True)
            self.assertIn("real-new", Path(second["classic_session_backup"]).read_text(encoding="utf-8"))
            saved = json.loads((lab / "backup" / "manifest.json").read_text(encoding="utf-8"))
            self.assertIn("refreshed_at", saved)

    def test_seeded_fixture_never_replaces_the_real_backup(self):
        mod = load_module()
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            lab = tmp_path / "lab"
            sess = tmp_path / "session-com.cmuxterm.app.json"
            mod.classic_session_path = lambda *a, **k: sess
            mod.next_migration_dir = lambda *a, **k: tmp_path / "no-migration"
            mod.stable_tui_session_dirs = lambda *a, **k: []

            sess.write_text(self._session(mod, tmp_path, "real"), encoding="utf-8")
            mod.backup_real_state(lab, backup_session=True, backup_migration=True)
            sess.write_text(json.dumps(mod.build_seed_session(tmp_path / "fixture")), encoding="utf-8")
            again = mod.backup_real_state(lab, backup_session=True, backup_migration=True)
            self.assertIn("real-real", Path(again["classic_session_backup"]).read_text(encoding="utf-8"))

    def _restore_fixture(self, mod, root: Path):
        lab = root / "lab"
        backup = lab / "backup" / "session.json"
        backup.parent.mkdir(parents=True)
        backup.write_text(self._session(mod, root, "old"), encoding="utf-8")
        (backup.parent / "manifest.json").write_text(json.dumps({
            "had_classic_session": True,
            "classic_session_backup": str(backup),
            "had_next_migration": False,
        }), encoding="utf-8")
        session = root / "session.json"
        migration = root / "classic-migration"
        migration.mkdir()
        mod.classic_session_path = lambda: session
        mod.next_migration_dir = lambda: migration
        mod.find_running_stable_processes = Mock(return_value=[])
        return Namespace(lab_dir=str(lab), clean=True), session, backup, migration

    def test_both_restore_actions_preserve_the_newer_session(self):
        """test-category: guard why=restore must not overwrite a newer Classic session or delete its lab backup."""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            mod = load_module()
            args, session, backup, migration = self._restore_fixture(mod, root)
            current = self._session(mod, root, "new")
            session.write_text(current, encoding="utf-8")
            with self.assertRaisesRegex(RuntimeError, "differs from the lab backup"):
                mod.cmd_restore(args)
            with self.assertRaisesRegex(RuntimeError, "differs from the lab backup"):
                mod.use_real_classic_session(Path(args.lab_dir))
            self.assertEqual(session.read_text(encoding="utf-8"), current)
            self.assertTrue(backup.is_file())
            self.assertTrue(migration.is_dir())

    def test_restore_leaves_running_classic_and_the_backup_alone(self):
        """test-category: guard why=restore must leave a running Classic app and its live session alone."""
        with tempfile.TemporaryDirectory() as tmp:
            mod = load_module()
            args, session, backup, migration = self._restore_fixture(mod, Path(tmp))
            mod.find_running_stable_processes.return_value = [{"pid": 123, "kind": "app"}]
            with self.assertRaisesRegex(RuntimeError, "Quit Classic"):
                mod.cmd_restore(args)
            self.assertFalse(session.exists())
            self.assertTrue(backup.is_file())
            self.assertTrue(migration.is_dir())

    def test_restore_can_replace_the_lab_fixture_after_classic_quits(self):
        """test-category: guard why=safe cleanup must still restore the backup over the lab's own fixture."""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            mod = load_module()
            args, session, backup, _ = self._restore_fixture(mod, root)
            saved = backup.read_bytes()
            session.write_text(json.dumps(mod.build_seed_session(root / "fixture")), encoding="utf-8")
            self.assertEqual(mod.cmd_restore(args), 0)
            self.assertEqual(session.read_bytes(), saved)
            self.assertFalse(Path(args.lab_dir).exists())

    def test_fresh_upgrade_menu_action_leaves_live_classic_alone(self):
        """test-category: guard why=fresh upgrade must not force quit the live app or reset its state."""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            mod = load_module()
            args, session, backup, migration = self._restore_fixture(mod, root)
            lab = Path(args.lab_dir)
            (lab / "staging-classic" / "cmux.app").mkdir(parents=True)
            (lab / "state.json").write_text(json.dumps({"lab_app": str(lab / "app" / "cmux.app")}))
            current = self._session(mod, root, "current")
            session.write_text(current)
            mod.find_running_stable_processes.return_value = [{"pid": 123, "kind": "app"}]
            mod.backup_real_state = Mock(side_effect=AssertionError("fresh reset must stop before backup"))
            with self.assertRaisesRegex(RuntimeError, "Quit Classic"):
                mod.switch_lab_bundle(lab, "classic", fresh=True)
            self.assertEqual(session.read_text(), current)
            self.assertTrue(migration.is_dir())
            self.assertTrue(backup.is_file())
            self.assertFalse((lab / "app").exists())

    def test_running_repackaged_next_is_detected_as_a_stable_app(self):
        """test-category: guard why=the lab upgrades to a stable bundle with the dev executable name."""
        mod = load_module()
        with unittest.mock.patch.object(mod.subprocess, "run") as ps:
            ps.return_value.stdout = (
                "100011 /Applications/cmux.app/Contents/MacOS/cmux\n"
                "100012 /isolated upgrade lab/app/cmux.app/Contents/MacOS/cmux DEV\n"
                "100013 /Applications/cmux NIGHTLY.app/Contents/MacOS/cmux\n"
                "100014 /Applications/cmux DEV other.app/Contents/MacOS/cmux DEV --onboarding\n"
            )
            self.assertEqual([row["pid"] for row in mod.find_running_stable_processes()], [100011, 100012])


if __name__ == "__main__":
    unittest.main()
