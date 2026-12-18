"""Run the Xcode phase with stand-ins for the macOS toolchain."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


class DiffSidecarCargoReuse(unittest.TestCase):
    def test_universal_and_native_builds_share_host_artifacts(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            scripts = root / "scripts"
            scripts.mkdir()
            (root / "bin").symlink_to(scripts, target_is_directory=True)
            crate = root / "Native/DiffSidecar"
            crate.mkdir(parents=True)
            shutil.copy(ROOT / "Native/DiffSidecar/rust-toolchain.toml", crate)
            for name in ("build-diff-sidecar.sh", "build-phase-caller-path.sh"):
                shutil.copy(ROOT / "scripts" / name, scripts)

            def tool(name, body):
                path = scripts / name
                path.write_text("#!/bin/bash\nset -eu\n" + body + "\n")
                path.chmod(0o755)

            tool("rustup", "printf '%s\\n' aarch64-apple-darwin x86_64-apple-darwin")
            tool("run-diff-sidecar-cargo.sh", """
while [[ "$1" != --target ]]; do shift; done
out="$CARGO_TARGET_DIR/$2/release/cmux-diff-sidecar"
mkdir -p "$(dirname "$out")"
echo "$2" > "$out"
chmod +x "$out"
echo "$CARGO_TARGET_DIR" >> "$LOG"
""")
            tool("lipo", 'cat "$4" "$5" > "$3"')
            tool("rsync", 'cp "$2" "$3"')
            tool("verify-diff-sidecar-artifact.sh", 'test -x "$1"')
            log = root / "calls"
            env = dict(HOME=temp, CARGO_HOME=temp, PATH=f"{scripts}:/usr/bin:/bin",
                       LOG=str(log), TARGET_TEMP_DIR=str(root / "Xcode temp"))
            binary = crate / "target/cmux-diff-sidecar/cmux-diff-sidecar"
            arm = "aarch64-apple-darwin"
            intel = "x86_64-apple-darwin"
            for archs, expected in (("arm64", [arm]), ("x86_64 arm64 arm64e", [intel, arm])):
                subprocess.run(["bash", scripts / "build-diff-sidecar.sh"], check=True,
                               env={**env, "CMUX_DIFF_SIDECAR_ARCHS": archs})
                self.assertEqual(binary.read_text().splitlines(), expected)
            calls = log.read_text().splitlines()
            self.assertEqual(len(calls), 3)
            self.assertEqual(len(set(calls)), 1)


if __name__ == "__main__":
    unittest.main()
