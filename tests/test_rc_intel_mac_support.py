#!/usr/bin/env python3
"""Unit tests for Intel (x86_64) + universal RC build support on feat-cmux-next.

Covers:
1. scripts/cmux-next/build-cloud-v2-bridge.sh universal (arm64 + x64 lipo) auto-detection and key invalidation.
2. scripts/cmux-next/drop-remote-browser-host-without-arch.sh dropping arm64-only host on x86_64 thinning.
3. scripts/cmux-next/pin-cmux-tui.sh resolve-newest-published with CMUX_TUI_TREE_REQUIRE_X86_64=1.
4. RC vs nightly-next publish scripts (assemble legacy names, release assets, release notes).
"""
from __future__ import annotations

import json
import os
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def write_exec(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


class TestCloudV2BridgeUniversal(unittest.TestCase):
    def _make_repo(self, tmp: Path) -> tuple[Path, Path]:
        repo = tmp / "repo"
        script = repo / "scripts/cmux-next/build-cloud-v2-bridge.sh"
        script.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(ROOT / "scripts/cmux-next/build-cloud-v2-bridge.sh", script)
        (repo / "cloud-ts/apps/cmux-bridge/src").mkdir(parents=True, exist_ok=True)
        (repo / "cloud-ts/packages/protocol/src").mkdir(parents=True, exist_ok=True)
        (repo / "cloud-ts/packages/client/src").mkdir(parents=True, exist_ok=True)
        (repo / "cloud-ts/apps/cmux-bridge/src/main.ts").write_text("console.log('bridge');\n", encoding="utf-8")
        (repo / "cloud-ts/tsconfig.json").write_text("{}\n", encoding="utf-8")

        stubs = tmp / "bin"
        stubs.mkdir(parents=True, exist_ok=True)
        write_exec(
            stubs / "bun",
            """#!/bin/sh
set -eu
log="${STUB_LOG:?}"
printf 'bun %s\\n' "$*" >> "$log"
target="host"
out=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --target=*) target="${1#--target=}"; shift ;;
    --outfile) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf 'slice:%s\\n' "$target" > "$out"
""",
        )
        write_exec(
            stubs / "lipo",
            """#!/bin/sh
set -eu
log="${STUB_LOG:?}"
printf 'lipo %s\\n' "$*" >> "$log"
out=""
inputs=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -create) shift ;;
    -output) out="$2"; shift 2 ;;
    *) inputs="$inputs $1"; shift ;;
  esac
done
: > "$out"
for f in $inputs; do
  cat "$f" >> "$out"
done
""",
        )
        return repo, stubs

    def test_auto_selects_universal_from_nightly_compile_archs_and_invalidates_host_key(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo, stubs = self._make_repo(tmp)
            log = tmp / "calls.log"
            script = repo / "scripts/cmux-next/build-cloud-v2-bridge.sh"
            base_env = {**os.environ, "PATH": f"{stubs}:{os.environ['PATH']}", "STUB_LOG": str(log)}
            base_env.pop("CMUX_CLOUD_V2_BRIDGE_TARGET", None)
            base_env.pop("ARCHS", None)
            base_env.pop("NIGHTLY_COMPILE_ARCHS", None)

            # First build: arm64-only (host default).
            subprocess.run([str(script)], env={**base_env, "NIGHTLY_COMPILE_ARCHS": "arm64"}, check=True)
            out_bin = repo / "cloud-ts/out/cmux-cloud-v2-bridge"
            self.assertEqual(out_bin.read_text(encoding="utf-8"), "slice:host\n")

            # Verify fails for universal because target changed from host -> universal.
            verify = subprocess.run(
                [str(script), "--verify"],
                env={**base_env, "NIGHTLY_COMPILE_ARCHS": "arm64 x86_64"},
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(verify.returncode, 0)

            # Build universal: compiles both arm64 and x64 targets and lipos them.
            log.write_text("", encoding="utf-8")
            subprocess.run([str(script)], env={**base_env, "NIGHTLY_COMPILE_ARCHS": "arm64 x86_64"}, check=True)
            calls = log.read_text(encoding="utf-8")
            self.assertIn("--target=bun-darwin-arm64", calls)
            self.assertIn("--target=bun-darwin-x64", calls)
            self.assertIn("lipo -create", calls)
            self.assertEqual(out_bin.read_text(encoding="utf-8"), "slice:bun-darwin-arm64\nslice:bun-darwin-x64\n")

            # Xcode's ARCHS="arm64 x86_64" verifies the same universal key without rebuilding.
            subprocess.run([str(script), "--verify"], env={**base_env, "ARCHS": "arm64 x86_64"}, check=True)


class TestDropRemoteBrowserHostWithoutArch(unittest.TestCase):
    def test_drops_arm64_only_host_for_x86_64_and_keeps_for_arm64(self) -> None:
        script = ROOT / "scripts/cmux-next/drop-remote-browser-host-without-arch.sh"
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            stubs = tmp / "bin"
            write_exec(
                stubs / "lipo",
                """#!/bin/sh
if [ "${2:-}" = "-verify_arch" ]; then
  [ "${3:-}" = "arm64" ] && exit 0
  exit 1
fi
echo "arm64"
""",
            )
            env = {**os.environ, "PATH": f"{stubs}:{os.environ['PATH']}"}

            app = tmp / "cmux.app"
            rbh_bin = app / "Contents/Helpers/cmux-remote-browser-host.app/Contents/MacOS/cmux-remote-browser-host"
            rbh_bin.parent.mkdir(parents=True)
            rbh_bin.write_text("fake", encoding="utf-8")

            # arm64 keeps the host.
            subprocess.run([str(script), str(app), "arm64"], env=env, check=True)
            self.assertTrue(rbh_bin.exists())

            # x86_64 drops the host and cleans empty Contents/Helpers.
            res = subprocess.run([str(script), str(app), "x86_64"], env=env, capture_output=True, text=True, check=True)
            self.assertIn("dropping it from the x86_64 variant", res.stdout)
            self.assertFalse((app / "Contents/Helpers/cmux-remote-browser-host.app").exists())
            self.assertFalse((app / "Contents/Helpers").exists())

            # Running again with no host embedded succeeds cleanly.
            subprocess.run([str(script), str(app), "x86_64"], env=env, check=True)


class TestPinCmuxTuiRequireX86_64(unittest.TestCase):
    def test_resolve_newest_published_requires_x86_64_and_prefers_universal_commit_manifest(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo = tmp / "repo"
            repo.mkdir()
            git_env = {
                **os.environ,
                "GIT_AUTHOR_NAME": "test",
                "GIT_AUTHOR_EMAIL": "test@example.com",
                "GIT_COMMITTER_NAME": "test",
                "GIT_COMMITTER_EMAIL": "test@example.com",
                "GIT_CONFIG_GLOBAL": "/dev/null",
                "GIT_CONFIG_NOSYSTEM": "1",
            }
            subprocess.run(["git", "init", "-q", "-b", "rc/v2.0.0"], cwd=repo, env=git_env, check=True)
            for rel in (
                "scripts/cmux-next/pin-cmux-tui.sh",
                "scripts/cmux-next/cmux-tui-build-profiles.json",
                "scripts/ci/cmux_tui_tree_key.py",
                "scripts/ci/ci_process_tree.py",
                "scripts/ci/cmux-tui-darwin-builder",
            ):
                src = ROOT / rel
                dst = repo / rel
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(src, dst)
            (repo / "scripts/cmux-next/cmux-tui-tree-inputs.txt").write_text("tree cmux-tui\n", encoding="utf-8")
            (repo / "cmux-tui/src").mkdir(parents=True, exist_ok=True)
            (repo / "cmux-tui/src/main.rs").write_text("fn main() {}\n", encoding="utf-8")
            subprocess.run(["git", "add", "-A"], cwd=repo, env=git_env, check=True)
            subprocess.run(["git", "commit", "-q", "-m", "c1"], cwd=repo, env=git_env, check=True)
            c1 = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip()

            # Second commit shares the same cmux-tui tree (like an RC cut commit).
            subprocess.run(["git", "commit", "-q", "--allow-empty", "-m", "rc cut"], cwd=repo, env=git_env, check=True)
            c2 = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip()

            key = subprocess.check_output(
                ["python3", "scripts/ci/cmux_tui_tree_key.py", "--version", "v2", "HEAD"], cwd=repo, text=True, stdin=subprocess.DEVNULL
            ).strip()

            store = tmp / "store"
            arm_sha = "1" * 64
            x64_sha = "2" * 64
            # Tree was first published by arm64-only c1 (like feat-cmux-next).
            (store / "tree" / key).mkdir(parents=True)
            (store / "tree" / key / "cmux-tui-aarch64-apple-darwin.sha256").write_text(
                f"{arm_sha}  cmux-tui-aarch64-apple-darwin\n", encoding="utf-8"
            )
            (store / "tree" / key / "source.json").write_text(json.dumps({"commit": c1}), encoding="utf-8")
            (store / c1).mkdir(parents=True)
            (store / c1 / "manifest.json").write_text(
                json.dumps({"commit": c1, "binaries": {"cmux-tui-aarch64-apple-darwin": arm_sha}}), encoding="utf-8"
            )

            stubs = tmp / "bin"
            write_exec(
                stubs / "curl",
                """#!/usr/bin/env python3
import os, shutil, sys
args = sys.argv[1:]
url = next(a for a in args if a.startswith("https://"))
out = args[args.index("-o") + 1] if "-o" in args else None
write_out = "-w" in args
prefix = "https://files.cmux.com/cmux-tui/"
rel = url[len(prefix):].split("?", 1)[0]
path = os.path.join(os.environ["FAKE_STORE"], rel)
if not os.path.isfile(path):
    if write_out:
        sys.stdout.write("404")
    sys.exit(22)
if out:
    shutil.copyfile(path, out)
else:
    sys.stdout.buffer.write(open(path, "rb").read())
if write_out:
    sys.stdout.write("200")
""",
            )
            env = {
                **git_env,
                "PATH": f"{stubs}:{os.environ['PATH']}",
                "FAKE_STORE": str(store),
                # short knob: pin-cmux-tui.sh reads 0 as "skip the wait" (resolve once, no publisher poll)
                "CMUX_TUI_TREE_TIP_WAIT_SECONDS": "0",
                "CMUX_TUI_TREE_REQUIRE_X86_64": "1",
            }
            # Without universal manifest on c2, resolve must refuse the arm64-only tree.
            miss = subprocess.run(
                ["bash", "scripts/cmux-next/pin-cmux-tui.sh", "resolve-newest-published"],
                cwd=repo,
                env=env,
                capture_output=True,
                text=True, stdin=subprocess.DEVNULL,
            )
            self.assertNotEqual(miss.returncode, 0)
            self.assertIn("arm64-only", miss.stderr)

            # Once c2 publishes its universal manifest, resolve picks c2 directly.
            (store / c2).mkdir(parents=True)
            (store / c2 / "manifest.json").write_text(
                json.dumps(
                    {
                        "commit": c2,
                        "binaries": {
                            "cmux-tui-aarch64-apple-darwin": arm_sha,
                            "cmux-tui-x86_64-apple-darwin": x64_sha,
                        },
                    }
                ),
                encoding="utf-8",
            )
            hit = subprocess.run(
                ["bash", "scripts/cmux-next/pin-cmux-tui.sh", "resolve-newest-published"],
                cwd=repo,
                env=env,
                capture_output=True,
                text=True,
                check=True, stdin=subprocess.DEVNULL,
            )
            out = dict(line.split("=", 1) for line in hit.stdout.splitlines() if "=" in line)
            self.assertEqual(out["commit"], c2)
            self.assertEqual(out["source_commit"], c2)
            self.assertEqual(out["key"], key)


class TestRcPublishScripts(unittest.TestCase):
    def test_assemble_legacy_names_copies_universal_dmg_on_rc(self) -> None:
        script = ROOT / "scripts/ci/nightly-steps/publish-assemble-legacy-names.sh"
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            out = tmp / "nightly-out"
            out.mkdir()
            (out / "cmux-rc-macos-arm64.dmg").write_text("arm64", encoding="utf-8")
            (out / "cmux-rc-macos-x86_64.dmg").write_text("x86_64", encoding="utf-8")
            (out / "cmux-rc-macos-universal.dmg").write_text("universal", encoding="utf-8")
            for feed in ("appcast-arm64.xml", "appcast-x86_64.xml", "appcast.xml"):
                (out / feed).write_text("<rss/>", encoding="utf-8")
            env = {
                **os.environ,
                "NIGHTLY_TRACK": "rc",
                "CHANNEL_DMG_PREFIX": "cmux-rc-macos",
                "NIGHTLY_FEEDS": "appcast-arm64.xml appcast-x86_64.xml appcast.xml",
            }
            subprocess.run(["bash", str(script)], cwd=tmp, env=env, check=True, stdin=subprocess.DEVNULL)
            self.assertEqual((out / "cmux-rc-macos.dmg").read_text(encoding="utf-8"), "universal")


class TestRequireCefArchs(unittest.TestCase):
    """scripts/cmux-next/require-cef-archs.sh: an RC or release never ships an app without its engine slice."""

    def run_check(self, slices: str | None, archs: str) -> subprocess.CompletedProcess[str]:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            app = tmp / "cmux.app"
            if slices is not None:
                binary = app / "Contents/Frameworks/Chromium Embedded Framework.framework/Versions/A/Chromium Embedded Framework"
                binary.parent.mkdir(parents=True)
                binary.write_text("cef", encoding="utf-8")
            stubs = tmp / "bin"
            write_exec(stubs / "lipo", f'#!/bin/sh\n[ "$1" = -archs ] && echo "{slices or ""}"\n')
            env = {**os.environ, "PATH": f"{stubs}:{os.environ['PATH']}"}
            return subprocess.run(["bash", str(ROOT / "scripts/cmux-next/require-cef-archs.sh"), str(app), archs],
                                  env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)

    def test_passes_with_every_slice(self) -> None:
        for archs in ("arm64 x86_64", "x86_64,aarch64", "arm64"):
            with self.subTest(archs=archs):
                result = self.run_check("x86_64 arm64", archs)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_fails_when_the_intel_slice_is_missing(self) -> None:
        result = self.run_check("arm64", "arm64 x86_64")
        self.assertEqual(result.returncode, 1)
        self.assertIn("missing: x86_64", result.stderr)

    def test_fails_when_no_engine_is_embedded(self) -> None:
        result = self.run_check(None, "arm64 x86_64")
        self.assertEqual(result.returncode, 1)
        self.assertIn("No Chromium engine", result.stderr)


class TestIntelGuardsInWorkflows(unittest.TestCase):
    """The RC (nightly.yml, track rc) and the release (release.yml) refuse a build that would leave Intel broken."""

    @staticmethod
    def steps(workflow: str) -> list[dict]:
        import yaml

        if workflow == "nightly.yml":
            from nightly_workflow_text import nightly_source  # build-nightly-app lives in nightly-build-app.yml

            data = yaml.safe_load(nightly_source())
        else:
            data = yaml.safe_load((ROOT / ".github/workflows" / workflow).read_text(encoding="utf-8"))
        return [step for job in data["jobs"].values() for step in job.get("steps", [])]

    @staticmethod
    def index(steps: list[dict], name: str) -> int:
        return next(i for i, step in enumerate(steps) if step.get("name") == name)

    def test_release_pins_a_universal_app_ffi_before_the_build(self) -> None:
        steps = self.steps("release.yml")
        pin = next(
            i for i, step in enumerate(steps)
            if "check_app_ffi_ops.py --check-modified" in step.get("run", "")
        )
        build = next(
            i for i, step in enumerate(steps)
            if step.get("name") in ("Build universal app (Release)", "Build app (Release)")
        )
        self.assertLess(pin, build)
        step = steps[pin]
        self.assertIn(step["env"]["NIGHTLY_COMPILE_ARCHS"], ("arm64 x86_64", "${{ matrix.arch }}"))
        self.assertIn("check_app_ffi_ops.py --check-modified", step["run"])
        self.assertIn("nightly-app-ffi-tip-pin.sh", step["run"])
        self.assertIn("--prepare-app-ffi", step["run"])

    def test_release_requires_both_engine_slices(self) -> None:
        steps = self.steps("release.yml")
        report = steps[self.index(steps, "Report the embedded Chromium engine")]
        self.assertTrue(
            'require-cef-archs.sh "$app" "arm64 x86_64"' in report["run"]
            or 'require-cef-archs.sh "$app" "$NIGHTLY_COMPILE_ARCHS"' in report["run"]
            or 'require-cef-archs.sh "$app" "${{ matrix.arch }}"' in report["run"],
            report["run"],
        )
        self.assertNotIn("ships the browser as unavailable", report["run"])

    def test_release_tag_refuses_an_arm64_only_cli(self) -> None:
        run = next(step["run"] for step in self.steps("release.yml") if "cmux-tui-x86_64-apple-darwin" in step.get("run", ""))
        refusal = run.index('if [[ "$GITHUB_EVENT_NAME" != workflow_dispatch ]]')
        refused = run.index("exit 1", refusal)
        self.assertIn("::error title=No Intel CLI::", run[refusal:refused])
        self.assertLess(refused, run.index("tui_arch=arm64"))

    def test_rc_requires_every_engine_slice_it_ships(self) -> None:
        steps = self.steps("nightly.yml")
        require = self.index(steps, "Require the Chromium engine for every RC architecture")
        self.assertEqual(require, self.index(steps, "Report the embedded Chromium engine") + 1)
        step = steps[require]
        self.assertIn("needs.decide.outputs.track == 'rc'", step["if"])
        self.assertIn('require-cef-archs.sh build-universal/Build/Products/Release/cmux.app "$NIGHTLY_COMPILE_ARCHS"', step["run"])


if __name__ == "__main__":
    unittest.main()
