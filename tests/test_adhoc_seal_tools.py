#!/usr/bin/env python3
"""cmux_adhoc_seal re-signs the copy's bundled daemon ad hoc along with the app (scripts/cmux-next/lib/adhoc-seal.sh).

A side-instance copy of the signed NIGHTLY was re-sealed ad hoc on the outside only, so its `bin/cmux` daemon kept the
team signature. A team-signed daemon accepts only a caller with the team's signature (cmux-tui server/app_trust.rs),
while the ad hoc app offers the install key instead, so no app connection was ever verified and every Cloud list in
the copy failed "needs the cmux Mac app connected" (Cloud MVP readback runs 46219856555 and 46221666526, cmux#66148).
`codesign` here is a stand-in that records what it signs.
"""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LIB = ROOT / "scripts/cmux-next/lib/adhoc-seal.sh"

# A codesign stand-in: `-dv` reports a Team ID for a file whose path is listed in $TEAM_FILE and not yet re-signed;
# `--force --sign -` records the path and marks it ad hoc; `-d --entitlements` prints an empty plist.
CODESIGN = r"""#!/usr/bin/env bash
last="${@: -1}"
case " $* " in
  *" --force --sign - "*)
    echo "$last" >>"$SIGNED_LOG"
    [[ -n "${STUCK_SIGN:-}" ]] || echo "$last" >>"$ADHOC_FILE"
    exit 0 ;;
  *" -dv "*)
    if grep -qxF "$last" "$TEAM_FILE" && ! grep -qxF "$last" "$ADHOC_FILE"; then
      echo "TeamIdentifier=7WLXT3NR37" >&2
      # The real codesign writes on after TeamIdentifier (Sealed Resources, Internal requirements).
      if [[ -n "${MORE_AFTER_TEAM:-}" ]]; then sleep 0.2; for _ in $(seq 400); do echo "Sealed Resources version=2 rules=13 files=1" >&2; done; fi
    else
      echo "TeamIdentifier=not set" >&2
    fi
    exit 0 ;;
  *" --entitlements :- "*) printf '' ; exit 0 ;;
  *" --verify "*) exit 0 ;;
esac
exit 0
"""


class AdhocSealToolsTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.bin = self.tmp / "stub-bin"
        self.bin.mkdir()
        for name, body in (("codesign", CODESIGN), ("xattr", "#!/bin/sh\nexit 0\n")):
            path = self.bin / name
            path.write_text(body)
            path.chmod(0o755)
        self.app = self.tmp / "side/cloudmvp/cmux cloud mvp.app"
        self.team = self.tmp / "team"
        self.adhoc = self.tmp / "adhoc"
        self.log = self.tmp / "signed"
        for f in (self.team, self.adhoc, self.log):
            f.write_text("")

    def tool(self, rel: str, team: bool = True) -> Path:
        path = self.app / "Contents" / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("#!/bin/sh\n")
        path.chmod(0o755)
        if team:
            with self.team.open("a") as f:
                f.write(f"{path}\n")
        return path

    def run_seal(self, **extra) -> subprocess.CompletedProcess:
        env = dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}", TEAM_FILE=str(self.team),
                   ADHOC_FILE=str(self.adhoc), SIGNED_LOG=str(self.log), TMPDIR=str(self.tmp), **extra)
        # Under the callers' own shell options (side-instance.sh and swap-binary.sh: set -euo pipefail).
        script = f'set -euo pipefail; source "{LIB}"; cmux_adhoc_seal "$1" "$1" "$2"'
        return subprocess.run(["bash", "-c", script, "seal", str(self.app), str(self.tmp / "ent.plist")], env=env,
                              capture_output=True, text=True)

    def seal(self, **extra) -> list[str]:
        result = self.run_seal(**extra)
        self.assertEqual(result.returncode, 0, result.stderr)
        return self.log.read_text().splitlines()

    def test_the_bundled_daemon_and_its_tools_are_resigned_ad_hoc(self):
        daemon = self.tool("Resources/bin/cmux")
        holder = self.tool("Resources/bin/cmux-holder")
        signed = self.seal()
        self.assertIn(str(daemon), signed)
        self.assertIn(str(holder), signed)
        # The outer seal comes last, after the code it covers.
        self.assertEqual(signed[-1], str(self.app))

    def test_nested_bundles_and_the_main_executable_keep_their_own_seal(self):
        main = self.tool("MacOS/cmux NEXT")
        framework = self.tool("Frameworks/Sparkle.framework/Versions/B/Autoupdate")
        helper = self.tool("Resources/Helper.app/Contents/MacOS/Helper")
        xpc = self.tool("XPCServices/Downloader.xpc/Contents/MacOS/Downloader")
        signed = self.seal()
        for path in (main, framework, helper, xpc):
            self.assertNotIn(str(path), signed)

    def test_an_executable_with_no_team_is_left_alone(self):
        script = self.tool("Resources/bin/cmux-shell-hook", team=False)
        self.assertNotIn(str(script), self.seal())

    def test_the_daemon_is_resigned_under_pipefail_when_codesign_writes_on_after_its_team(self):
        # Run 46238966361: `codesign -dv | grep -q` under pipefail failed on SIGPIPE, so the daemon stayed team-signed.
        daemon = self.tool("Resources/bin/cmux")
        self.assertIn(str(daemon), self.seal(MORE_AFTER_TEAM="1"))

    def test_a_tool_that_keeps_its_team_after_the_seal_fails_it_by_name(self):
        daemon = self.tool("Resources/bin/cmux")
        result = self.run_seal(STUCK_SIGN="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"{daemon} keeps its team signature", result.stderr)


    def test_unsigned_framework_is_signed_and_signed_framework_is_left_alone(self):
        good_fw = self.app / "Contents/Frameworks/Good.framework"
        bad_fw = self.app / "Contents/Frameworks/Unsigned.framework"
        good_fw.mkdir(parents=True)
        bad_fw.mkdir(parents=True)
        # Override codesign stub so --verify fails only for Unsigned.framework.
        stub = self.bin / "codesign"
        stub.write_text(stub.read_text().replace(
            '  *" --verify "*) exit 0 ;;',
            '  *" --verify "*) [[ "$last" == *Unsigned.framework ]] && exit 1 || exit 0 ;;',
        ))
        signed = self.seal()
        self.assertIn(str(bad_fw), signed)
        self.assertNotIn(str(good_fw), signed)
        self.assertEqual(signed[-1], str(self.app))

    def test_standalone_cmux_adhoc_seal_tools_resigns_multiple_tools(self):
        tools = [self.tool(f"Resources/bin/tool-{i}") for i in range(4)]
        env = dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}", TEAM_FILE=str(self.team),
                   ADHOC_FILE=str(self.adhoc), SIGNED_LOG=str(self.log), TMPDIR=str(self.tmp))
        script = f'set -euo pipefail; source "{LIB}"; cmux_adhoc_seal_tools "$1"'
        res = subprocess.run(["bash", "-c", script, "seal-tools", str(self.app)], env=env, capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stderr)
        signed = set(self.log.read_text().splitlines())
        for t in tools:
            self.assertIn(str(t), signed)


class NoCodesignPipedToGrepQTests(unittest.TestCase):
    """The class's detector: no script pipes codesign into `grep -q`. Under pipefail grep's early exit SIGPIPEs
    codesign and the pipeline fails, so a match reads as none (the adhoc-seal skip above, and
    scripts/cmux-next/check-bundled-browser-host.sh before it). Read codesign's output whole, then match."""

    def test_no_script_pipes_codesign_into_grep_q(self):
        import re
        pattern = re.compile(r"codesign\b[^|\n]*\|\s*grep\s+-[A-Za-z]*q")
        found = []
        for path in sorted((ROOT / "scripts").rglob("*")):
            if path.is_file() and path.suffix in ("", ".sh", ".bash"):
                try:
                    text = path.read_text()
                except (UnicodeDecodeError, OSError):
                    continue
                for n, line in enumerate(text.splitlines(), 1):
                    if pattern.search(line) and not line.lstrip().startswith("#"):
                        found.append(f"{path.relative_to(ROOT)}:{n}: {line.strip()}")
        self.assertEqual(found, [], "codesign piped into grep -q; read it whole, then match")


if __name__ == "__main__":
    unittest.main()
