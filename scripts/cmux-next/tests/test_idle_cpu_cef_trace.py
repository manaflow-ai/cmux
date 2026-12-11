#!/usr/bin/env python3
"""idle_cpu.py's Chromium trace of the app at idle (--cef-trace): Chromium's own startup trace, a ring buffer of capped
size kept in a folder removed after, read into tasks per second for each process and thread and the place that posted
them. It names what makes Chrome_IOThread ask the main thread for work about once a second (task 21, step 7289b85b).
Run: python3 -I scripts/cmux-next/tests/test_idle_cpu_cef_trace.py (not a CI job)."""
import ctypes, os, sys, unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
if sys.platform == "darwin":
    import idle_cpu  # noqa: E402
else:
    with mock.patch.object(ctypes, "CDLL", mock.MagicMock()):
        import idle_cpu  # noqa: E402

S = 1_000_000  # trace timestamps are microseconds


def task(ts_s, func, file="a/b.cc", tid=1, pid=10, style="src"):
    args = ({"src_func": func, "src_file": file} if style == "src"
            else {"task": {"posted_from": {"function_name": func, "file_name": file}}})
    return {"ph": "X", "name": "ThreadControllerImpl::RunTask", "ts": ts_s * S, "dur": 5, "pid": pid, "tid": tid,
            "args": args}


META = [{"ph": "M", "name": "process_name", "pid": 10, "args": {"name": "Browser"}},
        {"ph": "M", "name": "thread_name", "pid": 10, "tid": 1, "args": {"name": "CrBrowserMain"}},
        {"ph": "M", "name": "thread_name", "pid": 10, "tid": 2, "args": {"name": "Chrome_IOThread"}}]


class CefTraceSwitches(unittest.TestCase):
    def test_a_capped_ring_buffer_into_the_given_file(self):
        got = idle_cpu.cef_trace_switches("/tmp/t/cef-trace.json", 150).split(":")
        self.assertIn("trace-startup-file=/tmp/t/cef-trace.json", got)
        self.assertIn("trace-startup-duration=150", got)
        self.assertIn("trace-startup-record-mode=record-continuously", got)   # keeps the idle tail, not the startup
        self.assertIn(f"trace-buffer-size-in-kb={idle_cpu.CEF_TRACE_BUFFER_KB}", got)
        self.assertIn("trace-startup-format=json", got)
        self.assertTrue(any(s.startswith("trace-startup=") and "toplevel" in s for s in got))

    def test_joined_with_the_bench_switches(self):
        self.assertEqual(idle_cpu.join_switches("disable-component-update", "x=1"), "disable-component-update:x=1")
        self.assertEqual(idle_cpu.join_switches("none", "x=1"), "x=1")
        self.assertEqual(idle_cpu.join_switches("a", ""), "a")

    def test_a_path_with_a_colon_is_refused(self):
        with self.assertRaises(ValueError):
            idle_cpu.cef_trace_switches("/tmp/a:b/t.json", 150)

    def test_the_option_is_bounded(self):
        self.assertEqual(idle_cpu.parse_args(["--app", "/x.app", "--cef-trace", "150"]).cef_trace, 150)
        for bad in ("10", "601", "-1"):
            with self.assertRaises(SystemExit), mock.patch("sys.stderr"):
                idle_cpu.check_args(idle_cpu.parse_args(["--app", "/x.app", "--cef-trace", bad]))


class CefTraceTasks(unittest.TestCase):
    def test_tasks_per_second_after_the_startup_busiest_first(self):
        events = META + [task(0, "Startup")] * 50 + [task(t, "OnTimer", tid=1) for t in range(30, 130)] \
            + [task(t, "OnIpc", tid=2, style="task") for t in range(30, 130, 2)] + [task(130, "End")]
        got = idle_cpu.cef_trace_tasks({"traceEvents": events}, skip_s=30)
        self.assertEqual(got["seconds"], 100.0)
        rows = got["tasks"]
        self.assertEqual((rows[0]["process"], rows[0]["thread"], rows[0]["posted_from"], rows[0]["per_s"]),
                         ("Browser", "CrBrowserMain", "OnTimer (a/b.cc)", 1.0))
        self.assertEqual((rows[1]["thread"], rows[1]["posted_from"], rows[1]["per_s"]),
                         ("Chrome_IOThread", "OnIpc (a/b.cc)", 0.5))
        self.assertNotIn("Startup (a/b.cc)", [r["posted_from"] for r in rows], "startup tasks are skipped")

    def test_the_browser_process_tasks_have_their_own_rows(self):
        # The GPU process's display-link tasks (46/s under the trace) filled all 40 rows, so the browser's own delayed
        # tasks that wake the app's main thread (~0.8/s at idle) were never named. The browser process is the one with
        # a CrBrowserMain thread, whatever its process name (Chromium names it by pid).
        gpu = [{"ph": "M", "name": "process_name", "pid": 20, "args": {"name": "GPU Process"}},
               {"ph": "M", "name": "thread_name", "pid": 20, "tid": 5, "args": {"name": "CrGpuMain"}},
               {"ph": "M", "name": "thread_name", "pid": 10, "tid": 3, "args": {"name": "ThreadPoolForegroundWorker"}}]
        events = [e for e in META if e["name"] != "process_name"] + gpu + [task(0, "Startup")] \
            + [task(t / 10, "VSync", pid=20, tid=5) for t in range(300, 1300)] \
            + [task(t, "OnPoll", tid=1) for t in range(30, 130, 5)] \
            + [task(t, "OnSweep", tid=3) for t in range(30, 130, 10)] + [task(130, "End")]
        got = idle_cpu.cef_trace_tasks({"traceEvents": events}, skip_s=30, top=1)
        self.assertEqual([r["posted_from"] for r in got["tasks"]], ["VSync (a/b.cc)"])
        self.assertEqual([(r["thread"], r["posted_from"], r["per_s"]) for r in got["browser_tasks"]],
                         [("CrBrowserMain", "OnPoll (a/b.cc)", 0.2)],
                         "the browser's rows are cut at `top` on their own")
        got = idle_cpu.cef_trace_tasks({"traceEvents": events}, skip_s=30)
        self.assertEqual([(r["thread"], r["posted_from"], r["per_s"]) for r in got["browser_tasks"]][:2],
                         [("CrBrowserMain", "OnPoll (a/b.cc)", 0.2), ("ThreadPoolForegroundWorker", "OnSweep (a/b.cc)", 0.1)])
        self.assertNotIn("VSync (a/b.cc)", [r["posted_from"] for r in got["browser_tasks"]])

    def test_ipc_messages_on_the_browser_threads_by_name(self):
        # The main thread's wakes from Chrome_IOThread (task 21, ~0.9/s) are IPC messages the I/O thread forwards; the
        # mojom category names each one. RunTask rows say only "Accept (ipc_mojo_bootstrap.cc)".
        def ev(ts_s, name, tid, ph="X"):
            return {"ph": ph, "name": name, "ts": ts_s * S, "dur": 3, "pid": 10, "tid": tid, "args": {}}
        events = META + [task(0, "Startup")] \
            + [ev(t, "Receive blink.mojom.LocalFrameHost::UpdateState", 1) for t in range(30, 130)] \
            + [ev(t, "Send cef.mojom.RenderFrame::SendMessage", 2, ph="i") for t in range(30, 130, 4)] \
            + [ev(t, "ThreadControllerImpl::RunTask", 1) for t in range(30, 130)] \
            + [{"ph": "X", "name": "Other", "ts": 50 * S, "dur": 1, "pid": 11, "tid": 1, "args": {}}, task(130, "End")]
        rows = idle_cpu.cef_trace_tasks({"traceEvents": events}, skip_s=30)["events"]
        self.assertEqual([(r["thread"], r["name"], r["per_s"]) for r in rows],
                         [("CrBrowserMain", "Receive blink.mojom.LocalFrameHost::UpdateState", 1.0),
                          ("Chrome_IOThread", "Send cef.mojom.RenderFrame::SendMessage", 0.25)])

    def test_mojo_events_name_their_interface_and_requests_their_url(self):
        # 8571eee5 (cmux20-bench, 2026-11-25): the browser's I/O thread ran "SimpleWatcher::OnHandleReady" 10.6/s and
        # "Receive mojo message" 6.2/s at idle, and RunReadCallback (stream_reader_url_loader.cc) 2.7/s, but no row
        # said which interface or which URL. Their typed arguments do: the summary keeps them per event.
        def ev(ts_s, name, tid, args, pid=10):
            return {"ph": "X", "name": name, "ts": ts_s * S, "dur": 3, "pid": pid, "tid": tid, "args": args}
        watch = {"chrome_mojo_event_info": {"watcher_notify_interface_tag": "network.mojom.URLLoaderClient"}}
        other = {"chrome_mojo_event_info": {"watcher_notify_interface_tag": "blink.mojom.WidgetHost"}}
        events = META + [{"ph": "M", "name": "process_name", "pid": 11, "args": {"name": "Renderer"}},
                         {"ph": "M", "name": "thread_name", "pid": 11, "tid": 5, "args": {"name": "CrRendererMain"}}] \
            + [task(0, "Startup")] \
            + [ev(t, "SimpleWatcher::OnHandleReady", 2, watch) for t in range(30, 130)] \
            + [ev(t, "SimpleWatcher::OnHandleReady", 2, other) for t in range(30, 130, 4)] \
            + [ev(t, "ResourceSendRequest", 5, {"data": {"url": "cmux-page://cmux.agent/api/poll?x=1"}}, pid=11)
               for t in range(30, 130, 2)] \
            + [task(130, "End")]
        got = idle_cpu.cef_trace_tasks({"traceEvents": events}, skip_s=30)
        row = got["events"][0]
        self.assertEqual((row["name"], row["per_s"]), ("SimpleWatcher::OnHandleReady", 1.25))
        self.assertEqual(row["args"][0], {"arg": "chrome_mojo_event_info.watcher_notify_interface_tag=network.mojom.URLLoaderClient",
                                          "per_s": 1.0})
        self.assertEqual(row["args"][1]["arg"], "chrome_mojo_event_info.watcher_notify_interface_tag=blink.mojom.WidgetHost")
        self.assertEqual(got["urls"], [{"process": "Renderer", "url": "cmux-page://cmux.agent/api/poll", "count": 50,
                                        "per_s": 0.5}])

    def test_the_trace_records_url_loading(self):
        cats = idle_cpu.CEF_TRACE_CATEGORIES.split(",")
        for want in ("ipc", "mojom", "loading", "blink.resource"):
            self.assertIn(want, cats)

    def test_only_the_measured_windows_count(self):
        # 557acd48 (cmux20-bench, 2026-11-25): a 150 s trace from the launch covered only the settle before the
        # windows (the bench idles --minutes first), where the hidden agent pages still loaded their chunks. Events
        # count only between the windows' start and end (monotonic seconds, the clock Chromium stamps with).
        events = META + [task(t, "Settle") for t in range(0, 200)] + [task(t, "Idle") for t in range(200, 260, 2)] + [task(300, "After")]
        got = idle_cpu.cef_trace_tasks({"traceEvents": events}, skip_s=30, window=(200.0, 260.0))
        self.assertEqual([(r["posted_from"], r["per_s"]) for r in got["tasks"]], [("Idle (a/b.cc)", 0.5)])
        self.assertEqual((got["seconds"], got["window"]), (60.0, "measured"))
        # A window the trace does not reach (another clock): the old skip, said so.
        got = idle_cpu.cef_trace_tasks({"traceEvents": events}, skip_s=30, window=(9000.0, 9060.0))
        self.assertEqual(got["window"], "unmatched")
        self.assertIn("Settle (a/b.cc)", [r["posted_from"] for r in got["tasks"]])

    def test_the_trace_lasts_through_the_windows(self):
        self.assertEqual(idle_cpu.cef_trace_seconds(minutes=3, windows=3, window=60), 390)
        self.assertEqual(idle_cpu.cef_trace_seconds(minutes=10, windows=3, window=60), 600)

    def test_a_bare_event_list_and_no_tasks(self):
        self.assertEqual(idle_cpu.cef_trace_tasks(META, skip_s=30)["tasks"], [])

    def test_a_file_is_read_and_removed(self):
        import json, tempfile
        folder = tempfile.mkdtemp(prefix="cef-trace-test-")
        path = os.path.join(folder, "cef-trace.json")
        with open(path, "w") as handle:
            json.dump({"traceEvents": META + [task(t, "OnTimer") for t in range(0, 61)]}, handle)
        got = idle_cpu.read_cef_trace(folder, skip_s=0)
        self.assertEqual(got["tasks"][0]["per_s"], 1.02)
        self.assertFalse(os.path.exists(folder), "the folder is removed")

    def test_a_missing_file_is_an_error_not_a_raise(self):
        import tempfile
        folder = tempfile.mkdtemp(prefix="cef-trace-test-")
        self.assertIn("error", idle_cpu.read_cef_trace(folder, skip_s=0))
        self.assertFalse(os.path.exists(folder))


class CefTraceRenderers(unittest.TestCase):
    """A renderer that animates at idle (a GPU-process burst of about 100 wakes a second in 4 of 12 cmux20-bench runs,
    2026-12-05) is named by its pid, its page (Chromium's process label) and the URLs the whole trace saw for it: the
    shared "Renderer" rows merge every renderer and the idle window holds no navigation."""

    def test_each_renderer_with_its_label_urls_and_task_rate_busiest_first(self):
        meta = META + [{"ph": "M", "name": "process_name", "pid": 20, "args": {"name": "Renderer"}},
                       {"ph": "M", "name": "process_labels", "pid": 20, "args": {"labels": "cmux home"}},
                       {"ph": "M", "name": "thread_name", "pid": 20, "tid": 5, "args": {"name": "Compositor"}},
                       {"ph": "M", "name": "process_name", "pid": 21, "args": {"name": "Renderer"}},
                       {"ph": "M", "name": "thread_name", "pid": 21, "tid": 6, "args": {"name": "CrRendererMain"}}]
        # Startup: each renderer's page loads (before the measured window).
        loads = [{"ph": "X", "name": "ResourceLoad", "ts": 1 * S, "pid": 20, "tid": 5, "args": {"url": "https://a.test/x?q=1"}},
                 {"ph": "X", "name": "ResourceLoad", "ts": 1 * S, "pid": 21, "tid": 6, "args": {"url": "https://b.test/"}}]
        busy = [task(40 + i * 0.1, "TaskSetFinished", "cc/tiles/tile_manager.cc", tid=5, pid=20) for i in range(40)]
        calm = [task(41, "DOMTimer", "dom_timer.cc", tid=6, pid=21), task(50, "Idle", tid=1, pid=10)]
        got = idle_cpu.cef_trace_tasks(meta + loads + busy + calm, window=(40, 50))
        renderers = got["renderers"]
        self.assertEqual([r["pid"] for r in renderers], [20, 21])
        self.assertEqual(renderers[0]["labels"], ["cmux home"])
        self.assertEqual(renderers[0]["urls"], ["https://a.test/x"])
        self.assertEqual(renderers[1]["urls"], ["https://b.test/"])
        self.assertEqual(renderers[0]["per_s"], 4.0)
        self.assertEqual(renderers[0]["top"][0]["posted_from"], "TaskSetFinished (cc/tiles/tile_manager.cc)")
        self.assertEqual(renderers[0]["top"][0]["thread"], "Compositor")


if __name__ == "__main__":
    unittest.main()
