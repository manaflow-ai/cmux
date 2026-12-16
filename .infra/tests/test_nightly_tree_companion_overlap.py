"""Exercise the Nightly fetch, compile inputs and final bundle with the real supervisor."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

CI = Path(__file__).resolve().parents[1] / "scripts/ci"
STEPS = Path("scripts/ci/nightly-steps")


class CompanionOverlap(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        (self.root / STEPS).mkdir(parents=True)
        (self.root / "scripts/cmux-next").mkdir()
        for name in ("app-fetch-tree-companions", "app-prefetch-pending-cmux-tui", "app-build-in-tree-acpmux",
                     "inline-07-stand-in-for-the-acpmux-compan", "app-bundle-cmux-tui-client"):
            shutil.copy(CI / "nightly-steps" / (name + ".sh"), self.root / STEPS)
        shutil.copy(CI / "background_build.py", self.root / "scripts/ci")
        self.env = dict(PATH=os.environ["PATH"], RUNNER_TEMP=str(self.root), GITHUB_JOB="nightly-next-build",
                        GITHUB_ENV=str(self.root / "env"), GITHUB_OUTPUT=str(self.root / "out"),
                        TRACK="nightly-next", NIGHTLY_COMPILE_ARCHS="arm64", TREE_PENDING="false",
                        CMUX_TUI_TREE_TARGET="aarch64-apple-darwin", CMUX_TUI_TREE_KEY="a"*40,
                        CMUX_TUI_CLIENT_KEY="a"*40, CMUX_TUI_CLIENT_COMMIT="b"*40)
        self.script("cmux-next/bundle-acpmux", "mode=alias-to-cmux")
        self.script("cmux-next/pin-cmux-tui", """
case "$1" in
  fetch-acpmux)
    [[ ! -p hold ]] || read -r -t 5 ready < hold
    [[ ! -e bad-digest ]] || exit 9
    touch companion
    chmod +x companion ;;
  acpmux-path) echo "$PWD/companion" ;;
  *) exit 2 ;;
esac""")
        self.script("install-cmux-tui-client", 'test -x companion; echo "$@" > installed')
        for name in ("strip-release-bundle", "cmux-next/write-cmux-tui-version", "cmux-next/check-daemon-capabilities"):
            self.script(name, "true")

    def script(self, name, content):
        path = self.root / "scripts" / (name + ".sh")
        path.write_text("#!/bin/bash\nset -eu\n" + content + "\n")
        path.chmod(0o755)

    def step(self, name, *args, success=True):
        result = subprocess.run(["bash", STEPS / ("app-" + name + ".sh"), *args], cwd=self.root,
                                env=self.env, capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        if (self.root / "env").exists():
            self.env.update(line.split("=", 1) for line in (self.root / "env").read_text().splitlines())
        return result

    def companion_fixture(self, archs="arm64 x86_64"):
        self.env.update(TRACK="rc", NIGHTLY_COMPILE_ARCHS=archs, TREE_CANDIDATES="b"*40,
                        TREE_PENDING="true", CMUX_TUI_CLIENT_CACHE=str(self.root / "cache"))
        (self.root / "cmux-tui-prefetch/cmux.app/Contents").mkdir(parents=True)
        self.script("cmux-next/await-tree-client", 'echo "$CMUX_TUI_CLIENT_COMMIT"')
        # Match the product installer: an attested client may omit a companion on
        # older manifests. A strict install must have every requested slice.
        self.script("install-cmux-tui-client", """
[[ -z "${CMUX_TUI_CLIENT_LOCAL:-}" ]] || exit 0
[[ "$*" == *"--expected-commit $CMUX_TUI_CLIENT_COMMIT"* ]] || exit 2
echo verified > manifest-checked
slices=arm64
[[ "$*" != *"--arch universal"* ]] || slices="arm64 x86_64"
for slice in $slices; do
  if [[ ! -s "holder.$slice" ]]; then
    [[ "$*" != *--require-companions* ]] && exit 0
    echo "missing cmux-holder $slice" >&2
    exit 1
  fi
done
echo "$slices" > installed""")

    def test_exact_prefetch_requires_both_slices_and_bundle_rechecks_bytes(self):
        self.companion_fixture()
        receipt = self.root / "cmux-tui-prefetch/exact.out"
        arm, intel = (self.root / ("holder." + arch) for arch in ("arm64", "x86_64"))
        arm.write_bytes(b"arm")
        failure = self.step("prefetch-pending-cmux-tui", "run", success=False)
        self.assertIn("missing cmux-holder x86_64", failure.stderr)
        self.assertNotIn("companions verified", failure.stdout)
        self.assertTrue((self.root / "manifest-checked").exists())
        self.assertFalse(receipt.exists())
        intel.write_bytes(b"intel")
        verified = self.step("prefetch-pending-cmux-tui", "run")
        for arch in ("arm64", "x86_64"):
            self.assertIn(f"{arch} required companions verified", verified.stdout)
        self.assertEqual(receipt.read_text().split(), ["a"*40, "b"*40])
        self.assertEqual((self.root / "installed").read_text().strip(), "arm64 x86_64")
        arm.unlink()
        # A discovery receipt never substitutes for a fresh mandatory install.
        self.step("bundle-cmux-tui-client", success=False)
        self.assertFalse((self.root / "out").exists())
        failure = self.step("prefetch-pending-cmux-tui", "run", success=False)
        self.assertIn("missing cmux-holder arm64", failure.stderr)
        self.assertFalse(receipt.exists())
        self.assertEqual(intel.read_bytes(), b"intel")
        arm.write_bytes(b"arm")
        self.step("prefetch-pending-cmux-tui", "run")
        self.step("bundle-cmux-tui-client")
        self.assertIn("tree=exact", (self.root / "out").read_text())

    def test_local_client_override_cannot_produce_a_tree_receipt(self):
        self.companion_fixture()
        self.env["CMUX_TUI_CLIENT_LOCAL"] = "local-client"
        self.step("prefetch-pending-cmux-tui", "run", success=False)
        self.assertTrue((self.root / "manifest-checked").exists())
        self.assertFalse((self.root / "cmux-tui-prefetch/exact.out").exists())
        self.env["TREE_PENDING"] = "false"
        self.step("bundle-cmux-tui-client", success=False)
        self.assertFalse((self.root / "out").exists())

    def test_arm_only_prefetch_needs_no_intel_companion(self):
        self.companion_fixture("arm64")
        (self.root / "holder.arm64").write_bytes(b"arm")
        verified = self.step("prefetch-pending-cmux-tui", "run")
        self.assertNotIn("x86_64", verified.stdout)
        self.assertEqual((self.root / "installed").read_text().strip(), "arm64")

    def test_resolved_tree_prefetch_also_requires_companions(self):
        self.companion_fixture()
        self.env.update(TREE_PENDING="false", CMUX_TUI_CLIENT_LOCAL="local-client")
        self.step("fetch-tree-companions")
        state = self.root / "nightly-helper-builds"
        result = subprocess.run(["python3", "scripts/ci/background_build.py", "join", "--state", state,
                                 "cmux-tui-client", "--timeout", "5"], cwd=self.root, env=self.env,
                                text=True, capture_output=True, timeout=10)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing cmux-holder arm64", result.stdout + result.stderr)

    def test_compile_can_finish_before_fetch_but_install_requires_verified_companion(self):
        os.mkfifo(self.root / "hold")
        pipe = os.open(self.root / "hold", os.O_RDWR)
        self.addCleanup(os.close, pipe)
        self.step("fetch-tree-companions")
        self.step("build-in-tree-acpmux", "start")
        self.step("build-in-tree-acpmux", "join")
        self.assertFalse((self.root / "companion").exists())
        self.assertEqual(Path(self.env["CMUX_NEXT_ACPMUX_BIN"]).read_text(), "alias\n")
        os.write(pipe, b"ready\n")
        self.step("bundle-cmux-tui-client")
        args = (self.root / "installed").read_text()
        for option in ("--arch arm64", "--expected-commit " + "b"*40, "--require-acpmux",
                       "--require-companions", "--require-capability wireguard-hub"):
            self.assertIn(option, args)

    def test_missing_worker_cannot_reach_install(self):
        self.env["NIGHTLY_ACPMUX_FETCH"] = "a"*40 + ":" + "b"*40
        self.step("build-in-tree-acpmux", "join", success=False)
        self.step("bundle-cmux-tui-client", success=False)
        self.assertFalse((self.root / "installed").exists())

    def test_start_refusal_falls_back_to_verified_synchronous_fetch(self):
        state = self.root / "nightly-helper-builds"
        state.mkdir()
        (state / "tree-acpmux.pid").touch()
        self.step("fetch-tree-companions")
        self.assertNotIn("NIGHTLY_ACPMUX_FETCH", self.env)
        self.assertEqual(self.env["CMUX_NEXT_ACPMUX_BIN"], str(self.root / "companion"))
        self.step("bundle-cmux-tui-client")

    def test_verifier_failure_cannot_reach_install(self):
        (self.root / "bad-digest").touch()
        self.step("fetch-tree-companions")
        self.step("bundle-cmux-tui-client", success=False)
        self.assertFalse((self.root / "installed").exists())

    def test_held_result_cannot_follow_another_tree_or_target(self):
        self.step("fetch-tree-companions")
        for field, value in (("CMUX_TUI_CLIENT_KEY", "c"*40), ("CMUX_TUI_CLIENT_COMMIT", "d"*40),
                             ("NIGHTLY_COMPILE_ARCHS", "arm64 x86_64"), ("TRACK", "rc")):
            old = self.env[field]
            self.env[field] = value
            self.step("bundle-cmux-tui-client", success=False)
            self.env[field] = old
        self.assertFalse((self.root / "installed").exists())
        self.step("bundle-cmux-tui-client")

    def test_rc_and_older_compile_phase_still_fetch_synchronously(self):
        for track, mode in (("rc", "alias-to-cmux"), ("nightly-next", "copy")):
            self.env["TRACK"] = track
            self.script("cmux-next/bundle-acpmux", "mode=" + mode)
            self.step("fetch-tree-companions")
            self.assertNotIn("NIGHTLY_ACPMUX_FETCH", self.env)
            self.assertEqual(self.env["CMUX_NEXT_ACPMUX_BIN"], str(self.root / "companion"))


if __name__ == "__main__":
    unittest.main()
