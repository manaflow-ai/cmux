#!/usr/bin/env python3
"""app-resolve-daemon-metadata.sh: a nightly-next build this run minted is not refused by a classic NIGHTLY
build a later-started classic run published while it compiled (run 46312554076: "build 4631255407601 is not
above 4631297377501 in https://files.cmux.com/nightly/appcast-arm64.xml"). A resumed build, which carries an
older run's number, still checks the classic feeds.
"""

import os
import shutil
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
STEP = ROOT / "scripts" / "ci" / "nightly-steps" / "app-resolve-daemon-metadata.sh"

FAKE_VERSION = """#!/usr/bin/env python3
import os, sys
if sys.argv[1] == "check-build":
    open(os.environ["CHECK_ARGS"], "w").write("\\n".join(sys.argv[2:]))
elif sys.argv[1] == "next-base":
    print("1.0.0")
else:
    print("1.0.0-nightly.1")
"""


def feeds_checked(build, run_id):
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "scripts/ci/nightly-steps").mkdir(parents=True)
        shutil.copy(STEP, tmp / "scripts/ci/nightly-steps" / STEP.name)
        (tmp / "scripts/ci/nightly_version.py").write_text(FAKE_VERSION)
        plist = tmp / "plistbuddy"
        plist.write_text("#!/bin/sh\necho 0.64.25\n")
        plist.chmod(0o755)
        env = {
            **os.environ,
            "PLISTBUDDY": str(plist),
            "RESOLVED_DAEMON_BUILD": build,
            "DAEMON_DECIDE_TRACK": "nightly-next",
            "DECIDE_SHOULD_PUBLISH": "true",
            "NIGHTLY_NEXT_FEED_BASE": "https://files-next.cmux.com/nightly-next",
            "GITHUB_RUN_ID": run_id,
            "GITHUB_OUTPUT": str(tmp / "out"),
            "CHECK_ARGS": str(tmp / "args"),
        }
        result = subprocess.run(["bash", f"scripts/ci/nightly-steps/{STEP.name}"], cwd=tmp, env=env,
                                capture_output=True, text=True, timeout=60)
        assert result.returncode == 0, result.stderr
        args = (tmp / "args").read_text().split("\n")
        return [args[i + 1] for i, a in enumerate(args) if a == "--feed"]


def test_a_build_this_run_minted_checks_only_the_next_feeds():
    feeds = feeds_checked("4631255407601", "46312554076")
    assert feeds and all(f.startswith("https://files-next.cmux.com/nightly-next/") for f in feeds), feeds
    assert len(feeds) == 3


def test_a_resumed_build_keeps_the_classic_floor():
    feeds = feeds_checked("4631000000001", "46312554076")
    assert sum(f.startswith("https://files.cmux.com/nightly/") for f in feeds) == 3, feeds
    assert sum(f.startswith("https://files-next.cmux.com/nightly-next/") for f in feeds) == 3, feeds


def test_a_superseded_minted_build_leaves_slot_cleanly():
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "scripts/ci/nightly-steps").mkdir(parents=True)
        shutil.copy(STEP, tmp / "scripts/ci/nightly-steps" / STEP.name)
        (tmp / "scripts/ci/nightly_version.py").write_text(
            "#!/usr/bin/env python3\nimport sys\n"
            "if sys.argv[1] == 'check-build':\n"
            "    assert '--superseded-ok' in sys.argv, sys.argv\n"
            "    print('superseded=true')\n"
            "elif sys.argv[1] == 'next-base':\n    print('1.0.0')\n"
            "else:\n    print('1.0.0-nightly.1')\n"
        )
        plist = tmp / "plistbuddy"
        plist.write_text("#!/bin/sh\necho 0.64.25\n")
        plist.chmod(0o755)
        gh_env = tmp / "gh_env"
        gh_out = tmp / "gh_out"
        env = {
            **os.environ,
            "PLISTBUDDY": str(plist),
            "RESOLVED_DAEMON_BUILD": "4651182863801",
            "DAEMON_DECIDE_TRACK": "nightly-next",
            "DECIDE_SHOULD_PUBLISH": "true",
            "NIGHTLY_NEXT_FEED_BASE": "https://files-next.cmux.com/nightly-next",
            "GITHUB_RUN_ID": "46511828638",
            "GITHUB_ENV": str(gh_env),
            "GITHUB_OUTPUT": str(gh_out),
        }
        result = subprocess.run(["bash", f"scripts/ci/nightly-steps/{STEP.name}"], cwd=tmp, env=env,
                                capture_output=True, text=True, timeout=60)
        assert result.returncode == 0, result.stderr
        assert "LEFT_SLOT=1" in gh_env.read_text()
        assert "superseded=true" in gh_out.read_text()


if __name__ == "__main__":
    test_a_build_this_run_minted_checks_only_the_next_feeds()
    test_a_resumed_build_keeps_the_classic_floor()
    test_a_superseded_minted_build_leaves_slot_cleanly()
    print("ok")
