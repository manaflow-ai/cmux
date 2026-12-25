"""gh-merge-green's public-scan step (scripts/ci/public_scan_fresh.py, from cmux-infra): a line the head's public-scan excused as already
public must still be public at the public tip when the merge happens (2026-12-13: a line excused at 18:23:59Z left
public cmux at 18:25:42Z, and the change merged at 18:31:27Z on the stale excuse). Placeholders only: the fixture's
hit is a made-up name, and its text never reaches a log."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / "scripts/ci/public_scan_fresh.py"

PUB = "example-org/public-repo"
SNAP, TIP = "1" * 40, "2" * 40
LINE = 'HOST = "placeholder-box-7"'
PATH = "scripts/ci/example.py"


def key(line):
    return hashlib.sha256(re.sub(r"\d+", "0", line).encode()).hexdigest()


def scan_log(entries=((PATH, LINE, "scripts/ci/example.py:2"),), snap=SNAP, manifest=True):
    """A public-scan job log as GitHub serves it: a timestamp before each line."""
    lines = []
    if manifest:
        lines.append(f"public_scan: excused-manifest v1 public-snapshot {PUB} main {snap} count {len(entries)}")
        lines += [f"public_scan: excused-manifest v1 excused {p} {key(l)} {where}" for p, l, where in entries]
    lines.append(f"public_scan: 0 hit(s) in the files published at abcdef012345 ({len(entries)} excused: already public in cmux)")
    return "".join(f"2026-12-13T18:24:0{i}.0000000Z {l}\n" for i, l in enumerate(lines))


def checks(conclusion="success", name="public-scan"):
    return [{"check_runs": [{"id": 77, "name": name, "status": "completed", "conclusion": conclusion}]}]


class FakeGh:
    """A gh on PATH answering from ROUTES (a substring of the joined argv -> stdout, or None for a 404); every call
    is logged, and an unknown call fails, so a test sees each read the helper makes."""

    def __init__(self, directory, routes):
        self.dir = Path(directory)
        self.calls = self.dir / "gh-calls"
        (self.dir / "routes.json").write_text(json.dumps(routes))
        gh = self.dir / "gh"
        gh.write_text(
            f"#!{sys.executable}\n"
            "import json, os, sys\n"
            "argv = ' '.join(sys.argv[1:])\n"
            "open(os.environ['FAKE_GH_CALLS'], 'a').write(argv + '\\n')\n"
            "routes = json.load(open(os.environ['FAKE_GH_ROUTES']))\n"
            "for k in sorted(routes, key=len, reverse=True):\n"
            "    if k in argv:\n"
            "        if routes[k] is None:\n"
            "            sys.stderr.write('gh: Not Found (HTTP 404)\\n'); sys.exit(1)\n"
            "        sys.stdout.write(routes[k]); sys.exit(0)\n"
            "sys.stderr.write('unexpected gh call: ' + argv + '\\n'); sys.exit(2)\n")
        gh.chmod(0o755)
        self.env = {**os.environ, "PATH": f"{self.dir}{os.pathsep}{os.environ['PATH']}",
                    "FAKE_GH_ROUTES": str(self.dir / "routes.json"), "FAKE_GH_CALLS": str(self.calls)}

    def read_calls(self):
        return self.calls.read_text().splitlines() if self.calls.exists() else []


def routes(log, tip=TIP, public_text=None, compare_files=(PATH,), compare_status="ahead", job=77):
    r = {f"actions/jobs/{job}/logs": log, f"repos/{PUB}/commits/main": tip + "\n",
         f"repos/{PUB}/compare/{SNAP}...{tip}": json.dumps(
             {"status": compare_status, "files": [{"filename": f} for f in compare_files]})}
    r[f"repos/{PUB}/contents/{PATH}?ref={tip}"] = public_text
    return r


class MergeStep(unittest.TestCase):
    """gh-merge-green runs the check right before it merges and refuses on a stale excuse."""

    def test_gh_merge_green_refuses_a_stale_excuse_before_merging(self):
        # The merge fixture (its gh, its env) from tests/test_gh_merge_green.py.
        spec = importlib.util.spec_from_file_location("gh_merge_green_tests", ROOT / "tests/test_gh_merge_green.py")
        merge_tests = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(merge_tests)
        self.assertTrue(HELPER.is_file(), f"{HELPER} comes from cmux-infra (cmux/scripts/ci)")
        for public_text, merged in (("VALUE = 1\n", False), ('HOST = "placeholder-box-7"\n', True)):
            with self.subTest(merged=merged), tempfile.TemporaryDirectory() as d:
                sub = Path(d) / "fresh-gh"
                sub.mkdir()
                # The fixture's extra check runs are numbered from 2.
                fake = FakeGh(sub, routes(scan_log(), public_text=public_text, job=2))
                # The helper's gh calls go to FakeGh; every other gh call to the merge fixture's gh.
                python = Path(d) / "python3"
                python.write_text(
                    "#!/bin/sh\n"
                    "case \"$1\" in */public_scan_fresh.py) "
                    f"PATH={fake.dir}:$PATH FAKE_GH_ROUTES={fake.dir}/routes.json FAKE_GH_CALLS={fake.calls} "
                    f"exec {sys.executable} \"$@\";; esac\n"
                    f"exec {sys.executable} \"$@\"\n")
                python.chmod(0o755)
                case = merge_tests.InstalledHelperRegression()
                marker = Path(d) / "merged"
                r = case.run_helper(d, marker, base="main",
                                    extra_checks=(("public-scan", "completed", "success"),))
                self.assertEqual(marker.exists(), merged, r.stdout + r.stderr)
                if not merged:
                    self.assertNotEqual(r.returncode, 0)
                    self.assertIn("scripts/ci/example.py:2: excused as already public", r.stderr)


if __name__ == "__main__":
    unittest.main()
