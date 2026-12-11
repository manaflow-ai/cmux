#!/usr/bin/env python3
"""Fast Rust bundle identity contract. No network, remote runners, or Rust install."""
import hashlib
import os
import pathlib
import subprocess
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "scripts/ci/toolchain-r2.sh"
INTEL_TARGET = "x86_64-apple-darwin"
WASM_TARGET = "wasm32-unknown-unknown"


class RustBundleKeys(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = pathlib.Path(temporary.name)
        self.pin = self.root / "rust-toolchain.toml"
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        for command in ("curl", "aws", "rustup"):
            stub = bin_dir / command
            stub.write_text('#!/bin/sh\nprintf "%s\\n" "$0" >> "$KEY_TEST_NETWORK"\nexit 97\n')
            stub.chmod(0o755)
        uname = bin_dir / "uname"
        uname.write_text('#!/bin/sh\ncase "$1" in -s) echo Linux;; -m) echo "$KEY_TEST_ARCH";; *) exit 2;; esac\n')
        uname.chmod(0o755)
        self.net_log = self.root / "unexpected-calls"
        self.env = {
            "PATH": f"{bin_dir}:{os.defpath}",
            "HOME": str(self.root),
            "KEY_TEST_NETWORK": str(self.net_log),
            "TOOLCHAIN_R2_URL": "https://key-test.invalid",
            "RUNNER_OS": "Linux",
        }

    def key(self, targets="", channel="1.95.0", profile="minimal", components=("clippy", "rustfmt"),
            arch="x86_64", directory=None, mtime=None, legacy_shell=False):
        self.pin.write_text(f'[toolchain]\nchannel = "{channel}"\nprofile = "{profile}"\n'
                            + "components = [" + ", ".join(f'"{c}"' for c in components) + "]\n")
        if mtime is not None:
            os.utime(self.pin, (mtime, mtime))
        env = {**self.env, "TOOLCHAIN_R2_RUST_TARGETS": targets, "KEY_TEST_ARCH": arch,
               "RUNNER_ARCH": {"x86_64": "X64", "aarch64": "ARM64"}[arch]}
        shell = ["bash", "-c", 'enable -n mapfile readarray 2>/dev/null || true; source "$@"', "--"] if legacy_shell else ["bash"]
        result = subprocess.run([*shell, str(SCRIPT), "key", "rust", str(self.pin)],
                                cwd=directory or self.root, env=env, text=True,
                                capture_output=True, timeout=3)
        self.assertFalse(self.net_log.exists(), "key lookup attempted network or installation")
        return result

    def test_same_inputs_share_key_across_reordering_paths_and_mtime(self):
        expected_hash = hashlib.sha256(f"{WASM_TARGET}\n{INTEL_TARGET}\n".encode()).hexdigest()[:32]
        expected = f"Linux-X64/toolchain-rust-1.95.0-x86_64-unknown-linux-gnu-minimal-clippy-rustfmt-targets-{expected_hash}-v2"
        for i, targets in enumerate((f"{INTEL_TARGET} {WASM_TARGET}",
                                     f"{WASM_TARGET}  {INTEL_TARGET} {INTEL_TARGET}")):
            with self.subTest(targets=targets):
                checkout = self.root / f"checkout-{i}"
                checkout.mkdir()
                self.pin = checkout / "rust-toolchain.toml"
                result = self.key(targets, directory=checkout, mtime=1000000000 + i)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip(), expected)

    def test_target_key_without_bash4_array_builtins(self):
        pair = f"{INTEL_TARGET} {WASM_TARGET}"
        expected = self.key(pair)
        self.assertEqual(expected.returncode, 0, expected.stderr)
        for targets in (pair, f"{WASM_TARGET}  {INTEL_TARGET} {INTEL_TARGET}"):
            with self.subTest(targets=targets):
                result = self.key(targets, legacy_shell=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, expected.stdout)

    def test_non_equivalent_inputs_have_different_keys(self):
        pair = f"{INTEL_TARGET} {WASM_TARGET}"
        cases = [{}, {"targets": INTEL_TARGET}, {"targets": WASM_TARGET}, {"targets": pair},
                 {"targets": pair, "channel": "1.96.0"}, {"targets": pair, "profile": "default"},
                 {"targets": pair, "components": ("rustfmt",)}, {"targets": pair, "arch": "aarch64"}]
        outputs = []
        for args in cases:
            with self.subTest(args=args):
                result = self.key(**args)
                self.assertEqual(result.returncode, 0, result.stderr)
                outputs.append(result.stdout.strip())
        self.assertEqual(outputs[0], "Linux-X64/toolchain-rust-1.95.0-x86_64-unknown-linux-gnu-minimal-clippy-rustfmt-v1")
        self.assertEqual(len(set(outputs)), len(cases))

    def test_invalid_targets_cannot_make_a_key(self):
        for targets in ("../x86_64", "x86_64-apple-darwin\nwasm32-unknown-unknown", "notatriple"):
            with self.subTest(targets=targets):
                result = self.key(targets)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")


if __name__ == "__main__":
    unittest.main()
