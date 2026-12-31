#!/usr/bin/env python3
"""The chat-open build emits its reload tail when the fleet terminates its process group."""

import os
from pathlib import Path
import shutil
import signal
import subprocess
import tempfile
import time
import unittest


MEASURE = Path(__file__).resolve().parents[1]


class ChatOpenCancellation(unittest.TestCase):
    def test_cancelled_build_prints_a_bounded_reload_tail(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            scripts = root / "scripts"
            measure = scripts / "measure"
            measure.mkdir(parents=True)
            for name in ("chat-open.sh", "app-at-commit.sh", "remove-scratch.sh", "require-chromium.sh"):
                shutil.copyfile(MEASURE / name, measure / name)

            git = root / "git"
            git.write_text(
                "#!/usr/bin/env bash\n"
                'case "$*" in\n'
                '  "rev-parse --show-toplevel") pwd ;;\n'
                '  "rev-parse HEAD") echo fixture-sha ;;\n'
                '  "submodule update --init --depth 1 ghostty ghostty-next") ;;\n'
                '  *) exit 2 ;;\n'
                "esac\n"
            )
            git.chmod(0o755)

            detail_log = root / "per-user reload.log"
            reload = scripts / "reload.sh"
            reload.write_text(
                "#!/usr/bin/env bash\n"
                "printf '==> reload starting (tag: chatopen, log: %s)\\n' \"$PWD/per-user reload.log\"\n"
                "exec sleep 60\n"
            )
            reload.chmod(0o755)
            detail_log.write_text("earliest build log line\n" + "x" * 6000 + "\nlast build log line\n")

            scratch = root / "tmp"
            scratch.mkdir()
            mktemp = root / "mktemp"
            mktemp.write_text(
                "#!/usr/bin/env bash\n"
                '[[ "$*" == "-d" ]] || exit 2\n'
                'mkdir "$TMPDIR/build" || exit 2\n'
                'printf "%s\\n" "$TMPDIR/build"\n'
            )
            mktemp.chmod(0o755)

            env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}", TMPDIR=str(scratch))
            with subprocess.Popen(
                ["bash", "scripts/measure/chat-open.sh"], cwd=root, env=env, start_new_session=True,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
            ) as run:
                try:
                    deadline = time.monotonic() + 10
                    while time.monotonic() < deadline and run.poll() is None:
                        wrapper = next(scratch.glob("*/reload.log"), None)
                        if wrapper and "==> reload starting" in wrapper.read_text():
                            break
                        time.sleep(0.02)
                    else:
                        self.fail("the fake build never reached the reload stage")
                    os.killpg(run.pid, signal.SIGTERM)
                    output, _ = run.communicate(timeout=5)
                finally:
                    # Its own group, whatever the leader's state: a child of an exited leader goes too.
                    try:
                        os.killpg(run.pid, signal.SIGKILL)
                    except (ProcessLookupError, PermissionError):  # EPERM: only zombies left (macOS)
                        pass
                    if run.poll() is None:
                        run.wait()

            self.assertEqual(run.returncode, 143, output)
            self.assertIn("chat-open: interrupted while building the app.", output)
            self.assertIn("last build log line", output)
            self.assertNotIn("earliest build log line", output)
            self.assertLess(len(output.encode()), 4600)
            self.assertEqual(list(scratch.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
