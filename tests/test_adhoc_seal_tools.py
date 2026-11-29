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
  *" --force --sign - "*) echo "$last" >>"$SIGNED_LOG"; echo "$last" >>"$ADHOC_FILE"; exit 0 ;;
  *" -dv "*)
    if grep -qxF "$last" "$TEAM_FILE" && ! grep -qxF "$last" "$ADHOC_FILE"; then
      echo "TeamIdentifier=7WLXT3NR37" >&2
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

    def seal(self) -> list[str]:
        env = dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}", TEAM_FILE=str(self.team),
                   ADHOC_FILE=str(self.adhoc), SIGNED_LOG=str(self.log), TMPDIR=str(self.tmp))
        script = f'source "{LIB}"; cmux_adhoc_seal "$1" "$1" "$2"'
        subprocess.run(["bash", "-c", script, "seal", str(self.app), str(self.tmp / "ent.plist")], env=env,
                       check=True, capture_output=True, text=True)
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


if __name__ == "__main__":
    unittest.main()
