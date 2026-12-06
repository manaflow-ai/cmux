#!/usr/bin/env python3
"""acpmux-tree-cache.sh serves the app compile's acpmux by HEAD's own cmux-tui tree key.

The cmux app scheme compile and the NEXT DEV Release compile compiled acpmux with Cargo (about 20 min on a
Mac) whenever their tree was not published, though an earlier commit of the same tree had built the same
binary. Each case runs the real script in a scratch repo with stand-ins for pin-cmux-tui.sh (prints the
tree key), r2-cache.sh (a local directory as the bucket) and lipo.
"""
from __future__ import annotations

import hashlib
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/acpmux-tree-cache.sh"
OWN_KEY = "a" * 40
FALLBACK_KEY = "b" * 40

# Honors CMUX_TUI_TREE_KEY as the real one does, so a script that forgot `env -u` would name the fallback.
FAKE_PIN = f"""#!/usr/bin/env bash
[[ "$1" == key ]] || exit 2
echo "${{CMUX_TUI_TREE_KEY:-${{OWN_KEY_OVERRIDE:-{OWN_KEY}}}}}"
"""

# restore <dir> <key>: copy $BUCKET/<key>/ into <dir>; save <dir> <key>: copy <dir> to $BUCKET/<key>/.
FAKE_R2 = """#!/usr/bin/env bash
set -euo pipefail
mode="$1" dir="$2" key="$3"
if [[ "$mode" == save ]]; then
  [[ -n "${AWS_ACCESS_KEY_ID:-}" ]] || { echo "r2-cache: not saved"; exit 0; }
  rm -rf "$BUCKET/$key"; mkdir -p "$BUCKET"; cp -R "$dir" "$BUCKET/$key"
else
  [[ -d "$BUCKET/$key" ]] || { echo "r2-cache: no entry for $key"; exit 0; }
  mkdir -p "$dir"; cp -R "$BUCKET/$key/." "$dir/"
fi
"""

FAKE_LIPO = """#!/usr/bin/env bash
[[ "$1" == -archs ]] && { echo arm64; exit 0; }
exit 1
"""


class AcpmuxTreeCache(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="acpmux-tree-cache-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.repo = self.tmp / "repo"
        for rel, body in (("scripts/cmux-next/pin-cmux-tui.sh", FAKE_PIN), ("scripts/ci/r2-cache.sh", FAKE_R2)):
            path = self.repo / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(body)
            path.chmod(0o755)
        shutil.copy2(SCRIPT, self.repo / "scripts/ci/acpmux-tree-cache.sh")
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        (bin_dir / "lipo").write_text(FAKE_LIPO)
        (bin_dir / "lipo").chmod(0o755)
        for args in (["init", "-q"], ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "c"]):
            subprocess.run(["git", *args], cwd=self.repo, check=True)
        self.bucket = self.tmp / "bucket"
        self.env = {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "HOME": str(self.tmp),
            "BUCKET": str(self.bucket),
            "RUNNER_TEMP": str(self.tmp),
            "CMUX_NEXT_ACPMUX_ARCHS": "arm64",
        }

    def run_cache(self, mode: str, output: Path, **env: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", str(self.repo / "scripts/ci/acpmux-tree-cache.sh"), mode, str(output)],
            cwd=self.repo, env={**self.env, **env}, text=True, capture_output=True, check=False,
        )

    def built(self, body: bytes = b"\xcf\xfa\xed\xfe acpmux") -> Path:
        path = self.tmp / "built/acpmux"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(body)
        path.chmod(0o755)
        return path

    def test_round_trip_restores_the_same_bytes_for_the_same_tree(self) -> None:
        built = self.built()
        self.assertEqual(self.run_cache("save", built, AWS_ACCESS_KEY_ID="k").returncode, 0)
        out = self.tmp / "out/acpmux"
        result = self.run_cache("restore", out)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(out.read_bytes(), built.read_bytes())
        self.assertTrue(os.access(out, os.X_OK))
        ref = (out.parent / "acpmux.ref").read_text()
        self.assertIn(f"source=tree-cache {OWN_KEY}", ref)
        self.assertIn(f"sha256={hashlib.sha256(built.read_bytes()).hexdigest()}", ref)

    def test_another_tree_misses(self) -> None:
        self.run_cache("save", self.built(), AWS_ACCESS_KEY_ID="k")
        result = self.run_cache("restore", self.tmp / "out/acpmux", OWN_KEY_OVERRIDE="c" * 40)
        self.assertEqual(result.returncode, 1)
        self.assertFalse((self.tmp / "out/acpmux").exists())

    def test_the_fallback_tree_key_is_never_the_entry(self) -> None:
        # A job on a fallback tree saves and restores under HEAD's own key, not CMUX_TUI_TREE_KEY's.
        self.run_cache("save", self.built(), AWS_ACCESS_KEY_ID="k", CMUX_TUI_TREE_KEY=FALLBACK_KEY)
        names = [p.name for p in self.bucket.iterdir()]
        self.assertEqual(names, [f"acpmux-v1-{OWN_KEY}-arm64"])
        result = self.run_cache("restore", self.tmp / "out/acpmux", CMUX_TUI_TREE_KEY=FALLBACK_KEY)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_a_tampered_entry_misses(self) -> None:
        self.run_cache("save", self.built(), AWS_ACCESS_KEY_ID="k")
        (self.bucket / f"acpmux-v1-{OWN_KEY}-arm64/acpmux").write_bytes(b"other")
        self.assertEqual(self.run_cache("restore", self.tmp / "out/acpmux").returncode, 1)

    def test_a_profile_override_is_its_own_entry(self) -> None:
        self.run_cache("save", self.built(), AWS_ACCESS_KEY_ID="k")
        result = self.run_cache("restore", self.tmp / "out/acpmux", CARGO_PROFILE_RELEASE_LTO="false")
        self.assertEqual(result.returncode, 1)

    def test_save_without_credentials_uploads_nothing_and_succeeds(self) -> None:
        self.assertEqual(self.run_cache("save", self.built()).returncode, 0)
        self.assertFalse(self.bucket.exists())


if __name__ == "__main__":
    unittest.main()
