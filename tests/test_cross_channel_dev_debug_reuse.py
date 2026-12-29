#!/usr/bin/env python3
"""Cross-channel Dev / Debug / PR / Nightly / RC build-flag and cache-key reuse tests."""
from __future__ import annotations

import json
import os
from pathlib import Path
import platform
import re
import socket
import subprocess
import sys
import tempfile
import threading
import unittest

ROOT = Path(__file__).resolve().parents[1]


def _extract_bash_function(path: Path, name: str) -> str:
    text = path.read_text(encoding="utf-8")
    m = re.search(rf"(?m)^{re.escape(name)}\(\)\s*\{{.*?^\}}", text, re.S)
    if not m:
        raise AssertionError(f"function {name} not found in {path}")
    return m.group(0)


class SharedHelperCachesTest(unittest.TestCase):
    def test_helper_caches_lib_matches_nightly_host_cache_root_and_honors_overrides(self) -> None:
        lib = ROOT / "scripts/lib/helper-caches.sh"
        probe = (
            f'source "{lib}"; cmux_export_shared_helper_caches; '
            'printf "KEYED=%s\nCHIEF=%s\nMOBILE=%s\nSCREEN=%s\n" '
            '"${CMUX_NEXT_OPTCHAT_CHIEF_INPUT_KEYED:-}" '
            '"${CMUX_NEXT_OPTCHAT_CHIEF_CACHE:-}" '
            '"${CMUX_NEXT_MOBILE_HOST_CACHE:-}" '
            '"${CMUX_NEXT_SCREEN_HELPER_CACHE:-}"'
        )
        with tempfile.TemporaryDirectory() as tmp:
            base = {"PATH": "/usr/bin:/bin", "HOME": tmp}
            out = subprocess.check_output(["bash", "-euo", "pipefail", "-c", probe], env=base, text=True)
            got = dict(line.split("=", 1) for line in out.splitlines())
            self.assertEqual(got["KEYED"], "1")
            if platform.system() == "Darwin":
                expected_root = f"{tmp}/Library/Caches/cmux-nightly-next/host-caches"
                self.assertEqual(got["CHIEF"], f"{expected_root}/optchat-chief")
                self.assertEqual(got["MOBILE"], f"{expected_root}/cmux-mobile-host")
                self.assertEqual(got["SCREEN"], f"{expected_root}/screen-sharing-helper")
            else:
                self.assertEqual(got["CHIEF"], "")

            custom = subprocess.check_output(
                ["bash", "-euo", "pipefail", "-c", probe],
                env={
                    **base,
                    "CMUX_NEXT_OPTCHAT_CHIEF_INPUT_KEYED": "0",
                    "CMUX_NEXT_OPTCHAT_CHIEF_CACHE": "/custom/chief",
                    "CMUX_SHARED_HELPER_CACHES": "0",
                },
                text=True,
            )
            got_custom = dict(line.split("=", 1) for line in custom.splitlines())
            self.assertEqual(got_custom["KEYED"], "0")
            self.assertEqual(got_custom["CHIEF"], "/custom/chief")
            self.assertEqual(got_custom["MOBILE"], "")
            self.assertEqual(got_custom["SCREEN"], "")

    def test_dev_product_components_and_reload_wire_shared_helper_caches(self) -> None:
        for rel in ("scripts/cmux-next/dev-product-components.sh", "scripts/reload.sh"):
            with self.subTest(script=rel):
                text = (ROOT / rel).read_text(encoding="utf-8")
                self.assertIn("helper-caches.sh", text)
                self.assertIn("cmux_export_shared_helper_caches", text)


class SwiftPMArtifactStoreUnificationTest(unittest.TestCase):
    def _run_seed(self, env: dict[str, str], package_cache: str = "") -> list[str]:
        with tempfile.TemporaryDirectory() as tmp:
            stub = Path(tmp) / "python3"
            calls = Path(tmp) / "calls"
            stub.write_text(f'#!/bin/sh\necho "$@" >> "{calls}"\n', encoding="utf-8")
            stub.chmod(0o755)
            repo = Path(tmp) / "repo"
            (repo / "scripts/ci").mkdir(parents=True)
            (repo / "scripts/ci/swiftpm_prefetch_binary_artifacts.py").write_text("", encoding="utf-8")
            (repo / "Packages/macOS/CmuxNext").mkdir(parents=True)
            clean = {
                k: v
                for k, v in os.environ.items()
                if k not in ("CI", "GITHUB_ACTIONS", "CMUX_SWIFTPM_ARTIFACT_STORE", "CMUX_RELOAD_SEED_SWIFTPM_ARTIFACTS")
            }
            cmd = 'source "$1"; seed_swiftpm_binary_artifacts "$2" ${3:+"$3"}'
            args = ["bash", "-euo", "pipefail", "-c", cmd, "seed", str(ROOT / "scripts/lib/swiftpm-seed.sh"), str(repo)]
            if package_cache:
                args.append(package_cache)
            subprocess.run(
                args,
                check=True,
                capture_output=True,
                env={**clean, "PATH": f"{tmp}:{os.environ.get('PATH', '/usr/bin:/bin')}", **env},
            )
            return calls.read_text(encoding="utf-8").splitlines() if calls.exists() else []

    def test_swiftpm_seed_honors_artifact_store_and_optional_package_cache(self) -> None:
        [call] = self._run_seed({"CMUX_SWIFTPM_ARTIFACT_STORE": "/shared/store"}, "/dd/SourcePackages/.package-cache")
        self.assertIn("--store /shared/store", call)
        self.assertIn("--cache /dd/SourcePackages/.package-cache/artifacts", call)
        self.assertTrue(call.endswith("Packages/macOS/CmuxNext"), call)

        self.assertEqual(self._run_seed({}), [])
        self.assertEqual(
            self._run_seed({"CMUX_SWIFTPM_ARTIFACT_STORE": "/shared/store", "CMUX_RELOAD_SEED_SWIFTPM_ARTIFACTS": "0"}),
            [],
        )

    def test_compile_checks_seed_isolated_package_cache_and_scrub_xcodebuild_env(self) -> None:
        for rel in (
            "scripts/cmux-next/check-cmux-scheme-compile.sh",
            "scripts/cmux-next/check-release-compile.sh",
        ):
            with self.subTest(script=rel):
                text = (ROOT / rel).read_text(encoding="utf-8")
                self.assertIn("scripts/ci/lib/swiftpm-seed.sh", text)
                self.assertIn('swiftpm_seed_package_cache "$repo_root" "$derived_data/SourcePackages/.package-cache"', text)
                self.assertIn("scripts/lib/xcodebuild_env.py", text)


class XcodebuildEnvCliAndCasTest(unittest.TestCase):
    def test_xcodebuild_env_cli_scrubs_volatile_vars_and_keeps_build_vars(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out_file = Path(tmp) / "env.json"
            child = [
                sys.executable,
                "-I",
                str(ROOT / "scripts/lib/xcodebuild_env.py"),
                "--",
                sys.executable,
                "-c",
                f"import json, os; open({str(out_file)!r}, 'w').write(json.dumps(dict(os.environ)))",
            ]
            env = {
                "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                "CMUX_SWIFTPM_ARTIFACT_STORE": "/shared/spm-store",
                "CMUX_NEXT_TUI_MODE": "tree",
                "CMUX_CI_STEP_KEY": "step-123",
                "CMUX_BUILD_BRANCH": "feat/test",
                "ANTIGRAVITY_SOURCE_METADATA": "volatile",
                "ACPMUX_SESSION_ID": "sess-1",
                "SSH_CONNECTION": "10.0.0.1 1 10.0.0.2 22",
            }
            subprocess.run(child, env=env, check=True)
            got = json.loads(out_file.read_text(encoding="utf-8"))
            self.assertEqual(got.get("CMUX_SWIFTPM_ARTIFACT_STORE"), "/shared/spm-store")
            self.assertEqual(got.get("CMUX_NEXT_TUI_MODE"), "tree")
            for dropped in ("CMUX_CI_STEP_KEY", "CMUX_BUILD_BRANCH", "ANTIGRAVITY_SOURCE_METADATA", "ACPMUX_SESSION_ID", "SSH_CONNECTION"):
                self.assertNotIn(dropped, got)

    def test_reload_cas_and_explicit_modules_coordination(self) -> None:
        reload_sh = ROOT / "scripts/reload.sh"
        fn_cas = _extract_bash_function(reload_sh, "reload_uses_compilation_cache")
        fn_exp = _extract_bash_function(reload_sh, "reload_disables_explicit_modules")

        def run_fn(fn_def: str, call: str, env: dict[str, str]) -> int:
            res = subprocess.run(
                ["bash", "-c", f"{fn_def}\n{call}"],
                env={"PATH": "/usr/bin:/bin", **env},
                capture_output=True,
                text=True,
            )
            return res.returncode

        self.assertEqual(run_fn(fn_cas, "reload_uses_compilation_cache Release", {}), 0)
        self.assertNotEqual(run_fn(fn_cas, "reload_uses_compilation_cache Debug", {}), 0)
        self.assertEqual(run_fn(fn_cas, "reload_uses_compilation_cache Debug", {"CMUX_RELOAD_COMPILATION_CACHE": "1"}), 0)
        self.assertNotEqual(run_fn(fn_cas, "reload_uses_compilation_cache Release", {"CMUX_RELOAD_COMPILATION_CACHE": "0"}), 0)
        self.assertNotEqual(run_fn(fn_cas, "reload_uses_compilation_cache Release", {"CMUX_CI_DISABLE_COMPILATION_CACHE": "1"}), 0)
        self.assertNotEqual(run_fn(fn_cas, "reload_uses_compilation_cache Release", {"CMUX_LIVE_CODE_BUILD": "1"}), 0)
        self.assertNotEqual(run_fn(fn_cas, "reload_uses_compilation_cache Release", {"CMUX_LINK_ORDER_PROBE": "1"}), 0)
        self.assertNotEqual(run_fn(fn_cas, "reload_uses_compilation_cache Release", {"SWIFT_FRONTEND_WORKAROUND_EFFECTIVE": "1"}), 0)
        self.assertNotEqual(run_fn(fn_cas, "reload_uses_compilation_cache Release", {"BENCH_HOOKS": "1"}), 0)
        self.assertEqual(
            run_fn(fn_cas, "reload_uses_compilation_cache Release", {"BENCH_HOOKS": "1", "CMUX_RELOAD_COMPILATION_CACHE": "1"}),
            0,
        )

        self.assertEqual(run_fn(fn_exp, "reload_disables_explicit_modules Debug", {}), 0)
        self.assertNotEqual(run_fn(fn_exp, "reload_disables_explicit_modules Release", {}), 0)
        self.assertNotEqual(
            run_fn(fn_exp, "reload_disables_explicit_modules Debug", {"CMUX_RELOAD_COMPILATION_CACHE": "1"}),
            0,
        )

        text = reload_sh.read_text(encoding="utf-8")
        self.assertIn("cmux_next_cas_settings", text)
        self.assertIn("cmux_next_fleet_cas_plugin_settings", text)

    def test_fleet_cas_plugin_helper_emits_when_live_and_yields_when_off(self) -> None:
        lib = ROOT / "scripts/cmux-next/lib/compilation-cache.sh"
        with tempfile.TemporaryDirectory(prefix="fcas-", dir="/tmp") as td:
            root = Path(td)
            (root / "bin").mkdir()
            sock_path = root / "fleet-cas.sock"
            srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            srv.bind(str(sock_path))
            srv.listen(2)
            helper = root / "bin/fleet-cas-settings.sh"
            helper.write_text(
                f'#!/bin/sh\nprintf "COMPILATION_CACHE_ENABLE_PLUGIN=YES\nCOMPILATION_CACHE_REMOTE_SERVICE_PATH={sock_path}\n"\n',
                encoding="utf-8",
            )
            helper.chmod(0o755)
            try:
                cmd = ["bash", "-euo", "pipefail", "-c", f'source "{lib}"; cmux_next_fleet_cas_plugin_settings']
                out = subprocess.check_output(cmd, env={"PATH": "/usr/bin:/bin", "FLEET_CAS_ROOT": str(root)}, text=True)
                lines = out.splitlines()
                self.assertEqual(
                    lines,
                    [
                        f"COMPILATION_CACHE_CAS_PATH={root}/cas",
                        "COMPILATION_CACHE_ENABLE_PLUGIN=YES",
                        f"COMPILATION_CACHE_REMOTE_SERVICE_PATH={sock_path}",
                    ],
                )
                for flag in ("CMUX_CI_FLEET_CACHE_OFF", "CMUX_CI_DISABLE_COMPILATION_CACHE"):
                    off = subprocess.check_output(
                        cmd,
                        env={"PATH": "/usr/bin:/bin", "FLEET_CAS_ROOT": str(root), flag: "1"},
                        text=True,
                    )
                    self.assertEqual(off, "")
            finally:
                srv.close()


class RustCacheAndKeyUnificationTest(unittest.TestCase):
    def test_rust_cache_env_shell_and_python_disable_custom_profile_incremental(self) -> None:
        lib_sh = ROOT / "scripts/cmux-next/lib/rust-cache-env.sh"
        probe = (
            f'source "{lib_sh}"; cmux_next_rust_cache_env; '
            'printf "I=%s\nTRY=%s\nDEV=%s\nREL=%s\n" '
            '"${CARGO_INCREMENTAL:-}" "${CARGO_PROFILE_TRY_INCREMENTAL:-}" '
            '"${CARGO_PROFILE_DEV_INCREMENTAL:-}" "${CARGO_PROFILE_RELEASE_INCREMENTAL:-}"'
        )
        out = subprocess.check_output(
            ["bash", "-euo", "pipefail", "-c", probe],
            env={
                "PATH": "/usr/bin:/bin",
                "RUSTC_WRAPPER": "/opt/kache/kache",
                "CARGO_PROFILE_TRY_INCREMENTAL": "true",
                "CARGO_PROFILE_DEV_INCREMENTAL": "true",
                "CARGO_PROFILE_RELEASE_INCREMENTAL": "true",
            },
            text=True,
        )
        got = dict(line.split("=", 1) for line in out.splitlines())
        self.assertEqual(got, {"I": "0", "TRY": "false", "DEV": "false", "REL": "false"})

        sys.path.insert(0, str(ROOT / "scripts/lib"))
        import rust_cache_env

        with tempfile.TemporaryDirectory(prefix="kache-", dir="/tmp") as td:
            kbin = Path(td) / "kache"
            kbin.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            kbin.chmod(0o755)
            ksock = Path(td) / "daemon.sock"
            srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            srv.bind(str(ksock))
            srv.listen(4)
            stop = threading.Event()

            def serve() -> None:
                srv.settimeout(0.2)
                while not stop.is_set():
                    try:
                        conn, _ = srv.accept()
                        conn.close()
                    except socket.timeout:
                        continue
                    except OSError:
                        break

            t = threading.Thread(target=serve, daemon=True)
            t.start()
            try:
                base = {
                    "PATH": "/usr/bin:/bin",
                    "CMUX_KACHE_BIN": str(kbin),
                    "CMUX_KACHE_SOCKET": str(ksock),
                    "CARGO_PROFILE_TRY_INCREMENTAL": "true",
                }
                wired = rust_cache_env.apply_rust_cache_env(base)
                self.assertEqual(wired["RUSTC_WRAPPER"], str(kbin))
                self.assertEqual(wired["CARGO_INCREMENTAL"], "0")
                self.assertEqual(wired["CARGO_PROFILE_TRY_INCREMENTAL"], "false")
                self.assertEqual(wired["CARGO_PROFILE_RELEASE_INCREMENTAL"], "false")

                custom = rust_cache_env.apply_rust_cache_env({**base, "RUSTC_WRAPPER": "/custom/rustc-parallel.sh"})
                self.assertEqual(custom["RUSTC_WRAPPER"], "/custom/rustc-parallel.sh")
                self.assertEqual(custom["CARGO_PROFILE_TRY_INCREMENTAL"], "true")

                disabled = rust_cache_env.apply_rust_cache_env({**base, "CMUX_RUST_CACHE": "off"})
                self.assertNotIn("RUSTC_WRAPPER", disabled)
                self.assertEqual(disabled["CARGO_PROFILE_TRY_INCREMENTAL"], "true")
            finally:
                stop.set()
                srv.close()
                t.join(timeout=2)

    def test_build_cmux_tui_client_profile_key_ignores_transparent_cache_wrappers(self) -> None:
        script = (ROOT / "scripts/cmux-next/build-cmux-tui-client.sh").read_text(encoding="utf-8")
        m = re.search(r'compute_cmux_tui_profile_key\(\) \{\n\s*BUILD_ARCH="\$1" python3 - <<\x27PY\x27\n(.*?)\nPY\n\}', script, re.S)
        self.assertIsNotNone(m, "profile_key python snippet not found")
        snippet = m.group(1)

        def key_for(env: dict[str, str]) -> str:
            return subprocess.check_output(
                [sys.executable, "-c", snippet],
                env={"PATH": "/usr/bin:/bin", "BUILD_ARCH": "arm64", **env},
                text=True,
            ).strip()

        plain = key_for({})
        kache = key_for({
            "RUSTC_WRAPPER": "/opt/kache/kache",
            "CARGO_INCREMENTAL": "0",
            "CARGO_PROFILE_RELEASE_INCREMENTAL": "false",
        })
        sccache = key_for({
            "RUSTC_WRAPPER": "sccache",
            "CARGO_INCREMENTAL": "0",
            "CARGO_PROFILE_RELEASE_INCREMENTAL": "0",
        })
        fast_dev = key_for({"CARGO_PROFILE_RELEASE_LTO": "off", "CARGO_INCREMENTAL": "1"})
        self.assertEqual(plain, kache)
        self.assertEqual(plain, sccache)
        self.assertNotEqual(plain, fast_dev)

    def test_build_acpmux_profile_spec_ignores_release_default_incremental_false(self) -> None:
        script = (ROOT / "scripts/cmux-next/build-acpmux.sh").read_text(encoding="utf-8")
        start = script.index('profile_spec=""')
        end = script.index('cache_dir="$cache_root/in-tree-$source_commit$profile_suffix/$arch_key"')
        snippet = script[start:end] + '\nprintf "%s" "$profile_suffix"\n'

        def suffix_for(env: dict[str, str]) -> str:
            return subprocess.check_output(
                ["bash", "-euo", "pipefail", "-c", snippet],
                env={"PATH": "/usr/bin:/bin", **env},
                text=True,
            )

        self.assertEqual(suffix_for({}), "")
        self.assertEqual(suffix_for({"CARGO_PROFILE_RELEASE_INCREMENTAL": "false"}), "")
        self.assertEqual(suffix_for({"CARGO_PROFILE_RELEASE_INCREMENTAL": "0"}), "")
        self.assertTrue(suffix_for({"CARGO_PROFILE_RELEASE_INCREMENTAL": "true"}).startswith("-profile-"))
        self.assertTrue(suffix_for({"CARGO_PROFILE_RELEASE_LTO": "off"}).startswith("-profile-"))

    def test_hot_verify_and_daemon_restart_wire_kache(self) -> None:
        hv_text = (ROOT / "scripts/cmux-next/hot-verify.py").read_text(encoding="utf-8")
        self.assertIn("rust_cache_env.apply_rust_cache_env", hv_text)

        dr_text = (ROOT / "scripts/measure/dev-loop/daemon_restart/measure.py").read_text(encoding="utf-8")
        self.assertIn("rl.host_kache()", dr_text)


if __name__ == "__main__":
    unittest.main()
