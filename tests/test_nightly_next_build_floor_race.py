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
    if os.environ.get("SUPERSEDED") == "1":
        print("superseded=true")
elif sys.argv[1] == "next-base":
    print("1.0.0")
else:
    print("1.0.0-nightly.1")
"""


def run_step(build, run_id, superseded=False):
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
            "GITHUB_ENV": str(tmp / "env"),
            "CHECK_ARGS": str(tmp / "args"),
            "SUPERSEDED": "1" if superseded else "",
        }
        result = subprocess.run(["bash", f"scripts/ci/nightly-steps/{STEP.name}"], cwd=tmp, env=env,
                                capture_output=True, text=True, timeout=60)
        assert result.returncode == 0, result.stderr
        args = (tmp / "args").read_text().split("\n")
        return ([args[i + 1] for i, a in enumerate(args) if a == "--feed"],
                (tmp / "out").read_text(), (tmp / "env").read_text() if (tmp / "env").exists() else "", args)


def feeds_checked(build, run_id):
    return run_step(build, run_id)[0]


def test_a_build_this_run_minted_checks_only_the_next_feeds():
    feeds = feeds_checked("4631255407601", "46312554076")
    assert feeds and all(f.startswith("https://files-next.cmux.com/nightly-next/") for f in feeds), feeds
    assert len(feeds) == 3


def test_a_resumed_build_keeps_the_classic_floor():
    feeds = feeds_checked("4631000000001", "46312554076")
    assert sum(f.startswith("https://files.cmux.com/nightly/") for f in feeds) == 3, feeds
    assert sum(f.startswith("https://files-next.cmux.com/nightly-next/") for f in feeds) == 3, feeds


def test_a_newer_next_feed_is_a_clean_noop():
    feeds, output, environment, args = run_step("4631255407601", "46312554076", superseded=True)
    assert len(feeds) == 3 and all(f.startswith("https://files-next.cmux.com/nightly-next/") for f in feeds), feeds
    assert "--superseded-ok" in args, args
    assert "superseded=true\n" in output, output
    assert "LEFT_SLOT=1\n" in environment, environment


if __name__ == "__main__":
    test_a_build_this_run_minted_checks_only_the_next_feeds()
    test_a_resumed_build_keeps_the_classic_floor()
    print("ok")
