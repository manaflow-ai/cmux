#!/usr/bin/env python3
"""A side instance's own bundled CLI talks to the copy, never to the caller's acpmux.

Chat-move readback runs 46212427562 and 46217165940 failed "no acpmux daemon at /tmp/acpmux-501/<hash>.sock": the
copy's `cmux` ran with the runner's ACPMUX_HOME/ACPMUX_SOCKET and no CMUX_SOCKET_PATH, so it never asked the copy's
app which daemon its chats use. cmux#66509 fixed that one script. side-instance.sh now scopes the copy's CLI
(`env`, `cli-env`, `cli`), and every scripts/measure script that launches a copy evals that first.
PlistBuddy is a stand-in, so this runs anywhere with bash and python3.
"""

import os
import plistlib
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from runpy import run_path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/side-instance.sh"
FOREIGN = ("ACPMUX_HOME", "ACPMUX_SOCKET", "ACPMUX_SESSION_ID", "CMUX_CI_SIGNIN_FILE")

# Only `Print :CFBundleIdentifier PLIST`, the call cli_env makes.
BUDDY = """#!/usr/bin/env python3
import plistlib, sys
key = sys.argv[2].split(" ", 1)[1].lstrip(":")
print(plistlib.load(open(sys.argv[-1], "rb"))[key])
"""


class SideInstanceCliEnvTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="side-instance-cli-env-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        root = self.tmp / "side"
        buddy = self.tmp / "PlistBuddy"
        buddy.write_text(BUDDY)
        buddy.chmod(0o755)
        self.app = self.tmp / "copy.app"
        (self.app / "Contents/Resources/bin").mkdir(parents=True)
        with open(self.app / "Contents/Info.plist", "wb") as f:
            plistlib.dump({"CFBundleIdentifier": "com.cmuxterm.app.nightly.side-t", "CFBundleExecutable": "cmux"}, f)
        cli = self.app / "Contents/Resources/bin/cmux"
        cli.write_text('#!/usr/bin/env bash\necho "args=$*"; env | sort\n')
        cli.chmod(0o755)
        self.sock = str(self.tmp / "side/t/control.sock")
        (root / "t").mkdir(parents=True)
        (root / "t/.side-instance").write_text(f"app={self.app}\nsocket={self.sock}\n")
        self.env = {**os.environ, "HOME": str(self.tmp / "home"), "CMUX_SIDE_ROOT": str(root),
                    "SIDE_INSTANCE_PLISTBUDDY": str(buddy),
                    **{k: f"/runner/{k.lower()}" for k in FOREIGN}}

    def run_side(self, *args: str) -> str:
        done = subprocess.run(["bash", str(SCRIPT), *args], env=self.env, capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout

    def test_cli_env_unsets_the_callers_acpmux_and_names_the_copys_socket(self):
        script = self.run_side("cli-env", "t") + 'env | sort\n'
        done = subprocess.run(["bash", "-c", script], env=self.env, capture_output=True, text=True, timeout=60)
        seen = dict(line.split("=", 1) for line in done.stdout.splitlines() if "=" in line)
        for key in FOREIGN:
            self.assertNotIn(key, seen)
        self.assertEqual(seen["CMUX_SOCKET_PATH"], self.sock)
        self.assertEqual(seen["CMUX_BUNDLE_ID"], "com.cmuxterm.app.nightly.side-t")

    def test_env_carries_the_cli_scoping_too(self):
        out = self.run_side("env", "t")
        self.assertIn("unset " + " ".join(FOREIGN), out)
        self.assertIn("CMUX_SOCKET_PATH=", out)

    def test_cli_runs_the_copys_cmux_with_that_environment(self):
        out = self.run_side("cli", "t", "--", "app", "health", "--json")
        self.assertIn("args=app health --json", out)
        self.assertIn(f"CMUX_SOCKET_PATH={self.sock}", out)
        for key in FOREIGN:
            self.assertNotIn(f"{key}=", out)

    def test_cloud_move_matrix_keeps_only_the_selected_copys_acpmux_home(self):
        cli_type = run_path(str(ROOT / "scripts/measure/cloud-move-matrix.py"))["Cli"]
        bundle_id = "com.cmuxterm.app.nightly.side-t"
        copy_home = str(self.tmp / "copy-acpmux")
        for shell_bundle, expected_home in ((bundle_id, copy_home), ("other-copy", None), (None, None)):
            with self.subTest(shell_bundle=shell_bundle):
                env = {**self.env, "ACPMUX_HOME": copy_home}
                env.pop("CMUX_BUNDLE_ID", None)
                if shell_bundle is not None:
                    env["CMUX_BUNDLE_ID"] = shell_bundle
                with patch.dict(os.environ, env, clear=True):
                    cli = cli_type(self.app, self.sock, self.tmp)
                self.assertEqual(cli.env.get("ACPMUX_HOME"), expected_home)
                self.assertEqual(cli.env["CMUX_BUNDLE_ID"], bundle_id)
                self.assertEqual(cli.env["CMUX_SOCKET_PATH"], self.sock)
                for key in ("ACPMUX_SOCKET", "ACPMUX_SESSION_ID", "CMUX_CI_SIGNIN_FILE"):
                    self.assertNotIn(key, cli.env)

    def test_every_measure_script_scopes_the_copys_cli_before_it_launches_a_copy(self):
        launch = re.compile(r'"\$side" launch "\$name"')
        scoped = re.compile(r'eval "\$\("\$side" (?:cli-)?env "\$name"\)"')
        missing = []
        for path in sorted((ROOT / "scripts/measure").glob("*.sh")):
            text = path.read_text()
            first = launch.search(text)
            if first and not scoped.search(text[:first.start()]):
                missing.append(path.name)
        self.assertEqual(missing, [], 'eval "$("$side" cli-env "$name")" before the launch, as chat-move-nightly-readback.sh')


if __name__ == "__main__":
    unittest.main()
