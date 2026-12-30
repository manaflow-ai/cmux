#!/usr/bin/env python3
"""side-instance.sh: a spare copy that was killed part way does not stay for good.

`spare` and `clone` take the next free NAME-fN, and a killed one left its folder half made with nothing pointing at it, so
the next took the next number: one build Mac held 165 of them. Now `spare` and `remove` take the ones nobody uses along,
`leftovers` lists them, and a spare no longer ends with the job that started it. Every reason to keep a folder has a case.
"""
from __future__ import annotations

import os
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "cmux-next" / "side-instance.sh"
sys.path.insert(0, str(ROOT / "tests"))
from test_side_instance_half_made import BUDDY  # noqa: E402  (a stand-in for PlistBuddy)


class SpareLeftovers(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="side-spare-")).resolve()
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        for name, body in {"PlistBuddy": BUDDY, "codesign": "#!/bin/sh\nexit 0\n", "xattr": "#!/bin/sh\nexit 0\n",
                           "defaults": "#!/bin/sh\nexit 0\n", "lsof": "#!/bin/sh\necho p1\necho n/dev/null\n"}.items():
            self.tool(name, body)
        self.side = self.tmp / "side"
        self.env = {**os.environ, "HOME": str(self.tmp / "home"), "CMUX_SIDE_ROOT": str(self.side), "CMUX_SIDE_SPARE": "0",
                    "SIDE_INSTANCE_PLISTBUDDY": str(self.bin / "PlistBuddy"), "PATH": f"{self.bin}:{os.environ['PATH']}"}
        app = self.tmp / "built.app"
        (app / "Contents/MacOS").mkdir(parents=True)
        with open(app / "Contents/Info.plist", "wb") as f:
            plistlib.dump({"CFBundleIdentifier": "com.cmuxterm.app.debug.x", "CFBundleExecutable": "cmux",
                           "CFBundleVersion": "1", "LSEnvironment": {"CMUX_TAG": "x"}}, f)
        made = self.run_script("make", "warm-x", "--from", str(app), "--spare")
        self.assertEqual(made.returncode, 0, made.stderr)

    def tool(self, name: str, body: str) -> None:
        (self.bin / name).write_text(body)
        (self.bin / name).chmod(0o755)

    def run_script(self, *args: str, **env: str) -> subprocess.CompletedProcess:
        return subprocess.run(["bash", str(SCRIPT), *args], env={**self.env, **env}, capture_output=True, text=True, timeout=60)

    def half(self, name: str, age_s: int = 7200, maker: int | None = None, bundle: str = "", state: str = "state=making\n") -> Path:
        d = self.side / name
        for sub in ("config", "web-overlay", "web-slot", "live-code", f"cmux {name}.app/Contents"):
            (d / sub).mkdir(parents=True)
        marker = d / ".side-instance"
        marker.write_text(f"app={d}/cmux {name}.app\n{state}" + (f"maker={maker}\n" if maker else "")
                          + f"bundle={bundle}\nkey=\nhelper=\n")
        os.utime(marker, (time.time() - age_s,) * 2)
        return d

    def leftovers(self) -> list[str]:
        p = self.run_script("leftovers", "warm-x")
        self.assertEqual(p.returncode, 0, p.stderr)
        return sorted(Path(x).name for x in p.stdout.splitlines())

    @staticmethod
    def dead_pid() -> int:
        p = subprocess.Popen(["true"])
        p.wait()
        return p.pid

    def test_a_killed_spare_is_listed_and_goes_with_the_next_one(self) -> None:
        for n in range(1, 6):
            self.half(f"warm-x-f{n}")
        self.half("warm-x-f6", age_s=0, maker=self.dead_pid())
        self.assertEqual(self.leftovers(), [f"warm-x-f{n}" for n in range(1, 7)])
        self.assertTrue((self.side / "warm-x-f1").is_dir(), "listing removes nothing")
        made = self.run_script("spare", "warm-x")
        self.assertEqual(made.returncode, 0, made.stderr)
        self.assertIn("removed 6 half-made copies", made.stdout)
        self.assertEqual(sorted(p.name for p in self.side.iterdir() if p.name != "builds"), ["warm-x", "warm-x-f7"])
        self.assertIn("spare_for=warm-x\n", (self.side / "warm-x-f7/.side-instance").read_text())
        self.assertEqual(self.leftovers(), [])

    def test_a_folder_with_any_doubt_stays(self) -> None:
        self.half("warm-x-f1", age_s=60)  # no maker named, and young: an older script may be making it
        self.half("warm-x-f2", maker=os.getpid())  # its maker lives
        self.half("warm-x-f3", bundle="com.cmuxterm.app.debug.x.side-1")  # it replaces a copy that had data
        self.half("warm-x-f4", state="")  # finished
        (self.half("warm-x-f5") / "notes.txt").write_text("someone's file")
        (self.half("warm-x-f6") / "home").mkdir()
        self.half("warm-x-fast")
        self.half("warm-xy-f1")  # another NAME's
        elsewhere = self.half("warm-x-f7")
        marker = elsewhere / ".side-instance"
        marker.write_text(marker.read_text().replace(str(elsewhere), str(self.tmp)))
        os.utime(marker, (time.time() - 7200,) * 2)
        (self.side / "warm-x-f8").symlink_to(self.half("other"))
        self.half("warm-x-f9")
        self.half("warm-x-f91")
        self.tool("lsof", f"#!/bin/sh\necho p9\necho 'n{self.side}/warm-x-f91/cmux warm-x-f91.app/Contents/x'\n")
        self.half("warm-x-f10")
        user = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)", f"{self.side}/warm-x-f10/x"])
        self.addCleanup(user.wait)
        self.addCleanup(user.kill)
        self.assertEqual(self.leftovers(), ["warm-x-f9"])
        before = {p.name for p in self.side.iterdir()}
        self.assertEqual(self.run_script("remove", "warm-x").returncode, 0)
        self.assertEqual(before - {p.name for p in self.side.iterdir()}, {"warm-x", "warm-x-f9"})

    def test_what_a_killed_sweep_left_goes_with_the_next_one(self) -> None:
        gone = self.dead_pid()
        aside = self.half("warm-x-f1").rename(self.side / f"warm-x-f1.gone-{gone}")
        cut = self.half("warm-x-f2").rename(self.side / f"warm-x-f2.gone-{gone}")
        (cut / ".side-instance").unlink()  # killed part way: the marker went first
        shutil.rmtree(cut / "config")
        self.half("warm-x-f3").rename(self.side / f"warm-x-f3.gone-{os.getpid()}")  # its sweep still runs
        (self.half("warm-x-f4").rename(self.side / f"warm-x-f4.gone-{gone}") / "notes.txt").write_text("someone's file")
        held = self.half("warm-x-f5").rename(self.side / f"warm-x-f5.gone-{gone}")
        used = self.half("warm-x-f6", state="")  # a copy in use keeps itself, not what was once under its number
        self.half("warm-x-f16").rename(self.side / f"warm-x-f6.gone-{gone}")
        self.tool("lsof", f"#!/bin/sh\necho p9\necho 'n{held}/x'\necho 'n{used}/x'\n")
        takes = [aside.name, cut.name, f"warm-x-f6.gone-{gone}"]
        self.assertEqual(self.leftovers(), takes)
        before = {p.name for p in self.side.iterdir()}
        self.assertEqual(self.run_script("remove", "warm-x").returncode, 0)
        self.assertEqual(before - {p.name for p in self.side.iterdir()}, {"warm-x", *takes})

    def test_a_sweep_killed_between_the_move_and_the_removal_is_finished_by_the_next(self) -> None:
        self.half("warm-x-f1")
        self.tool("rm", '#!/bin/sh\ncase "$*" in *.gone-*) kill -9 $PPID; exit 1 ;; esac\nexec /bin/rm "$@"\n')
        self.assertNotEqual(self.run_script("spare", "warm-x").returncode, 0)
        left = [p.name for p in self.side.iterdir() if ".gone-" in p.name]
        self.assertEqual([x.split(".gone-")[0] for x in left], ["warm-x-f1"])
        (self.bin / "rm").unlink()
        self.assertEqual(self.leftovers(), left)
        shutil.rmtree(self.side / "warm-x-f2")  # the spare that sweep followed; with it current, `spare` does nothing
        again = self.run_script("spare", "warm-x")
        self.assertEqual(again.returncode, 0, again.stderr)
        self.assertIn("removed 1 half-made copies", again.stdout)
        self.assertEqual(sorted(p.name for p in self.side.iterdir()), ["warm-x", "warm-x-f1"])

    def swept_with(self, text: str | None, link: bool = False) -> tuple[str, bool]:
        """(what a `spare` said, whether both leftovers are still there) on a Mac whose skip file holds TEXT."""
        kept = [self.half("warm-x-f1"), self.half("warm-x-f2").rename(self.side / f"warm-x-f2.gone-{self.dead_pid()}")]
        skip = self.tmp / "home/.config/cmux-side/sweep-skip"
        skip.parent.mkdir(parents=True)
        if link:
            skip.symlink_to(self.tmp / "nowhere")
        elif text is not None:
            skip.write_text(text)
        p = self.run_script("spare", "warm-x")
        self.assertEqual(p.returncode, 0, p.stderr)
        there = [d.is_dir() for d in kept]
        self.assertEqual(len(set(there)), 1, there)
        if there[0]:
            self.assertLessEqual({d.name for d in kept}, set(self.leftovers()))  # still listed
        return p.stdout, there[0]

    def test_a_mac_with_a_skip_file_removes_nothing_and_says_why(self) -> None:
        said, kept = self.swept_with("2026-12-26 the owner of these folders is not known yet\n")
        self.assertTrue(kept)
        self.assertIn("half-made copies stay on this Mac", said)
        self.assertIn(": 2026-12-26 the owner of these folders is not known yet", said)

    def test_a_skip_file_with_no_date_and_reason_still_keeps_them(self) -> None:
        said, kept = self.swept_with("later\n")
        self.assertTrue(kept)
        self.assertIn("no date and reason in it", said)

    def test_an_empty_skip_file_still_keeps_them(self) -> None:
        self.assertTrue(self.swept_with("")[1])

    def test_a_skip_file_that_links_to_nothing_still_keeps_them(self) -> None:
        self.assertTrue(self.swept_with(None, link=True)[1])

    def test_with_no_skip_file_they_go(self) -> None:
        said, kept = self.swept_with(None)
        self.assertFalse(kept)
        self.assertNotIn("stay on this Mac", said)

    def test_no_answer_about_open_files_keeps_them_all(self) -> None:
        self.half("warm-x-f1")
        self.tool("lsof", "#!/bin/sh\nexit 1\n")
        self.assertEqual(self.leftovers(), [])

    def test_a_spare_outlives_the_job_that_started_it(self) -> None:
        self.tool("codesign", "#!/bin/sh\nsleep 0.5\nexit 0\n")
        job = subprocess.Popen(["bash", "-c", f'"$0" "$@"; sleep 60', "bash", str(SCRIPT), "make", "warm-x", "--from",
                                str(self.tmp / "built.app"), "--spare"], env={**self.env, "CMUX_SIDE_SPARE": "1"},
                               start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.addCleanup(job.wait)
        pid = self.side / "warm-x/spare.pid"
        self.wait(pid.exists)
        os.killpg(job.pid, signal.SIGKILL)
        spare = self.side / "warm-x-f1/.side-instance"
        self.wait(lambda: spare.exists() and "spare_for=warm-x" in spare.read_text())
        self.wait(lambda: not pid.exists())

    def wait(self, ready) -> None:
        end = time.time() + 40
        while not ready():
            self.assertLess(time.time(), end, "not in 40 s")
            time.sleep(0.05)


if __name__ == "__main__":
    unittest.main()
