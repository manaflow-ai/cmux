#!/usr/bin/env python3
"""Offline inventories and fake Mach-O/lipo; no Apple or fleet execution."""
from copy import deepcopy
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
sys.path.insert(0, str(ROOT / "tests"))
import universal_reuse_plan as planner
from test_rc_packaging_reuse import make_fake_lipo, write_fake_macho

SHA = "e1d77bff536eeb94a8075f5c9879d409edb13f98"
MAIN = "Contents/MacOS/cmux"
CEF = planner.CEF + "Versions/A/Resources/"


def evidence():
    contract = {k: "a" * (40 if k == "source_sha" else 64) for k in planner.CONTRACT}
    contract["source_sha"] = SHA
    pins = {arch: dict(repository="manaflow-ai/cmux", run_id=i, run_attempt=1,
                       job_id=i + 10, artifact_id=i + 20, archive_sha256="b" * 64)
            for i, arch in enumerate(planner.ARCHS, 1)}
    result = dict(schema=planner.SCHEMA, target={**contract, "producers": pins})
    for arch in planner.ARCHS:
        result[arch] = dict(contract, architecture=arch, stage="unsigned-compile",
                            producer=deepcopy(pins[arch]), files={
            MAIN: dict(kind="macho", sha256=("c" if arch == "arm64" else "d") * 64,
                       bytes=12, archs=[arch], abi_sha256="e" * 64),
            "Contents/Resources/web.js": dict(kind="resource", sha256="f" * 64, bytes=7),
        })
    return result


class OfflinePlan(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)

    def cli(self, doc):
        path = self.root / "evidence.json"
        path.write_text(json.dumps(doc))
        run = subprocess.run([sys.executable, "-IB", str(ROOT / "scripts/ci/universal_reuse_plan.py"), str(path)],
                             capture_output=True, text=True, check=False)
        return run.returncode, json.loads(run.stdout)

    def test_exact_source_pair_has_offline_plan_only(self):
        status, plan = self.cli(evidence())
        self.assertEqual(status, 0)
        self.assertEqual(plan["decision"], "compatible-offline")
        self.assertFalse(plan["live_verified"])
        self.assertEqual((plan["merge_macho"], plan["shared_resources"], plan["reusable_arm64_bytes"]), (1, 1, 12))

    def test_each_contract_mismatch_falls_back(self):
        for arch in planner.ARCHS:
            for field in planner.CONTRACT:
                doc = evidence()
                doc[arch][field] = "0" * len(doc[arch][field])
                with self.subTest(arch=arch, field=field):
                    status, plan = self.cli(doc)
                    self.assertEqual(status, 1)
                    self.assertIn(field, plan["reason"])
                    self.assertEqual(plan["decision"], "fallback-full-universal")

    def test_frozen_rc_intel_cannot_pair_with_selected_nightly(self):
        doc = evidence()
        doc["x86_64"]["source_sha"] = "2e97f08bd44510a47e37a779a0c1eab7df57d653"
        self.assertIn("source_sha", self.cli(doc)[1]["reason"])

    def test_provenance_is_pinned_per_architecture_and_attempt(self):
        for arch in planner.ARCHS:
            for key in planner.PIN:
                doc = evidence()
                doc[arch]["producer"][key] = "changed"
                with self.subTest(arch=arch, field=key):
                    self.assertIn("provenance", self.cli(doc)[1]["reason"])
        doc = evidence()
        doc["arm64"]["producer"]["run_attempt"] = True
        self.assertEqual(self.cli(doc)[0], 1)

    def test_architecture_abi_entitlements_and_resource_mismatches_refused(self):
        cases = [
            (lambda d: d["arm64"].update(architecture="x86_64"), "architecture"),
            (lambda d: d["arm64"]["files"][MAIN].update(archs=["x86_64"]), "architecture"),
            (lambda d: d["arm64"]["files"][MAIN].update(abi_sha256="0" * 64), "ABI"),
            (lambda d: d["arm64"].update(entitlements_sha256="0" * 64), "entitlements"),
            (lambda d: d["arm64"]["files"]["Contents/Resources/web.js"].update(sha256="0" * 64), "resource"),
            (lambda d: d["arm64"].update(stage="signed-nightly"), "unsigned"),
            (lambda d: d["arm64"]["files"].pop("Contents/Resources/web.js"), "unmatched"),
        ]
        for mutate, reason in cases:
            doc = evidence()
            mutate(doc)
            with self.subTest(reason=reason):
                status, result = self.cli(doc)
                self.assertEqual(status, 1)
                self.assertIn(reason, result["reason"])

    def test_missing_malformed_and_empty_evidence_fails_closed(self):
        cases = [None, [], {}, {"schema": planner.SCHEMA}, evidence()]
        cases[-1]["arm64"]["files"] = {}
        for doc in cases:
            self.assertEqual(self.cli(doc)[0], 1)
        for field in planner.CONTRACT:
            doc = evidence()
            del doc["target"][field]
            self.assertEqual(self.cli(doc)[0], 1)
        for key in ("producer", "files", "stage"):
            doc = evidence()
            del doc["arm64"][key]
            self.assertEqual(self.cli(doc)[0], 1)

    def test_existing_universal_requires_same_bytes_and_abi(self):
        doc = evidence()
        for arch in planner.ARCHS:
            doc[arch]["files"][MAIN].update(archs=list(planner.ARCHS), sha256="c" * 64)
        self.assertEqual(self.cli(doc)[1]["retain_universal"], 1)
        doc["x86_64"]["files"][MAIN]["sha256"] = "d" * 64
        self.assertEqual(self.cli(doc)[0], 1)

    def test_arch_specific_payload_allowlist_is_narrow(self):
        doc = evidence()
        for arch in planner.ARCHS:
            doc[arch]["files"][CEF + f"v8_context_snapshot.{arch}.bin"] = dict(kind="resource", sha256="f" * 64, bytes=4)
        result = self.cli(doc)[1]
        self.assertEqual((result["copy_arm64_payload"], result["retain_intel_resource"]), (1, 1))
        doc["arm64"]["files"]["Contents/Resources/unknown.bin"] = dict(kind="resource", sha256="f" * 64, bytes=4)
        self.assertEqual(self.cli(doc)[0], 1)

    def test_plan_then_actual_merge_cli_preserves_inputs_and_shared_resources(self):
        doc = evidence()
        products = {}
        for arch in planner.ARCHS:
            products[arch] = self.root / arch
            app = products[arch] / "cmux.app"
            write_fake_macho(app / MAIN, arch)
            resource = app / "Contents/Resources/web.js"
            resource.parent.mkdir(parents=True)
            resource.write_bytes(b"webview")
            for path, item in doc[arch]["files"].items():
                data = (app / path).read_bytes()
                item.update(sha256=hashlib.sha256(data).hexdigest(), bytes=len(data))
        before = (products["arm64"] / "cmux.app" / MAIN).read_bytes()
        self.assertEqual(self.cli(doc)[0], 0)
        lipo = make_fake_lipo(self.root)
        run = subprocess.run([sys.executable, "-IB", str(ROOT / "scripts/ci/lipo_merge_app_bundles.py"),
                              "--arm64-products", str(products["arm64"]), "--x86-64-products", str(products["x86_64"]),
                              "--lipo", str(lipo)], capture_output=True, text=True, check=False)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("merged 1 Mach-O files", run.stdout)
        self.assertEqual((products["arm64"] / "cmux.app" / MAIN).read_bytes(), before)
        self.assertEqual((products["x86_64"] / "cmux.app/Contents/Resources/web.js").read_bytes(), b"webview")
        self.assertIn(b"arm64 x86_64", (products["x86_64"] / "cmux.app" / MAIN).read_bytes())


class ActualBuildEntry(unittest.TestCase):
    def _run_build(self, extra_env: dict[str, str], bad_x86: bool = False):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "repo"
            runner_temp = Path(tmp) / "temp"
            runner_temp.mkdir()
            (root / "scripts/ci/nightly-steps").mkdir(parents=True)
            (root / "scripts/ci/lib").mkdir(parents=True)
            (root / "scripts/cmux-next/lib").mkdir(parents=True)
            shutil.copy(ROOT / "scripts/ci/nightly-steps/app-build-release.sh", root / "scripts/ci/nightly-steps/")
            shutil.copy(ROOT / "scripts/ci/nightly-steps/build-phase.sh", root / "scripts/ci/nightly-steps/")

            stubs = {
                "scripts/cmux-next/lib/nightly-swift-defines.sh": 'CMUX_NIGHTLY_NEXT_SWIFT_DEFINES="-DCMUX_BLOCKING_CHECKS"\n',
                "scripts/cmux-next/lib/swift-size-opt.sh": "swift_size_opt_xcodebuild_args() { echo SWIFT_OPTIMIZATION_LEVEL=-Osize; }\n",
                "scripts/cmux-next/lib/compilation-cache.sh": "cmux_next_runtime_cas_failed() { return 1; }\ncmux_next_build_service_crashed() { return 1; }\n",
                "scripts/cmux-next/cef-cache-root.sh": "#!/bin/sh\necho /tmp/cef\n",
                "scripts/ci/fleet-compilation-cache.sh": "#!/bin/sh\nexit 0\n",
                "scripts/ci/nightly-steps/app-host-build-root.sh": 'host_root=""\nbuild_root="$PWD"\nderived_data="build-universal"\n',
                "scripts/ci/github-egress-direct.sh": "github_egress_probe() { :; }\ngithub_egress_retry_direct() { return 1; }\n",
                "scripts/ci/spm_artifact_preflight.py": "import sys; sys.exit(0)\n",
                "scripts/ci/lib/compile-output-cache.sh": 'cmux_compile_cache_run() { shift 5; "$@"; }\n',
                "scripts/ci/run-with-helper-prebuild.py": "import subprocess, sys; i = sys.argv.index('--'); sys.exit(subprocess.call(sys.argv[i+1:]))\n",
                "scripts/ci/run-xcodebuild-with-diagnostics.sh": '#!/bin/sh\nshift\nexec "$@"\n',
                "scripts/ci/lipo_merge_app_bundles.py": (ROOT / "scripts/ci/lipo_merge_app_bundles.py").read_text(),
            }
            for rel, content in stubs.items():
                p = root / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(content)
                p.chmod(0o755)

            log_args = runner_temp / "xcodebuild-calls.log"
            bin_dir = Path(tmp) / "bin"
            bin_dir.mkdir()
            xc = bin_dir / "xcodebuild"
            xc.write_text(
                "#!/usr/bin/env python3\n"
                "import sys\nfrom pathlib import Path\n"
                f"log = Path({str(log_args)!r})\n"
                "with log.open('a') as out: out.write(' '.join(sys.argv[1:]) + '\\n')\n"
                "archs = next(a.split('=', 1)[1] for a in sys.argv if a.startswith('ARCHS='))\n"
                f"if {bad_x86!r} and archs == 'x86_64': archs = 'arm64'\n"
                "app = Path('build-universal/Build/Products/Release/cmux.app/Contents/MacOS')\n"
                "app.mkdir(parents=True, exist_ok=True)\n"
                "(app / 'cmux').write_bytes(bytes.fromhex('cffaedfe') + ('ARCH:' + archs + '\\n').encode())\n"
            )
            xc.chmod(0o755)

            env = {
                **os.environ,
                "PATH": f"{bin_dir}:{os.environ['PATH']}",
                "CMUX_LIPO_TOOL": str(make_fake_lipo(bin_dir)),
                "RUNNER_TEMP": str(runner_temp),
                "IMPORT_VARIANT": "full",
                "SWIFT_IMPORT_FLAGS": "",
                "EMPTY_BROWSER_SOURCES": "false",
                "BUILD_TRACK": "rc",
                "NIGHTLY_COMPILE_ARCHS": "arm64 x86_64",
                "CHANNEL_ICON_NAME": "AppIcon-RC",
                "DECIDE_COLD_CACHE_DISABLE": "",
                "CMUX_SKIP_APP_FFI_OP_PIN": "1",
                **extra_env,
            }
            proc = subprocess.run(
                ["bash", "scripts/ci/nightly-steps/app-build-release.sh"],
                cwd=root,
                env=env,
                capture_output=True,
                text=True,
                check=False, stdin=subprocess.DEVNULL,
            )
            calls = log_args.read_text().splitlines() if log_args.exists() else []
            merged = root / "build-universal/Build/Products/Release/cmux.app/Contents/MacOS/cmux"
            content = merged.read_bytes() if merged.exists() else b""
            return proc.returncode, calls, proc.stdout + proc.stderr, content

    def test_hit_runs_intel_compile_and_real_merge_entry(self):
        with tempfile.TemporaryDirectory() as tmp:
            arm = Path(tmp)
            write_fake_macho(arm / "cmux.app" / MAIN, "arm64")
            rc, calls, output, binary = self._run_build({"RC_ARM64_REUSE_DIR": str(arm)})
            self.assertEqual(rc, 0, output)
            self.assertEqual(len(calls), 1)
            self.assertIn("ARCHS=x86_64", calls[0])
            self.assertIn("lipo_merge_app_bundles: merged 1", output)
            self.assertIn(b"arm64 x86_64", binary)

    def test_real_merge_rejection_keeps_existing_full_build_fallback(self):
        with tempfile.TemporaryDirectory() as tmp:
            arm = Path(tmp)
            write_fake_macho(arm / "cmux.app" / MAIN, "arm64")
            rc, calls, output, binary = self._run_build({"RC_ARM64_REUSE_DIR": str(arm)}, bad_x86=True)
            self.assertEqual(rc, 0, output)
            self.assertEqual(len(calls), 2)
            self.assertIn("ARCHS=x86_64", calls[0])
            self.assertIn("ARCHS=arm64 x86_64", calls[1])
            self.assertIn("unexpected archs", output)
            self.assertIn("RC arm64 reuse fallback", output)
            self.assertIn(b"arm64 x86_64", binary)

    def test_no_reuse_keeps_existing_universal_path(self):
        rc, calls, output, binary = self._run_build({"RC_ARM64_REUSE_DIR": ""})
        self.assertEqual(rc, 0, output)
        self.assertEqual(len(calls), 1)
        self.assertIn("ARCHS=arm64 x86_64", calls[0])
        self.assertNotIn("lipo_merge_app_bundles:", output)
        self.assertIn(b"arm64 x86_64", binary)


if __name__ == "__main__":
    unittest.main()
