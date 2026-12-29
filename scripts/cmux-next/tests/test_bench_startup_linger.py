#!/usr/bin/env python3
"""bench-startup.py's linger probe: after the app's quit it reports every process of the bundle with its exit time,
names the ones alive past LINGER_LIMIT_S, and ends none of them. It also watches the helpers under
`Contents/Resources/bin/` (acpmux, cmux-browser-host): an idle acpmux outlived every quit while the probe, which read
only `Contents/MacOS/`, reported none (PR #30090). Fake bundle processes (`sleep` copied into a bundle path, or run
with that path as its argv[0]), no app. Run: python3 -I scripts/cmux-next/tests/test_bench_startup_linger.py"""
import importlib.util
import io
import multiprocessing
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from contextlib import redirect_stdout

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("bench_startup", os.path.join(HERE, "..", "bench-startup.py"))
bench_startup = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bench_startup)

_SCENARIO_CONFIGS: dict = {}


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def copy_sleep(dest):
    """Copy `sleep` to DEST, a path inside a fake app bundle, as a binary that runs there. macOS's own sleep is an
    Apple platform binary whose launch constraint lets it run only from the system volume: a copy run from a bundle
    path is killed at exec (AMFI "Launch Constraint Violation"), and for a bundle's Contents/MacOS executable macOS
    then shows `"cmux DEV <tag>" is damaged and can't be opened` on the Mac's screen (a CI mini, 2026-11-16;
    manaflow-ai/cmuxterm-hq#12838). An ad hoc signature gives the copy its own code identity, outside the constraint."""
    shutil.copy(shutil.which("sleep"), dest)
    if sys.platform == "darwin":
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", dest], check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60)
    return dest


def _run_linger_scenario(name: str):
    cfg = _SCENARIO_CONFIGS[name]
    root, tag, app, helper, bin_dir = cfg["root"], cfg["tag"], cfg["app"], cfg["helper"], cfg["bin"]
    saved = (bench_startup.LINGER_LIMIT_S, bench_startup.LINGER_WAIT_S, bench_startup.app_binary)
    bench_startup.APPS[tag] = app
    procs = []

    def shown(p, argv0):
        # Right after its start a process has no command line yet, and the probe's first look then misses it.
        deadline = time.monotonic() + 10
        while p.pid not in bench_startup.pgrep(re.escape(argv0)):
            if p.poll() is not None or time.monotonic() >= deadline:
                raise AssertionError(f"pid {p.pid} never showed as {argv0!r} in pgrep -f")
            time.sleep(0.05)
        return p

    def start(seconds):
        p = subprocess.Popen([helper, str(seconds)])
        procs.append(p)
        return shown(p, helper)

    def start_helper(hname, seconds, *flags):
        argv0 = " ".join([os.path.join(bin_dir, hname), *flags])
        p = subprocess.Popen(["bash", "-c", 'exec -a "$0" sleep "$1"', argv0, str(seconds)])
        procs.append(p)
        return shown(p, argv0)

    def watch():
        out = io.StringIO()
        with redirect_stdout(out):
            report = bench_startup.watch_linger(tag, time.monotonic())
        return report, out.getvalue()

    try:
        if name == "short_lived_helper":
            p = start(3)
            report, text = watch()
            return name, {"pid": p.pid, "report": report, "text": text}
        if name == "alive_past_limit":
            bench_startup.LINGER_LIMIT_S, bench_startup.LINGER_WAIT_S = 0.3, 1.0
            p = start(30)
            report, text = watch()
            return name, {"pid": p.pid, "report": report, "text": text, "poll": p.poll()}
        if name == "bench_clock":
            fake = os.path.join(root, "fake-app.py")
            with open(fake, "w") as f:
                f.write("import os, sys, time\nfd = int(os.environ['CMUX_NEXT_LAUNCH_MARKS_FD'])\ntime.sleep(0.5)\n"
                        "os.write(fd, b'main_start 9999\\nfirst_terminal_frame 10100\\n')\ntime.sleep(5)\n")
            bench_startup.app_binary = lambda _tag: sys.executable
            launch = bench_startup.Launch.__new__(bench_startup.Launch)
            read_fd, write_fd = os.pipe()
            try:
                launch.spawned_at = time.monotonic()
                launch.process = subprocess.Popen([sys.executable, fake],
                                                  env={"CMUX_NEXT_LAUNCH_MARKS_FD": str(write_fd)},
                                                  pass_fds=(write_fd,))
                launch.popen_returned_at = time.monotonic()
                procs.append(launch.process)
                os.close(write_fd)
                write_fd = -1
                launch.read_fd, launch.buffer, launch.marks, launch.arrived = read_fd, b"", {}, {}
                launch.wait_for(["first_terminal_frame"], 10, any_of=True)
            finally:
                if write_fd >= 0:
                    os.close(write_fd)
                os.close(read_fd)
            return name, {"marks": launch.marks, "arrived": launch.arrived}
        if name == "idle_acpmux":
            bench_startup.LINGER_LIMIT_S, bench_startup.LINGER_WAIT_S = 0.3, 1.0
            p = start_helper("acpmux", 30, "daemon", "run", "--ready-fd", "3")
            report, text = watch()
            return name, {"pid": p.pid, "report": report, "text": text, "poll": p.poll()}
        if name == "short_lived_browser_host":
            p = start_helper("cmux-browser-host", 3, "serve", "--supervised")
            report, _ = watch()
            return name, {"pid": p.pid, "report": report}
        if name == "kept_cmux_tui":
            bench_startup.LINGER_LIMIT_S, bench_startup.LINGER_WAIT_S = 0.3, 5.0
            p = start_helper("cmux-tui", 30, "--headless", "--session", f"cmux-app-{tag}")
            started = time.monotonic()
            report, _ = watch()
            took = time.monotonic() - started
            return name, {"pid": p.pid, "report": report, "took": took, "poll": p.poll()}
        if name == "ssh_cloud_not_kept":
            bench_startup.LINGER_LIMIT_S, bench_startup.LINGER_WAIT_S = 0.3, 1.0
            p = start_helper("cmux-tui", 30, "remote", "connect", "host", "--headless", "--exit-with-parent")
            report, _ = watch()
            return name, {"pid": p.pid, "report": report}
        if name == "no_process":
            report, _ = watch()
            return name, {"report": report}
        raise AssertionError(f"unknown scenario: {name}")
    finally:
        for p in procs:
            if p.poll() is None:
                p.kill()  # this test's own child
            p.wait()
        bench_startup.APPS.pop(tag, None)
        bench_startup.LINGER_LIMIT_S, bench_startup.LINGER_WAIT_S, bench_startup.app_binary = saved


class Linger(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._base_root = tempfile.mkdtemp(prefix="linger-base-")
        cls.addClassCleanup(shutil.rmtree, cls._base_root, True)

        scenarios = (
            "short_lived_helper",
            "alive_past_limit",
            "bench_clock",
            "idle_acpmux",
            "short_lived_browser_host",
            "kept_cmux_tui",
            "ssh_cloud_not_kept",
            "no_process",
        )
        need_signed_sleep = {"short_lived_helper", "alive_past_limit"}
        configs = {}
        # Pre-create all bundle directories and sign the 2 sleep binaries on the main thread before forking.
        for name in scenarios:
            root = os.path.join(cls._base_root, name)
            tag = f"lingertest-{name}"
            app = os.path.join(root, f"cmux DEV {tag}.app")
            helper_dir = os.path.join(app, "Contents/Frameworks/cmux DEV Helper (Renderer).app/Contents/MacOS")
            os.makedirs(helper_dir)
            helper = os.path.join(helper_dir, "cmux DEV Helper (Renderer)")
            if name in need_signed_sleep:
                copy_sleep(helper)
            bin_dir = os.path.join(app, "Contents/Resources/bin")
            os.makedirs(bin_dir)
            configs[name] = {"root": root, "tag": tag, "app": app, "helper": helper, "bin": bin_dir}

        global _SCENARIO_CONFIGS
        prev_configs = _SCENARIO_CONFIGS
        _SCENARIO_CONFIGS = configs
        try:
            workers = min(_usable_cpus(), len(scenarios), 8)
            if (
                workers >= 2
                and threading.active_count() == 1
                and getattr(sys.modules.get(__name__), "_run_linger_scenario", None) is _run_linger_scenario
            ):
                try:
                    ctx = multiprocessing.get_context("fork")
                    pool = ctx.Pool(processes=workers)
                    try:
                        items = pool.map(_run_linger_scenario, scenarios)
                        pool.close()
                        pool.join()
                    except BaseException:
                        pool.terminate()
                        pool.join()
                        raise
                except (OSError, ValueError):
                    items = [_run_linger_scenario(name) for name in scenarios]
            else:
                items = [_run_linger_scenario(name) for name in scenarios]
        finally:
            _SCENARIO_CONFIGS = prev_configs
        cls._results = dict(items)

    def test_a_short_lived_helper_is_reported_with_its_exit_time(self):
        d = self._results["short_lived_helper"]
        pid, report, text = d["pid"], d["report"], d["text"]
        self.assertIn(pid, [r["pid"] for r in report["at_quit"]])
        self.assertLess(report["exit_s"][pid], bench_startup.LINGER_LIMIT_S)
        self.assertEqual(report["past_limit"], [])
        self.assertEqual(report["still"], [])
        self.assertIn("BENCH-LINGER ", text)

    def test_a_helper_alive_past_the_limit_is_named_and_left_running(self):
        d = self._results["alive_past_limit"]
        pid, report, text = d["pid"], d["report"], d["text"]
        self.assertEqual([r["pid"] for r in report["still"]], [pid])
        self.assertEqual(report["still_running_after_s"], 1.0)
        self.assertIn(f"LINGER: {pid}", text)
        self.assertIsNone(d["poll"], "the probe must never end a process itself")

    def test_the_bench_clock_times_each_mark_from_the_spawn(self):
        d = self._results["bench_clock"]
        self.assertEqual(d["marks"]["main_start"], 9999.0)  # the app's own value, kept
        self.assertGreaterEqual(d["arrived"]["main_start"], 450)  # the bench saw the 0.5 s itself
        self.assertLess(d["arrived"]["main_start"], 5000)

    def test_an_idle_acpmux_under_resources_bin_alive_past_the_limit_is_named(self):
        d = self._results["idle_acpmux"]
        pid, report, text = d["pid"], d["report"], d["text"]
        self.assertEqual([r["pid"] for r in report["still"]], [pid])
        self.assertIn(f"LINGER: {pid}", text)
        self.assertIsNone(d["poll"], "the probe must never end a process itself")

    def test_a_short_lived_browser_host_is_reported_with_its_exit_time(self):
        d = self._results["short_lived_browser_host"]
        pid, report = d["pid"], d["report"]
        self.assertIn(pid, [r["pid"] for r in report["at_quit"]])
        self.assertLess(report["exit_s"][pid], bench_startup.LINGER_LIMIT_S)
        self.assertEqual(report["still"], [])

    def test_the_kept_cmux_tui_daemon_is_listed_as_kept_and_not_waited_for(self):
        # plans/cmux-next/quit-persistence.md: a quit that keeps sessions keeps the cmux-tui daemon (its terminals).
        d = self._results["kept_cmux_tui"]
        pid, report = d["pid"], d["report"]
        self.assertEqual([r["pid"] for r in report["kept"]], [pid])
        self.assertEqual(report["still"], [])
        self.assertEqual(report["past_limit"], [])
        self.assertLess(d["took"], 4.0, "the probe waited for a documented survivor")
        self.assertIsNone(d["poll"])

    def test_an_ssh_or_cloud_link_is_not_kept(self):
        # `cmux-tui remote connect ... --headless --exit-with-parent` ends with the app: it is watched, not kept.
        d = self._results["ssh_cloud_not_kept"]
        pid, report = d["pid"], d["report"]
        self.assertEqual(report["kept"], [])
        self.assertEqual([r["pid"] for r in report["still"]], [pid])

    def test_the_survivor_rules(self):
        app = os.path.join(self._base_root, "cmux DEV lingertest.app/Contents/Resources/bin")
        row = lambda pid, ppid, words: {"pid": pid, "ppid": ppid, "command": f"{app}/{words}"}
        tui = row(10, 1, "cmux-tui --headless --session s")
        chief = row(20, 1, "optchat-chief host --daemon-socket x")
        chief_acpmux = row(21, 20, "acpmux daemon run")
        role = bench_startup.kept_role
        self.assertTrue(role(tui, None, None))
        self.assertTrue(role(row(11, 10, "cmux-agent-screen-detection"), tui, None))
        self.assertIsNone(role(row(12, 1, "cmux-agent-screen-detection"), None, None), "a plugin with no kept daemon")
        self.assertTrue(role(chief, None, None))
        self.assertIsNone(role(row(22, 1, "optchat-chief usage"), None, None), "a one-shot Chief command")
        self.assertTrue(role(chief_acpmux, chief, None))
        self.assertTrue(role(row(23, 21, "acpmux router"), chief_acpmux, chief))
        self.assertIsNone(role(row(30, 1, "acpmux daemon run --ready-fd 3"), None, None), "the app's own acpmux")
        self.assertIsNone(role(row(31, 10, "cmux-browser-host serve --supervised"), tui, None), "the browser host")

    def test_no_process_is_an_empty_report(self):
        report = self._results["no_process"]["report"]
        self.assertEqual((report["at_quit"], report["still"], report["past_limit"]), ([], [], []))


if __name__ == "__main__":
    unittest.main()
