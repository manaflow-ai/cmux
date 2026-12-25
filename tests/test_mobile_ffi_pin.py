#!/usr/bin/env python3
"""The cmux-mobile-ffi publish-and-pin pipeline (RFD 0213 slice 1).

cmux-mobile-ffi.yml publishes each feat-cmux-next build of the iOS Rust core as
the release cmux-mobile-ffi-<sha> and its repin job pins it in
Packages/Shared/CmuxMobileFFI (mobile-ffi-pin.json and the uniffi bindings, one
commit), the package ios/CmuxiOS links. This test holds:

- the pin file's one format (scripts/cmux-next/mobile_ffi_pin.py), and the
  committed pin parses;
- the additive judgment that lets a re-pin skip the pull request;
- the workflow's push paths cover every input check-mobile-ffi-pin.sh lists, or a
  change to one would never be published;
- publish-mobile-ffi-repin.sh against a local remote and release: the first pin
  goes to the mobile-ffi-repin branch, an additive one lands on the base, a
  narrowing one goes to the branch, and an older release never pins backwards.
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
PIN_TOOL = ROOT / "scripts/cmux-next/mobile_ffi_pin.py"
CHECK = ROOT / "scripts/cmux-next/check-mobile-ffi-pin.sh"
WORKFLOW = ROOT / ".github/workflows/cmux-mobile-ffi.yml"
RELEASE_WORKFLOW = ROOT / ".github/workflows/cmux-mobile-ffi-release.yml"
PIN = ROOT / "Packages/Shared/CmuxMobileFFI/mobile-ffi-pin.json"
SCRIPTS = [
    "scripts/cmux-next/mobile_ffi_pin.py",
    "scripts/cmux-next/check-mobile-ffi-pin.sh",
    "scripts/cmux-next/repin-mobile-ffi.sh",
    "scripts/cmux-next/publish-mobile-ffi-repin.sh",
    "scripts/ci/app_ffi_pin.py",
]
CLEAN_ENV = {k: v for k, v in os.environ.items() if not k.startswith(("GIT_", "GITHUB_"))}
# The system git, never a wrapper on PATH (a lane VM's git routes pushes through its broker).
_GIT = shutil.which("git", path="/usr/local/bin:/usr/bin:/bin") or "git"
_BIN = tempfile.mkdtemp(prefix="mobile-ffi-pin-bin-")
os.symlink(_GIT, os.path.join(_BIN, "git"))
CLEAN_ENV.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
# without_auto_maintenance: the test points GIT_CONFIG_GLOBAL at os.devnull itself.
git_fixture_env.without_auto_maintenance(CLEAN_ENV)
CLEAN_ENV["PATH"] = _BIN + os.pathsep + CLEAN_ENV.get("PATH", "")


def run(args, cwd=None, env=None, check=True):
    result = subprocess.run(args, cwd=cwd, env=env or CLEAN_ENV, capture_output=True, text=True)
    if check and result.returncode != 0:
        raise AssertionError(f"{args} exited {result.returncode}\n{result.stdout}\n{result.stderr}")
    return result


class PinFormat(unittest.TestCase):
    def tool(self, *args):
        return run([sys.executable, "-I", str(PIN_TOOL), *args], check=False)

    def test_committed_pin_reads(self):
        result = self.tool("read", str(PIN))
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_round_trip_and_refusals(self):
        with tempfile.TemporaryDirectory() as tmp:
            pin = Path(tmp, "pin.json")
            sha, checksum = "a" * 40, "b" * 64
            self.assertEqual(self.tool("write", sha, checksum, str(pin)).returncode, 0)
            self.assertEqual(self.tool("read", str(pin)).stdout.strip(), f"{sha} {checksum}")
            for text in (
                '{"url": "", "checksum": ""}',  # no trailing newline: not the one format
                '{"checksum": "", "url": ""}\n',
                json.dumps({"url": "https://example.com/x.zip", "checksum": checksum}) + "\n",
                json.dumps({"url": "", "checksum": "", "extra": 1}) + "\n",
            ):
                pin.write_text(text)
                self.assertNotEqual(self.tool("read", str(pin)).returncode, 0, text)
            self.assertNotEqual(self.tool("write", "abc", checksum, str(pin)).returncode, 0)

    def test_additive(self):
        with tempfile.TemporaryDirectory() as tmp:
            old, new, narrow = Path(tmp, "old"), Path(tmp, "new"), Path(tmp, "narrow")
            old.write_text("public func feedPushJson(op: String, request: String) -> String {\n  x\n}\n")
            new.write_text(old.read_text() + "public func screenJson(request: String) -> String {\n}\n")
            narrow.write_text("public func screenJson(request: String) -> String {\n}\n")
            self.assertEqual(self.tool("additive", str(old), str(new)).returncode, 0)
            self.assertNotEqual(self.tool("additive", str(old), str(narrow)).returncode, 0)


class Workflow(unittest.TestCase):
    def test_android_16k_segments(self):
        steps = yaml.safe_load(WORKFLOW.read_text())["jobs"]["android"]["steps"]
        build = next(step["run"] for step in steps if step["name"] == "Build Android libraries")
        self.assertIn("link-arg=-Wl,-z,max-page-size=16384", build)
        self.assertIn("llvm-readelf", build)
        self.assertIn("align < 16384", build)

        # Exercise the local check without Rust, an SDK or a network connection.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ndk = root / "toolchains/llvm/prebuilt/test/bin"
            ndk.mkdir(parents=True)
            cargo = root / "cargo"
            cargo.write_text("""#!/bin/bash
set -eu
case "$1" in
    ndk) [[ "$RUSTFLAGS" == *link-arg=-Wl,-z,max-page-size=16384* ]] ;;
    run) [[ "$*" == *"$CARGO_TARGET_DIR/debug/libcmux_mobile_ffi."* ]] ;;
    build) [[ "$RUSTFLAGS" == "-C opt-level=1" ]] ;;
    *) exit 1 ;;
esac
""")
            cargo.chmod(0o755)
            (root / "cargo-ndk").symlink_to(cargo)
            readelf = ndk / "llvm-readelf"
            readelf.write_text("""#!/bin/bash
echo "  LOAD 0x0 0x4000"
if [[ "$2" == */x86_64/* ]]; then echo "  LOAD 0x0 $ALIGN"; fi
""")
            readelf.chmod(0o755)
            env = dict(PATH=f"{root}:/usr/bin:/bin", ANDROID_NDK_HOME=tmp, PROFILE="dev",
                       CARGO_TARGET_DIR=str(root / "cargo target"), RUSTFLAGS="-C opt-level=1",
                       CMUX_ANDROID_FFI_OUT=str(root / "generated"))
            script = ROOT / "cmux-next-android/scripts/build-shared-ffi.sh"
            for align in ("0x4000", "0x10000"):
                run(["bash", str(script)], env=dict(env, ALIGN=align))
            bad = run(["bash", str(script)], env=dict(env, ALIGN="0x1000"), check=False)
            self.assertNotEqual(bad.returncode, 0)
            self.assertIn("x86_64/libcmux_mobile_ffi.so needs 16 KiB", bad.stderr)

    def test_push_paths_cover_inputs(self):
        workflow = yaml.safe_load(WORKFLOW.read_text())
        on = workflow.get("on", workflow.get(True))
        paths = on["push"]["paths"]
        inputs = run(["bash", str(CHECK), "--list-inputs"]).stdout.split()
        self.assertIn("cmux-tui/crates/cmux-mobile-ffi", inputs)
        for item in inputs:
            self.assertTrue(
                any(p == item or (p.endswith("/**") and item.startswith(p[:-3])) for p in paths),
                f"{item} is an input of the published library but not in cmux-mobile-ffi.yml's push paths",
            )

    def test_no_gh_pr_edit_in_ci(self):
        # `gh pr edit` reads repository.pullRequest.projectCards, which GitHub refuses ("Projects (classic) is
        # being deprecated"): the mobile FFI repin went red on it after the app FFI repin had already moved to
        # REST (run 46992028951). Every script and workflow edits pull requests through `gh api` instead.
        offenders = []
        for top in ("scripts", ".github"):
            for path in sorted((ROOT / top).rglob("*")):
                if not path.is_file() or path.suffix not in {".sh", ".py", ".yml", ".yaml", ".bash", ""}:
                    continue
                try:
                    text = path.read_text(encoding="utf-8")
                except (UnicodeDecodeError, OSError):
                    continue
                for number, line in enumerate(text.splitlines(), 1):
                    code = line.split("#", 1)[0]
                    # `gh issue edit` reads the same refused fields (risk-tier.yml spent six job-token calls a run on it).
                    if re.search(r"\bgh\s+(pr|issue)\s+edit\b", code):
                        offenders.append(f"{path.relative_to(ROOT)}:{number}")
        self.assertEqual(offenders, [], "edit pull requests and issues with `gh api` (REST), not `gh pr edit` / `gh issue edit`")

    def test_publish_and_repin_jobs(self):
        build = yaml.safe_load(WORKFLOW.read_text())["jobs"]
        self.assertIn("check-mobile-ffi-pin.sh", json.dumps(build["rust"]["steps"]))
        self.assertIn("refs/heads/feat-cmux-next", build["release"]["if"])
        # Called in the same run, never dispatched: `gh workflow run` spends the
        # shared Actions installation REST budget (HTTP 403, run 46205839614).
        self.assertEqual(build["release"]["uses"], "./.github/workflows/cmux-mobile-ffi-release.yml")
        self.assertEqual(sorted(build["release"]["with"]), ["checksum", "run_id", "source"])
        self.assertNotIn("gh workflow run", json.dumps(build))
        # The wildcard-push build workflow hands the release the base pin's push
        # identity and the FFI release App credentials by name only: the caller
        # has no environment, so its value is empty, and GitHub gives a called
        # job its own ffi-release value only for a name the caller passed (not
        # passed, it was "" and the publish failed: runs 46247187514, 46298962770).
        self.assertNotIn("environment", build["release"])
        self.assertEqual(
            build["release"]["secrets"],
            {name: "${{ secrets.%s }}" % name for name in (
                "CMUX_PR_AUTOFIX_APP_ID", "CMUX_PR_AUTOFIX_APP_KEY",
                "CMUX_FFI_RELEASE_APP_ID", "CMUX_FFI_RELEASE_APP_KEY")},
        )
        others = {name: job for name, job in build.items() if name != "release"}
        self.assertNotIn("secrets.", json.dumps(others), "no other build job reads a secret")
        self.assertNotIn("CMUX_FFI_RELEASE_APP", json.dumps(others))
        release = yaml.safe_load(RELEASE_WORKFLOW.read_text())
        on = release.get("on", release.get(True))
        self.assertEqual(sorted(on), ["push", "workflow_call", "workflow_dispatch"])
        # The push of the file itself only registers it for a manual dispatch;
        # both jobs need inputs.source (asserted below), so a push runs nothing.
        self.assertEqual(on["push"]["paths"], [".github/workflows/cmux-mobile-ffi-release.yml"])
        self.assertEqual(sorted(on["workflow_call"]["inputs"]), ["checksum", "run_id", "source"])
        self.assertEqual(sorted(on["workflow_dispatch"]["inputs"]), ["checksum", "run_id", "source"])
        jobs = release["jobs"]
        for name in ("publish", "repin"):
            self.assertEqual(jobs[name].get("environment"), "ffi-release", name)
            self.assertIn("inputs.source != ''", jobs[name]["if"], name)
            self.assertIn("github.ref == 'refs/heads/feat-cmux-next'", jobs[name]["if"], name)
        self.assertIn("publish-mobile-ffi-repin.sh", json.dumps(jobs["repin"]["steps"]))

    def test_ios_package_reads_the_pin(self):
        manifest = (ROOT / "ios/CmuxiOS/Package.swift").read_text()
        self.assertIn("Packages/Shared/CmuxMobileFFI/mobile-ffi-pin.json", manifest)
        self.assertIn('.product(name: "CmuxMobileFFI", package: "CmuxMobileFFI")', manifest)


class Repin(unittest.TestCase):
    """publish-mobile-ffi-repin.sh against a bare remote and a file:// release."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.remote = self.tmp / "remote.git"
        self.work = self.tmp / "work"
        self.releases = self.tmp / "releases"
        git_fixture_env.init_repo(self.remote, "--bare", "-b", "feat-cmux-next", env=CLEAN_ENV)
        run(["git", "init", "--quiet", "-b", "feat-cmux-next", str(self.work)])
        for rel in SCRIPTS:
            dest = self.work / rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / rel, dest)
        crate = self.work / "cmux-tui/crates/cmux-mobile-ffi"
        (crate / "src").mkdir(parents=True)
        (crate / "Cargo.toml").write_text('[package]\nname = "cmux-mobile-ffi"\n')
        (crate / "src/lib.rs").write_text("// 1\n")
        (self.work / "cmux-tui/rust-toolchain.toml").write_text("[toolchain]\n")
        pkg = self.work / "Packages/Shared/CmuxMobileFFI"
        pkg.mkdir(parents=True)
        (pkg / "mobile-ffi-pin.json").write_text('{"url": "", "checksum": ""}\n')
        self.git("config", "user.name", "t")
        self.git("config", "user.email", "t@example.com")
        self.git("config", f"url.{self.remote}.insteadOf", "https://github.com/manaflow-ai/cmux.git")
        self.commit("base")
        self.git("push", "--quiet", "https://github.com/manaflow-ai/cmux.git", "HEAD:refs/heads/feat-cmux-next")

    def git(self, *args):
        return run(["git", *args], cwd=self.work).stdout.strip()

    def commit(self, message):
        self.git("add", "-A")
        self.git("commit", "--quiet", "--allow-empty", "-m", message)
        return self.git("rev-parse", "HEAD")

    def advance(self, text):
        """A new FFI source commit on the remote base; returns its sha."""
        self.git("fetch", "--quiet", "https://github.com/manaflow-ai/cmux.git", "feat-cmux-next")
        self.git("checkout", "--quiet", "--force", "--detach", "FETCH_HEAD")
        (self.work / "cmux-tui/crates/cmux-mobile-ffi/src/lib.rs").write_text(text)
        sha = self.commit(f"ffi {text.strip()}")
        self.git("push", "--quiet", "https://github.com/manaflow-ai/cmux.git", "HEAD:refs/heads/feat-cmux-next")
        return sha

    def release(self, sha, bindings):
        directory = self.releases / f"cmux-mobile-ffi-{sha}"
        directory.mkdir(parents=True)
        checksum = hashlib.sha256(sha.encode()).hexdigest()
        (directory / "CmuxMobileFFI.swift").write_text(bindings)
        digest = hashlib.sha256(bindings.encode()).hexdigest()
        (directory / "SHA256SUMS").write_text(
            f"{checksum}  CmuxMobileFFIFFI.xcframework.zip\n{digest}  CmuxMobileFFI.swift\n")
        (directory / "SOURCE_SHA").write_text(sha + "\n")
        return checksum

    def repin(self, sha, checksum, base_pin=True):
        env = dict(CLEAN_ENV, SOURCE=sha, CHECKSUM=checksum, APP_TOKEN="app", GH_TOKEN="",
                   BASE_TOKEN="base", BASE_PIN_ENABLED="true" if base_pin else "false",
                   GITHUB_REPOSITORY="manaflow-ai/cmux",
                   CMUX_MOBILE_FFI_RELEASE_BASE=f"file://{self.releases}")
        return run(["bash", "scripts/cmux-next/publish-mobile-ffi-repin.sh"], cwd=self.work, env=env)

    def remote_pin(self, branch):
        return run(["git", "--git-dir", str(self.remote), "show",
                    f"{branch}:Packages/Shared/CmuxMobileFFI/mobile-ffi-pin.json"], check=False).stdout

    def test_pipeline(self):
        api = "public func feedPushJson(op: String, request: String) -> String {\n}\n"
        first = self.advance("// 2\n")
        out = self.repin(first, self.release(first, api)).stdout
        self.assertIn("first pin", out)
        self.assertIn(first, self.remote_pin("mobile-ffi-repin"))
        self.assertNotIn(first, self.remote_pin("feat-cmux-next"), "the first pin goes through the pull request")

        # Merge that pull request (fast-forward), then an additive release lands on the base.
        tip = run(["git", "--git-dir", str(self.remote), "rev-parse", "mobile-ffi-repin"]).stdout.strip()
        run(["git", "--git-dir", str(self.remote), "update-ref", "refs/heads/feat-cmux-next", tip])
        second = self.advance("// 3\n")
        self.repin(second, self.release(second, api + "public func screenJson(request: String) -> String {\n}\n"))
        self.assertIn(second, self.remote_pin("feat-cmux-next"))

        # An older release finishing late pins nothing.
        out = self.repin(first, hashlib.sha256(first.encode()).hexdigest()).stdout
        self.assertIn("already newer", out)
        self.assertIn(second, self.remote_pin("feat-cmux-next"))

        # A release that drops a public declaration goes through the pull request.
        third = self.advance("// 4\n")
        out = self.repin(third, self.release(third, "public func screenJson(request: String) -> String {\n}\n")).stdout
        self.assertIn("drop or change a public declaration", out)
        self.assertIn(second, self.remote_pin("feat-cmux-next"))
        self.assertIn(third, self.remote_pin("mobile-ffi-repin"))

        # The pinned base passes the check against the release.
        self.git("fetch", "--quiet", "https://github.com/manaflow-ai/cmux.git", "feat-cmux-next")
        self.git("checkout", "--quiet", "--force", "--detach", "FETCH_HEAD")
        self.git("reset", "--quiet", "--hard", "HEAD~1")  # back to the pinned tip, before // 4
        env = dict(CLEAN_ENV, CMUX_MOBILE_FFI_RELEASE_BASE=f"file://{self.releases}")
        out = run(["bash", "scripts/cmux-next/check-mobile-ffi-pin.sh", "--verify-release"], cwd=self.work, env=env).stdout
        self.assertIn("committed bindings", out)



FAKE_GH = r"""#!/usr/bin/env bash
# A release store in $STATE: create answers HTTP 504 yet makes the release with
# only the archive, as a GitHub 5xx can; view, upload and download act on it.
set -u
rel="$STATE/release"
echo "$*" >> "$STATE/calls"
case "$1 $2" in
  "release view")
    [[ -d "$rel" ]] || { echo "release not found" >&2; exit 1; }
    if [[ " $* " == *" --json assets "* ]]; then ls "$rel"; fi
    exit 0 ;;
  "release create")
    mkdir -p "$rel"; cp "$4" "$rel/"
    echo "HTTP 504: We couldn't respond to your request in time." >&2; exit 1 ;;
  "release upload")
    shift 3
    for f in "$@"; do [[ "$f" == --clobber ]] && exit 9; cp "$f" "$rel/"; done ;;
  "release download")
    cp "$rel/CmuxMobileFFIFFI.xcframework.zip" "${@: -1}/" ;;
esac
"""


class PublishStepIsIdempotent(unittest.TestCase):
    """A create that answers 504 but half-makes the release is finished by
    uploading only the missing assets, never by overwriting (forum 1671)."""

    def test_half_made_release_gets_its_missing_assets(self):
        steps = yaml.safe_load(RELEASE_WORKFLOW.read_text())["jobs"]["publish"]["steps"]
        script = next(s["run"] for s in steps if s.get("name") == "Create the release (never overwrite)")
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            assets = tmp / "artifact/xcframework"
            assets.mkdir(parents=True)
            source = "a" * 40
            (assets / "CmuxMobileFFIFFI.xcframework.zip").write_bytes(b"zip")
            (assets / "CmuxMobileFFI.swift").write_text("swift")
            (assets / "SOURCE_SHA").write_text(source + "\n")
            checksum = hashlib.sha256(b"zip").hexdigest()
            sums = f"{checksum}  CmuxMobileFFIFFI.xcframework.zip\n"
            sums += f"{hashlib.sha256(b'swift').hexdigest()}  CmuxMobileFFI.swift\n"
            (assets / "SHA256SUMS").write_text(sums)
            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            for name, body in (("gh", FAKE_GH), ("sleep", "#!/bin/sh\nexit 0\n")):
                (bin_dir / name).write_text(body)
                (bin_dir / name).chmod(0o755)
            state = tmp / "state"
            state.mkdir()
            env = git_fixture_env.fixture_env({
                "PATH": f"{bin_dir}:{os.environ['PATH']}",
                "STATE": str(state),
                "RUNNER_TEMP": str(tmp),
                "TAG": f"cmux-mobile-ffi-{source}",
                "SOURCE": source,
                "CHECKSUM": checksum,
                "HAND_PUBLISH": "by hand",
                "GH_REPO": "o/r",
            })
            result = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual(
                sorted(p.name for p in (state / "release").iterdir()),
                ["CmuxMobileFFI.swift", "CmuxMobileFFIFFI.xcframework.zip", "SHA256SUMS", "SOURCE_SHA"],
            )
            calls = (state / "calls").read_text()
            self.assertEqual(calls.count("release create"), 1, calls)
            self.assertNotIn("--clobber", calls)

if __name__ == "__main__":
    try:
        unittest.main()
    finally:
        shutil.rmtree(_BIN, ignore_errors=True)
