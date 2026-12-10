#!/usr/bin/env python3
"""Drive file-menu-look.sh against a tagged-app socket and Computer Use fixture."""

import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "file-menu-look.sh"


class FileMenuLookTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.tools = self.root / "bin"
        self.tools.mkdir()
        self.log = self.root / "computer-use.log"
        self.pid = self.root / "app.pid"
        bench = self.root / "scripts/measure"
        bench.mkdir(parents=True)
        self.script = bench / SCRIPT.name
        shutil.copyfile(SCRIPT, self.script)
        subprocess.run(["git", "init", "-q", str(self.root)], check=True)

        app = self.root / "Fixture.app/Contents/MacOS"
        app.mkdir(parents=True)
        self.write_executable(app / "fixture", f"""#!/usr/bin/env python3
import os
from pathlib import Path
import socket
with socket.socket(socket.AF_UNIX) as server:
    server.bind(os.environ["CMUX_NEXT_SOCKET_PATH"])
    server.listen()
    Path({str(self.pid)!r}).write_text(str(os.getpid()))
    client, _ = server.accept()
    with client, client.makefile() as request:
        assert '"action.list"' in request.readline()
        client.sendall(b'{{"result":{{"actions":[{{"name":"cloudMove"}},{{"name":"unrelated"}}]}}}}\\n')
    server.accept()
""")
        (bench / "app-at-commit.sh").write_text(
            'measure_app_at_commit() { printf "%s\\n" "$PWD/Fixture.app"; }\n'
            'measure_remove_scratch() { rm -rf "$1"; }\n'
        )
        self.write_executable(self.tools / "plutil", """#!/bin/sh
case "$2" in
  CFBundleExecutable) echo fixture ;;
  CFBundleIdentifier) echo com.cmux.fixture ;;
  *) exit 1 ;;
esac
""")
        self.write_executable(self.tools / "cmux", f"""#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys

log = Path({str(self.log)!r})
assert os.environ["CMUX_COMPUTER_USE_SESSION"].startswith("file-menu-")
args = sys.argv[1:]
if args[:2] == ["computer-use", "screenshot"]:
    assert args[2:5] == ["--display", "test-display", "--out"]
    Path(args[5]).write_bytes(b"fixture screenshot")
    with log.open("a") as entries:
        entries.write("screenshot\\n")
    sys.exit(0)

assert args[:3] == ["--json", "computer-use", "call"]
tool, params = args[3], json.loads(args[5])
with log.open("a") as entries:
    entries.write(tool + " " + params.get("delivery", "") + "\\n")
if tool == "list_windows":
    assert params == {{"app_id": "com.cmux.fixture"}}
    result = {{"windows": [{{"window_id": "window", "pid": int(Path({str(self.pid)!r}).read_text()), "on_screen": True}}]}}
elif tool == "get_ui_tree":
    assert params == {{"window_id": "window", "format": "json", "full": True}}
    result = {{"root": {{"role": "window", "children": [
        {{"role": "button", "name": "File", "id": "1"}},
        {{"role": "menu_bar_item", "name": "File", "id": "2"}},
    ]}}}}
elif tool == "click":
    assert params["window_id"] == "window" and params["element_id"] == "2"
    if os.environ.get("FML_TEST_DENY"):
        print(json.dumps({{"error": {{"code": "consent_required"}}}}))
        sys.exit(1)
    result = {{"menu": {{"state": "menu_bar", "title": "File"}}, "tree": "Move to Cloud\\nBring Back Local"}}
elif tool == "press_key":
    assert params == {{"window_id": "window", "delivery": "foreground", "keys": "Escape", "observe": False}}
    result = {{}}
else:
    raise AssertionError(tool)
print(json.dumps({{"result": result}}))
""")

    @staticmethod
    def write_executable(path, contents):
        path.write_text(contents)
        path.chmod(0o755)

    def run_look(self, *args, **env):
        return subprocess.run(
            ["bash", str(self.script), "head=" + "a" * 40, *args],
            cwd=self.root,
            env={**os.environ, "PATH": str(self.tools) + os.pathsep + os.environ["PATH"], **env},
            capture_output=True,
            text=True,
            timeout=40,
        )

    def archive(self):
        return tarfile.open(self.root / ".build/file-menu-look/out.tgz")

    def test_background_readback_for_both_arms(self):
        result = self.run_look("base=" + "b" * 40)
        self.assertEqual(result.returncode, 0, result.stderr)
        with self.archive() as archive:
            self.assertEqual(
                sorted(name for name in archive.getnames() if name != "."),
                ["./base-actions.json", "./base-menu-items.txt", "./head-actions.json", "./head-menu-items.txt"],
            )
            self.assertIn(b"Move to Cloud", archive.extractfile("./head-menu-items.txt").read())
            self.assertNotIn(b"unrelated", archive.extractfile("./head-actions.json").read())
        self.assertNotIn("foreground", self.log.read_text())

    def test_explicit_display_opens_and_dismisses_menu(self):
        result = self.run_look("display=test-display")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.log.read_text().splitlines()[-4:],
            ["get_ui_tree ", "click foreground", "screenshot", "press_key foreground"],
        )
        with self.archive() as archive:
            self.assertIn("./head-file-menu.png", archive.getnames())

    def test_consent_refusal_exits_without_foreground_click(self):
        result = self.run_look("display=test-display", FML_TEST_DENY="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("consent_required", result.stderr)
        self.assertNotIn("foreground", self.log.read_text())
        self.assertFalse((self.root / ".build/file-menu-look/out.tgz").exists())


if __name__ == "__main__":
    unittest.main()
