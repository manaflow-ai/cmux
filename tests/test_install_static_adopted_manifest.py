#!/usr/bin/env python3
"""The newest install-static copies install on a Mac from the manifest of an adopted build.

scripts/ci/adopt_cmux_tui_commit.py names two commits in such a manifest: the commit itself and, in `adoptedFrom`, the
one whose build it takes. The copy before this one stopped there with "manifest has no commit" (2026-12-25 18:44Z, every
new Mac). Each copy is served by its sha256 forever, so the old one stays as it is and is not tested here."""
import hashlib
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

COPY = Path(__file__).resolve().parents[1] / "web/public/tui/install-static/0c88e6f46f26e6341708ca07717b8f7b2393bd53efb000a629b3724565d83d8a.sh"
COMMIT, PUBLISHER, NAME = "a" * 40, "b" * 40, "cmux-tui-aarch64-apple-darwin"
BINARY = b"#!/bin/sh\necho cmux 2.0.0\n"


class AdoptedManifest(unittest.TestCase):
    def install(self, manifest: dict) -> tuple[subprocess.CompletedProcess, Path]:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        bin_dir, home, cdn = root / "bin", root / "home", root / "cdn"
        for folder in (bin_dir, home, cdn / COMMIT):
            folder.mkdir(parents=True)
        (cdn / COMMIT / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
        (cdn / COMMIT / NAME).write_bytes(BINARY)
        # A Mac to the script, files.cmux.com from a folder, and no install event.
        (bin_dir / "uname").write_text('#!/bin/sh\n[ "$1" = -m ] && echo arm64 || echo Darwin\n')
        (bin_dir / "curl").write_text(f"""#!/bin/sh
out= url=
while [ $# -gt 0 ]; do
  case "$1" in -o) out="$2"; shift ;; https://*) url="$1" ;; esac
  shift
done
case "$url" in
  https://files.cmux.com/cmux-tui/*) cat "{cdn}/${{url#https://files.cmux.com/cmux-tui/}}" >"${{out:-/dev/stdout}}" ;;
  https://cmux.com/api/install-events) ;;
  *) echo "unexpected $url" >&2; exit 22 ;;
esac
""")
        for tool in ("uname", "curl"):
            (bin_dir / tool).chmod(0o755)
        done = subprocess.run(["sh", str(COPY), "--commit", COMMIT], capture_output=True, text=True, timeout=60,
                              env={"HOME": str(home), "PATH": f"{bin_dir}:{os.environ['PATH']}", "TMPDIR": str(root)})
        return done, home / ".cmux/bin/cmux"

    def manifest(self, **more) -> dict:
        return {"commit": COMMIT, "sourceCommit": COMMIT, "binaries": {NAME: hashlib.sha256(BINARY).hexdigest()}, **more}

    def test_an_adopted_build_installs(self) -> None:
        done, cmux = self.install(self.manifest(adoptedFrom={"commit": PUBLISHER, "treeKey": "c" * 40}))
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(cmux.read_bytes(), BINARY)

    def test_a_build_of_its_own_installs(self) -> None:
        self.assertEqual(self.install(self.manifest())[0].returncode, 0)

    def test_a_manifest_without_a_commit_is_refused(self) -> None:
        done, cmux = self.install({"binaries": self.manifest()["binaries"]})
        self.assertIn("manifest has no commit", done.stderr)
        self.assertFalse(cmux.exists())

    def test_a_manifest_that_is_too_large_says_so(self) -> None:
        done, cmux = self.install(self.manifest(padding="x" * 1048576))
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("manifest.json is larger than the 1048576 bytes allowed", done.stderr)
        self.assertIn("next: run this again later", done.stderr)
        self.assertFalse(cmux.exists())

    def test_the_copy_is_named_by_its_sha256(self) -> None:
        self.assertEqual(hashlib.sha256(COPY.read_bytes()).hexdigest(), COPY.stem)


if __name__ == "__main__":
    unittest.main()
