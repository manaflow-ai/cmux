#!/usr/bin/env python3
"""Tests of the degenerate lab's own logic: the transcript generator's shape and determinism, and
the god-small rows the nightly report reads. `python3 -I test_lab.py`."""

from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
import signal
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent


def load(name: str):
    spec = importlib.util.spec_from_file_location(name, HERE / f"{name}.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


gen = load("gen_transcript")
lab = load("lab")


def generate(tmp: Path, scale: float, seed: int, fmt: str = "claude") -> tuple[Path, dict]:
    out = tmp / f"{fmt}-{scale}-{seed}.jsonl"
    text = subprocess.run([sys.executable, "-I", str(HERE / "gen_transcript.py"), "--out", str(out), "--scale", str(scale),
                           "--seed", str(seed), "--format", fmt], check=True, capture_output=True, text=True).stdout
    return out, json.loads(text)


class Transcript(unittest.TestCase):
    def test_every_line_is_json_with_the_measured_type_counts(self):
        with tempfile.TemporaryDirectory() as tmp:
            out, summary = generate(Path(tmp), 0.02, 3)
            types: dict[str, int] = {}
            for line in out.read_text().splitlines():
                types[json.loads(line)["type"]] = types.get(json.loads(line)["type"], 0) + 1
            for kind, shape in gen.SHAPE.items():
                self.assertEqual(types.get(kind, 0), round(shape[0] * 0.02), kind)
            self.assertEqual(summary["lines"], sum(types.values()))

    def test_tool_results_answer_tool_uses(self):
        with tempfile.TemporaryDirectory() as tmp:
            out, _ = generate(Path(tmp), 0.02, 4)
            uses, answered = set(), 0
            for line in out.read_text().splitlines():
                d = json.loads(line)
                for block in (d.get("message") or {}).get("content") or []:
                    if isinstance(block, dict) and block.get("type") == "tool_use":
                        uses.add(block["id"])
                    if isinstance(block, dict) and block.get("type") == "tool_result" and block["tool_use_id"] in uses:
                        answered += 1
            self.assertGreater(answered, 0.8 * len(uses))

    def test_the_same_seed_writes_the_same_bytes(self):
        with tempfile.TemporaryDirectory() as tmp:
            a, _ = generate(Path(tmp) / "a", 0.01, 7)
            b, _ = generate(Path(tmp) / "b", 0.01, 7)
            self.assertEqual(a.read_bytes(), b.read_bytes())

    def test_sizes_follow_the_quantiles(self):
        import random

        sizes = sorted(gen.quantile_sizes(random.Random(1), 20000, 1378, 4639, 83785, 4154812, 265647059 * 20000 // 34646))
        self.assertAlmostEqual(sizes[10000] / 1378, 1, delta=0.1)
        self.assertAlmostEqual(sizes[18000] / 4639, 1, delta=0.1)
        self.assertEqual(sizes[-1], 4154812)

    def test_codex_lines_are_json(self):
        with tempfile.TemporaryDirectory() as tmp:
            out, _ = generate(Path(tmp), 0.01, 5, "codex")
            kinds = {json.loads(line)["type"] for line in out.read_text().splitlines()}
            self.assertLessEqual({"session_meta", "response_item", "event_msg"}, kinds)


class GodSmall(unittest.TestCase):
    def test_daemon_runs_become_rows_the_report_reads(self):
        small = {"firstListMs": 100, "peersMs": 200, "attachUs": {"p95": 900}, "sendFirstTokenUs": {"p95": 5000}, "rss": 10}
        god = {"firstListMs": 400, "peersMs": 210, "attachUs": {"p95": 1000}, "sendFirstTokenUs": None, "rss": 30}
        rows = lab.god_small_rows([{"part": "daemon", "scale": 1.0, "load": "idle", "runs": [small, god]}])
        names = {r["name"]: r for r in rows}
        self.assertEqual(names["daemon.first_list_ms.idle.x1"], {"name": "daemon.first_list_ms.idle.x1", "small_p95": 100, "god_p95": 400})
        self.assertNotIn("daemon.send_first_token_us.idle.x1", names)
        self.assertIn("over 1.2x", lab.summary_md([], rows))

    def test_webview_rows_carry_their_load(self):
        report = {"rows": [{"name": "degenerate.scroll.interval_p95_ms", "small_p95": 8, "god_p95": 9}]}
        rows = lab.god_small_rows([{"part": "webview", "scale": 1.0, "load": "cpu", "report": report}])
        self.assertEqual(rows[0]["name"], "degenerate.scroll.interval_p95_ms.cpu")

    def test_each_finished_phase_leaves_rows_a_cut_log_keeps(self):
        r = {"part": "daemon", "scale": 0.1, "load": "cpu", "exit": 0,
             "runs": [{"shape": "god", "pad": "x" * 900}], "churnSamples": [{"t": 60, "rssMb": 879}]}
        lines = lab.result_lines(r)
        self.assertTrue(all(len(line) <= lab.LOG_LINE + len("LAB-RESULT+ ") for line in lines))
        whole, part = [], []
        for line in lines:
            tag, _, text = line.partition(" ")
            part.append(text)
            if tag == "LAB-RESULT":
                whole.append(json.loads("".join(part)))
                part = []
        self.assertEqual([w["row"] for w in whole], [r["runs"][0], r["churnSamples"][0]])
        self.assertEqual(whole[1]["load"], "cpu")
        self.assertEqual(len(lab.result_lines({"part": "chat", "load": "idle", "skipped": "no harness"})), 1)


class Jobs(unittest.TestCase):
    def test_the_daemon_benches_run_one_at_a_time(self):
        """Run 46312553805: the god restart gate, timed beside chat_size_sweep and two churn benches, read 4290 ms."""
        cmd = lab.daemon_command(type("Args", (), {"heap": False})())
        self.assertEqual(cmd[cmd.index("--"):], ["--", "--ignored", "--nocapture", "--test-threads=1"])

    def test_a_panic_reaches_the_job_log(self):
        log = "\n".join(["compiling"] * 50 + ["thread 'god_and_small' panicked at tests/god_daemon.rs:1418:9:",
                                                 "god attach p95 over budget", "test result: FAILED. 0 passed; 1 failed"])
        lines = lab.failure_lines(101, log)
        self.assertEqual(lines[0], "exit 101")
        self.assertIn("thread 'god_and_small' panicked at tests/god_daemon.rs:1418:9:", lines)
        self.assertIn("god attach p95 over budget", lines)
        self.assertEqual(lab.failure_lines(0, log), [])
        out = lab.result_lines({"part": "daemon", "scale": 0.1, "load": "idle", "exit": 101, "failure": lines})
        fails = [line for line in out if line.startswith("LAB-FAIL daemon x0.1 idle: ")]
        self.assertIn("LAB-FAIL daemon x0.1 idle: god attach p95 over budget", fails)
        self.assertTrue(all(len(line) <= lab.LOG_LINE for line in fails))

    def test_a_panic_message_outside_the_log_tail_is_kept(self):
        """Run 47244232091: the restart gate's message (restart_ms, split) sat before 30 lines of daemon log."""
        msg = 'Daemon restart -> chat attach exceeded 2 s: 4229 ms; split={"shutdownMs":1473}'
        log = "\n".join(["thread 'god' panicked at tests/god_daemon.rs:1379:9:", msg] + ["daemon log"] * 60)
        self.assertIn(msg, lab.failure_lines(101, log))

    def test_a_killed_compiler_names_its_signal(self):
        """Runs 46145570589, 46148652685: rustc was SIGKILLed and the job log showed only warnings."""
        died = ("  process didn't exit successfully: `/home/runner/.rustup/toolchains/x/bin/rustc --crate-name acpmux "
                + "--extern a=b " * 400 + "` (signal: 9, SIGKILL: kill)")
        log = "\n".join(["warning: unused"] * 40 + ["error: could not compile `acpmux` (lib test)", "", "Caused by:", died])
        lines = lab.failure_lines(101, log)
        self.assertEqual(lines[1], "process didn't exit successfully: rustc (signal: 9, SIGKILL: kill)")
        out = lab.result_lines({"part": "chat", "scale": 0.02, "load": "idle", "exit": 101, "failure": lines})
        self.assertIn("LAB-FAIL chat x0.02 idle: process didn't exit successfully: rustc (signal: 9, SIGKILL: kill)", out)

    def test_the_lab_build_fits_a_pool_slot(self):
        env = lab.cargo_env(lab.argparse.Namespace(target_dir=None, out=tempfile.mkdtemp()))
        self.assertEqual(env["CARGO_PROFILE_RELEASE_LTO"], "off")
        self.assertEqual(env["CARGO_PROFILE_RELEASE_CODEGEN_UNITS"], "16")

    def test_the_mem_hog_is_the_oom_victim_and_its_kill_is_recorded(self):
        # A bench that outgrows the headroom must lose the hog, not the CI runner (webview-x0.1-mem ended as
        # "the runner has received a shutdown signal", run 46338597157).
        held = lab.Load("mem", 1, 0)
        real, real_scope = lab.meminfo, lab.hog_scope
        lab.meminfo = lambda field: (64 << 20) if field == "MemAvailable" else 0
        lab.hog_scope = lambda: []
        try:
            held.start()
        finally:
            lab.meminfo, lab.hog_scope = real, real_scope
        hog = held.procs[0]
        self.assertEqual(open(f"/proc/{hog.pid}/oom_score_adj").read().strip(), "1000")
        os.kill(hog.pid, signal.SIGKILL)
        hog.wait()
        held.stop()
        self.assertTrue(held.detail.get("hogOomKilled"))

    def test_the_mem_hog_runs_in_its_own_scope_where_systemd_and_sudo_allow(self):
        # Its OOM kill counts against the cgroup it sits in: in the runner's unit (OOMPolicy=stop) it stopped the
        # runner (daemon-x1-mem, run 46536891430). Its own scope, at OOMPolicy=continue, loses only the hog.
        scope = lab.hog_scope()
        if scope:
            self.assertEqual(scope[:4], ["sudo", "-n", "systemd-run", "--scope"])
            self.assertIn("OOMPolicy=continue", scope)
            self.assertIn(f"--uid={os.getuid()}", scope)
            self.assertEqual(scope[-1], "--")
            held = lab.Load("mem", 1, 0)
            real = lab.meminfo
            lab.meminfo = lambda field: (64 << 20) if field == "MemAvailable" else 0
            try:
                held.start()
            finally:
                lab.meminfo = real
            self.assertTrue(held.detail["ownScope"])
            held.stop()
            self.assertFalse(held.detail.get("hogOomKilled"))
        else:
            self.assertEqual(scope, [])

    def test_the_cpu_load_yields_to_the_daemon(self):
        # At nice 0 the 100 workers took 11/12 of every CPU and the restart a person waits on took 6.2 s
        # (0.27 s recovered, run 46338597157): the load runs as a background build, at the lowest priority.
        held = lab.Load("cpu", 1, 0)
        real = lab.shutil.which
        lab.shutil.which = lambda name: None
        try:
            held.start()
            burner = held.procs[0]
            self.assertEqual(int(open(f"/proc/{burner.pid}/stat").read().rsplit(")", 1)[1].split()[16]), 19)
        finally:
            lab.shutil.which = real
            held.stop()
        self.assertEqual(held.detail["nice"], 19)

    def test_the_plan_is_one_job_per_part_scale_and_load(self):
        jobs = lab.plan(lab.PRESETS["nightly"])
        names = [j["name"] for j in jobs]
        self.assertEqual(len(names), len(set(names)))
        self.assertIn("daemon-x1-cpu", names)
        self.assertIn("webview-x0.1-mem", names)
        self.assertNotIn("webview-x1-idle", names)
        self.assertEqual(sum(j["part"] == "fixtures" for j in jobs), 2)
        self.assertEqual(len(jobs), 2 + 6 + 6 + 3)
        smoke = lab.plan(lab.PRESETS["smoke"])
        self.assertEqual([j["name"] for j in smoke], ["fixtures-x0.02-idle", "daemon-x0.02-idle", "chat-x0.02-idle", "webview-x0.02-idle"])

    def test_merge_reads_every_jobs_results(self):
        small = {"firstListMs": 100, "peersMs": 200, "attachUs": {"p95": 900}, "sendFirstTokenUs": {"p95": 5000}, "rss": 10}
        with tempfile.TemporaryDirectory() as t:
            t = Path(t)
            for name, rs in (("webview-x0.1-idle", [{"part": "webview", "scale": 0.1, "load": "idle", "exit": 0}]),
                             ("daemon-x0.1-cpu", [{"part": "daemon", "scale": 0.1, "load": "cpu", "exit": 0, "runs": [small, small]},
                                                   {"part": "daemon", "scale": 0.1, "load": "recovered", "exit": 101}])):
                (t / name).mkdir()
                (t / name / "results.json").write_text(json.dumps(rs))
            merged = lab.merge([str(t)], t / "out")
            self.assertEqual([r["part"] for r in merged], ["daemon", "daemon", "webview"])
            out = t / "out"
            out.mkdir()
            lab.write_outputs(merged, out)
            rows = json.loads((out / "god-small.json").read_text())["rows"]
            self.assertIn("daemon.first_list_ms.cpu.x0.1", [r["name"] for r in rows])
            self.assertIn("| daemon | 0.1 | recovered | 101 |", (out / "summary.md").read_text())

    def test_merge_runs_as_the_workflow_calls_it(self):
        # The report job passes --out before the folder; a plain parse_args refused that.
        with tempfile.TemporaryDirectory() as t:
            t = Path(t)
            (t / "jobs" / "chat-x0.02-idle").mkdir(parents=True)
            (t / "jobs" / "chat-x0.02-idle" / "results.json").write_text(
                json.dumps([{"part": "chat", "scale": 0.02, "load": "idle", "exit": 0}]))
            run = subprocess.run([sys.executable, "-I", str(Path(lab.__file__)), "merge", "--out", str(t / "out"), str(t / "jobs")],
                                 capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertTrue((t / "out" / "summary.md").exists())



done_today = load("done_today")


class DoneToday(unittest.TestCase):
    KEY = "cmux-next-degenerate-lab-2026-11-28"

    def art(self, **kw):
        a = {"name": self.KEY, "expired": False, "workflow_run": {"head_branch": "nightly-next"}}
        a.update(kw)
        return a

    def test_tonights_nightly_artifact_counts(self):
        self.assertTrue(done_today.done({"artifacts": [self.art()]}, self.KEY))

    def test_another_day_branch_or_expired_does_not(self):
        for a in (self.art(name="cmux-next-degenerate-lab-2026-11-27"), self.art(workflow_run={"head_branch": "lane/x"}),
                  self.art(expired=True)):
            self.assertFalse(done_today.done({"artifacts": [a]}, self.KEY), a)
        self.assertFalse(done_today.done({}, self.KEY))

    def test_cli_reads_a_bad_listing_as_not_done(self):
        r = subprocess.run([sys.executable, "-I", str(HERE / "done_today.py"), self.KEY], input="not json",
                           capture_output=True, text=True, check=True)
        self.assertEqual(r.stdout.strip(), "false")

    def test_marking_run_is_the_newest_nightly_marker(self):
        listing = {"artifacts": [
            self.art(created_at="2026-11-29T00:50:00Z", workflow_run={"head_branch": "nightly-next", "id": 1}),
            self.art(created_at="2026-11-29T02:24:00Z", workflow_run={"head_branch": "nightly-next", "id": 2}),
            self.art(created_at="2026-11-29T03:00:00Z", workflow_run={"head_branch": "lane/x", "id": 3}),
            self.art(created_at="2026-11-29T03:00:00Z", expired=True, workflow_run={"head_branch": "nightly-next", "id": 4}),
        ]}
        self.assertEqual(done_today.marking_run(listing, self.KEY), 2)
        self.assertIsNone(done_today.marking_run({"artifacts": [self.art()]}, self.KEY))

    def test_cli_run_id(self):
        listing = json.dumps({"artifacts": [self.art(workflow_run={"head_branch": "nightly-next", "id": 46207768846})]})
        cmd = [sys.executable, "-I", str(HERE / "done_today.py"), self.KEY, "--run-id"]
        r = subprocess.run(cmd, input=listing, capture_output=True, text=True, check=True)
        self.assertEqual(r.stdout.strip(), "46207768846")
        r = subprocess.run(cmd, input="not json", capture_output=True, text=True, check=True)
        self.assertEqual(r.stdout.strip(), "")


class PrivateTmp(unittest.TestCase):
    """The TMPDIR the store takes: a workspace under another user's home moves it to /tmp (run 46117643851)."""

    def test_own_folder_is_kept(self):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d) / "out"
            got = lab.private_tmp(out)
            if lab.ancestor_refused(got) is None and got == out / "tmp":
                self.assertEqual(got.stat().st_mode & 0o777, 0o700)

    def test_foreign_owner_moves_to_tmp(self):
        real = lab.os.getuid
        lab.os.getuid = lambda: real() + 4242
        try:
            with tempfile.TemporaryDirectory() as d:
                self.assertIn("owned by uid", lab.ancestor_refused(Path(d)) or "")
        finally:
            lab.os.getuid = real
        real_mkdtemp = tempfile.mkdtemp
        tried = []

        def mkdtemp(*args, **kwargs):
            tried.append(str(kwargs.get("dir")))
            return real_mkdtemp(*args, **kwargs)

        with tempfile.TemporaryDirectory() as d:
            calls = []
            orig = lab.ancestor_refused
            lab.ancestor_refused = lambda p: calls.append(p) or "owned by uid 1"
            tempfile.mkdtemp = mkdtemp
            try:
                got = lab.private_tmp(Path(d) / "out")
            finally:
                tempfile.mkdtemp = real_mkdtemp
                lab.ancestor_refused = orig
            # /tmp first; a host whose /tmp refuses mkdir is the next test's.
            self.assertEqual(tried[0], "/tmp")
            if os.access("/tmp", os.W_OK | os.X_OK):
                self.assertEqual(got.parent, Path("/tmp"))
            else:
                self.assertEqual(str(got.parent), tried[-1])
            self.assertEqual(got.stat().st_mode & 0o777, 0o700)
            got.rmdir()

    def test_a_refused_tmp_moves_to_another_private_folder(self):
        """Nightly-next run 48693603497 (fixtures-x0.1-idle): the runner's /tmp refused mkdir, so the
        fallback raised PermissionError instead of finding a folder the store takes."""
        real_mkdtemp = tempfile.mkdtemp
        tried = []

        def mkdtemp(*args, **kwargs):
            where = kwargs.get("dir")
            tried.append(str(where))
            if str(where) == "/tmp":
                raise PermissionError(13, "Permission denied", "/tmp/degenerate-lab-x")
            return real_mkdtemp(*args, **kwargs)

        with tempfile.TemporaryDirectory() as d:
            orig = lab.ancestor_refused
            lab.ancestor_refused = lambda p: "owned by uid 1"
            tempfile.mkdtemp = mkdtemp
            try:
                got = lab.private_tmp(Path(d) / "out")
            finally:
                tempfile.mkdtemp = real_mkdtemp
                lab.ancestor_refused = orig
            self.assertEqual(tried[0], "/tmp")
            self.assertNotEqual(got.parent, Path("/tmp"))
            self.assertTrue(got.is_dir())
            self.assertEqual(got.stat().st_mode & 0o777, 0o700)
            self.assertTrue(got.name.startswith("degenerate-lab-"))
            got.rmdir()



class MemHogShare(unittest.TestCase):
    """2026-12-10: the `mem` load held 545 GB of a shared 1 TiB host. The hog presses on the job's own share only."""

    def test_a_vm_job_keeps_the_whole_machine(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(lab.own_memory_share(64 << 30, Path(tmp), cpus=8, pinned=8), 64 << 30)

    def test_a_pinned_job_on_a_shared_host_takes_its_cpu_share(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(lab.own_memory_share(800 << 30, Path(tmp), cpus=128, pinned=8), 50 << 30)


class WorkflowRust(unittest.TestCase):
    """The webview part builds webviews, whose postinstall compiles githubRefs.wasm.ts from cmux-tui crate
    cmux-github-refs (scripts/gen-github-refs-wasm.mjs). A runner without rustup skipped it under --best-effort
    and the bench's vite build then failed "Could not resolve './githubRefs.wasm'" (run 48693603497, jobs
    webview-x0.1-idle and webview-x0.1-cpu on two hosts with no rustup)."""

    def test_webview_part_sets_up_rust_with_the_wasm_target(self):
        workflow = (HERE.parents[2] / ".github" / "workflows" / "cmux-next-degenerate-lab.yml").read_text(encoding="utf-8")
        steps = workflow.split("\n      - ")
        rust = [s for s in steps if "uses: ./.github/actions/setup-cmux-tui-rust" in s]
        self.assertTrue(rust, "the lab sets up the pinned Rust toolchain")
        webview = [s for s in rust if "'webview'" in s.split("uses:", 1)[0]]
        self.assertTrue(webview, "a Rust setup step runs for the webview part")
        self.assertIn("wasm32-unknown-unknown", webview[0])


if __name__ == "__main__":
    unittest.main()
