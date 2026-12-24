#!/usr/bin/env python3
"""side-instance.sh make NAME --fresh: a from-zero copy for onboarding.

Leo, 2026-12-07: "ok but that was too happy of a path / my things are already configured / how do we get a
from-zero state of stuff". A copy showed Accessibility Done (it read the installed NIGHTLY helper's grants) and every
agent CLI of the account Connected. A fresh copy gets a new bundle id per make, its own Screen Sharing helper under a
new id, HOME=NAME/home (the account's login PATH, so installed agent CLIs stay found), no kept sign-in, and its TCC rows reset; remove resets them
again. PlistBuddy, codesign, xattr, defaults, security and tccutil are stand-ins.
"""

import functools
import multiprocessing
import os
import plistlib
import subprocess
import sys
import threading
import traceback
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, os.path.dirname(str(HERE / "test_side_instance_remake_clears_old_identity.py")))
import test_side_instance_remake_clears_old_identity as remake  # noqa: E402  # by name: one module object per file (tests/test_script_module_loads.py)


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def _fork_case(fn):
    @functools.wraps(fn)
    def wrapper(self):
        if getattr(self, "_running_in_pool", False):
            return fn(self)
        outcome = self._case_results[fn.__name__]
        if outcome is not None:
            kind, detail = outcome
            if kind == "skip":
                self.skipTest(detail)
            self.fail(detail)

    wrapper._is_fork_case = True
    return wrapper


_FORK_CLS = None


def _run_fork_case(name: str):
    assert _FORK_CLS is not None
    inst = _FORK_CLS(methodName=name)
    inst._running_in_pool = True
    try:
        try:
            inst.setUp()
            try:
                getattr(inst, name)()
            finally:
                inst.tearDown()
        finally:
            inst.doCleanups()
        return name, None
    except unittest.SkipTest as exc:
        return name, ("skip", str(exc))
    except BaseException:
        return name, ("fail", traceback.format_exc())


def _run_cases_in_fork_pool(cls, case_names, max_workers: int):
    global _FORK_CLS
    prev = _FORK_CLS
    _FORK_CLS = cls
    try:
        workers = min(_usable_cpus(), len(case_names), max_workers)
        if (
            workers >= 2
            and threading.active_count() == 1
            and getattr(sys.modules.get(__name__), "_run_fork_case", None) is _run_fork_case
        ):
            try:
                ctx = multiprocessing.get_context("fork")
                pool = ctx.Pool(processes=workers)
                try:
                    items = pool.map(_run_fork_case, case_names)
                    pool.close()
                    pool.join()
                except BaseException:
                    pool.terminate()
                    pool.join()
                    raise
                return dict(items)
            except (OSError, ValueError):
                pass
        return dict(_run_fork_case(name) for name in case_names)
    finally:
        _FORK_CLS = prev


class SideInstanceFreshTests(remake.SideInstanceRemakeTests):
    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        case_names = sorted(
            name for name, val in cls.__dict__.items()
            if getattr(val, "_is_fork_case", False)
        )
        cls._case_results = _run_cases_in_fork_pool(cls, case_names, max_workers=3)

    def setUp(self):
        if not getattr(self, "_running_in_pool", False):
            return
        super().setUp()
        bin_dir = self.tmp / "bin"
        log = self.tmp / "tcc.log"
        (bin_dir / "tccutil").write_text(f"#!/bin/sh\necho \"$*\" >>'{log}'\n")
        (bin_dir / "security").write_text("#!/bin/sh\nfor a; do last=$a; done\n"
                                          "[ \"$1\" = create-keychain ] && : >\"$last\"\nexit 0\n")
        for tool in ("tccutil", "security"):
            (bin_dir / tool).chmod(0o755)
        self.env.update(SIDE_INSTANCE_TCCUTIL=str(bin_dir / "tccutil"), SIDE_INSTANCE_SECURITY=str(bin_dir / "security"),
                        SIDE_INSTANCE_BOOT_ID="1",
                        SIDE_INSTANCE_FRESH_PATH="/Users/me/.local/bin:/opt/homebrew/bin:/usr/bin")

    def nightly_with_helper(self) -> Path:
        app = self.app("nightly", "com.cmuxterm.app.nightly", "cmux-next")
        helper = app / "Contents/Library/cmux NIGHTLY Helper.app"
        (helper / "Contents/MacOS").mkdir(parents=True)
        exe = helper / "Contents/MacOS/cmux-screen-sharing"
        exe.write_text("#!/bin/sh\n")
        exe.chmod(0o755)
        with open(helper / "Contents/Info.plist", "wb") as f:
            plistlib.dump({"CFBundleIdentifier": "com.cmuxterm.app.nightly.screen-sharing"}, f)
        return app

    def make_fresh(self, app: Path) -> dict:
        subprocess.run(["bash", str(remake.SCRIPT), "make", "pr-1", "--from", str(app), "--fresh", "--label", "cmux fresh"],
                       env=self.env, check=True, capture_output=True, text=True, timeout=60)
        marker = self.tmp / "side/pr-1/.side-instance"
        return dict(line.split("=", 1) for line in marker.read_text().splitlines())

    @_fork_case
    def test_each_fresh_make_is_a_new_identity_with_its_own_helper_and_home(self):
        app = self.nightly_with_helper()
        first = self.make_fresh(app)
        copy = Path(first["app"])
        plist = plistlib.load(open(copy / "Contents/Info.plist", "rb"))
        env = plist["LSEnvironment"]
        side = (self.tmp / "side").resolve()
        self.assertEqual(env["HOME"], str(side / "pr-1/home"))
        # From zero resets config and sign-ins, never hides installed CLIs (Leo, 2026-12-08: "i saw "install" for
        # claude and codex and it was a bit weird since they were already installed"): the account's PATH.
        self.assertNotIn("ACPMUX_HARNESS_SEARCH", env)
        self.assertEqual(env["PATH"], "/Users/me/.local/bin:/opt/homebrew/bin:/usr/bin")
        self.assertTrue((self.tmp / "side/pr-1/home/Library/Keychains/login.keychain-db").exists())
        lib = copy / "Contents/Library"
        self.assertEqual(sorted(p.name for p in lib.iterdir()), ["cmux fresh Helper.app"])
        helper = plistlib.load(open(lib / "cmux fresh Helper.app/Contents/Info.plist", "rb"))
        self.assertEqual(helper["CFBundleIdentifier"], first["helper"])
        self.assertRegex(first["helper"], r"^com\.cmuxterm\.app\.side-pr-1-[0-9a-f]{6}-f[0-9a-f]{6}\.screen-sharing$")
        self.assertEqual(first["fresh"], "1")
        tcc = (self.tmp / "tcc.log").read_text()
        self.assertIn(f"reset All {first['bundle']}", tcc)
        self.assertIn(f"reset All {first['helper']}", tcc)
        # The CLI follows the copy's HOME, and the app's acpmux home under the account's.
        out = subprocess.run(["bash", str(remake.SCRIPT), "cli-env", "pr-1"], env=self.env, check=True,
                             capture_output=True, text=True).stdout
        self.assertIn(f"HOME={side}/pr-1/home", out)
        self.assertIn(f".acpmux/builds/{first['key']}", out)
        second = self.make_fresh(app)
        self.assertNotEqual(first["bundle"], second["bundle"])
        self.assertNotEqual(first["helper"], second["helper"])
        self.assertIn(f"delete {first['bundle']}", (self.tmp / "defaults.log").read_text())

    @_fork_case
    def test_fresh_never_restores_a_kept_session(self):
        app = self.nightly_with_helper()
        self.make(app)
        config = self.tmp / "side/pr-1/config/cmux-next.json"
        config.write_text('{"cloud":{"autoCloud":true}}\n')
        subprocess.run(["bash", str(remake.SCRIPT), "remove", "pr-1", "--keep-sign-in"], env=self.env, check=True,
                       capture_output=True, text=True)
        self.make_fresh(app)
        self.assertFalse(config.exists())
        self.assertFalse((self.tmp / "side/.kept-sign-in/pr-1").exists())

    @_fork_case
    def test_remove_resets_the_fresh_copys_tcc_rows(self):
        ident = self.make_fresh(self.nightly_with_helper())
        (self.tmp / "tcc.log").write_text("")
        subprocess.run(["bash", str(remake.SCRIPT), "remove", "pr-1"], env=self.env, check=True, capture_output=True,
                       text=True)
        tcc = (self.tmp / "tcc.log").read_text()
        self.assertIn(f"reset All {ident['bundle']}", tcc)
        self.assertIn(f"reset All {ident['helper']}", tcc)


# The inherited tests run once, in their own file.
for _name in [n for n in dir(remake.SideInstanceRemakeTests) if n.startswith("test_")]:
    setattr(SideInstanceFreshTests, _name, None)

if __name__ == "__main__":
    unittest.main()
