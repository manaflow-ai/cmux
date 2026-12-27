#!/usr/bin/env python3
"""Unit tests for scripts/cmux-next/classic-upgrade-local-lab.py."""

from __future__ import annotations

import argparse
import importlib.util
import json
import re
import shutil
import tempfile
import unittest
import uuid
import xml.etree.ElementTree as ET
from pathlib import Path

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
                ws["key"]: {"stage": "done", "nextWorkspace": f"ws-{index}"}
                for index, ws in enumerate(expected, start=1)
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
        daemon["data"]["registry_id"] = "local"
        for workspace in daemon["data"]["workspaces"]:
            workspace["key"] = workspace["id"]
        daemon["personal"] = {"data": {
            "groups": [{"id": "new-group", "name": "Migration Lab"}],
            "workspaces": [{"session_id": "local", "workspace_key": key, "group": "new-group"}
                           for key in ("ws-1", "ws-2")],
        }}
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
                daemon_tree=daemon, daemon_personal=daemon["personal"],
                installed_info=info,
                expected_min_build=117,
                expected_short_version="2.0.0",
                classic_sha_before="abc123",
                classic_sha_after="abc123",
            )
            self.assertTrue(report["ok"], report)
            self.assertEqual(report["warnings"], [])

    def test_wrong_group_title_or_agent_surface_fails_even_with_matching_counts(self):
        mod = load_module()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _, ledger, daemon, info = self._fixture_and_matching_daemon(mod, root)
            sid = str(uuid.uuid4())
            seed = mod.build_seed_session(root, codex_session_id=sid)
            worker = seed["windows"][0]["tabManager"]["workspaces"][0]["panels"][1]["terminal"]
            self.assertEqual(worker["resumeBinding"]["checkpointId"], sid)
            self.assertTrue(worker["wasAgentRunning"])
            expected = mod.extract_expected_from_classic_session(seed)
            ws = daemon["data"]["workspaces"][0]
            ws["screens"][0]["panes"][0]["tabs"][1]["terminal_id"] = "worker"
            agent = {"surface": 2, "agent_session_id": sid, "source": "hook", "state": "idle"}
            def verify():
                return mod.evaluate_migration(expected_workspaces=expected, ledger_data=ledger,
                    daemon_tree=daemon, daemon_personal=daemon["personal"], installed_info=info,
                    daemon_agents={"data": {"agents": [agent]}})
            report = verify()
            self.assertTrue(report["ok"])
            self.assertEqual(report["warnings"], [])
            ws["title"] = "wrong"
            daemon["personal"]["data"]["workspaces"][0]["group"] = None
            agent["surface"] = 1
            report = verify()
            self.assertFalse(report["workspaces"][0]["ok"])
            self.assertEqual({c["check"].split(":")[0] for c in report["checks"] if not c["ok"]},
                             {"title", "group"})
            self.assertTrue(any("agent resume hook not observed" in w for w in report["warnings"]))

    def test_agy_fixture_preserves_its_own_local_conversation(self):
        mod = load_module()
        with tempfile.TemporaryDirectory() as tmp:
            sid = str(uuid.uuid4())
            seed = mod.build_seed_session(Path(tmp), agy_conversation_id=sid)
            agents = [a for w in mod.extract_expected_from_classic_session(seed) for a in w["agents"]]
            self.assertEqual(agents, [{"kind": "antigravity", "session_id": sid,
                                      "working_directory": str(Path(tmp) / "web")}])

    def test_missing_browser_url_fails(self):
        mod = load_module()
        with tempfile.TemporaryDirectory() as tmp:
            expected, ledger, daemon, info = self._fixture_and_matching_daemon(mod, Path(tmp))
            daemon["data"]["workspaces"][1]["screens"][0]["panes"][0]["tabs"].pop()
            report = mod.evaluate_migration(
                expected_workspaces=expected,
                ledger_data=ledger,
                daemon_tree=daemon, daemon_personal=daemon["personal"],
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
                daemon_tree=daemon, daemon_personal=daemon["personal"],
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
                daemon_tree=daemon, daemon_personal=daemon["personal"],
                installed_info=info,
                expected_min_build=117,
                expected_short_version="2.0.0",
                classic_sha_before="aaa",
                classic_sha_after="bbb",
                next_config={"sidebar": {"showProjects": False}},
            )
            self.assertFalse(report["ok"])
            failed = [c["check"] for c in report["checks"] if not c["ok"]]
            self.assertEqual(failed, ["migration_ledger_completed"])
            rewrote, hidden = report["warnings"]
            self.assertIn("Classic rewrote its live session", rewrote)
            self.assertIn("showProjects", hidden)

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

        self.assertEqual(prior, {key: key == "onboarding.v2.finished" for key in mod.V2_FIRST_LAUNCH_KEYS})
        self.assertIn(["defaults", "delete", "com.example.test", "onboarding.v2.finished"], calls)
        self.assertNotIn(
            ["defaults", "delete", "com.example.test", "onboarding.immersive.demoWorkspaceIDs"], calls
        )

    def test_a_saved_next_sidebar_is_set_aside_and_the_first_backup_kept(self):
        mod = load_module()
        with tempfile.TemporaryDirectory() as tmp:
            home, lab = Path(tmp) / "home", Path(tmp) / "lab"
            snapshot = mod.next_sidebar_snapshot_path(home)
            self.assertFalse(mod.set_aside_next_sidebar(lab, home))
            snapshot.parent.mkdir(parents=True)
            for text in ("first", "second"):
                snapshot.write_text(text)
                self.assertTrue(mod.set_aside_next_sidebar(lab, home))
                self.assertFalse(snapshot.exists())
            self.assertEqual((lab / "backup" / snapshot.name).read_text(), "first")

    def test_the_reset_clears_every_key_that_marks_a_returning_user(self):
        mod = load_module()
        sources = Path(__file__).resolve().parents[1] / "Packages/macOS/CmuxNext/Sources"
        found = set()
        for name in (
            "CmuxNextOnboarding/Model/FirstLaunchOnboarding.swift",
            "CmuxNextOnboarding/Model/FirstRunSetup.swift",
            "CmuxNextOnboarding/Views/OnboardingWindowPresenter.swift",
            "CmuxNextUpdater/WhatsNew/WhatsNewTracker.swift",
        ):
            text = (sources / name).read_text(encoding="utf-8")
            found |= set(re.findall(r'let \w*(?:[kK]ey) = "([^"]+)"', text))
        read_at_launch = {k for k in found if k.startswith(("onboarding.v2.", "home.firstRun.", "cmux.next."))}
        self.assertGreater(len(read_at_launch), 10)
        self.assertEqual(read_at_launch - set(mod.V2_FIRST_LAUNCH_KEYS), set())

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

    def _reset_module(self, tmp: Path):
        """The lab with every real path under ``tmp`` and nothing stopped, launched or cleared."""
        mod = load_module()
        home = tmp / "home"
        for name in ("classic_session_path", "next_migration_dir", "next_sidebar_snapshot_path",
                     "stable_tui_session_dirs", "prefs_plist_path"):
            real = getattr(mod, name)
            setattr(mod, name, lambda *_a, _real=real, **_k: _real(home))
        mod.stop_stable_cmux_instances = lambda *a, **k: []
        mod.clear_v2_onboarding_defaults = lambda *a, **k: {}
        ledger = mod.next_migration_dir() / "ledger.json"
        session = home / "Library/Application Support/cmux-tui/sessions/cmux-app-0123456789abcdef/state.json"
        prefs = mod.prefs_plist_path()
        return mod, ledger, session, prefs

    def _write(self, text: str, *paths: Path) -> None:
        for path in paths:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text, encoding="utf-8")

    def test_a_reset_backs_up_next_state_an_older_backup_lacks(self):
        with tempfile.TemporaryDirectory() as tmp:
            mod, ledger, session, prefs = self._reset_module(Path(tmp))
            lab = Path(tmp) / "lab"
            self._write("real", ledger, session, prefs)
            # An earlier run backed up the Classic session only.
            mod.backup_real_state(lab, backup_session=True, backup_migration=False)
            mod.reset_fresh_upgrade_state(lab)
            self.assertFalse(ledger.exists() or session.exists())
            manifest = json.loads((lab / "backup" / "manifest.json").read_text(encoding="utf-8"))
            self.assertTrue(manifest["had_next_migration"] and manifest["had_prefs_plist"])
            self.assertEqual((Path(manifest["next_migration_backup"]) / "ledger.json").read_text(), "real")
            self.assertEqual(Path(manifest["prefs_plist_backup"]).read_text(), "real")
            (entry,) = manifest["stable_tui_session_backups"]
            self.assertEqual(entry["original"], str(session.parent))
            self.assertEqual((Path(entry["backup"]) / "state.json").read_text(), "real")

            # A later reset, with state a lab update made, keeps the first backup.
            self._write("lab", ledger, session)
            mod.reset_fresh_upgrade_state(lab)
            self.assertEqual((Path(manifest["next_migration_backup"]) / "ledger.json").read_text(), "real")
            self.assertEqual((Path(entry["backup"]) / "state.json").read_text(), "real")

    def test_a_reset_keeps_a_copy_of_next_state_made_after_the_backup(self):
        with tempfile.TemporaryDirectory() as tmp:
            mod, ledger, session, prefs = self._reset_module(Path(tmp))
            lab = Path(tmp) / "lab"
            mod.backup_real_state(lab, backup_session=True, backup_migration=True)
            self._write("later", ledger, session, prefs)
            mod.reset_fresh_upgrade_state(lab)
            self.assertFalse(ledger.exists() or session.exists())
            manifest = json.loads((lab / "backup" / "manifest.json").read_text(encoding="utf-8"))
            self.assertFalse(manifest["had_next_migration"])
            self.assertEqual(manifest["stable_tui_session_backups"], [])
            copies = {e["original"]: Path(e["backup"]) for e in manifest["next_state_made_since"]}
            self.assertEqual((copies[str(ledger.parent)] / "ledger.json").read_text(), "later")
            self.assertEqual((copies[str(session.parent)] / "state.json").read_text(), "later")
            self.assertEqual(copies[str(prefs)].read_text(), "later")

            # The lab holds the only copies: a clean restore keeps it until they are gone from there.
            clean = argparse.Namespace(lab_dir=str(lab), clean=True)
            self.assertEqual(mod.cmd_restore(clean), 1)
            self.assertTrue(all(path.exists() for path in copies.values()))
            shutil.rmtree(lab / "backup" / "made-since")
            self.assertEqual(mod.cmd_restore(clean), 0)
            self.assertFalse(lab.exists())

    def test_a_backup_that_fails_deletes_nothing(self):
        with tempfile.TemporaryDirectory() as tmp:
            mod, ledger, session, _ = self._reset_module(Path(tmp))
            self._write("real", ledger, session)

            def refuse(*_a, **_k):
                raise OSError("disk full")

            mod._back_up_copy = refuse
            with self.assertRaises(OSError):
                mod.reset_fresh_upgrade_state(Path(tmp) / "lab")
            self.assertTrue(ledger.exists() and session.exists())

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

            # A fixture written by an older lab still cannot replace this backup.
            old_fixture = mod.build_seed_session(tmp_path / "fixture")
            workspaces = old_fixture["windows"][0]["tabManager"]["workspaces"]
            for ws, key in zip(workspaces, sorted(mod.LEGACY_SEEDED_WORKSPACE_KEYS)):
                ws["stableId"] = key
            sess.write_text(json.dumps(old_fixture), encoding="utf-8")
            again = mod.backup_real_state(lab, backup_session=True, backup_migration=True)
            self.assertIn("real-real", Path(again["classic_session_backup"]).read_text(encoding="utf-8"))


class ClassicFixtureTests(unittest.TestCase):
    # test-category: guard why=Classic v0.65.2.2 rejects the entire session when a fixture omits required snapshot fields or uses invalid UUIDs.
    def test_seed_matches_classic_snapshot_contract_and_has_a_dock(self):
        mod = load_module()
        with tempfile.TemporaryDirectory() as tmp:
            session = mod.build_seed_session(Path(tmp))
        window = session["windows"][0]
        self.assertEqual(window["sidebar"]["selection"], "tabs")
        manager = window["tabManager"]
        group_ids = {uuid.UUID(g["id"]) for g in manager["workspaceGroups"]}
        for workspace in manager["workspaces"]:
            self.assertEqual(str(uuid.UUID(workspace["stableId"])).upper(), workspace["stableId"])
            uuid.UUID(workspace["workspaceId"])
            if "groupId" in workspace:
                self.assertIn(uuid.UUID(workspace["groupId"]), group_ids)

        def leaf_panel_ids(layout):
            if layout["type"] == "split":
                return leaf_panel_ids(layout["split"]["first"]) + leaf_panel_ids(layout["split"]["second"])
            pane = layout["pane"]
            self.assertIn(pane["selectedPanelId"], pane["panelIds"])
            return [uuid.UUID(panel_id) for panel_id in pane["panelIds"]]

        for container in [*manager["workspaces"], window["dock"]]:
            ids = []
            for panel in container["panels"]:
                ids.append(uuid.UUID(panel["id"]))
                self.assertIsInstance(panel["isPinned"], bool)
                self.assertIsInstance(panel["isManuallyUnread"], bool)
                self.assertIsInstance(panel["listeningPorts"], list)
                if panel["type"] == "browser":
                    browser = panel["browser"]
                    self.assertTrue(browser["shouldRenderWebView"])
                    self.assertGreater(browser["pageZoom"], 0)
                    self.assertIsInstance(browser["developerToolsVisible"], bool)
            self.assertCountEqual(ids, leaf_panel_ids(container["layout"]))
        self.assertEqual(window["dock"]["panels"][0]["browser"]["urlString"], "https://example.org/")


class AdhocSigningTests(unittest.TestCase):
    def test_nested_code_covers_helpers_deep_misses_inside_out(self):
        # `codesign --deep` leaves Contents/Resources/bin team signed: a team-signed cmux-tui
        # then refuses the ad-hoc app as unverified (classic_import.plan origin.forbidden).
        mod = load_module()
        macho = b"\xcf\xfa\xed\xfe" + b"\0" * 28
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "cmux.app"
            files = {
                "Contents/MacOS/cmux": macho,
                "Contents/Resources/bin/cmux-tui": macho,
                "Contents/Resources/libexec/cmux-server-helper": macho,
                "Contents/Resources/bin/notes.txt": b"plain text",
                "Contents/Frameworks/X.framework/Versions/A/Libraries/libx.dylib": macho,
                "Contents/Library/Helper.app/Contents/MacOS/helper": macho,
            }
            for rel, data in files.items():
                path = app / rel
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(data)
            found = [str(p.relative_to(app)) for p in mod.nested_code_inside_out(app)]
            self.assertIn("Contents/Resources/bin/cmux-tui", found)
            self.assertIn("Contents/Resources/libexec/cmux-server-helper", found)
            self.assertIn("Contents/Library/Helper.app", found)
            self.assertIn("Contents/Frameworks/X.framework", found)
            self.assertNotIn("Contents/MacOS/cmux", found, "the main executable is signed with the app")
            self.assertNotIn("Contents/Resources/bin/notes.txt", found)
            # Inner code before the bundle that seals it.
            self.assertLess(found.index("Contents/Library/Helper.app/Contents/MacOS/helper"),
                            found.index("Contents/Library/Helper.app"))
            self.assertLess(found.index("Contents/Frameworks/X.framework/Versions/A/Libraries/libx.dylib"),
                            found.index("Contents/Frameworks/X.framework"))


if __name__ == "__main__":
    unittest.main()
