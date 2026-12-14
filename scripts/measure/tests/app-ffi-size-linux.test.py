#!/usr/bin/env python3
"""The Linux size proxy must keep the same declared ABI as the macOS builder."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


@unittest.skipUnless(all(shutil.which(t) for t in ("cc", "ar", "nm", "strip", "size"))
                     and os.uname().sysname == "Linux", "requires Linux ELF tools")
class AppFFISizeLinux(unittest.TestCase):
    def test_declared_exports_and_dead_stripping(self):
        self.check_measurement(["z"], False)

    def test_attribution_uses_the_checked_linked_abi_in_each_mode(self):
        self.check_measurement(["--crates", "3", "z"], True)

    def check_measurement(self, args, attribution):
        measure = Path(__file__).resolve().parents[1] / "app-ffi-size-linux.sh"
        with tempfile.TemporaryDirectory() as temp:
            repo = Path(temp)
            for directory in ("scripts/measure", "scripts/cmux-next",
                              "cmux-tui/crates/cmux-app-ffi", "bin"):
                (repo / directory).mkdir(parents=True)
            shutil.copyfile(measure, repo / "scripts/measure" / measure.name)
            if attribution:
                shutil.copyfile(measure.with_name("ffi_crates.py"), repo / "scripts/measure/ffi_crates.py")
            (repo / "scripts/cmux-next/build-app-ffi.sh").write_text(
                'set -eu\ntest "$1" = --list-exports\n'
                'printf "%s\\n" _acpmux_client_open _acpmux_page_driver_poll _cmux_kept _cmux_platform_only\n'
            )
            (repo / "bin/cargo").write_text(
                '#!/bin/sh\nset -eu\n'
                'if [ "$1" = tree ]; then printf "%s\\n" serde\\ v1.0.0; exit 0; fi\n'
                'mkdir -p "$CARGO_TARGET_DIR/release"\n'
                'cd "$CARGO_TARGET_DIR/release"\n'
                'cat > abi.c <<\'C\'\n'
                'int cmux_kept(void) { return 1; }\n'
                'int acpmux_client_open(void) { return 2; }\n'
                'int acpmux_page_driver_poll(void) { return 3; }\n'
                'int cmux_internal_unused(void) { return 4; }\n'
                'C\n'
                'cc -fPIC -ffunction-sections -c abi.c -o abi.o\n'
                'ar rcs libcmux_app_ffi.a abi.o\n'
            )
            (repo / "bin/cargo").chmod(0o755)
            # Save the linked export table before the harness deletes its scratch directory.
            real_strip = shutil.which("strip")
            (repo / "bin/strip").write_text(
                '#!/bin/sh\nset -eu\n'
                f'nm -D --defined-only --format=posix "$1" > "{repo / "exports"}"\n'
                f'exec "{real_strip}" "$@"\n'
            )
            (repo / "bin/strip").chmod(0o755)
            result = subprocess.run(
                ["bash", "scripts/measure/app-ffi-size-linux.sh", *args],
                cwd=repo, env=dict(os.environ, PATH=f"{repo / 'bin'}:{os.environ['PATH']}"),
                text=True, capture_output=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            names = {line.split()[0] for line in (repo / "exports").read_text().splitlines()}
            self.assertEqual(names, {"cmux_kept", "acpmux_client_open", "acpmux_page_driver_poll"})
            self.assertRegex(result.stdout, r"exports=3\b")
            self.assertIn("cmux_platform_only", result.stderr)
            if attribution:
                for mode in ("3", "z"):
                    self.assertIn(f"{mode} ffi-crate-total", result.stdout)
                    self.assertIn(f"app-ffi-size-linux {mode} ", result.stdout)
                    for name in names:
                        self.assertRegex(result.stdout, rf"(?m)^{mode} ffi-symbol .* {name}$")
                self.assertNotIn("cmux_internal_unused", result.stdout)
                self.assertIn("ffi-duplicate-crates", result.stdout)
                self.assertIn("serde v1.0.0", result.stdout)


if __name__ == "__main__":
    unittest.main()
