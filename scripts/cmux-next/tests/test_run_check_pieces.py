#!/usr/bin/env python3
"""Unit tests for scripts/cmux-next/run-check-pieces.py.

    python3 -I scripts/cmux-next/tests/test_run_check_pieces.py
"""
from __future__ import annotations

import importlib.util
import json
import os
import stat
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
RUNNER = REPO / "scripts/cmux-next/run-check-pieces.py"
WEBVIEWS_PKG = REPO / "webviews/package.json"


def load_runner():
    spec = importlib.util.spec_from_file_location("run_check_pieces", RUNNER)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def run_cli(
    package: Path,
    *args: str,
    env_overrides: dict[str, str | None] | None = None,
) -> subprocess.CompletedProcess[str]:
    env = dict(os.environ)
    env.pop("CMUX_WEB_CHECK_JOBS", None)
    env.pop("CMUX_WEB_CHECK_HEAVY_JOBS", None)
    if env_overrides:
        for key, value in env_overrides.items():
            if value is None:
                env.pop(key, None)
            else:
                env[key] = value
    return subprocess.run(
        [sys.executable, "-I", str(RUNNER), *args],
        cwd=package,
        env=env,
        text=True,
        capture_output=True,
    )


def make_fake_bin(package: Path, name: str, body: str) -> Path:
    bin_dir = package / "node_modules" / ".bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    exe = bin_dir / name
    exe.write_text(body, encoding="utf-8")
    exe.chmod(exe.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    return exe


class RunCheckPiecesClassificationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.mod = load_runner()

    def test_webviews_package_stages_and_heavy_classification(self) -> None:
        scripts = self.mod.load_scripts(WEBVIEWS_PKG.parent)
        piece_list = self.mod.pieces(WEBVIEWS_PKG.parent, "check:pieces", scripts)
        self.assertGreaterEqual(len(piece_list), 40)
        self.assertEqual(piece_list[0], "bun run protocol:codegen")

        stages = self.mod.partition_stages(piece_list, scripts)
        self.assertEqual(len(stages), 2, f"expected 2 stages (codegen barrier + parallel batch), got {stages!r}")
        self.assertEqual(stages[0], (True, ["bun run protocol:codegen"]))
        self.assertFalse(stages[1][0])
        self.assertEqual(stages[1][1], piece_list[1:])

        heavy = [p for p in stages[1][1] if self.mod.is_heavy_piece(p, scripts)]
        self.assertEqual(
            set(heavy),
            {
                "bun run check:closed-kit",
                "bun run check:effect-cleanup",
                "vp lint",
                "vp check --no-fmt --no-lint",
            },
        )
        self.assertEqual(self.mod.piece_priority("vp check --no-fmt --no-lint", scripts), self.mod.PRIORITY_VP_HEAVY)
        self.assertEqual(self.mod.piece_priority("vp lint", scripts), self.mod.PRIORITY_VP_HEAVY)
        self.assertEqual(self.mod.piece_priority("bun run check:closed-kit", scripts), self.mod.PRIORITY_TSC_HEAVY)
        self.assertEqual(self.mod.piece_priority("vp fmt --check", scripts), self.mod.PRIORITY_LIGHT)
        self.assertEqual(
            self.mod.piece_priority("oxlint --tsconfig tsconfig.closed.json --type-aware --type-check src", {}),
            self.mod.PRIORITY_TSC_HEAVY,
        )
        self.assertEqual(self.mod.piece_priority("oxlint src", {}), self.mod.PRIORITY_LIGHT)

    def test_mutating_classification_handles_generators_flags_and_cycles(self) -> None:
        scripts = {
            "protocol:codegen": "echo gen",
            "gen:manifest": "bun scripts/gen-manifest.ts",
            "check:manifest": "bun scripts/gen-manifest.ts --check",
            "check:mutating-body": "python3 scripts/gen-tokens.py",
            "check:fix": "vp check --fix",
            "loop:a": "bun run loop:b",
            "loop:b": "bun run loop:a",
        }
        self.assertTrue(self.mod.is_mutating_piece("bun run protocol:codegen", scripts))
        self.assertTrue(self.mod.is_mutating_piece("bun run gen:manifest", scripts))
        self.assertTrue(self.mod.is_mutating_piece("bun run check:mutating-body", scripts))
        self.assertTrue(self.mod.is_mutating_piece("bun run check:fix", scripts))
        self.assertTrue(self.mod.is_mutating_piece("vp fmt", scripts))
        self.assertTrue(self.mod.is_mutating_piece("vp build", scripts))
        self.assertTrue(self.mod.is_mutating_piece("bun scripts/check-foo.ts --update-baseline", scripts))

        self.assertFalse(self.mod.is_mutating_piece("bun run check:manifest", scripts))
        self.assertFalse(self.mod.is_mutating_piece("vp fmt --check", scripts))
        self.assertFalse(self.mod.is_mutating_piece("vp lint", scripts))
        self.assertFalse(self.mod.is_mutating_piece("vp check --no-fmt --no-lint", scripts))
        self.assertFalse(self.mod.is_mutating_piece("bun run loop:a", scripts))
        self.assertEqual(self.mod.piece_priority("bun run loop:a", scripts), self.mod.PRIORITY_LIGHT)

    def test_resource_bounds(self) -> None:
        self.assertEqual(self.mod.default_jobs(cores=1), 1)
        self.assertEqual(self.mod.default_jobs(cores=4), 4)
        self.assertEqual(self.mod.default_jobs(cores=8), 8)
        self.assertEqual(self.mod.default_jobs(cores=32), 8)

        # 32-core VM in a 16 GiB slice: memory cap bounds heavy checks to 1.
        self.assertEqual(self.mod.default_heavy_jobs(jobs=8, cores=32, free_gib=15.0), 1)
        # 8-core, 32 GiB host: 32 // 9 = 3.
        self.assertEqual(self.mod.default_heavy_jobs(jobs=8, cores=8, free_gib=32.0), 3)
        # Unknown memory: conservative cap of 2.
        self.assertEqual(self.mod.default_heavy_jobs(jobs=8, cores=16, free_gib=None), 2)
        # Never exceeds jobs.
        self.assertEqual(self.mod.default_heavy_jobs(jobs=1, cores=16, free_gib=64.0), 1)

    def test_cgroup_and_vm_stat_parsers(self) -> None:
        vm_text = (
            "Mach Virtual Memory Statistics: (page size of 16384 bytes)\n"
            "Pages free:                               100000.\n"
            "Pages active:                             200000.\n"
            "Pages inactive:                           300000.\n"
            "Pages speculative:                         50000.\n"
        )
        expected_gib = (100000 + 300000 + 50000) * 16384 / (1024 ** 3)
        self.assertAlmostEqual(self.mod.vm_stat_available_gib(vm_text), expected_gib, places=6)
        self.assertIsNone(self.mod.vm_stat_available_gib("not vm_stat"))

        with tempfile.TemporaryDirectory(prefix="cmux-cgroup-") as tmp:
            root = Path(tmp) / "cgroup"
            leaf = root / "slice" / "app"
            leaf.mkdir(parents=True)
            (root / "slice" / "memory.max").write_text(str(16 * 1024 ** 3), encoding="utf-8")
            (root / "slice" / "memory.current").write_text(str(4 * 1024 ** 3), encoding="utf-8")
            (root / "slice" / "cpu.max").write_text("400000 100000\n", encoding="utf-8")
            (leaf / "memory.max").write_text("max", encoding="utf-8")
            (leaf / "memory.current").write_text("0", encoding="utf-8")
            proc_cgroup = Path(tmp) / "proc_cgroup"
            proc_cgroup.write_text("0::/slice/app\n", encoding="utf-8")
            self.assertAlmostEqual(
                self.mod.cgroup_headroom_gib(str(proc_cgroup), str(root)),
                12.0,
                places=6,
            )
            self.assertEqual(self.mod.cgroup_cpu_quota(str(proc_cgroup), str(root)), 4)


class RunCheckPiecesExecutionTests(unittest.TestCase):
    def test_prerequisite_runs_strictly_before_parallel_checks(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cmux-check-prereq-") as tmp:
            pkg = Path(tmp)
            (pkg / "gen-proto.py").write_text(
                textwrap.dedent("""\
                    import time
                    from pathlib import Path
                    time.sleep(0.15)
                    Path("generated.txt").write_text("ready-v1\\n", encoding="utf-8")
                    print("codegen-done")
                """),
                encoding="utf-8",
            )
            (pkg / "read-proto.py").write_text(
                textwrap.dedent("""\
                    import sys
                    from pathlib import Path
                    text = Path("generated.txt").read_text(encoding="utf-8").strip()
                    assert text == "ready-v1", text
                    print(f"reader-{sys.argv[1]}:{text}")
                """),
                encoding="utf-8",
            )
            chain = " && ".join(
                [f"{sys.executable} -I gen-proto.py"]
                + [f"{sys.executable} -I read-proto.py {i}" for i in range(6)]
            )
            (pkg / "package.json").write_text(json.dumps({"scripts": {"check:pieces": chain}}), encoding="utf-8")

            res = run_cli(pkg, "--jobs", "6")
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn("codegen-done", res.stdout)
            for i in range(6):
                self.assertIn(f"reader-{i}:ready-v1", res.stdout)

    def test_mid_chain_mutating_barrier_separates_batches(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cmux-check-barrier-") as tmp:
            pkg = Path(tmp)
            (pkg / "step.py").write_text(
                textwrap.dedent("""\
                    import sys, time
                    from pathlib import Path
                    name = sys.argv[1]
                    log = Path("events.log")
                    with log.open("a", encoding="utf-8") as f:
                        f.write(f"start:{name}\\n")
                    time.sleep(float(sys.argv[2]))
                    with log.open("a", encoding="utf-8") as f:
                        f.write(f"end:{name}\\n")
                """),
                encoding="utf-8",
            )
            (pkg / "gen-mid.py").write_text(
                textwrap.dedent("""\
                    import time
                    from pathlib import Path
                    log = Path("events.log")
                    with log.open("a", encoding="utf-8") as f:
                        f.write("start:gen\\n")
                    time.sleep(0.05)
                    with log.open("a", encoding="utf-8") as f:
                        f.write("end:gen\\n")
                """),
                encoding="utf-8",
            )
            chain = " && ".join([
                f"{sys.executable} -I step.py pre1 0.1",
                f"{sys.executable} -I step.py pre2 0.1",
                f"{sys.executable} -I gen-mid.py",
                f"{sys.executable} -I step.py post1 0.05",
                f"{sys.executable} -I step.py post2 0.05",
            ])
            (pkg / "package.json").write_text(json.dumps({"scripts": {"check:pieces": chain}}), encoding="utf-8")

            res = run_cli(pkg, "--jobs", "4")
            self.assertEqual(res.returncode, 0, res.stderr)
            events = (pkg / "events.log").read_text(encoding="utf-8").splitlines()
            gen_start = events.index("start:gen")
            gen_end = events.index("end:gen")
            self.assertLess(events.index("end:pre1"), gen_start)
            self.assertLess(events.index("end:pre2"), gen_start)
            self.assertLess(gen_end, events.index("start:post1"))
            self.assertLess(gen_end, events.index("start:post2"))

    def test_parallel_execution_runs_concurrently_and_faster_than_serial(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cmux-check-parallel-") as tmp:
            pkg = Path(tmp)
            # Rendezvous proof: 4 pieces must all be alive simultaneously to pass without timing out.
            (pkg / "rendezvous.py").write_text(
                textwrap.dedent("""\
                    import sys, time
                    from pathlib import Path
                    d = Path("alive")
                    d.mkdir(exist_ok=True)
                    (d / sys.argv[1]).write_text("1", encoding="utf-8")
                    deadline = time.monotonic() + 5.0
                    while len(list(d.iterdir())) < 4:
                        if time.monotonic() > deadline:
                            raise SystemExit("did not run concurrently")
                        time.sleep(0.01)
                    print(f"ok-{sys.argv[1]}")
                """),
                encoding="utf-8",
            )
            chain = " && ".join(f"{sys.executable} -I rendezvous.py {i}" for i in range(4))
            (pkg / "package.json").write_text(json.dumps({"scripts": {"check:pieces": chain}}), encoding="utf-8")
            res = run_cli(pkg, "--jobs", "4")
            self.assertEqual(res.returncode, 0, res.stderr)

            # Speedup proof: 4 x 0.25s sleeps under --jobs 4 vs --jobs 1.
            (pkg / "sleep_piece.py").write_text("import time\ntime.sleep(0.25)\n", encoding="utf-8")
            sleep_chain = " && ".join(f"{sys.executable} -I sleep_piece.py {i}" for i in range(4))
            (pkg / "package.json").write_text(json.dumps({"scripts": {"check:pieces": sleep_chain}}), encoding="utf-8")

            t0 = time.monotonic()
            res_serial = run_cli(pkg, "--jobs", "1")
            serial_elapsed = time.monotonic() - t0
            self.assertEqual(res_serial.returncode, 0, res_serial.stderr)

            t1 = time.monotonic()
            res_parallel = run_cli(pkg, "--jobs", "4")
            parallel_elapsed = time.monotonic() - t1
            self.assertEqual(res_parallel.returncode, 0, res_parallel.stderr)

            self.assertGreaterEqual(serial_elapsed, 0.9)
            self.assertLess(parallel_elapsed, serial_elapsed * 0.75)

    def test_heavy_jobs_cap_bounds_heavy_without_starving_light(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cmux-check-heavy-") as tmp:
            pkg = Path(tmp)
            tracker = pkg / "track_heavy.py"
            tracker.write_text(
                textwrap.dedent("""\
                    import fcntl, time
                    from pathlib import Path
                    state = Path("heavy.state")
                    lock = Path("heavy.lock").open("w")
                    def bump(delta):
                        fcntl.flock(lock, fcntl.LOCK_EX)
                        cur, peak = (0, 0)
                        if state.exists():
                            cur, peak = [int(x) for x in state.read_text(encoding="utf-8").split()]
                        cur += delta
                        peak = max(peak, cur)
                        state.write_text(f"{cur} {peak}\\n", encoding="utf-8")
                        fcntl.flock(lock, fcntl.LOCK_UN)
                    bump(1)
                    Path("heavy.started").write_text("1", encoding="utf-8")
                    time.sleep(0.2)
                    bump(-1)
                """),
                encoding="utf-8",
            )
            fake_bin = f'#!/bin/sh\nexec {sys.executable} -I "{tracker}" "$@"\n'
            make_fake_bin(pkg, "vp", fake_bin)
            make_fake_bin(pkg, "tsc", fake_bin)

            (pkg / "light.py").write_text(
                textwrap.dedent("""\
                    import time
                    from pathlib import Path
                    deadline = time.monotonic() + 5.0
                    while not Path("heavy.started").exists():
                        if time.monotonic() > deadline:
                            raise SystemExit("heavy never started")
                        time.sleep(0.01)
                    Path("light.ran").write_text("1", encoding="utf-8")
                """),
                encoding="utf-8",
            )
            scripts = {
                "check:pieces": f"vp lint && vp check --no-fmt --no-lint && tsc -p tsconfig.json && {sys.executable} -I light.py",
            }
            (pkg / "package.json").write_text(json.dumps({"scripts": scripts}), encoding="utf-8")

            res = run_cli(pkg, "--jobs", "4", env_overrides={"CMUX_WEB_CHECK_HEAVY_JOBS": "1"})
            self.assertEqual(res.returncode, 0, res.stderr)
            cur, peak = [int(x) for x in (pkg / "heavy.state").read_text(encoding="utf-8").split()]
            self.assertEqual(cur, 0)
            self.assertEqual(peak, 1, "heavy checks exceeded CMUX_WEB_CHECK_HEAVY_JOBS=1")
            self.assertTrue((pkg / "light.ran").exists())

    def test_jobs_1_runs_strictly_serially_and_cli_overrides_env(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cmux-check-serial-") as tmp:
            pkg = Path(tmp)
            (pkg / "serial_probe.py").write_text(
                textwrap.dedent("""\
                    import sys, time
                    from pathlib import Path
                    active = Path("active.flag")
                    if active.exists():
                        raise SystemExit("overlap detected in serial mode")
                    active.write_text(sys.argv[1], encoding="utf-8")
                    time.sleep(0.08)
                    active.unlink()
                    print(f"serial-{sys.argv[1]}")
                """),
                encoding="utf-8",
            )
            chain = " && ".join(f"{sys.executable} -I serial_probe.py {i}" for i in range(4))
            (pkg / "package.json").write_text(json.dumps({"scripts": {"check:pieces": chain}}), encoding="utf-8")

            # CLI --jobs 1 overrides CMUX_WEB_CHECK_JOBS=4
            res = run_cli(pkg, "--jobs", "1", env_overrides={"CMUX_WEB_CHECK_JOBS": "4"})
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(
                [ln for ln in res.stdout.splitlines() if ln.startswith("serial-")],
                ["serial-0", "serial-1", "serial-2", "serial-3"],
            )

            # Env CMUX_WEB_CHECK_JOBS=1 alone also forces serial
            res_env = run_cli(pkg, env_overrides={"CMUX_WEB_CHECK_JOBS": "1"})
            self.assertEqual(res_env.returncode, 0, res_env.stderr)

    def test_deterministic_output_ordering_and_stream_separation(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cmux-check-order-") as tmp:
            pkg = Path(tmp)
            (pkg / "emit.py").write_text(
                textwrap.dedent("""\
                    import sys, time
                    label, delay = sys.argv[1], float(sys.argv[2])
                    time.sleep(delay)
                    sys.stdout.write(f"out-{label}-line1\\nout-{label}-line2\\n")
                    sys.stderr.write(f"err-{label}\\n")
                """),
                encoding="utf-8",
            )
            # Deliberately finish in reverse order: piece 0 slowest, piece 2 fastest.
            p0 = f"{sys.executable} -I emit.py p0 0.25"
            p1 = f"{sys.executable} -I emit.py p1 0.12"
            p2 = f"{sys.executable} -I emit.py p2 0.01"
            (pkg / "package.json").write_text(
                json.dumps({"scripts": {"check:pieces": f"{p0} && {p1} && {p2}"}}),
                encoding="utf-8",
            )

            res = run_cli(pkg, "--jobs", "3")
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(
                res.stdout,
                f"==> {p0}\nout-p0-line1\nout-p0-line2\n"
                f"==> {p1}\nout-p1-line1\nout-p1-line2\n"
                f"==> {p2}\nout-p2-line1\nout-p2-line2\n",
            )
            self.assertEqual(res.stderr, "err-p0\nerr-p1\nerr-p2\n")

    def test_failure_propagation_preserves_order_and_runs_all_pieces(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cmux-check-fail-") as tmp:
            pkg = Path(tmp)
            (pkg / "gen-fail.py").write_text('import sys\nprint("gen-ran")\nsys.exit(2)\n', encoding="utf-8")
            p0 = f"{sys.executable} -I gen-fail.py"
            p1 = f'{sys.executable} -I -c "import time, sys; time.sleep(0.15); print(\'p1\'); sys.exit(1)"'
            p2 = f'{sys.executable} -I -c "print(\'p2-ok\')"'
            p3 = f'{sys.executable} -I -c "import sys; print(\'p3\'); sys.exit(3)"'
            (pkg / "package.json").write_text(
                json.dumps({"scripts": {"check:pieces": f"{p0} && {p1} && {p2} && {p3}"}}),
                encoding="utf-8",
            )

            res = run_cli(pkg, "--jobs", "4")
            self.assertEqual(res.returncode, 1)
            for marker in ("gen-ran", "p1", "p2-ok", "p3"):
                self.assertIn(marker, res.stdout)
            expected_summary = f"\n3 red:\n  {p0}\n  {p1}\n  {p3}\n"
            self.assertTrue(res.stderr.endswith(expected_summary), repr(res.stderr))

    def test_invalid_jobs_arguments_fail_cleanly(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cmux-check-invalid-") as tmp:
            pkg = Path(tmp)
            (pkg / "package.json").write_text(json.dumps({"scripts": {"check:pieces": "true"}}), encoding="utf-8")
            for args, env in (
                (("--jobs", "0"), None),
                (("--jobs", "-2"), None),
                (("--jobs", "nope"), None),
                ((), {"CMUX_WEB_CHECK_JOBS": "0"}),
                ((), {"CMUX_WEB_CHECK_JOBS": "abc"}),
                ((), {"CMUX_WEB_CHECK_HEAVY_JOBS": "0"}),
            ):
                with self.subTest(args=args, env=env):
                    res = run_cli(pkg, *args, env_overrides=env)
                    self.assertNotEqual(res.returncode, 0)
                    self.assertIn("positive integer", res.stderr)


if __name__ == "__main__":
    unittest.main()
