"""The Mac app review.sh pairs the phones with is a build of the hand-off's own tag, and a new build replaces it.

cmux-next-ios/scripts/review.sh installs a tagged Mac app and proves each iPhone links with it. Phone and Mac
find each other only inside one build space (`dev:<tag>`, skills/cmux-dev-workflow/references/dev-build-spaces.md),
and a Mac app's space is baked in when it is built: cmux-next-ios/scripts/review_mac.py `space` reads it from the
app's Info.plist. Two faults kept a hand-off BLOCKED on every phone, retry after retry (2026-12-11):

1. A head that changes nothing in the Mac app builds its merge base. That build was asked for under any tag, so
   the fleet answered with a job another lane had made for another tag. Installed at this tag's path it was still
   the other tag's app, in the other tag's space: each phone ended "the app's build space is 'dev:<tag>', not the
   tagged Mac's 'dev:<other>'".
2. The tag's install record is "<head> <job>", and only the head was compared: once a build of this tag existed
   for the same head (another job), the wrong app counted as already installed and stayed.

Now the base's build is asked for under the hand-off's own tag; a job whose app is in another space (a saved
one from before, which every rerun resumed) is set aside before it is published and a build for this tag
submitted, once; only an app in `dev:<tag>` is installed; and a record of another job replaces the app.

A stand-in fleet client and `ditto` replace the fleet and the macOS copy, so this runs on Linux; no app is
launched and no phone is touched.
Run: python3 tests/test_ios_review_mac_build_space.py
"""
import concurrent.futures
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[1]
REVIEW = ROOT / "cmux-next-ios/scripts/review.sh"
MAC_PY = ROOT / "cmux-next-ios/scripts/review_mac.py"
TAG = "handoff-tag"
OTHER_TAG = "another-lane"
SHA = "a" * 40
BASE = "b" * 40
# macOS's own bash (3.2) where it exists: review.sh runs under it.
BASH = "/bin/bash" if os.path.exists("/bin/bash") else "bash"

# The fleet as review.sh sees it. `build`: an ask that takes any tag's equal build is answered with the job
# another tag already made; an ask for this tag gets this tag's job (`always-other`: a fleet that answers every
# ask with the other tag's). `artifact` hands out that job's app.
FLEET = """#!/bin/sh
dir="${FAKE_FLEET_DIR:-$(dirname "$0")}"
zips="${FAKE_ZIPS_DIR:-$dir}"
case "$1" in
  build)
    printf '%s\\n' "$*" >>"$dir/builds"
    job=own-job
    case " $* " in *" --any-tag "*) job=other-job ;; esac
    [ ! -f "$dir/always-other" ] || job=other-job
    printf '{"id": "%s"}\\n' "$job" ;;
  wait) printf '{"state": "done"}\\n' >"$4" ;;
  artifact) cp "$zips/$2.zip" "$3" ;;
  publish-hq) printf '%s\\n' "$2" >>"$dir/published" ;;
  status) printf '{"state": "done"}\\n' ;;
esac
"""

# macOS's ditto, as review.sh uses it: `-x -k ZIP DIR` unpacks, `SRC DST` copies a bundle.
DITTO = """#!/bin/sh
if [ "$1" = -x ]; then
  exec python3 -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' "$3" "$4"
fi
exec cp -R "$1" "$2"
"""


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def app_plist(tag):
    return plistlib.dumps({
        "CFBundleIdentifier": "com.cmuxterm.app.debug." + tag.replace("-", "."),
        "LSEnvironment": {"CMUX_TAG": tag, "CMUX_SOCKET_PATH": f"/tmp/cmux-debug-{tag}.sock"},
    })


def _make_shared_tools(base_dir: Path) -> tuple[Path, Path, Path]:
    bin_dir = base_dir / "bin"
    zips_dir = base_dir / "zips"
    bin_dir.mkdir(parents=True, exist_ok=True)
    zips_dir.mkdir(parents=True, exist_ok=True)
    cmux_ci = bin_dir / "cmux-ci"
    ditto = bin_dir / "ditto"
    for path, text in ((cmux_ci, FLEET), (ditto, DITTO)):
        path.write_text(text)
        path.chmod(0o755)
    for job, tag in (("own-job", TAG), ("other-job", OTHER_TAG)):
        with zipfile.ZipFile(zips_dir / f"{job}.zip", "w") as z:
            z.writestr(f"cmux DEV {tag}.app/Contents/Info.plist", app_plist(tag))
            z.writestr(f"cmux DEV {tag}.app/Contents/job", job)
    return cmux_ci, bin_dir, zips_dir


class Handoff:
    """One hand-off's folders: the fleet's jobs, the tag's state and the home the Mac app is installed in."""

    def __init__(self, temp, shared_tools=None):
        self.root = Path(temp)
        self.fleet = self.root / "fleet"
        self.tag_state = self.root / "state"
        self.state = self.tag_state / SHA
        self.home = self.root / "home"
        self.app = self.home / f"Library/Developer/Xcode/DerivedData/cmux-{TAG}/Build/Products/Debug/cmux DEV {TAG}.app"
        for folder in (self.fleet, self.state, self.home):
            folder.mkdir(parents=True)
        if shared_tools is not None:
            self._cmux_ci, self._bin_dir, self._zips_dir = shared_tools
        else:
            self._cmux_ci, self._bin_dir, self._zips_dir = _make_shared_tools(self.root / "tools")

    def zip_bytes(self, job):
        return (self._zips_dir / f"{job}.zip").read_bytes()

    def install(self, job, tag, record):
        """An app this tool installed at the tag's path earlier, and its install record."""
        (self.app / "Contents").mkdir(parents=True)
        (self.app / "Contents/Info.plist").write_bytes(app_plist(tag))
        (self.app / "Contents/job").write_text(job)
        (self.tag_state / "mac-installed").write_text(record)

    def run(self, steps):
        script = f"""set -uo pipefail
source "{REVIEW}"
HOME="{self.home}" SLUG={TAG} SHA={SHA} STATE="{self.state}" TAG_STATE="{self.tag_state}" WORKSPACE=w
mac_quit_installed() {{ echo QUIT_CALLED; }}
if {steps}; then echo RESULT=OK; else echo "RESULT=$REPORT_MAC"; fi
echo "JOB=$MAC_JOB\""""
        env = dict(
            os.environ,
            CMUX_CI=str(self._cmux_ci),
            FAKE_FLEET_DIR=str(self.fleet),
            FAKE_ZIPS_DIR=str(self._zips_dir),
            PATH=f"{self._bin_dir}:{os.environ['PATH']}",
        )
        return subprocess.run([BASH, "-c", script], capture_output=True, text=True, env=env, timeout=120)

    def installed_job(self):
        return (self.app / "Contents/job").read_text() if self.app.is_dir() else None

    def installed_space(self):
        r = subprocess.run(["python3", str(MAC_PY), "space", str(self.app)], capture_output=True, text=True, timeout=60)
        return r.stdout.strip()

    def builds(self):
        return (self.fleet / "builds").read_text().splitlines() if (self.fleet / "builds").exists() else []

    def published(self):
        return (self.fleet / "published").read_text().split() if (self.fleet / "published").exists() else []


class BaseBuildIsThisTagsTests(unittest.TestCase):
    """A head that changes nothing in the Mac app builds its base ($STATE/mac-ref): for this tag."""

    HANDOFF = "fleet_submit_mac && fleet_finish_mac && mac_install"

    @classmethod
    def setUpClass(cls):
        cls._shared_dir = Path(tempfile.mkdtemp(prefix="review-mac-base-"))
        cls._shared_tools = _make_shared_tools(cls._shared_dir)
        scenarios = ("base_build", "saved_other_tag", "always_other", "head_build")
        workers = min(_usable_cpus(), len(scenarios), 8)
        if workers >= 2:
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
                cls._results = dict(pool.map(cls._run_scenario, scenarios))
        else:
            cls._results = dict(cls._run_scenario(name) for name in scenarios)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls._shared_dir, ignore_errors=True)

    @classmethod
    def _run_scenario(cls, name):
        with tempfile.TemporaryDirectory(prefix=f"review-mac-{name}-") as temp:
            h = Handoff(temp, shared_tools=cls._shared_tools)
            if name == "base_build":
                (h.state / "mac-ref").write_text(BASE + "\n")
                r = h.run(cls.HANDOFF)
            elif name == "saved_other_tag":
                (h.state / "mac-ref").write_text(BASE + "\n")
                (h.state / "cmux-job").write_text("other-job\n")
                (h.state / "cmux-terminal.json").write_text('{"state": "done"}\n')
                h.install("other-job", OTHER_TAG, f"{SHA} other-job\n")
                r = h.run(cls.HANDOFF)
            elif name == "always_other":
                (h.fleet / "always-other").write_text("")
                (h.state / "mac-ref").write_text(BASE + "\n")
                r = h.run(cls.HANDOFF)
            elif name == "head_build":
                (h.state / "mac-ref").write_text(SHA + "\n")
                r = h.run(cls.HANDOFF)
            else:
                raise AssertionError(f"unknown scenario: {name}")
            mac_installed = h.tag_state / "mac-installed"
            cmux_job = h.state / "cmux-job"
            return name, {
                "r": r,
                "builds": h.builds(),
                "installed_job": h.installed_job(),
                "installed_space": h.installed_space() if h.app.is_dir() else "",
                "mac_installed_exists": mac_installed.exists(),
                "mac_installed_split": mac_installed.read_text().split() if mac_installed.exists() else [],
                "cmux_job": cmux_job.read_text().strip() if cmux_job.exists() else "",
                "published": h.published(),
            }

    def test_a_base_build_is_asked_for_this_tag_and_installed_in_its_space(self):
        d = self._results["base_build"]
        r = d["r"]
        self.assertIn("RESULT=OK", r.stdout, r.stderr)
        self.assertEqual(len(d["builds"]), 1, d["builds"])
        ask = d["builds"][0].split()
        # The base's commit, so its compile caches still serve, as this tag's own build.
        self.assertEqual(ask[ask.index("--ref") + 1], BASE)
        self.assertEqual(ask[ask.index("--tag") + 1], TAG)
        self.assertNotIn("--any-tag", ask)
        self.assertEqual(d["installed_job"], "own-job")
        self.assertEqual(d["installed_space"], f"dev:{TAG}")
        self.assertEqual(d["mac_installed_split"], [SHA, "own-job"])
        self.assertEqual(d["published"], ["own-job"])

    def test_a_saved_job_of_another_tag_is_set_aside_and_one_for_this_tag_installed(self):
        # The state a run before this fix left behind: the head's saved job is the other tag's, and its app
        # is installed at this tag's path under a record of this head. A rerun resumes that job.
        d = self._results["saved_other_tag"]
        r = d["r"]
        self.assertIn("RESULT=OK", r.stdout, r.stderr)
        self.assertIn(f"dev:{OTHER_TAG}", r.stdout)
        self.assertIn("JOB=own-job", r.stdout)
        self.assertEqual(d["cmux_job"], "own-job")
        self.assertEqual(len(d["builds"]), 1, d["builds"])
        self.assertNotIn("--any-tag", d["builds"][0].split())
        # The other tag's job is not published as this hand-off's build.
        self.assertEqual(d["published"], ["own-job"])
        # This tool's own tagged app is quit, then replaced.
        self.assertIn("QUIT_CALLED", r.stdout)
        self.assertEqual(d["installed_job"], "own-job")
        self.assertEqual(d["installed_space"], f"dev:{TAG}")
        self.assertEqual(d["mac_installed_split"], [SHA, "own-job"])

    def test_another_tags_build_is_never_installed_at_this_tags_path(self):
        # A fleet that answers every ask with the other tag's job: a blocker that names both spaces, and no app.
        d = self._results["always_other"]
        r = d["r"]
        self.assertIn("RESULT=BLOCKED", r.stdout, r.stderr)
        self.assertIn(f"dev:{OTHER_TAG}", r.stdout)
        self.assertIn(f"dev:{TAG}", r.stdout)
        self.assertIsNone(d["installed_job"])
        self.assertFalse(d["mac_installed_exists"])
        self.assertEqual(d["published"], [])
        # One more ask after the first answer, not a loop.
        self.assertEqual(len(d["builds"]), 2, d["builds"])

    def test_a_head_build_is_this_tags_too(self):
        d = self._results["head_build"]
        r = d["r"]
        self.assertIn("RESULT=OK", r.stdout, r.stderr)
        self.assertNotIn("--any-tag", d["builds"][0].split())
        self.assertEqual(d["installed_space"], f"dev:{TAG}")


class InstallRecordJobTests(unittest.TestCase):
    """$TAG_STATE/mac-installed is "<head> <job>": the installed app is this run's only when both match."""

    @classmethod
    def setUpClass(cls):
        cls._shared_dir = Path(tempfile.mkdtemp(prefix="review-mac-install-"))
        cls._shared_tools = _make_shared_tools(cls._shared_dir)
        scenarios = ("another_job", "no_job", "same_head_job", "other_tag_app", "not_installed_by_tool")
        workers = min(_usable_cpus(), len(scenarios), 8)
        if workers >= 2:
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
                cls._results = dict(pool.map(cls._run_scenario, scenarios))
        else:
            cls._results = dict(cls._run_scenario(name) for name in scenarios)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls._shared_dir, ignore_errors=True)

    @classmethod
    def _run_install(cls, record, job="own-job"):
        with tempfile.TemporaryDirectory(prefix="review-mac-inst-") as temp:
            h = Handoff(temp, shared_tools=cls._shared_tools)
            h.install("earlier-job", TAG, record)
            (h.state / "cmux.zip").write_bytes(h.zip_bytes(job))
            r = h.run(f"MAC_JOB={job}; mac_install")
            return r, h.installed_job(), (h.tag_state / "mac-installed").read_text().split()

    @classmethod
    def _run_scenario(cls, name):
        if name == "another_job":
            return name, cls._run_install(f"{SHA} earlier-job\n")
        if name == "no_job":
            return name, cls._run_install(f"{SHA}\n")
        if name == "same_head_job":
            return name, cls._run_install(f"{SHA} own-job\n")
        if name == "other_tag_app":
            return name, cls._run_install(f"{SHA} earlier-job\n", job="other-job")
        if name == "not_installed_by_tool":
            with tempfile.TemporaryDirectory(prefix="review-mac-notinst-") as temp:
                h = Handoff(temp, shared_tools=cls._shared_tools)
                h.install("earlier-job", TAG, "")
                (h.tag_state / "mac-installed").unlink()
                (h.state / "cmux.zip").write_bytes(h.zip_bytes("own-job"))
                r = h.run("MAC_JOB=own-job; mac_install")
                return name, (r, h.installed_job(), [])
        raise AssertionError(f"unknown scenario: {name}")

    def test_the_same_head_from_another_job_is_quit_and_replaced(self):
        r, installed, record = self._results["another_job"]
        self.assertIn("RESULT=OK", r.stdout, r.stderr)
        self.assertIn("QUIT_CALLED", r.stdout)
        self.assertEqual(installed, "own-job")
        self.assertEqual(record, [SHA, "own-job"])

    def test_a_record_that_names_no_job_is_replaced(self):
        r, installed, record = self._results["no_job"]
        self.assertIn("RESULT=OK", r.stdout, r.stderr)
        self.assertIn("QUIT_CALLED", r.stdout)
        self.assertEqual(installed, "own-job")
        self.assertEqual(record, [SHA, "own-job"])

    def test_the_same_head_and_job_is_reused(self):
        r, installed, record = self._results["same_head_job"]
        self.assertIn("RESULT=OK", r.stdout, r.stderr)
        self.assertNotIn("QUIT_CALLED", r.stdout)
        self.assertEqual(installed, "earlier-job")
        self.assertEqual(record, [SHA, "own-job"])

    def test_another_tags_app_never_replaces_this_tags(self):
        # The installer's own check, whatever handed it the artifact.
        r, installed, record = self._results["other_tag_app"]
        self.assertIn("RESULT=BLOCKED", r.stdout, r.stderr)
        self.assertIn(f"dev:{OTHER_TAG}", r.stdout)
        self.assertNotIn("QUIT_CALLED", r.stdout)
        self.assertEqual(installed, "earlier-job")
        self.assertEqual(record, [SHA, "earlier-job"])

    def test_an_app_this_tool_did_not_install_is_still_refused(self):
        r, installed, _ = self._results["not_installed_by_tool"]
        self.assertIn("RESULT=BLOCKED", r.stdout, r.stderr)
        self.assertIn("did not install", r.stdout)
        self.assertNotIn("QUIT_CALLED", r.stdout)
        self.assertEqual(installed, "earlier-job")


if __name__ == "__main__":
    unittest.main()
