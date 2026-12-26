"""Regression tests for Scripts Syscall, fork+exec & CoW Wave 11."""
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
WAVE11_SCRIPTS = [
    "scripts/cmux-next/build-acpmux.sh",
    "scripts/prebuild_sparkle_deltas.sh",
    "scripts/install-zig-ci.sh",
    "scripts/cmux-next/embed-cmux-remote-dev.sh",
    "scripts/cmux-next/web-overlay.sh",
]


class TestScriptsSyscallForkWave11(unittest.TestCase):
    def test_bash_syntax_and_no_herestrings(self):
        for rel in WAVE11_SCRIPTS:
            p = ROOT / rel
            res = subprocess.run(["bash", "-n", str(p)], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, f"bash -n failed for {rel}: {res.stderr}")
            text = p.read_text(encoding="utf-8")
            self.assertNotIn("<<<", text, f"{rel} must stay macOS bash 3.2 safe without <<<")

    def test_build_acpmux_warm_hit_skips_pin_script_and_uses_cow(self):
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            (repo / "scripts/cmux-next").mkdir(parents=True)
            (repo / "cmux-tui/crates/acpmux").mkdir(parents=True)
            (repo / "cmux-tui/crates/acpmux/Cargo.toml").write_text('[package]\nname="acpmux"\n')
            dst_script = repo / "scripts/cmux-next/build-acpmux.sh"
            shutil.copy2(ROOT / "scripts/cmux-next/build-acpmux.sh", dst_script)
            pin_log = repo / "pin.log"
            pin = repo / "scripts/cmux-next/pin-cmux-tui.sh"
            pin.write_text(f"#!/usr/bin/env bash\necho called >> {pin_log}\nexit 0\n")
            pin.chmod(0o755)
            subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.email", "t@e"], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.name", "t"], check=True)
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True)
            subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "init"], check=True)
            commit = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()
            cdir = repo / "cmux-tui/target/hosted/acpmux" / f"in-tree-{commit}" / "arm64"
            cdir.mkdir(parents=True)
            cbin = cdir / "acpmux"
            cbin.write_bytes(b"#!/bin/sh\necho ok\n")
            cbin.chmod(0o755)
            (cdir / "acpmux.ref").write_text(f"commit={commit}\nsource=in-tree\narchs=arm64\nsha256=abc\n")
            out_bin = repo / "out/bin/acpmux"
            env = dict(os.environ, CMUX_NEXT_ACPMUX_ARCHS="arm64")
            res = subprocess.run(
                ["bash", str(dst_script), "--cached-only", "--print-path", "--output", str(out_bin)],
                env=env,
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertEqual(res.stdout.strip(), str(cbin))
            self.assertFalse(pin_log.exists(), "warm in-tree hit must not invoke pin-cmux-tui.sh")
            self.assertTrue(out_bin.is_file() and os.access(out_bin, os.X_OK))
            self.assertEqual(out_bin.read_bytes(), cbin.read_bytes())

    def test_prebuild_sparkle_deltas_real_plistlib_path(self):
        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            archives = td_p / "archives"
            archives.mkdir()
            for name in ("new-200.dmg", "old-199.dmg", "dup-199.dmg", "old-198.dmg", "ancient-197.dmg"):
                (archives / name).write_text("dmg")
            bd = td_p / "BinaryDelta"
            calls = td_p / "calls.txt"
            bd.write_text(
                "#!/usr/bin/env bash\n"
                f'if [ "$1" = create ]; then echo "${{4##*/}}" >> "{calls}"; touch "$4"; fi\n'
            )
            bd.chmod(0o755)
            runner = """
hdiutil() {
  [ "$1" = attach ] || return 0
  archive="$2"; shift 2
  while [ "$1" != -mountpoint ]; do shift; done
  mp="$2"
  name="${archive##*/}"; ver="${name%.dmg}"; ver="${ver##*-}"
  fw=2041; [ "$ver" = 197 ] && fw=2000
  mkdir -p "$mp/cmux.app/Contents/Frameworks/Sparkle.framework/Resources"
  python3 -I - "$mp/cmux.app/Contents/Info.plist" "$ver" <<'PY'
import plistlib, sys
with open(sys.argv[1], "wb") as f:
    plistlib.dump({"CFBundleVersion": sys.argv[2]}, f)
PY
  python3 -I - "$mp/cmux.app/Contents/Frameworks/Sparkle.framework/Resources/Info.plist" "$fw" <<'PY'
import plistlib, sys
with open(sys.argv[1], "wb") as f:
    plistlib.dump({"CFBundleVersion": sys.argv[2]}, f)
PY
}
ditto() { cp -R "$1" "$2"; }
script="$1"; shift; source "$script"
"""
            res = subprocess.run(
                [
                    "bash", "-c", runner, "_",
                    str(ROOT / "scripts/prebuild_sparkle_deltas.sh"),
                    str(bd), str(archives), str(archives / "new-200.dmg"), "3",
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertIn("ships Sparkle framework '2000'", res.stdout)
            built = sorted(calls.read_text().splitlines())
            self.assertEqual(built, ["200-198.delta", "200-199.delta"])
            self.assertTrue((archives / "cmux200-199.delta").is_file())
            self.assertTrue((archives / "cmux200-198.delta").is_file())
            self.assertFalse((archives / "cmux200-197.delta").exists())

    def test_embed_cmux_remote_dev_verifier_structure(self):
        script_src = (ROOT / "scripts/cmux-next/embed-cmux-remote-dev.sh").read_text(encoding="utf-8")
        self.assertIn("os.scandir", script_src)
        self.assertIn("plistlib.load", script_src)
        self.assertNotIn("PlistBuddy", script_src)

    def test_web_overlay_uses_plistlib_instead_of_plistbuddy(self):
        script_src = (ROOT / "scripts/cmux-next/web-overlay.sh").read_text(encoding="utf-8")
        self.assertNotIn("PlistBuddy", script_src)
        self.assertIn("plistlib.load", script_src)


if __name__ == "__main__":
    unittest.main()
