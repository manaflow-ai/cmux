#!/usr/bin/env python3
"""Unit tests for cross-channel CI compiler cache and build-flag unification."""
from __future__ import annotations

import concurrent.futures
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest

CI_DIR = Path(__file__).resolve().parents[1]
LIB = CI_DIR / "lib/rust-cache-env.sh"


class CiCacheFlagUnificationTests(unittest.TestCase):
    def _run_helper(self, env: dict[str, str]) -> dict[str, str]:
        cmd = [
            "bash", "-euo", "pipefail", "-c",
            f'source "{LIB}"; cmux_next_rust_cache_env; '
            'printf "W=%s\\nI=%s\\nDI=%s\\nRI=%s\\nTI=%s\\nBI=%s\\n" '
            '"${RUSTC_WRAPPER:-}" "${CARGO_INCREMENTAL:-}" '
            '"${CARGO_PROFILE_DEV_INCREMENTAL:-}" '
            '"${CARGO_PROFILE_RELEASE_INCREMENTAL:-}" '
            '"${CARGO_PROFILE_TEST_INCREMENTAL:-}" '
            '"${CARGO_PROFILE_BENCH_INCREMENTAL:-}"',
        ]
        out = subprocess.check_output(cmd, env=env, text=True)
        return dict(line.split("=", 1) for line in out.splitlines() if "=" in line)

    def test_rust_cache_env_live_kache_active_cache_wrapper_and_yield_rules(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fake_kache = root / "kache"
            fake_kache.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            fake_kache.chmod(0o755)
            sock_path = root / "daemon.sock"
            srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            srv.bind(str(sock_path))
            srv.listen(4)
            stop = threading.Event()

            def accept_loop() -> None:
                srv.settimeout(0.2)
                while not stop.is_set():
                    try:
                        conn, _ = srv.accept()
                        conn.close()
                    except socket.timeout:
                        continue
                    except OSError:
                        break

            thr = threading.Thread(target=accept_loop, daemon=True)
            thr.start()
            try:
                base = {
                    "PATH": "/usr/bin:/bin",
                    "CMUX_KACHE_BIN": str(fake_kache),
                    "CMUX_KACHE_SOCKET": str(sock_path),
                    "CARGO_PROFILE_DEV_INCREMENTAL": "true",
                    "CARGO_PROFILE_RELEASE_INCREMENTAL": "true",
                    "CARGO_PROFILE_TEST_INCREMENTAL": "true",
                    "CARGO_PROFILE_BENCH_INCREMENTAL": "true",
                }
                wrappers = ("/custom/sccache", "sccache", "/opt/kache/kache")
                with concurrent.futures.ThreadPoolExecutor(max_workers=4) as ex:
                    f_base = ex.submit(self._run_helper, base)
                    f_wrap = [(w, ex.submit(self._run_helper, {**base, "RUSTC_WRAPPER": w})) for w in wrappers]
                    f_giant = ex.submit(self._run_helper, {
                        **base,
                        "RUSTC_WRAPPER": "/repo/scripts/ci/cargo-giant-lock.sh",
                        "CARGO_GROUPS_INNER_WRAPPER": "/usr/local/bin/sccache",
                    })
                    f_non = ex.submit(self._run_helper, {**base, "RUSTC_WRAPPER": "/custom/rustc-parallel-acpmux.sh"})
                    f_off = ex.submit(self._run_helper, {**base, "CMUX_RUST_CACHE": "off"})
                    got = f_base.result()
                    wrap_results = [(w, f.result()) for w, f in f_wrap]
                    got_giant = f_giant.result()
                    got_non_cache = f_non.result()
                    got_off = f_off.result()

                self.assertEqual(got["W"], str(fake_kache))
                self.assertEqual(got["I"], "0")
                self.assertEqual(got["DI"], "false")
                self.assertEqual(got["RI"], "false")
                self.assertEqual(got["TI"], "false")
                self.assertEqual(got["BI"], "false")

                for wrapper, got_cache in wrap_results:
                    with self.subTest(wrapper=wrapper):
                        self.assertEqual(got_cache["W"], wrapper)
                        self.assertEqual(got_cache["I"], "0")
                        self.assertEqual(got_cache["DI"], "false")
                        self.assertEqual(got_cache["RI"], "false")
                        self.assertEqual(got_cache["TI"], "false")
                        self.assertEqual(got_cache["BI"], "false")

                self.assertEqual(got_giant["W"], "/repo/scripts/ci/cargo-giant-lock.sh")
                self.assertEqual(got_giant["I"], "0")
                self.assertEqual(got_giant["RI"], "false")

                self.assertEqual(got_non_cache["W"], "/custom/rustc-parallel-acpmux.sh")
                self.assertEqual(got_non_cache["DI"], "true")
                self.assertEqual(got_non_cache["RI"], "true")

                self.assertEqual(got_off["W"], "")
                self.assertEqual(got_off["DI"], "true")
                self.assertEqual(got_off["RI"], "true")
            finally:
                stop.set()
                srv.close()
                thr.join(timeout=2)

    def test_cargo_mem_env_disables_profile_incremental_only_for_cache_wrappers(self) -> None:
        env_sh = CI_DIR / "cargo-mem-env.sh"
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            fake_getconf = bin_dir / "getconf"
            fake_getconf.write_text("#!/bin/sh\necho 8\n", encoding="utf-8")
            fake_getconf.chmod(0o755)
            (root / "cg/slot").mkdir(parents=True)
            (root / "proc-cgroup").write_text("0::/slot\n", encoding="utf-8")
            (root / "cg/memory.max").write_text("max\n", encoding="utf-8")
            (root / "cg/slot/memory.max").write_text("max\n", encoding="utf-8")
            (root / "meminfo").write_text(f"MemTotal:       {1024 * 1048576} kB\n", encoding="utf-8")
            base = {
                "PATH": f"{bin_dir}:/usr/bin:/bin",
                "RUNNER_TEMP": td,
                "CARGO_GROUPS_CGROUP_ROOT": str(root / "cg"),
                "CARGO_GROUPS_PROC_CGROUP": str(root / "proc-cgroup"),
                "CARGO_GROUPS_MEMINFO": str(root / "meminfo"),
                "CARGO_PROFILE_DEV_INCREMENTAL": "true",
                "CARGO_PROFILE_RELEASE_INCREMENTAL": "true",
                "CARGO_PROFILE_TEST_INCREMENTAL": "true",
                "CARGO_PROFILE_BENCH_INCREMENTAL": "true",
            }
            probe = (
                f'source "{env_sh}" >/dev/null; '
                'printf "W=%s\\nIW=%s\\nI=%s\\nDI=%s\\nRI=%s\\nTI=%s\\nBI=%s\\n" '
                '"${RUSTC_WRAPPER:-}" "${CARGO_GROUPS_INNER_WRAPPER:-}" "${CARGO_INCREMENTAL:-}" '
                '"${CARGO_PROFILE_DEV_INCREMENTAL:-}" '
                '"${CARGO_PROFILE_RELEASE_INCREMENTAL:-}" '
                '"${CARGO_PROFILE_TEST_INCREMENTAL:-}" '
                '"${CARGO_PROFILE_BENCH_INCREMENTAL:-}"'
            )

            out_cache = subprocess.check_output(
                ["bash", "-euo", "pipefail", "-c", probe],
                env={**base, "RUSTC_WRAPPER": "/opt/homebrew/bin/sccache"},
                text=True,
            )
            got_cache = dict(line.split("=", 1) for line in out_cache.splitlines())
            self.assertEqual(got_cache["W"], "/opt/homebrew/bin/sccache")
            self.assertEqual(got_cache["I"], "0")
            self.assertEqual(got_cache["DI"], "false")
            self.assertEqual(got_cache["RI"], "false")
            self.assertEqual(got_cache["TI"], "false")
            self.assertEqual(got_cache["BI"], "false")

            (root / "cg/slot/memory.max").write_text(f"{14 * 1073741824}\n", encoding="utf-8")
            out_capped = subprocess.check_output(
                ["bash", "-euo", "pipefail", "-c", probe],
                env={**base, "RUSTC_WRAPPER": "/opt/homebrew/bin/sccache"},
                text=True,
            )
            got_capped = dict(line.split("=", 1) for line in out_capped.splitlines())
            if shutil.which("flock", path="/usr/bin:/bin"):
                self.assertTrue(got_capped["W"].endswith("/cargo-giant-lock.sh"))
                self.assertEqual(got_capped["IW"], "/opt/homebrew/bin/sccache")
            else:
                self.assertEqual(got_capped["W"], "/opt/homebrew/bin/sccache")
            self.assertEqual(got_capped["I"], "0")
            self.assertEqual(got_capped["DI"], "false")
            self.assertEqual(got_capped["RI"], "false")

            (root / "cg/slot/memory.max").write_text("max\n", encoding="utf-8")
            out_plain = subprocess.check_output(
                ["bash", "-euo", "pipefail", "-c", probe],
                env={**base, "RUSTC_WRAPPER": "/custom/non-cache-wrapper"},
                text=True,
            )
            got_plain = dict(line.split("=", 1) for line in out_plain.splitlines())
            self.assertEqual(got_plain["W"], "/custom/non-cache-wrapper")
            self.assertEqual(got_plain["DI"], "true")
            self.assertEqual(got_plain["RI"], "true")

    def test_refresh_universal_compilation_cache_unifies_flags_and_bounds_local_cas(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            ws = Path(td) / "ws"
            for rel in (
                "nightly-steps/refresh-universal-compilation-cache.sh",
                "lib/fleet-cache-fallback.sh",
                "lib/swiftpm-seed.sh",
            ):
                dst = ws / "scripts/ci" / rel
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(CI_DIR / rel, dst)

            lib_dir = ws / "scripts/cmux-next/lib"
            lib_dir.mkdir(parents=True, exist_ok=True)
            (lib_dir / "nightly-swift-defines.sh").write_text(
                'CMUX_NIGHTLY_NEXT_SWIFT_DEFINES="-DCMUX_BLOCKING_CHECKS"\n',
                encoding="utf-8",
            )
            (lib_dir / "swift-size-opt.sh").write_text(
                'swift_size_opt_xcodebuild_args() {\n'
                '  printf "%s\\n" \'SWIFT_OPTIMIZATION_LEVEL=$(CMUX_SWIFT_OPT_$(TARGET_NAME):default=-Osize)\' CMUX_SWIFT_OPT_CmuxNextTerminal=-O\n'
                '}\n',
                encoding="utf-8",
            )
            (lib_dir / "compilation-cache.sh").write_text(
                'cmux_next_cas_limit_bytes() { echo 10737418240; }\n',
                encoding="utf-8",
            )

            dd_log = Path(td) / "fleet-dd.log"
            xcode_args_log = Path(td) / "xcode-args.log"
            stub_fleet = ws / "scripts/ci/fleet-compilation-cache.sh"
            stub_fleet.write_text(
                f"#!/usr/bin/env bash\n"
                f"printf '%s\\n' \"${{CMUX_FLEET_CAS_DERIVED_DATA:-}}\" >> '{dd_log}'\n"
                f"printf '%s\\n' SWIFT_ENABLE_PREFIX_MAPPING=YES\n"
                f"if [[ \"${{STUB_FLEET_CAS:-0}}\" == 1 ]]; then\n"
                f"  printf '%s\\n' COMPILATION_CACHE_CAS_PATH=/Users/Shared/cmux-build-fleet/xcode/cas\n"
                f"fi\n",
                encoding="utf-8",
            )
            stub_fleet.chmod(0o755)

            stub_bin = Path(td) / "bin"
            stub_bin.mkdir()
            stub_xcb = stub_bin / "xcodebuild"
            stub_xcb.write_text(
                f"#!/usr/bin/env bash\n"
                f"printf '%s\\n' \"$@\" > '{xcode_args_log}'\n"
                f"exit 0\n",
                encoding="utf-8",
            )
            stub_xcb.chmod(0o755)

            env = {"PATH": f"{stub_bin}:/usr/bin:/bin", "HOME": td, "RUNNER_TEMP": td}

            # Local cache (no COMPILATION_CACHE_CAS_PATH): stays at 3 GiB under R2's 5 GiB bound.
            res_local = subprocess.run(
                ["bash", str(ws / "scripts/ci/nightly-steps/refresh-universal-compilation-cache.sh")],
                cwd=ws, env=env, capture_output=True, text=True,
            )
            self.assertEqual(res_local.returncode, 0, res_local.stdout + res_local.stderr)
            args_local = xcode_args_log.read_text(encoding="utf-8").splitlines()
            self.assertIn("COMPILATION_CACHE_ENABLE_CACHING=YES", args_local)
            self.assertIn("COMPILATION_CACHE_LIMIT_SIZE=3221225472", args_local)
            self.assertIn("OTHER_SWIFT_FLAGS=$(inherited) -DCMUX_BLOCKING_CHECKS", args_local)
            self.assertIn(
                "SWIFT_OPTIMIZATION_LEVEL=$(CMUX_SWIFT_OPT_$(TARGET_NAME):default=-Osize)",
                args_local,
            )
            self.assertIn("CMUX_SWIFT_OPT_CmuxNextTerminal=-O", args_local)
            dd_seen = [line for line in dd_log.read_text(encoding="utf-8").splitlines() if line]
            self.assertEqual(Path(dd_seen[-1]).resolve(), (ws / "build-universal").resolve())

            # Managed fleet CAS: uses disk-aware cmux_next_cas_limit_bytes (10 GiB).
            res_fleet = subprocess.run(
                ["bash", str(ws / "scripts/ci/nightly-steps/refresh-universal-compilation-cache.sh")],
                cwd=ws, env={**env, "STUB_FLEET_CAS": "1"}, capture_output=True, text=True,
            )
            self.assertEqual(res_fleet.returncode, 0, res_fleet.stdout + res_fleet.stderr)
            args_fleet = xcode_args_log.read_text(encoding="utf-8").splitlines()
            self.assertIn("COMPILATION_CACHE_LIMIT_SIZE=10737418240", args_fleet)

    def test_ci_rust_scripts_wire_rust_cache_env(self) -> None:
        for rel in (
            "cmux-tui-mac-cargo-builds.sh",
            "cmux-next-member-tests.sh",
            "release-signer/build.sh",
            "macos-cross.sh",
            "windows-gnu-cross-build.sh",
            "cmux-remote-browser-host-build.sh",
        ):
            with self.subTest(script=rel):
                text = (CI_DIR / rel).read_text(encoding="utf-8")
                self.assertIn("lib/rust-cache-env.sh", text)
                self.assertIn("cmux_next_rust_cache_env", text)
        member_text = (CI_DIR / "cmux-next-member-tests.sh").read_text(encoding="utf-8")
        self.assertLess(
            member_text.index("cmux_next_rust_cache_env"),
            member_text.index("cargo-giant-lock.sh"),
        )


def _run_pool_case(item: tuple[str, str]) -> tuple[str, str, int, list[tuple[str, str]], list[tuple[str, str]], list[tuple[str, str]]]:
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), r) for t, r in result.skipped],
    )


def _run_parallel_main() -> bool:
    import multiprocessing as mp  # noqa: PLC0415
    if (
        len(sys.argv) > 1
        or os.environ.get("TEST_CI_CACHE_FLAG_UNIFICATION_SERIAL") == "1"
        or sys.platform == "win32"
        or "fork" not in mp.get_all_start_methods()
    ):
        return False
    loader = unittest.defaultTestLoader
    items = [(CiCacheFlagUnificationTests.__name__, m) for m in loader.getTestCaseNames(CiCacheFlagUnificationTests)]
    workers = min(len(items), os.cpu_count() or 1, 4)
    if workers <= 1:
        return False
    t0 = time.monotonic()
    ctx = mp.get_context("fork")
    with ctx.Pool(processes=workers) as pool:
        rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    dt = time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in fails + errs:
        sys.stderr.write(f"FAIL/ERROR: {label}\n{tb}\n")
    sys.stderr.write(f"Ran {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        sys.stderr.write(f"FAILED (failures={len(fails)}, errors={len(errs)})\n")
        sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    sys.stderr.write(f"OK{suffix}\n")
    return True


if __name__ == "__main__":
    if not _run_parallel_main():
        unittest.main()
