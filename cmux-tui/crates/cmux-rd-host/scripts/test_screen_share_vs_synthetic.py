"""screen-share-vs.py --source synthetic: the host command and marker of a rig-less run.

    python3 -m unittest cmux-tui/crates/cmux-rd-host/scripts/test_screen_share_vs_synthetic.py
"""
import contextlib
import importlib.util
import io
import json
import os
import shlex
import types
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("screen_share_vs", os.path.join(HERE, "screen-share-vs.py"))
vs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(vs)


def orchestrator(**kw):
    args = dict(source="synthetic", synthetic_size=None, synthetic_scene=None, link_bind=None,
                host="h", viewer="v",
                via="ssh", root="/home/u/cmux rd", python="/usr/bin/python3", out=None)
    args.update(kw)
    return vs.Orchestrator(types.SimpleNamespace(**args))


class SyntheticSource(unittest.TestCase):
    def test_key_trials_serve_a_still_picture_with_the_timing_log(self):
        cmd = orchestrator(synthetic_size="1280x720", link_bind="10.0.0.2").synthetic_serve("key")
        timing = shlex.quote("/home/u/cmux rd/state/timing.jsonl")
        self.assertTrue(cmd.startswith(f": > {timing} && CMUX_RD_TIMING_LOG={timing} "), cmd)
        argv = shlex.split(cmd.split(f"CMUX_RD_TIMING_LOG={timing} ", 1)[1])
        self.assertEqual(argv[:6], ["/home/u/cmux rd/bin/cmux-rd", "serve", "--profile", "high",
                                    "--source", "synthetic-still"])
        self.assertIn("--synthetic-size", argv)
        self.assertEqual(argv[argv.index("--link-bind") + 1], "10.0.0.2:0")
        self.assertEqual(argv[-2:], ["2>", "/home/u/cmux rd/state/serve.err"])

    def test_fps_trials_move_and_tick_with_the_timing_log(self):
        cmd = orchestrator().synthetic_serve("fps")
        self.assertIn("CMUX_RD_TIMING_LOG=", cmd)
        self.assertIn("--source synthetic-tick", cmd)
        self.assertNotIn("--synthetic-size", cmd)
        self.assertNotIn("--synthetic-scene", cmd)

    def test_the_scene_reaches_the_host(self):
        argv = shlex.split(orchestrator(synthetic_scene="text").synthetic_serve("fps"))
        self.assertEqual(argv[argv.index("--synthetic-scene") + 1], "text")

    def test_host_frames_accounts_for_every_slot(self):
        # 60 fps cap (16.667 ms slots): frames every slot for 2 s, except one gap of three slots
        # (two missed), each 4 ms at the gate, 6 ms in the encoder, 2500 bytes.
        t, lines = 1_000_000, []
        for i in range(121):
            if i == 60:
                t += 2 * 16_667
            lines.append({"damage_us": t - 4_000, "release_us": t, "encoded_us": t + 6_000,
                          "sent_us": t + 6_100, "encoded_bytes": 2500, "idr": i == 0})
            t += 16_667
        lines.append({"inject_us": 5})  # not a frame
        got = vs.host_frames(lines, 60)
        self.assertEqual(got["frames"], 121)
        self.assertEqual(got["missed_slots"], 2)
        self.assertEqual(got["gaps_over_1_5_slots"], 1)
        self.assertEqual(got["idr"], 1)
        self.assertEqual(got["gate_wait_ms"]["p50"], 4.0)
        self.assertEqual(got["encode_ms"]["p50"], 6.0)
        self.assertEqual(got["frames_series"][0], 60)
        self.assertEqual(got["encoded_kbps_series"][0], 60 * 20)
        self.assertLess(abs(got["host_fps"] - 120 / (122 * 0.016667)), 0.2)

    def test_motion_link_keeps_the_target_every_second(self):
        series = [{"bytes": 125_000, "duration_ms": 1000, "host_stats": {"kbps": k, "loss_pct": 0}}
                  for k in (30000, 12000, 11881)]
        got = vs.motion_link(series)
        self.assertEqual(got["target_kbps_series"], [30000, 12000, 11881])
        self.assertEqual(got["mbit_per_s_series"], [1.0, 1.0, 1.0])

    def test_fine_rate_reads_each_100_ms_bucket(self):
        # 125 000 bytes in 100 ms is 10 Mbit/s; a late bucket divides by its own span.
        got = vs.fine_rate([[100, 125_000, 30000], [200, 250_000, 30000], [400, 250_000, None]])
        self.assertEqual(got, [[100, 10.0, 30000], [200, 20.0, 30000], [400, 10.0, None]])

    def test_link_bind_must_be_an_ipv4_literal(self):
        with self.assertRaises(ValueError):
            orchestrator(link_bind="1.2.3.4; rm -rf ~").synthetic_serve("key")

    def test_the_marker_is_at_the_origin_without_a_rig(self):
        o = orchestrator()

        def no_rig(*_a, **_k):
            raise AssertionError("a synthetic run never calls the rig")

        o.rig = no_rig
        self.assertEqual(o.marker([]), [0, 0])
        self.assertEqual(o.marker(["--tick", "--motion"]), [0, 0])

    def test_motion_quality_is_null_with_a_reason_and_no_marker_log_read(self):
        o = orchestrator()

        def no_host(*_a, **_k):
            raise AssertionError("a synthetic run reads no marker log")

        o.host.run = no_host
        self.assertIsNone(o.motion_geometry())
        self.assertIn("--source synthetic", o.quality_null)

    def test_the_presented_leg_is_skipped_without_the_rig(self):
        o = orchestrator(presented_pid=1, presented_window=2, presented_origin="0,0",
                         presented_at="300,16")
        calls = []

        def no_rig(req, timeout=30):
            calls.append(req["cmd"])
            raise ConnectionRefusedError("no rig.sock")

        o.rig = no_rig
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertIsNone(o.run_presented())
        self.assertEqual(calls, ["ping"])  # no app to start it in: no marker, no observe
        self.assertIn("no rig runs it", o.presented_source["null"])
        self.assertIn("--rig-launch", o.presented_source["null"])

    def test_the_presented_leg_starts_the_rig_in_the_sharing_app(self):
        o = orchestrator()
        # Set after construction: the constructor's --app-viewer check wants --tools' locate binary.
        o.a.app_viewer = o.a.app_host_app = "/Applications/cmux NIGHTLY.app"
        pings = []

        def rig(req, timeout=30):
            pings.append(req["cmd"])
            if len(pings) == 1:
                raise ConnectionRefusedError("no rig.sock yet")
            return {"ok": True, "pid": 7}

        host_cmds = []
        o.rig = rig
        o.host = types.SimpleNamespace(run=lambda cmd, timeout=120: host_cmds.append(cmd) or "")
        o.open_app_pane = lambda rec: (_ for _ in ()).throw(RuntimeError("stop after the rig"))
        o.close_app_pane = lambda rec: None
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertIsNone(o.run_presented())
        # The failed pane's evidence reads the host too (its hub row and log): the rig's start is first.
        self.assertTrue(host_cmds[0].startswith(
            shlex.quote("/Applications/cmux NIGHTLY.app/Contents/Resources/bin/cmux")
            + " workspace create --name rd-share-rig -- "), host_cmds[0])
        self.assertEqual(pings[:2], ["ping", "ping"])
        # Past the rig, the leg went on to open the pane (and its error is the leg's reason).
        self.assertIn("stop after the rig", o.presented_source["null"])

    def test_a_pane_with_no_picture_keeps_the_hub_row_and_both_macs_logs(self):
        # A pane that ends stream_failed with no hub_reason names neither end: the leg keeps the host
        # app's whole hub row and each Mac's Mac Screen log lines so the cause is in the report.
        o = orchestrator()
        o.a.app_viewer = "/Applications/viewer copy.app"
        o.a.app_host_app = "/Applications/host copy.app"
        o.a.timeout = 30
        o.app_release = True
        o.rig = lambda req, timeout=30: {"ok": True, "pid": 7}
        o.log = lambda rec: recs.append(rec)
        recs, calls = [], []

        def remote(side):
            def run(cmd, timeout=120, stdin=None):
                calls.append((side, cmd, timeout))
                if " app logs " in cmd:
                    return json.dumps({"lines": [f"{side} screen host failed: denied"], "count": 1}) + "\n"
                if "mac_screen.state" in cmd:
                    return json.dumps({"hub": {"sharing": True, "last_error": "capture denied"}}) + "\n"
                return json.dumps({"error": "method_not_found"}) + "\n"
            return types.SimpleNamespace(run=run)

        o.host, o.viewer = remote("host"), remote("viewer")
        o.open_app_pane = lambda rec: (_ for _ in ()).throw(RuntimeError("showed no frame"))
        o.close_app_pane = lambda rec: None
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertIsNone(o.run_presented())
        ev = recs[-1]["evidence"]
        self.assertEqual(ev["host_hub"]["last_error"], "capture denied")
        self.assertEqual(ev["viewer_log"]["lines"], ["viewer screen host failed: denied"])
        self.assertEqual(ev["host_log"]["lines"], ["host screen host failed: denied"])
        logs = {side: cmd for side, cmd, _ in calls if " app logs " in cmd}
        # Each Mac reads its own app's log: the host's copy is not the viewer's path.
        self.assertIn(shlex.quote("/Applications/host copy.app"), logs["host"])
        self.assertIn(shlex.quote("/Applications/viewer copy.app"), logs["viewer"])

    def test_a_trial_with_no_report_keeps_the_host_stderr(self):
        # 12-16 ultra pair: the viewer said only "bytes 0"; the host's reason was in serve.err.
        for synthetic in (True, False):
            o = orchestrator()
            o.synthetic = synthetic  # the rig's serve writes the same state/serve.err
            cmds = []
            o.host = types.SimpleNamespace(
                run=lambda cmd, timeout=120: cmds.append(cmd) or "encoder: session create failed -12902\n")
            viewer = types.SimpleNamespace(poll=lambda: 1, stderr=io.StringIO("no marker within 15 s (bytes 0)"))
            host = types.SimpleNamespace(poll=lambda: None, stderr=io.StringIO(""))
            got = o.no_report(viewer, host)
            self.assertEqual(got["error"], "no marker within 15 s (bytes 0)")
            self.assertEqual(got["host_error"], "running; stderr: encoder: session create failed -12902")
            self.assertIn(shlex.quote("/home/u/cmux rd/state/serve.err"), cmds[0])

    def test_the_log_lines_keep_the_newest_and_drop_the_header(self):
        text = "Timestamp               Ty Process[PID:TID]\n" + "".join(f"line {i}\n" for i in range(5))
        lines, n = vs.app_diag_lines(text, max_lines=2, line_chars=4)
        self.assertEqual((lines, n), (["line", "line"], 5))
        pred = vs.app_diag_predicate(("mac-screen", "device-hub"))
        self.assertEqual(pred, 'subsystem == "com.cmuxterm.app.next" AND category IN {"mac-screen", "device-hub"}')

    def test_a_synthetic_run_emits_the_budget_table_and_compares(self):
        row = {"up": 1.0, "inject": 0.5, "draw": None, "sck": None, "gate": None, "encode": 5.0,
               "send": 3.0, "first_packet": 1.0, "down": 4.0, "decode": 2.0, "total": 20.0}
        why = "--source synthetic streams no display (cmux leg only)"
        before = vs.build_budget({"rows": [row], "quality_null": "synthetic"}, {"skipped": why},
                                 label="before", source="synthetic")
        after = vs.build_budget({"rows": [dict(row, total=15.0)], "quality_null": "synthetic"},
                                {"skipped": why}, label="after", source="synthetic")
        self.assertEqual(after["source"], "synthetic")
        total = next(r for r in after["rows"] if r["row"] == "Total")
        self.assertEqual(total["cmux"]["p50"], 15.0)
        self.assertEqual(total["apple"], {"null": why})
        present = next(r for r in after["rows"] if r["row"] == "Present")
        self.assertIn("--source synthetic", present["cmux"]["null"])
        text = "\n".join(vs.format_budget(after))
        self.assertIn("(--source synthetic)", text)
        self.assertIn(why, text)
        cmp = "\n".join(vs.format_compare(before, after))
        self.assertIn("before (synthetic) -> after (synthetic)", cmp)
        self.assertIn("-5", cmp)


if __name__ == "__main__":
    unittest.main()
