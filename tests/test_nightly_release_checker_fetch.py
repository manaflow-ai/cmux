"""Release checker transport, with both clients offline."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


class ReleaseCheckerFetch(unittest.TestCase):
    def test_single_read_and_git_fallback(self):
        script = Path(__file__).resolve().parents[1] / "scripts/ci/nightly-steps/fetch-private-names.sh"
        for mode, calls, result in (
            ("ok", "gh", "api"),
            ("empty", "gh git git", "git"),
            ("partial", "gh git git", "git"),
            ("offline", "gh git", None),
            ("missing", "", None),
        ):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                envfile = root / "env"
                # Stub the portable deadline wrapper. Never invoke a network client.
                (root / "steps").mkdir()
                step = root / "steps" / script.name
                step.write_bytes(script.read_bytes())
                (root / "gh").touch(mode=0o755)
                (root / "timeout.sh").write_text("""echo "$2" >> "$RUNNER_TEMP/calls"
if [[ $2 == gh ]]; then
    [[ $1 == 8 && $GH_TOKEN == fake && $* == *'private_names.py?ref=main' ]] || exit 2
    case $MODE in
        ok) echo api ;;
        empty) exit 0 ;;
        *) echo incomplete; exit 1 ;;
    esac
elif [[ $MODE == offline ]]; then
    exit 1
elif [[ $* == *cat-file* ]]; then
    echo git
fi
""")
                env = dict(os.environ, RUNNER_TEMP=tmp, GITHUB_ENV=str(envfile),
                           PRIVATE_NAMES_TOKEN="" if mode == "missing" else "fake",
                           MODE=mode, PATH=tmp + os.pathsep + os.environ["PATH"])
                subprocess.run(["bash", str(step)], check=True, env=env, capture_output=True, timeout=5)
                log = root / "calls"
                self.assertEqual(log.read_text().split() if log.exists() else [], calls.split())
                if result:
                    checker = root / "release_private_names.py"
                    self.assertEqual(envfile.read_text().strip(), f"CMUX_RELEASE_PRIVATE_NAMES={checker}")
                    self.assertEqual(checker.read_text().strip(), result)
                else:
                    self.assertFalse(envfile.exists())


if __name__ == "__main__":
    unittest.main()
