#!/usr/bin/env python3
"""Exercise managed CAS settings and the nightly's emitted Xcode command."""
import concurrent.futures
import json
import os
from pathlib import Path
import re
import shlex
import sys
import shutil
import socket
import subprocess
import tempfile
import unittest
sys.path.insert(0, str(Path(__file__).resolve().parent))
from nightly_workflow_text import expand, write_out_step_aliases  # noqa: E402  (moved step scripts back inline)


def nightly_expand(text: str) -> str:
    """nightly.yml with moved step scripts inline and its YAML-anchored steps written out."""
    return write_out_step_aliases(expand(text))


ROOT = Path(__file__).resolve().parents[1]
SETTINGS = ROOT / "scripts/ci/fleet-compilation-cache.sh"
NIGHTLY_RELEASE = ROOT / "scripts/ci/nightly-steps/app-build-release.sh"
COLD_CACHE = "${{ needs.decide.outputs.cold_cache == 'true' && '1' || '' }}"


class FleetCacheTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._tmpl_tmp = tempfile.TemporaryDirectory(prefix="fleet-cache-tmpl-")
        cls._tmpl_root = Path(cls._tmpl_tmp.name)
        scripts = cls._tmpl_root / "scripts/ci"
        scripts.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(SETTINGS, scripts / SETTINGS.name)
        adapter = Path("lib/compile-output-cache.sh")
        if (ROOT / "scripts/ci" / adapter).is_file():
            (scripts / adapter.parent).mkdir(exist_ok=True)
            shutil.copyfile(ROOT / "scripts/ci" / adapter, scripts / adapter)
        cache_lib = cls._tmpl_root / "scripts/cmux-next/lib"
        cache_lib.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(ROOT / "scripts/cmux-next/lib/compilation-cache.sh",
                        cache_lib / "compilation-cache.sh")
        (scripts / "nightly-steps").mkdir(exist_ok=True)
        shutil.copyfile(ROOT / "scripts/ci/nightly-steps/app-host-build-root.sh",
                        scripts / "nightly-steps/app-host-build-root.sh")
        shutil.copyfile(ROOT / "scripts/ci/nightly-steps/release-build-summary.sh",
                        scripts / "nightly-steps/release-build-summary.sh")
        shutil.copyfile(ROOT / "scripts/ci/spm_artifact_preflight.py", scripts / "spm_artifact_preflight.py")
        shutil.copyfile(ROOT / "scripts/ci/github-egress-direct.sh", scripts / "github-egress-direct.sh")
        (scripts / "run-with-helper-prebuild.py").write_text(
            "import os,sys\na=sys.argv[sys.argv.index('--')+1:]\nos.execvp(a[0],a)\n")
        wrapper = scripts / "run-xcodebuild-with-diagnostics.sh"
        wrapper.write_text('#!/bin/bash\nshift\nexec "$@"\n')
        wrapper.chmod(0o755)
        # Static env-driven xcodebuild stub pre-written on the main thread (avoids ETXTBSY under ThreadPoolExecutor)
        cls._stub_bin = cls._tmpl_root / "stub-bin"
        cls._stub_bin.mkdir()
        stub_xcode = cls._stub_bin / "xcodebuild"
        stub_xcode.write_text(
            "#!/bin/bash\n"
            "count=0; [[ -f \"$STUB_COUNT\" ]] && count=$(cat \"$STUB_COUNT\"); count=$((count + 1)); echo $count > \"$STUB_COUNT\"\n"
            "printf '%s\\n' --- >> \"$STUB_ARGS_LOG\"; printf '%s\\n' \"$@\" >> \"$STUB_ARGS_LOG\"\n"
            "if [[ $count -eq 1 || -n \"${STUB_FAIL_EVERY_BUILD:-}\" ]]; then printf '%s\\n' \"$STUB_DIAGNOSTIC\"; exit ${STUB_BUILD_STATUS:-65}; fi\n"
        )
        stub_xcode.chmod(0o755)

    @classmethod
    def tearDownClass(cls):
        cls._tmpl_tmp.cleanup()

    def setUp(self):
        # Runner TMPDIR may exceed sockaddr_un's ~100-byte pathname limit.
        self.scratch = tempfile.TemporaryDirectory(prefix="fleet-cas-", dir="/tmp")
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name)
        self.cache = self.root / "cache with spaces"
        self.cache.mkdir()
        self.sock = socket.socket(socket.AF_UNIX)
        self.addCleanup(self.sock.close)
        self.sock.bind(str(self.cache / "fleet-cas.sock"))
        self.helper = self.cache / "settings.sh"
        self.env = {**os.environ, "CMUX_FLEET_CAS_ROOT": str(self.cache),
                    "CMUX_FLEET_CAS_SETTINGS": str(self.helper),
                    "CMUX_FLEET_CAS_SOCKET": str(self.cache / "fleet-cas.sock"),
                    "CMUX_GITHUB_EGRESS_PROBE": "0", "CMUX_CI_DISABLE_COMPILATION_CACHE": ""}
        self.helper.write_text('#!/bin/bash\nprintf "%s\\n" COMPILATION_CACHE_ENABLE_PLUGIN=YES '
                               '"COMPILATION_CACHE_REMOTE_SERVICE_PATH=$1" '
                               'COMPILATION_CACHE_CAS_PATH=/untrusted '
                               'OTHER_SWIFT_FLAGS=-unsafe\n')
        self.helper.chmod(0o755)

    def settings(self):
        return subprocess.check_output(["bash", str(SETTINGS)], env=self.env, text=True).splitlines()

    def assert_local(self):
        settings = self.settings()
        self.assertIn("SWIFT_ENABLE_PREFIX_MAPPING=YES", settings)
        self.assertIn("CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES", settings)
        self.assertFalse(any("REMOTE_SERVICE" in s or "CAS_PATH=" in s or "ENABLE_PLUGIN" in s for s in settings))

    def test_healthy_node_uses_fixed_cas_and_filters_helper_settings(self):
        settings = self.settings()
        self.assertIn(f"COMPILATION_CACHE_CAS_PATH={self.cache}/cas", settings)
        self.assertIn(f"COMPILATION_CACHE_REMOTE_SERVICE_PATH={self.cache}/fleet-cas.sock", settings)
        self.assertNotIn("COMPILATION_CACHE_CAS_PATH=/untrusted", settings)
        self.assertNotIn("OTHER_SWIFT_FLAGS=-unsafe", settings)

    def test_missing_socket_keeps_local_cache(self):
        self.env["CMUX_FLEET_CAS_SOCKET"] = str(self.root / "absent.sock")
        self.assert_local()

    def test_failed_helper_keeps_local_cache(self):
        self.helper.write_text("#!/bin/bash\nexit 1\n")
        self.assert_local()

    def test_partial_response_keeps_local_cache(self):
        self.helper.write_text("#!/bin/bash\necho COMPILATION_CACHE_ENABLE_PLUGIN=YES\n")
        self.assert_local()

    def test_disabled_cache_never_probes_node(self):
        self.env["CMUX_CI_DISABLE_COMPILATION_CACHE"] = "1"
        marker = self.root / "probed"
        self.helper.write_text(f"#!/bin/bash\ntouch '{marker}'\n")
        self.assert_local()
        self.assertFalse(marker.exists())

    def _stage_nightly_release_scripts(self):
        scripts = self.root / "scripts/ci"
        scripts.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(SETTINGS, scripts / SETTINGS.name)
        adapter = Path("lib/compile-output-cache.sh")
        if (ROOT / "scripts/ci" / adapter).is_file():
            (scripts / adapter.parent).mkdir(exist_ok=True)
            shutil.copyfile(ROOT / "scripts/ci" / adapter, scripts / adapter)
        cache_lib = self.root / "scripts/cmux-next/lib"
        cache_lib.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(ROOT / "scripts/cmux-next/lib/compilation-cache.sh",
                        cache_lib / "compilation-cache.sh")
        # Sourced by the build; off here (no CMUX_NIGHTLY_HOST_BUILD_ROOT), so it builds in place.
        (scripts / "nightly-steps").mkdir(exist_ok=True)
        shutil.copyfile(ROOT / "scripts/ci/nightly-steps/app-host-build-root.sh",
                        scripts / "nightly-steps/app-host-build-root.sh")
        # Writes the job summary after a build; the real one, so its cache label is checked too.
        shutil.copyfile(ROOT / "scripts/ci/nightly-steps/release-build-summary.sh",
                        scripts / "nightly-steps/release-build-summary.sh")
        # The SourcePackages preflight; with no .spm-cache here it resolves nothing.
        shutil.copyfile(ROOT / "scripts/ci/spm_artifact_preflight.py", scripts / "spm_artifact_preflight.py")
        # Sourced before the preflight (a dead github.com proxy is probed and routed around).
        shutil.copyfile(ROOT / "scripts/ci/github-egress-direct.sh", scripts / "github-egress-direct.sh")
        (scripts / "run-with-helper-prebuild.py").write_text(
            "import os,sys\na=sys.argv[sys.argv.index('--')+1:]\nos.execvp(a[0],a)\n")
        wrapper = scripts / "run-xcodebuild-with-diagnostics.sh"
        wrapper.write_text('#!/bin/bash\nshift\nexec "$@"\n')
        wrapper.chmod(0o755)

    def _run_nightly_release(self, **extra_env):
        # Run the Release step from its entry point so it initializes its own
        # state, including RC arm64 reuse in the CI overlay.
        env = {
            **self.env,
            "PATH": str(self.root) + os.pathsep + self.env["PATH"],
            "RUNNER_TEMP": str(self.root),
            "CMUX_XCODEBUILD_STALL_DIR": str(self.root / "xcode-stall"),
            "CHANNEL_ICON_NAME": "AppIcon-Nightly",
            "IMPORT_VARIANT": "full",
            "SWIFT_IMPORT_FLAGS": "",
            "EMPTY_BROWSER_SOURCES": "false",
            "NIGHTLY_COMPILE_ARCHS": "arm64",
            "BUILD_TRACK": "",
            "CMUX_LIVE_CODE_BUILD": "0",
            "CMUX_COMPILE_CACHE_HELPER": "",
            "DECIDE_COLD_CACHE_DISABLE": "",
            **extra_env,
        }
        return subprocess.run(
            ["bash", str(NIGHTLY_RELEASE)], cwd=self.root, env=env,
            text=True, capture_output=True,
        )

    def test_nightly_xcode_command_receives_shared_settings(self):
        # Execute the workflow's actual compile command through tiny pass-through
        # wrappers. No Xcode or compiler runs; the last executable records argv.
        self._stage_nightly_release_scripts()
        args_file = self.root / "xcode-args.json"
        xcode = self.root / "xcodebuild"
        xcode.write_text(
            "#!/usr/bin/env python3\nimport json, sys\nfrom pathlib import Path\n"
            f"Path({str(args_file)!r}).write_text(json.dumps(sys.argv[1:]))\n"
        )
        xcode.chmod(0o755)
        result = self._run_nightly_release()
        self.assertEqual(result.returncode, 0, result.stderr)
        args = json.loads(args_file.read_text())
        self.assertIn(f"COMPILATION_CACHE_CAS_PATH={self.cache}/cas", args)
        self.assertIn("COMPILATION_CACHE_ENABLE_PLUGIN=YES", args)
        self.assertIn("SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES", args)
        self.assertIn("CODE_SIGNING_ALLOWED=NO", args)
        self.assertEqual(args[-1], "build")

    def test_warmer_and_pr_release_use_the_same_cache_settings(self):
        # The warmer job moved to the reusable nightly-compilation-cache.yml (#64722, nightly.yml's size budget).
        nightly = nightly_expand((ROOT / ".github/workflows/nightly-compilation-cache.yml").read_text())
        ci_macos = (ROOT / ".github/workflows/ci-macos.yml").read_text()
        warmer = nightly.split("      - name: Refresh universal nightly compilation cache\n", 1)[1].split("      - name:", 1)[0]
        release = ci_macos.split("      - name: Build app (Release)\n", 1)[1].split("      - name:", 1)[0]
        for step in (warmer, release):
            self.assertIn("bash scripts/ci/fleet-compilation-cache.sh", step)
            self.assertIn('"${fleet_cache_settings[@]}"', step)
        self.assertIn(
            'CMUX_FLEET_CAS_DERIVED_DATA="$PWD/build-universal" '
            'bash scripts/ci/fleet-compilation-cache.sh',
            release,
        )

    def _prepare_case_dir(self, case_dir: Path) -> Path:
        # Clone staged scripts on the main thread before entering ThreadPoolExecutor so every
        # concurrent run has an isolated cwd and no worker thread writes executable files.
        shutil.copytree(self._tmpl_root, case_dir, dirs_exist_ok=True)
        return case_dir

    def _run_nightly_release_stub_in(self, case_dir: Path, diagnostic: str, **extra_env):
        count = case_dir / "build-count"
        count.unlink(missing_ok=True)
        args_log = case_dir / "xcode-args"
        args_log.unlink(missing_ok=True)
        env = {
            **self.env,
            "PATH": f"{self._stub_bin}{os.pathsep}{case_dir}{os.pathsep}{self.env['PATH']}",
            "RUNNER_TEMP": str(case_dir),
            "CMUX_XCODEBUILD_STALL_DIR": str(case_dir / "xcode-stall"),
            "CHANNEL_ICON_NAME": "AppIcon-Nightly",
            "IMPORT_VARIANT": "full",
            "SWIFT_IMPORT_FLAGS": "",
            "EMPTY_BROWSER_SOURCES": "false",
            "NIGHTLY_COMPILE_ARCHS": "arm64",
            "BUILD_TRACK": "",
            "CMUX_LIVE_CODE_BUILD": "0",
            "CMUX_COMPILE_CACHE_HELPER": "",
            "DECIDE_COLD_CACHE_DISABLE": "",
            "STUB_DIAGNOSTIC": diagnostic,
            "STUB_COUNT": str(count),
            "STUB_ARGS_LOG": str(args_log),
            **extra_env,
        }
        result = subprocess.run(
            ["bash", str(NIGHTLY_RELEASE)], cwd=case_dir, env=env,
            text=True, capture_output=True, timeout=60,
        )
        return result, count, args_log

    def _run_nightly_release_stub(self, diagnostic, **extra_env):
        self._prepare_case_dir(self.root)
        return self._run_nightly_release_stub_in(self.root, diagnostic, **extra_env)

    def test_nightly_release_retries_only_on_runtime_cas_diagnostic(self):
        cas_diags = (
            "error: CAS error encountered during compilation",
            "error: CAS error: No such file or directory",
            "error: remote service unavailable",
            "error: cache plugin failed",
        )
        specs = [(d, {}) for d in cas_diags] + [
            ("error: use of unresolved identifier 'cas'", {"DECIDE_COLD_CACHE_DISABLE": "1"})
        ]
        case_dirs = [self._prepare_case_dir(self.root / f"cas-{i}") for i in range(len(specs))]
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(specs)) as pool:
            outcomes = list(
                pool.map(
                    lambda item: self._run_nightly_release_stub_in(case_dirs[item[0]], item[1][0], **item[1][1]),
                    enumerate(specs),
                )
            )
        for result, count, args_log in outcomes[:-1]:
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(count.read_text().strip(), "2")
            attempts = args_log.read_text().split("---\n")[1:]
            self.assertIn("SWIFT_ENABLE_PREFIX_MAPPING=YES\n", attempts[0])
            self.assertIn("COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES\n", attempts[0])
            self.assertIn("COMPILATION_CACHE_CAS_PATH=", attempts[0])
            self.assertIn("SWIFT_ENABLE_PREFIX_MAPPING=YES\n", attempts[1])
            self.assertIn("COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES\n", attempts[1])
            self.assertNotIn("COMPILATION_CACHE_CAS_PATH=", attempts[1])
            self.assertNotIn("COMPILATION_CACHE_ENABLE_PLUGIN=YES", attempts[1])
            self.assertNotIn("COMPILATION_CACHE_REMOTE_SERVICE_PATH=", attempts[1])

        # Without the fleet cache (a cold-cache run), a code error is not a cache failure: one build, red.
        result, count, _ = outcomes[-1]
        self.assertEqual(result.returncode, 65)
        self.assertEqual(count.read_text().strip(), "1")

    def test_a_fleet_cache_build_retries_once_whatever_the_error_says(self):
        """The fleet cache's failures keep changing form, so a fleet-cache build that fails for any reason
        retries once with the local cache; a real error fails the retry too, and there is no third build."""
        specs = [
            ("error: use of unresolved identifier 'cas'", {}),
            ("<unknown>:0: error: fatal error encountered during compilation; please submit a bug report", {}),
            ("error: some failure no one has seen yet", {}),
            ("error: use of unresolved identifier 'cas'", {"STUB_FAIL_EVERY_BUILD": "1"}),
        ]
        case_dirs = [self._prepare_case_dir(self.root / f"any-{i}") for i in range(len(specs))]
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(specs)) as pool:
            outcomes = list(
                pool.map(
                    lambda item: self._run_nightly_release_stub_in(case_dirs[item[0]], item[1][0], **item[1][1]),
                    enumerate(specs),
                )
            )
        for result, count, args_log in outcomes[:-1]:
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(count.read_text().strip(), "2")
            attempts = args_log.read_text().split("---\n")[1:]
            self.assertIn("COMPILATION_CACHE_CAS_PATH=", attempts[0])
            self.assertNotIn("COMPILATION_CACHE_CAS_PATH=", attempts[1])
            self.assertIn("failed on the managed fleet compilation cache", result.stdout + result.stderr)
        result, count, _ = outcomes[-1]
        self.assertEqual(result.returncode, 65)
        self.assertEqual(count.read_text().strip(), "2")

    def test_a_stalled_build_retries_once_without_the_fleet_cache_too(self):
        """Status 124 is run-xcodebuild-with-diagnostics.sh ending a build that stopped (run 43673773157's
        build service deadlocked for hours). That build gets one more try, also on a cold-cache run, and
        there is no third build."""
        specs = [
            {"DECIDE_COLD_CACHE_DISABLE": "1", "STUB_BUILD_STATUS": "124"},
            {"DECIDE_COLD_CACHE_DISABLE": "1", "STUB_BUILD_STATUS": "124", "STUB_FAIL_EVERY_BUILD": "1"},
        ]
        case_dirs = [self._prepare_case_dir(self.root / f"stall-{i}") for i in range(len(specs))]
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(specs)) as pool:
            outcomes = list(
                pool.map(
                    lambda item: self._run_nightly_release_stub_in(case_dirs[item[0]], "", **item[1]),
                    enumerate(specs),
                )
            )
        result, count, _ = outcomes[0]
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(count.read_text().strip(), "2")
        self.assertIn("the Release build stalled", result.stdout + result.stderr)
        result, count, _ = outcomes[1]
        self.assertEqual(result.returncode, 124)
        self.assertEqual(count.read_text().strip(), "2")

    def test_a_crashed_build_service_retries_once_without_the_fleet_cache_too(self):
        """Xcode's build service crashing mid-build ends with status 65 and "Build again to continue"
        (nightly-next run 46020152626, no compile error in its tree). That build gets one more try, also on
        a cold-cache run; a crash on the retry too ends red, and there is no third build."""
        crash = "error: unexpected service error: The Xcode build system has crashed. Build again to continue."
        specs = [
            {"DECIDE_COLD_CACHE_DISABLE": "1"},
            {"DECIDE_COLD_CACHE_DISABLE": "1", "STUB_FAIL_EVERY_BUILD": "1"},
        ]
        case_dirs = [self._prepare_case_dir(self.root / f"crash-{i}") for i in range(len(specs))]
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(specs)) as pool:
            outcomes = list(
                pool.map(
                    lambda item: self._run_nightly_release_stub_in(case_dirs[item[0]], crash, **item[1]),
                    enumerate(specs),
                )
            )
        result, count, args_log = outcomes[0]
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(count.read_text().strip(), "2")
        self.assertIn("build service crashed", result.stdout + result.stderr)
        # Xcode 27.2 crashes replaying cached diagnostics (runs 46024218260, 46026219141, 46033303025), so the
        # retry builds with the compilation cache off; the first build kept it on.
        attempts = args_log.read_text().split("---\n")[1:]
        self.assertIn("COMPILATION_CACHE_ENABLE_CACHING=YES\n", attempts[0])
        self.assertIn("COMPILATION_CACHE_ENABLE_CACHING=NO\n", attempts[1])
        self.assertIn("without the compilation cache", result.stdout + result.stderr)
        result, count, _ = outcomes[1]
        self.assertEqual(result.returncode, 65)
        self.assertEqual(count.read_text().strip(), "2")

    def test_a_build_service_crash_in_a_large_log_is_seen_under_pipefail(self):
        """The real Release log runs to about 110k lines. With `awk | grep -q` under pipefail, grep left at the
        first match, awk failed writing the rest, and the crash read as no crash, so the no-cache retry never
        ran (nightly-next runs 46074261734, 46076637784, 46079235693)."""
        log = self.root / "big-release.log"
        crash = "error: unexpected service error: The Xcode build system has crashed. Build again to continue."
        filler = "CompileSwift normal arm64 /src/File.swift\n" * 200000
        log.write_text(filler[: len(filler) // 2] + crash + "\n" + filler + "xcodebuild exit status: 65\n")
        lib = ROOT / "scripts/cmux-next/lib/compilation-cache.sh"
        result = subprocess.run(["bash", "-euo", "pipefail", "-c",
                                 f"source '{lib}'; cmux_next_build_service_crashed '{log}' && echo crashed || echo none"],
                                text=True, capture_output=True)
        self.assertEqual(result.stdout.strip(), "crashed", result.stderr)
        clean = self.root / "clean-release.log"
        clean.write_text(filler + "xcodebuild exit status: 65\n" + crash + "\n")
        result = subprocess.run(["bash", "-euo", "pipefail", "-c",
                                 f"source '{lib}'; cmux_next_build_service_crashed '{clean}' && echo crashed || echo none"],
                                text=True, capture_output=True)
        self.assertEqual(result.stdout.strip(), "none", result.stderr)

    def test_the_job_summary_names_the_retry_s_cache_from_the_first_build(self):
        """Only a retry of a fleet-cache build is "after the fleet cache failed"; a cold-cache first build
        that hits the same diagnostic retries with the same local cache and says so."""
        summary = self.root / "summary.md"
        for cold, said in (("", "local cache after the fleet cache failed"), ("1", "local cache (a cold-cache run)")):
            summary.write_text("")
            result, count, _ = self._run_nightly_release_stub(
                "error: CAS error encountered during compilation",
                GITHUB_STEP_SUMMARY=str(summary), DECIDE_COLD_CACHE_DISABLE=cold)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(count.read_text().strip(), "2")
            self.assertIn(f"- cache: {said}\n", summary.read_text())

    def test_fleet_cache_off_keeps_mapping_without_the_fleet(self):
        self.env["CMUX_CI_FLEET_CACHE_OFF"] = "1"
        self.assert_local()

    def _fallback(self, fail_every_build, fleet=True):
        """Run lib/fleet-cache-fallback.sh's build under set -e with a stub build that records the settings
        fleet-compilation-cache.sh gave it, failing the first build (or every build)."""
        if not fleet:
            self.env["CMUX_FLEET_CAS_SOCKET"] = str(self.root / "absent.sock")
        seen = self.root / "seen"
        seen.unlink(missing_ok=True)
        script = (
            f"source '{ROOT}/scripts/ci/lib/fleet-cache-fallback.sh'\n"
            # The build runs inside a pipeline (a subshell), so its count lives in the file it appends to.
            f"b() {{ bash '{SETTINGS}' | tr '\\n' ' ' >> '{seen}'; echo >> '{seen}'; "
            f"[[ $(wc -l < '{seen}') -gt 1 && -z '{'1' if fail_every_build else ''}' ]] || {{ echo 'error: any failure'; return 65; }}; }}\n"
            f"cmux_fleet_cache_build '{ROOT}/scripts/ci' '{self.root}/build.log' b\n"
            "echo after-build\n"
        )
        result = subprocess.run(["bash", "-euo", "pipefail", "-c", script], env=self.env, text=True, capture_output=True)
        return result, seen.read_text().splitlines()

    def test_every_fleet_cache_build_retries_once_on_the_local_cache(self):
        """The PR Release build and the cache warmer share the nightly's rule: a fleet-cache build that fails
        for any reason runs once more on the local cache, even under set -e."""
        result, builds = self._fallback(fail_every_build=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("after-build", result.stdout)
        self.assertEqual(len(builds), 2)
        self.assertIn("COMPILATION_CACHE_REMOTE_SERVICE_PATH=", builds[0])
        self.assertNotIn("COMPILATION_CACHE_REMOTE_SERVICE_PATH=", builds[1])
        self.assertIn("SWIFT_ENABLE_PREFIX_MAPPING=YES", builds[1])
        self.assertIn("retrying it once with the local cache", result.stdout)
        result, builds = self._fallback(fail_every_build=True)
        self.assertEqual(result.returncode, 65)
        self.assertEqual(len(builds), 2)

    def test_a_build_without_the_fleet_cache_is_not_retried(self):
        result, builds = self._fallback(fail_every_build=True, fleet=False)
        self.assertEqual(result.returncode, 65)
        self.assertEqual(len(builds), 1)

    def test_every_fleet_cache_build_uses_the_fallback(self):
        # The warmer job moved to the reusable nightly-compilation-cache.yml (#64722, nightly.yml's size budget).
        nightly = nightly_expand((ROOT / ".github/workflows/nightly-compilation-cache.yml").read_text())
        ci_macos = (ROOT / ".github/workflows/ci-macos.yml").read_text()
        warmer = nightly.split("      - name: Refresh universal nightly compilation cache\n", 1)[1].split("      - name:", 1)[0]
        release = ci_macos.split("      - name: Build app (Release)\n", 1)[1].split("      - name:", 1)[0]
        for step in (warmer, release):
            self.assertIn("cmux_fleet_cache_build scripts/ci ", step)
        admission = ci_macos.split("          compile_once() {\n", 1)[1].split("      - name:", 1)[0]
        self.assertIn("cmux_next_runtime_cas_failed \"$compile_log\"", admission)
        self.assertIn("export CMUX_CI_FLEET_CACHE_OFF=1", admission)

    def test_every_fleet_cache_caller_maps_its_derived_data(self):
        """Each caller hands the fleet script its own -derivedDataPath, so paths under DerivedData (generated
        sources, module maps) map to /^dd and a moved or slotted DerivedData still hits. Runs each caller's own
        call of fleet-compilation-cache.sh and reads the /^dd map it emits."""
        callers = ("scripts/ci/compile-app-host-test-product.sh", "scripts/ci/cmux-next-ios-sim.sh",
                   "cmux-next-ios/scripts/testflight-build.sh")
        call = re.compile(r'(CMUX_FLEET_CAS_DERIVED_DATA=("[^"]+") bash "?[^"\s)]*fleet-compilation-cache\.sh"?)')
        scope = self.root / "caller"
        variables = {"derived_data": scope / "dd", "dd_root": scope, "work": scope, "repo": ROOT,
                     "SCRIPT_DIR": ROOT / "scripts/ci"}
        prelude = "".join(f"{name}={shlex.quote(str(value))}\n" for name, value in variables.items())
        for path in callers:
            text = (ROOT / path).read_text()
            calls = call.findall(text)
            self.assertEqual(len(calls), 1, path)
            command, derived = calls[0]
            self.assertIn(f"-derivedDataPath {derived}", text, path)
            script = f'{prelude}printf "%s\\n" {derived}\n{command}\n'
            out = subprocess.check_output(["bash", "-c", script], env=self.env, cwd=ROOT, text=True).splitlines()
            maps = [line.split("=", 1)[1].split() for line in out[1:]
                    if line.startswith("SWIFT_OTHER_PREFIX_MAPPINGS=")]
            self.assertEqual(len(maps), 1, path)
            self.assertIn(f"{out[0]}=/^dd", maps[0], path)

    def test_admission_retries_when_the_fleet_socket_dies_during_the_compile(self):
        """Review F1 on #39233: admission reads the first compile's cache before it runs, so a fleet socket that
        is gone by the time the compile fails still gets its local-cache retry."""
        ci_macos = (ROOT / ".github/workflows/ci-macos.yml").read_text()
        step = ci_macos.split("          : > \"$compile_log\"\n", 1)[1]
        before = step.split("          compile_once() {\n", 1)[0]
        decide = step.split("          retry_compile=0\n", 1)[1].split("            # An adopted DerivedData tree", 1)[0]
        decide = decide.rsplit("          if [ \"$retry_compile\" -eq 1 ]; then\n", 1)[0]
        unindent = lambda text: "\n".join(line[10:] for line in text.splitlines())
        log = self.root / "compile.log"
        log.write_text("error: remote service unavailable\n")
        body = (f"cd '{ROOT}'\ncompile_log='{log}'\n" + unindent(before)
                + f"\nrm -f '{self.cache / 'fleet-cas.sock'}'\nstatus=65\nretry_compile=0\n" + unindent(decide)
                + "\necho \"retry=$retry_compile off=${CMUX_CI_FLEET_CACHE_OFF:-}\"\n")
        result = subprocess.run(["bash", "-uo", "pipefail", "-c", body], env=self.env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("retry=1 off=1", result.stdout)

    def test_nightly_release_retries_local_cache_after_runtime_cas_failure(self):
        workflow = nightly_expand((ROOT / ".github/workflows/nightly.yml").read_text())
        step = workflow.split("      - name: Build nightly app (Release)\n", 1)[1].split("      - name:", 1)[0]
        self.assertIn(f"          DECIDE_COLD_CACHE_DISABLE: {COLD_CACHE}\n", step)
        self.assertIn("run_release_build()", step)
        self.assertIn("release_status=${PIPESTATUS[0]}", step)
        self.assertIn("cmux_next_runtime_cas_failed \"$RUNNER_TEMP/nightly-release-build.log\"", step)
        self.assertIn('"$release_status" -ne 0 && "$build_cache" == fleet', step)
        self.assertIn("local_cache_settings=()", step)
        self.assertIn("local_cache_settings+=(\"$setting\")", step)
        self.assertIn('settings=("${local_cache_settings[@]}")', step)
        self.assertIn('${settings[@]+"${settings[@]}"}', step)
        self.assertIn("retry_mode=1\n", step)
        self.assertIn('run_release_build "$retry_mode"', step)
        self.assertIn("echo 'with the local cache'", step)
        self.assertIn('exit "$release_status"', step)

    def test_release_and_pr_workflows_align_compilation_cache_flags_with_nightly(self):
        """Release, PR Release, and nightly-next Release builds must pass matching
        CompilationCache, index-store, package-cache, and Swift size-opt flags so
        CAS entries are shared across channels instead of missing on flag drift."""
        release_wf = (ROOT / ".github/workflows/release.yml").read_text()
        release_steps = [
            chunk.split("      - name:", 1)[0]
            for chunk in release_wf.split("      - name: Build app (Release)\n")[1:]
        ]
        self.assertEqual(len(release_steps), 2, "expected universal and per-variant Build app (Release) steps")
        ci_macos = (ROOT / ".github/workflows/ci-macos.yml").read_text()
        pr_release_step = ci_macos.split("      - name: Build app (Release)\n", 1)[1].split("      - name:", 1)[0]

        for label, step in (
            ("release.yml universal", release_steps[0]),
            ("release.yml per-variant", release_steps[1]),
            ("ci-macos.yml PR release", pr_release_step),
        ):
            with self.subTest(step=label):
                self.assertIn("COMPILER_INDEX_STORE_ENABLE=NO", step)
                self.assertIn('-packageCachePath "$PWD/.spm-cache/.package-cache"', step)
                self.assertIn('COMPILATION_CACHE_LIMIT_SIZE="$cas_limit_bytes"', step)
                self.assertIn("cas_limit_bytes=3221225472", step)
                self.assertIn("cas_limit_bytes=10737418240", step)
                self.assertIn("scripts/cmux-next/lib/swift-size-opt.sh", step)
                self.assertIn("swift_size_opt_xcodebuild_args", step)
                self.assertIn('${size_opt_args[@]+"${size_opt_args[@]}"}', step)
                self.assertIn("CMUX_FLEET_CAS_DERIVED_DATA=", step)
                self.assertIn("fleet-compilation-cache.sh", step)

        size_opt_out = subprocess.check_output(
            ["bash", "-euo", "pipefail", "-c",
             f"source '{ROOT}/scripts/cmux-next/lib/swift-size-opt.sh'; swift_size_opt_xcodebuild_args"],
            text=True,
        ).splitlines()
        self.assertIn("SWIFT_OPTIMIZATION_LEVEL=$(CMUX_SWIFT_OPT_$(TARGET_NAME):default=-Osize)", size_opt_out)
        self.assertIn("CMUX_SWIFT_OPT_CmuxNextTerminal=-O", size_opt_out)

    def test_release_cross_channel_derived_data_seed_picks_freshest_and_strips_artifacts(self):
        """release.yml delegates DerivedData APFS-clone seeding to
        scripts/cmux-next/seed-release-derived-data.sh, which must pick the
        freshest sibling channel Build dir and strip XCBuildData and *.app."""
        release_wf = (ROOT / ".github/workflows/release.yml").read_text()
        release_steps = [
            chunk.split("      - name:", 1)[0]
            for chunk in release_wf.split("      - name: Build app (Release)\n")[1:]
        ]
        self.assertEqual(len(release_steps), 2)
        for step in release_steps:
            self.assertIn(
                'bash scripts/cmux-next/seed-release-derived-data.sh "$slot_root" "$slot_dd"',
                step,
            )

        helper = ROOT / "scripts/cmux-next/seed-release-derived-data.sh"
        self.assertTrue(helper.is_file())
        dd_parent = self.root / "dd"
        slot_root = dd_parent / "rc"
        slot_dd = slot_root / "release-universal"
        slot_dd.mkdir(parents=True)

        # Older in-slot Build vs fresher sibling nightly-next Build.
        older = slot_root / "Build"
        (older / "Intermediates.noindex").mkdir(parents=True)
        (older / "Intermediates.noindex/origin.txt").write_text("older-rc")
        os.utime(older, (1_700_000_000, 1_700_000_000))
        os.utime(older / "Intermediates.noindex", (1_700_000_000, 1_700_000_000))

        fresher = dd_parent / "nightly-next" / "Build"
        (fresher / "Intermediates.noindex/XCBuildData").mkdir(parents=True)
        (fresher / "Intermediates.noindex/XCBuildData/build.db").write_text("stale-db")
        (fresher / "Intermediates.noindex/origin.txt").write_text("fresher-nightly-next")
        (fresher / "Products/Release/cmux.app/Contents").mkdir(parents=True)
        (fresher / "Products/Release/cmux.app/Contents/Info.plist").write_text("prior-app")
        (fresher / "Products/Release/keep.framework").mkdir(parents=True)
        (fresher / "Products/Release/keep.framework/bin").write_text("ok")
        os.utime(fresher, (1_700_000_500, 1_700_000_500))
        os.utime(fresher / "Products", (1_700_000_500, 1_700_000_500))
        os.utime(fresher / "Intermediates.noindex", (1_700_000_500, 1_700_000_500))

        env = dict(os.environ)
        if sys.platform != "darwin":
            # apfs_clone.py uses macOS clonefile(2); substitute copytree on Linux CI
            # so this test exercises the full helper end-to-end on both OSes.
            clone_stub = self.root / "clone_stub.py"
            clone_stub.write_text("import shutil, sys\nshutil.copytree(sys.argv[1], sys.argv[2])\n")
            env["CMUX_APFS_CLONE_BIN"] = str(clone_stub)

        res = subprocess.run(
            ["bash", str(helper), str(slot_root), str(slot_dd)],
            cwd=ROOT, env=env, text=True, capture_output=True,
        )
        self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
        self.assertTrue((slot_dd / "Build").is_dir())
        self.assertEqual(
            (slot_dd / "Build/Intermediates.noindex/origin.txt").read_text(),
            "fresher-nightly-next",
        )
        self.assertFalse((slot_dd / "Build/Intermediates.noindex/XCBuildData").exists())
        self.assertFalse((slot_dd / "Build/Products/Release/cmux.app").exists())
        self.assertTrue((slot_dd / "Build/Products/Release/keep.framework/bin").is_file())
        # Source sibling must remain untouched.
        self.assertTrue((fresher / "Products/Release/cmux.app/Contents/Info.plist").is_file())

        # Re-running when slot_dd/Build already exists must be a no-op.
        (slot_dd / "Build/Intermediates.noindex/origin.txt").write_text("keep-existing")
        res2 = subprocess.run(
            ["bash", str(helper), str(slot_root), str(slot_dd)],
            cwd=ROOT, env=env, text=True, capture_output=True,
        )
        self.assertEqual(res2.returncode, 0, res2.stderr + res2.stdout)
        self.assertEqual(
            (slot_dd / "Build/Intermediates.noindex/origin.txt").read_text(),
            "keep-existing",
        )


    def test_release_compile_fleet_cas_unifies_prefix_mapping_and_batch_guard(self):
        """release-compile-fleet-cas.sh must emit the same prefix-mapping and Xcode 27.2
        batch-mode guard as fleet-compilation-cache.sh so fill-next-release and PR Release
        checks share path-portable CAS keys with Nightly and Release builds."""
        script = (ROOT / "scripts/cmux-next/release-compile-fleet-cas.sh").read_text()
        for expected in (
            "SWIFT_ENABLE_PREFIX_MAPPING=YES",
            "CLANG_ENABLE_PREFIX_MAPPING=YES",
            "SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES",
            "CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES",
            "SWIFT_OTHER_PREFIX_MAPPINGS=",
            "CLANG_OTHER_PREFIX_MAPPINGS=",
            "CMUX_CI_SWIFT_BATCH_WHEN_CACHE_YES=NO",
            "CMUX_CI_SWIFT_BATCH_WHEN_CACHE_NO=YES",
        ):
            self.assertIn(expected, script)


    def test_cas_other_prefix_mappings_gated_on_xcode_27(self):
        """Xcode 26.6 breaks appintentsmetadataprocessor on *_OTHER_PREFIX_MAPPINGS;
        lib/compilation-cache.sh must omit them on Xcode 26.6 and emit them on Xcode 27+."""
        lib = ROOT / "scripts/cmux-next/lib/compilation-cache.sh"
        def run_for_xcode(ver: str) -> str:
            app = self.root / f"Xcode_{ver}.app" / "Contents"
            dev = app / "Developer"
            dev.mkdir(parents=True, exist_ok=True)
            (app / "version.plist").write_text(
                f"<plist version=\"1.0\">\n<dict>\n\t<key>CFBundleShortVersionString</key>\n\t<string>{ver}</string>\n</dict>\n</plist>\n"
            )
            return subprocess.check_output(
                ["bash", "-euo", "pipefail", "-c",
                 f'source "{lib}"; cmux_next_cas_settings /tmp/dd /tmp/repo'],
                env={"PATH": "/usr/bin:/bin", "DEVELOPER_DIR": str(dev)},
                text=True,
            )
        out26 = run_for_xcode("26.6")
        self.assertNotIn("SWIFT_OTHER_PREFIX_MAPPINGS=", out26)
        self.assertNotIn("CLANG_OTHER_PREFIX_MAPPINGS=", out26)
        self.assertIn("SWIFT_ENABLE_PREFIX_MAPPING=YES", out26)
        out27 = run_for_xcode("27.2")
        self.assertIn("SWIFT_OTHER_PREFIX_MAPPINGS=/tmp/repo=/^repo /tmp/dd=/^dd", out27)
        self.assertIn("CLANG_OTHER_PREFIX_MAPPINGS=/tmp/repo=/^repo /tmp/dd=/^dd", out27)


if __name__ == "__main__":
    unittest.main()
