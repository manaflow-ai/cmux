"""rust-live never puts a build the app's launcher refuses into a Team-signed app (scripts/cmux-next/rust-live.py).

2026-12-06: a live swap renamed an ad-hoc build over a Team-signed app's Contents/Resources/bin/cmux. The app's
launcher (AcpmuxServerPeer.executableSignedByAppTeam) refused it at every launch, so the app had no daemon
for twelve minutes and showed "cmux's background service stopped and couldn't start again".
"""
import importlib.util
import os
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
SCRIPT = HERE.parent / "scripts" / "cmux-next" / "rust-live.py"


def load():
    sys.path.insert(0, str(SCRIPT.parent))
    spec = importlib.util.spec_from_file_location("rust_live", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    sys.modules["rust_live"] = module  # dataclasses look their module up while the file runs
    spec.loader.exec_module(module)
    return module


rust_live = load()


def fake_app(root: Path, name: str = "cmux NIGHTLY.app") -> Path:
    app = root / name
    (app / "Contents" / "MacOS").mkdir(parents=True)
    (app / "Contents" / "Resources" / "bin").mkdir(parents=True)
    (app / "Contents" / "MacOS" / "cmux").write_text("app")
    (app / "Contents" / "Resources" / "bin" / "cmux").write_text("daemon")
    os.symlink("cmux", app / "Contents" / "Resources" / "bin" / "acpmux")
    return app


class TeamGateTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="rust-live-team-"))
        self.app = fake_app(self.root)
        self.target = self.app / "Contents" / "Resources" / "bin" / "cmux"
        self.new = self.root / "build" / "cmux-tui"
        self.new.parent.mkdir()
        self.new.write_text("new build")

    def refusal(self, app_team, build_team):
        return rust_live.team_refusal(self.new, self.target, team_of=lambda _p: build_team,
                                      app_team_of=lambda _a: app_team)

    def test_an_ad_hoc_build_is_refused_for_a_team_signed_app(self):
        why = self.refusal("TEAM1", None)
        self.assertIsNotNone(why)
        self.assertIn("ad-hoc", why)
        self.assertIn("unchanged", why)

    def test_another_teams_build_is_refused(self):
        self.assertIn("signed by team TEAM2", self.refusal("TEAM1", "TEAM2"))

    def test_the_apps_own_team_build_swaps(self):
        self.assertIsNone(self.refusal("TEAM1", "TEAM1"))

    def test_a_dev_app_takes_any_build(self):
        self.assertIsNone(self.refusal(None, None))

    def test_a_daemon_outside_any_app_is_not_gated(self):
        outside = self.root / "bin" / "cmux"
        outside.parent.mkdir()
        outside.write_text("x")
        self.assertIsNone(rust_live.team_refusal(self.new, outside, team_of=lambda _p: None,
                                                 app_team_of=lambda _a: "TEAM1"))

    def test_a_daemon_run_through_a_link_into_the_app_is_the_apps(self):
        # launchd ran ~/.local/bin/acpmux, a link to the app's bin/acpmux: that daemon runs the app's file.
        link = self.root / "local-bin-acpmux"
        os.symlink(self.app / "Contents" / "Resources" / "bin" / "acpmux", link)
        self.assertEqual(rust_live.Swapper.app_file(link), self.target.resolve())

    def test_a_refused_swap_leaves_the_app_file_and_signals_no_one(self):
        """The swap step itself: the refusal comes before any file is placed or any SIGTERM is sent."""
        swapper = rust_live.Swapper.__new__(rust_live.Swapper)
        swapper.previous = None
        calls = []
        swapper.owner = lambda cli, timeout=60: (4242, self.target)
        swapper.app_handoff = lambda *a: calls.append(("handoff", a))
        swapper.cli = lambda *a, **k: calls.append(("cli", a))
        original = rust_live.team_refusal
        rust_live.team_refusal = lambda new, target: "refused: test"
        try:
            with self.assertRaisesRegex(RuntimeError, "refused"):
                swapper.swap({"cmux-tui": self.new})
        finally:
            rust_live.team_refusal = original
        self.assertEqual(calls, [])
        self.assertEqual(self.target.read_text(), "daemon")

    def test_app_bundle_finds_the_app(self):
        self.assertEqual(rust_live.app_bundle(self.target), self.app)
        self.assertIsNone(rust_live.app_bundle(self.new))


@unittest.skipUnless(sys.platform == "darwin", "codesign is macOS")
class CodesignTests(unittest.TestCase):
    def test_an_ad_hoc_binary_has_no_team(self):
        root = Path(tempfile.mkdtemp(prefix="rust-live-codesign-"))
        binary = root / "true"
        binary.write_bytes(Path("/usr/bin/true").read_bytes())
        binary.chmod(0o755)
        rust_live.run(["codesign", "--force", "-s", "-", str(binary)])
        self.assertIsNone(rust_live.code_team(binary))


if __name__ == "__main__":
    unittest.main()
