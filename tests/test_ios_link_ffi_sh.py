#!/usr/bin/env python3
"""scripts/ci/ios_link_ffi.sh: the build fleet builds the framework, a fleet red is the step's red, and a copy is
marked with its input key, so the job's next step reuses it.

Only a run that cannot ask the fleet (no client, no OIDC token: a fork's pull request; an OIDC token that names
another commit than the checkout's: a dispatched ios fast verdict) or gets no answer from it (timeout, unreachable,
no output) builds on its Mac; a fleet red still fails the step.

The `ios` job runs ios-kit (`ios_link_ffi.sh 8`) and then ios-phone-cells (`ios_link_ffi.sh 4`) in one checkout. Only
a fleet copy was marked, so after a Mac fallback the second step built the framework again (1.9 min of Blacksmith run
45720177041). The test runs the script in a throwaway repo with the key script and the build script stubbed.

The ios fast verdict runs the simulator alone (`ios_link_ffi.sh 8 --simulator-only`). Its Mac fallback built both slices,
the host library and the bindgen binary, 22 min of the 40 that cancelled run 46454351608 (cmux#66704, a dispatched
verdict); it now builds the simulator slice alone (build-xcframework.sh --simulator-only, run for real below with cargo,
xcrun and rustup stubbed). That copy is marked `KEY simulator-only` and carries a `simulator-only` file, and no full
consumer takes it: not this script without the flag, not the batch workflow's save, not the worker cache
(tests/test_ios_ffi_cache.py).
"""
import os
import pathlib
import plistlib
import shutil
import subprocess
import tempfile
import unittest

import yaml

# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/ios_link_ffi.sh"

KEY_STUB = """import os, sys
k = os.environ.get("STUB_KEY", "")
if not k:
    sys.exit(1)
print(k)
"""

BUILD_STUB = """#!/usr/bin/env bash
echo "build $*" >> "$STUB_COUNT"
[[ "${STUB_BUILD_FAIL:-0}" == 1 ]] && exit 7
d=cmux-next-ios/CmuxMobileKit/Frameworks/CmuxMobileLinkFFI.xcframework
rm -rf "$d"
mkdir -p "$d"
echo plist > "$d/Info.plist"
[[ " $* " == *" --simulator-only "* ]] && echo sim > "$d/simulator-only"
exit 0
"""


class Repo(unittest.TestCase):
    """A throwaway repo with the key script and the build script stubbed (no tests of its own)."""

    def setUp(self):
        self.dir = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.dir)
        (self.dir / "scripts/ci").mkdir(parents=True)
        shutil.copy(SCRIPT, self.dir / "scripts/ci/ios_link_ffi.sh")
        (self.dir / "scripts/ci/ios_link_ffi_key.py").write_text(KEY_STUB)
        build = self.dir / "cmux-next-ios/rust/scripts/build-xcframework.sh"
        build.parent.mkdir(parents=True)
        build.write_text(BUILD_STUB)
        self.tmp = self.dir / "runner-temp"
        self.tmp.mkdir()
        self.count = self.dir / "builds.txt"

    def run_step(self, key="k1", args=("4",), **extra):
        env = git_fixture_env.fixture_env({
            "PATH": os.environ["PATH"],
            "HOME": str(self.dir),
            "RUNNER_TEMP": str(self.tmp),
            "RUNNER_NAME": "blacksmith-6vcpu-macos-26-test",  # a hosted runner: always the Mac build
            "STUB_KEY": key,
            "STUB_COUNT": str(self.count),
            **extra,
        })
        return subprocess.run(["bash", "scripts/ci/ios_link_ffi.sh", *args], cwd=self.dir, env=env,
                              capture_output=True, text=True)

    def builds(self):
        return len(self.build_calls())

    def build_calls(self):
        """Each build-xcframework.sh call's arguments."""
        return [line.split(" ", 1)[1] if " " in line else "" for line in
                (self.count.read_text().splitlines() if self.count.exists() else [])]

    def mark(self):
        return (self.tmp / "link-ffi-fleet.key").read_text().strip()

class MacBuildMarkTest(Repo):
    """A hosted Mac with no client and no OIDC token (a fork's pull request): the one Mac build left."""

    def test_second_step_reuses_a_mac_build(self):
        first = self.run_step()
        self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
        self.assertIn("Mac fallback", first.stdout)
        self.assertEqual((self.tmp / "link-ffi-fleet.key").read_text().strip(), "k1")
        second = self.run_step()
        self.assertEqual(second.returncode, 0, second.stdout + second.stderr)
        self.assertIn("an earlier step's copy", second.stdout)
        self.assertEqual(self.builds(), 1)

    def test_changed_inputs_build_again(self):
        self.assertEqual(self.run_step(key="k1").returncode, 0)
        self.assertEqual(self.run_step(key="k2").returncode, 0)
        self.assertEqual(self.builds(), 2)
        self.assertEqual((self.tmp / "link-ffi-fleet.key").read_text().strip(), "k2")

    def test_a_failed_build_marks_nothing_and_keeps_its_exit(self):
        r = self.run_step(STUB_BUILD_FAIL="1")
        self.assertEqual(r.returncode, 7, r.stdout + r.stderr)
        self.assertFalse((self.tmp / "link-ffi-fleet.key").exists())

    def test_no_key_marks_nothing(self):
        r = self.run_step(key="")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertFalse((self.tmp / "link-ffi-fleet.key").exists())
        self.assertEqual(self.run_step(key="").returncode, 0)
        self.assertEqual(self.builds(), 2)


CLIENT_STUB = """#!/usr/bin/env bash
echo "$*" >> "$STUB_FLEET"
out=""; while [[ $# -gt 0 ]]; do [[ "$1" == --out ]] && out="$2"; shift; done
rc="${STUB_FLEET_RC:-0}"
if [[ "$rc" == 0 ]]; then mkdir -p "$out/CmuxMobileLinkFFI.xcframework"; echo fleet > "$out/CmuxMobileLinkFFI.xcframework/Info.plist"; fi
exit "$rc"
"""


class FleetRepo(Repo):
    """A throwaway git repo with a stub build fleet client and OIDC route (no tests of its own)."""

    def setUp(self):
        super().setUp()
        self.fleet = self.dir / "fleet.txt"
        subprocess.run(["git", "init", "-q"], cwd=self.dir, check=True)
        subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "x"],
                       cwd=self.dir, check=True)
        client = self.dir / ".local/bin/cmux-ci"
        client.parent.mkdir(parents=True)
        client.write_text(CLIENT_STUB)
        client.chmod(0o755)
        route = self.dir / "scripts/ci/fleet_ios_build.py"
        route.write_text("import os, subprocess, sys\n"
                         "sys.exit(subprocess.call([os.environ['HOME'] + '/.local/bin/cmux-ci', 'route'] + sys.argv[1:]))\n")

    def run_fleet(self, **extra):
        return self.run_step(**{"STUB_FLEET": str(self.fleet), "RUNNER_NAME": "cmux-mac-1", **extra})

    def fleet_calls(self):
        return self.fleet.read_text().splitlines() if self.fleet.exists() else []

    def framework(self):
        return (self.dir / "cmux-next-ios/CmuxMobileKit/Frameworks/CmuxMobileLinkFFI.xcframework/Info.plist").read_text()

    def hosted(self, github_sha):
        (self.dir / ".local/bin/cmux-ci").rename(self.dir / ".local/bin/stub")
        (self.dir / "scripts/ci/fleet_ios_build.py").write_text(
            "import os, subprocess, sys\n"
            "sys.exit(subprocess.call([os.environ['HOME'] + '/.local/bin/stub', 'route'] + sys.argv[1:]))\n")
        return self.run_fleet(RUNNER_NAME="blacksmith-6vcpu-macos-26", ACTIONS_ID_TOKEN_REQUEST_URL="https://token.example",
                              GITHUB_SHA=github_sha)

    def head(self):
        return subprocess.run(["git", "rev-parse", "HEAD"], cwd=self.dir, capture_output=True, text=True,
                              check=True).stdout.strip()


class FleetTest(FleetRepo):
    """The fleet is the builder: its copy is installed and marked; its red fails the step; no answer builds on the Mac."""

    def test_owned_mac_takes_the_fleet_copy(self):
        r = self.run_fleet()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertNotIn("Mac fallback", r.stdout)
        self.assertEqual(self.builds(), 0)
        self.assertEqual(self.framework().strip(), "fleet")
        self.assertIn("--queue-timeout 600", self.fleet_calls()[0])
        self.assertEqual((self.tmp / "link-ffi-fleet.key").read_text().strip(), "k1")
        again = self.run_fleet()
        self.assertIn("an earlier step's copy", again.stdout)
        self.assertEqual(len(self.fleet_calls()), 1)

    def test_a_fleet_red_fails_the_step_with_no_mac_build(self):
        r = self.run_fleet(STUB_FLEET_RC="1")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("::error", r.stdout)
        self.assertIn("bindings", r.stdout)
        self.assertEqual(self.builds(), 0)
        self.assertFalse((self.tmp / "link-ffi-fleet.key").exists())

    def test_no_fleet_answer_builds_on_the_mac(self):
        # cmux#59376 run 46198306598: the fleet job never started, `ios-build` timed out (124) twice, no test ran.
        for rc in ("124", "2", "75"):
            with self.subTest(rc=rc):
                (self.tmp / "link-ffi-fleet.key").unlink(missing_ok=True)
                before = self.builds()
                r = self.run_fleet(STUB_FLEET_RC=rc)
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                self.assertIn("no answer from the build fleet", r.stdout)
                self.assertIn("Mac fallback", r.stdout)
                self.assertNotIn("::error", r.stdout)
                self.assertEqual(self.builds(), before + 1)
                self.assertEqual((self.tmp / "link-ffi-fleet.key").read_text().strip(), "k1")

    def test_no_fleet_answer_then_a_failed_mac_build_keeps_its_exit(self):
        r = self.run_fleet(STUB_FLEET_RC="124", STUB_BUILD_FAIL="1")
        self.assertEqual(r.returncode, 7, r.stdout + r.stderr)
        self.assertFalse((self.tmp / "link-ffi-fleet.key").exists())

    def test_fleet_exit_zero_without_output_builds_on_the_mac(self):
        (self.dir / ".local/bin/cmux-ci").write_text("#!/usr/bin/env bash\necho \"$*\" >> \"$STUB_FLEET\"\nexit 0\n")
        r = self.run_fleet()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("Mac fallback", r.stdout)
        self.assertEqual(self.builds(), 1)

    def test_hosted_mac_asks_the_oidc_route(self):
        r = self.hosted(self.head())
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.builds(), 0)
        self.assertTrue(self.fleet_calls()[0].startswith("route --what ffi"), self.fleet_calls())
        self.assertEqual(self.framework().strip(), "fleet")

    def test_a_checkout_that_is_not_the_tokens_commit_builds_on_the_mac(self):
        # Run 46437201221 (cmux#66704, a dispatched ios fast verdict): the checkout was the merge commit 6743147e, the
        # token named feat-cmux-next's ab41b255, and the route's framework from ab41b255 failed every test bundle
        # with "UniFFI API checksum mismatch" against the pull request's own bindings.
        for github_sha in ("ab41b255ae0c885bf75469da1ac6284cc25dd053", ""):
            with self.subTest(github_sha=github_sha):
                (self.tmp / "link-ffi-fleet.key").unlink(missing_ok=True)
                if (self.dir / ".local/bin/stub").exists():
                    (self.dir / ".local/bin/stub").rename(self.dir / ".local/bin/cmux-ci")
                before = self.builds()
                r = self.hosted(github_sha)
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                self.assertEqual(self.fleet_calls(), [])
                self.assertIn("Mac fallback", r.stdout)
                self.assertIn("is not the token's commit", r.stdout)
                self.assertEqual(self.builds(), before + 1)
                self.assertEqual(self.framework().strip(), "plist")
                self.assertEqual((self.tmp / "link-ffi-fleet.key").read_text().strip(), "k1")

    def test_the_kill_switch_builds_on_the_mac(self):
        r = self.run_fleet(CI_IOS_FFI_FLEET="0")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("Mac fallback", r.stdout)
        self.assertEqual(self.fleet_calls(), [])
        self.assertEqual(self.builds(), 1)


class SimulatorOnlyTest(FleetRepo):
    """The ios fast verdict asks for the simulator slice alone; nothing that needs the whole framework takes that copy."""

    SIM = ("8", "--simulator-only")

    def dispatched(self, args=SIM):
        """A dispatched ios fast verdict on a hosted Mac: no client, and the token names another commit."""
        if (self.dir / ".local/bin/cmux-ci").exists():
            (self.dir / ".local/bin/cmux-ci").rename(self.dir / ".local/bin/stub")
        return self.run_step(args=args, STUB_FLEET=str(self.fleet), RUNNER_NAME="blacksmith-6vcpu-macos-26",
                             ACTIONS_ID_TOKEN_REQUEST_URL="https://token.example",
                             GITHUB_SHA="ab41b255ae0c885bf75469da1ac6284cc25dd053")

    def xcf(self):
        return self.dir / "cmux-next-ios/CmuxMobileKit/Frameworks/CmuxMobileLinkFFI.xcframework"

    def test_a_simulator_only_fallback_asks_for_the_simulator_slice_alone(self):
        # Run 46454351608: the fallback built aarch64-apple-ios (7m03s), aarch64-apple-ios-sim (5m30s), the host
        # library (4m57s) and the bindgen binary (3m38s); the verdict runs only the simulator.
        r = self.dispatched()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("Mac fallback", r.stdout)
        self.assertIn("(the simulator slice only)", r.stdout)
        self.assertEqual(self.build_calls(), ["--simulator-only"])
        self.assertEqual(self.fleet_calls(), [])
        self.assertEqual(self.mark(), "k1 simulator-only")
        self.assertTrue((self.xcf() / "simulator-only").is_file())

    def test_without_the_flag_the_fallback_builds_the_whole_framework(self):
        r = self.dispatched(args=("8",))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertNotIn("simulator slice only", r.stdout)
        self.assertEqual(self.build_calls(), [""])
        self.assertEqual(self.mark(), "k1")

    def test_a_full_consumer_refuses_the_simulator_only_copy(self):
        self.assertEqual(self.dispatched().returncode, 0)
        r = self.dispatched(args=("4",))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertNotIn("an earlier step's copy", r.stdout)
        self.assertEqual(self.build_calls(), ["--simulator-only", ""])
        self.assertEqual(self.mark(), "k1")
        self.assertFalse((self.xcf() / "simulator-only").exists())

    def test_a_full_consumer_refuses_a_framework_holding_the_file_even_when_marked_with_the_key(self):
        self.assertEqual(self.dispatched().returncode, 0)
        (self.tmp / "link-ffi-fleet.key").write_text("k1\n")
        r = self.dispatched(args=("4",))
        self.assertNotIn("an earlier step's copy", r.stdout)
        self.assertEqual(self.builds(), 2)

    def test_a_simulator_only_consumer_reuses_its_own_copy_and_a_full_one(self):
        self.assertEqual(self.dispatched().returncode, 0)
        again = self.dispatched()
        self.assertIn("an earlier step's copy", again.stdout)
        self.assertEqual(self.builds(), 1)
        full = self.dispatched(args=("4",))
        self.assertEqual(full.returncode, 0, full.stdout + full.stderr)
        self.assertEqual(self.builds(), 2)
        self.assertIn("an earlier step's copy", self.dispatched().stdout)
        self.assertEqual(self.builds(), 2)

    def test_other_inputs_are_not_reused_by_a_simulator_only_consumer(self):
        self.assertEqual(self.dispatched().returncode, 0)
        self.assertEqual(self.run_step(key="k2", args=self.SIM, RUNNER_NAME="blacksmith-6vcpu-macos-26").returncode, 0)
        self.assertEqual(self.builds(), 2)
        self.assertEqual(self.mark(), "k2 simulator-only")

    def test_the_fleet_still_builds_the_whole_framework(self):
        r = self.run_fleet(args=self.SIM)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.builds(), 0)
        self.assertNotIn("--simulator-only", self.fleet_calls()[0])
        self.assertEqual(self.mark(), "k1")
        # A full consumer takes the fleet's copy.
        self.assertIn("an earlier step's copy", self.run_fleet().stdout)

    def test_the_fast_verdict_asks_for_the_simulator_slice(self):
        script = (ROOT / "scripts/ci/ios_fast_verdict.sh").read_text()
        self.assertIn("bash scripts/ci/ios_link_ffi.sh 8 --simulator-only || exit 1", script)
        # The ci/steps.toml steps (ios-kit, ios-phone-cells) stay full consumers.
        steps = (ROOT / "ci/steps.toml").read_text()
        self.assertIn("bash scripts/ci/ios_link_ffi.sh", steps)
        self.assertNotIn("ios_link_ffi.sh 8 --simulator-only", steps)
        self.assertNotIn("ios_link_ffi.sh 4 --simulator-only", steps)

    def batch_save_key(self, mark):
        """cmux-next-pr-pipeline-ios-batch.yml's save gate, run as the workflow runs it: the cache key it would save
        the job's framework under, or '' for none."""
        wf = yaml.safe_load((ROOT / ".github/workflows/cmux-next-pr-pipeline-ios-batch.yml").read_text())
        step = next(s for s in wf["jobs"]["ios"]["steps"] if s.get("id") == "xcf-key")
        bin_dir = self.dir / "stub-bin"
        bin_dir.mkdir(exist_ok=True)
        (bin_dir / "xcodebuild").write_text("#!/usr/bin/env bash\necho 'Xcode 26.2'\necho 'Build version 17C52'\n")
        (bin_dir / "xcodebuild").chmod(0o755)
        (self.tmp / "link-ffi-fleet.key").write_text(mark + "\n")
        out = self.dir / "github-output"
        out.write_text("")
        env = git_fixture_env.fixture_env({
            "PATH": f"{bin_dir}:{os.environ['PATH']}", "HOME": str(self.dir), "RUNNER_TEMP": str(self.tmp),
            "RUNNER_OS": "macOS", "RUNNER_ARCH": "ARM64", "STUB_KEY": "k1", "GITHUB_OUTPUT": str(out)})
        r = subprocess.run(["bash", "-c", step["run"]], cwd=self.dir, env=env, capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        return "".join(line.split("=", 1)[1] for line in out.read_text().splitlines() if line.startswith("key="))

    def test_the_batch_save_never_saves_a_simulator_only_copy(self):
        # The only Actions cache save fed by this script's output: it saves only what the mark names as KEY.
        self.assertEqual(self.dispatched().returncode, 0)
        self.assertEqual(self.mark(), "k1 simulator-only")
        self.assertEqual(self.batch_save_key(self.mark()), "")
        self.assertTrue(self.batch_save_key("k1").endswith("-k1"))  # the full copy's mark still saves


REAL_BUILD = ROOT / "cmux-next-ios/rust/scripts/build-xcframework.sh"
RESTORE_LOCK = ROOT / "cmux-next-ios/rust/scripts/restore-ios-patch-lock.sh"

# cargo, as build-xcframework.sh calls it: a --target build leaves that slice's static library, a host build the
# dylib, and `run ... generate --library L` writes bindings only when L was built (so a mode that names a library it
# never built fails here as it would on a Mac).
CARGO_STUB = """#!/usr/bin/env bash
echo "cargo $*" >> "$STUB_LOG"
case "$1" in
  build)
    t=""; prev=""
    for a in "$@"; do [[ "$prev" == --target ]] && t="$a"; prev="$a"; done
    if [[ -n "$t" ]]; then
      mkdir -p "$CARGO_TARGET_DIR/$t/release" && echo "$t" > "$CARGO_TARGET_DIR/$t/release/libcmux_mobile_link_ffi.a"
    else
      mkdir -p "$CARGO_TARGET_DIR/release" && echo host > "$CARGO_TARGET_DIR/release/libcmux_mobile_link_ffi.dylib"
    fi ;;
  run)
    lib=""; out=""; prev=""
    for a in "$@"; do [[ "$prev" == --library ]] && lib="$a"; [[ "$prev" == --out-dir ]] && out="$a"; prev="$a"; done
    [[ -f "$lib" ]] || { echo "uniffi-bindgen: no library at $lib" >&2; exit 1; }
    echo "// bindings from $(cat "$lib")" > "$out/CmuxMobileLinkFFI.swift"
    echo "// header" > "$out/CmuxMobileLinkFFIFFI.h" ;;
esac
"""
RUSTUP_STUB = """#!/usr/bin/env bash
echo "rustup $*" >> "$STUB_LOG"
[[ "$1 $2" == "target list" ]] && printf '%s\\n' $STUB_INSTALLED
exit 0
"""
XCRUN_STUB = """#!/usr/bin/env bash
echo "xcrun $*" >> "$STUB_LOG"
for a in "$@"; do [[ "$a" == --show-sdk-path ]] && { echo "$STUB_SDK"; exit 0; }; done
exit 0
"""
NM_STUB = """#!/usr/bin/env bash
echo "0000000000000000 T _uniffi_cmux_mobile_link_ffi_fn_func_cmux_mobile_version"
"""
# The build patches nix with BSD `sed -i ''`; on a Linux runner's GNU sed that is `sed -i`.
SED_SHIM = """#!/usr/bin/env bash
if [[ "$1" == -i && "$2" == "" ]] && "$REAL_SED" --version >/dev/null 2>&1; then
  shift 2
  exec "$REAL_SED" -i "$@"
fi
exec "$REAL_SED" "$@"
"""


class BuildScriptSlicesTest(unittest.TestCase):
    """build-xcframework.sh itself, with the toolchain stubbed: what --simulator-only builds and leaves."""

    def setUp(self):
        self.dir = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.dir)
        rust = self.dir / "cmux-next-ios/rust"
        (rust / "scripts").mkdir(parents=True)
        shutil.copy(REAL_BUILD, rust / "scripts/build-xcframework.sh")
        shutil.copy(RESTORE_LOCK, rust / "scripts/restore-ios-patch-lock.sh")
        (rust / "Cargo.lock").write_text("# lock\n")
        (rust / "crates/cmux-mobile-link-ffi").mkdir(parents=True)
        (rust / "crates/cmux-mobile-link-ffi/Cargo.toml").write_text('[package]\nversion = "0.1.0"\n')
        nix = self.dir / "cargo/registry/src/index/nix-0.26.4/src"
        (nix / "sys/socket").mkdir(parents=True)
        (nix / "lib.rs").write_text("#![deny(unused)]\n")
        (nix / "sys/socket/addr.rs").write_text("libc::sockaddr_ctl libc::AF_SYS_CONTROL\n")
        (nix / "sys/socket/mod.rs").write_text("libc::SYSPROTO_EVENT libc::SYSPROTO_CONTROL\n")
        (self.dir / "sdk").mkdir()
        self.bin = self.dir / "bin"
        self.bin.mkdir()
        for name, body in (("cargo", CARGO_STUB), ("rustup", RUSTUP_STUB), ("xcrun", XCRUN_STUB), ("nm", NM_STUB),
                           ("plutil", "#!/usr/bin/env bash\nexit 0\n"), ("sed", SED_SHIM)):
            (self.bin / name).write_text(body)
            (self.bin / name).chmod(0o755)
        self.log = self.dir / "calls.log"
        self.xcf = self.dir / "cmux-next-ios/CmuxMobileKit/Frameworks/CmuxMobileLinkFFI.xcframework"

    def build(self, *args, installed="aarch64-apple-ios aarch64-apple-ios-sim"):
        env = git_fixture_env.fixture_env({
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "HOME": str(self.dir),
            "CARGO_HOME": str(self.dir / "cargo"),
            "CARGO_TARGET_DIR": str(self.dir / "target"),
            "REAL_SED": shutil.which("sed"),
            "STUB_LOG": str(self.log),
            "STUB_SDK": str(self.dir / "sdk"),
            "STUB_INSTALLED": installed,
        })
        return subprocess.run(["bash", "cmux-next-ios/rust/scripts/build-xcframework.sh", *args], cwd=self.dir,
                              env=env, capture_output=True, text=True)

    def calls(self, tool):
        return [line for line in self.log.read_text().splitlines() if line.startswith(tool + " ")]

    def cargo_builds(self):
        """The release builds' --target (`host` for none)."""
        out = []
        for line in self.calls("cargo"):
            words = line.split()
            if words[1] == "build":
                out.append(words[words.index("--target") + 1] if "--target" in words else "host")
        return out

    def bindgen_library(self):
        words = next(line for line in self.calls("cargo") if line.split()[1] == "run").split()
        return words[words.index("--library") + 1]

    def libraries(self):
        with open(self.xcf / "Info.plist", "rb") as f:
            return sorted(lib["LibraryIdentifier"] for lib in plistlib.load(f)["AvailableLibraries"])

    def test_the_default_builds_the_whole_framework_as_before(self):
        r = self.build()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        # No redundant separate host library build: uniffi-bindgen reads byte-identical metadata
        # from the simulator static library that both modes already build.
        self.assertEqual(self.cargo_builds(), ["aarch64-apple-ios", "aarch64-apple-ios-sim"])
        self.assertTrue(self.bindgen_library().endswith("/target/aarch64-apple-ios-sim/release/libcmux_mobile_link_ffi.a"))
        self.assertEqual(self.libraries(), ["ios-arm64", "ios-arm64-simulator"])
        self.assertFalse((self.xcf / "simulator-only").exists())
        self.assertIn("verified: bindings typecheck and link for the iOS simulator", r.stdout)

    def test_unchanged_bindings_preserve_swift_mtime(self):
        self.assertEqual(self.build("--simulator-only").returncode, 0)
        swift_file = self.dir / "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLinkFFI/CmuxMobileLinkFFI.swift"
        old_ns = swift_file.stat().st_mtime_ns - 60_000_000_000
        os.utime(swift_file, ns=(old_ns, old_ns))
        r = self.build("--simulator-only")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(swift_file.stat().st_mtime_ns, old_ns)

    def test_simulator_only_builds_the_simulator_slice_alone(self):
        r = self.build("--simulator-only", installed="")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        # No device slice and no separate host library build: the bindgen binary's own build is the one host build.
        self.assertEqual(self.cargo_builds(), ["aarch64-apple-ios-sim"])
        self.assertEqual([c for c in self.calls("rustup") if " add " in c], ["rustup target add aarch64-apple-ios-sim"])
        # uniffi's library mode reads the metadata from the slice's own static library.
        self.assertTrue(self.bindgen_library().endswith("/target/aarch64-apple-ios-sim/release/libcmux_mobile_link_ffi.a"))
        # Marked twice over: the Info.plist names no device library (a device or archive build stops on it), and the
        # file every full consumer refuses.
        self.assertEqual(self.libraries(), ["ios-arm64-simulator"])
        self.assertFalse((self.xcf / "ios-arm64").exists())
        self.assertIn("not the full framework", (self.xcf / "simulator-only").read_text())
        # The bindings still typecheck and link against the simulator slice.
        self.assertTrue(any("swiftc" in c and "ios-arm64-simulator" in c for c in self.calls("xcrun")))
        sources = self.dir / "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLinkFFI/CmuxMobileLinkFFI.swift"
        self.assertIn("aarch64-apple-ios-sim", sources.read_text())

    def test_a_full_build_after_a_simulator_only_one_drops_the_mark(self):
        self.assertEqual(self.build("--simulator-only").returncode, 0)
        r = self.build()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertFalse((self.xcf / "simulator-only").exists())
        self.assertEqual(self.libraries(), ["ios-arm64", "ios-arm64-simulator"])

    def test_an_unknown_argument_is_refused(self):
        r = self.build("--device-only")
        self.assertEqual(r.returncode, 2)
        self.assertIn("usage: build-xcframework.sh [--simulator-only]", r.stderr)
        self.assertFalse(self.log.exists())


if __name__ == "__main__":
    unittest.main()
