#!/usr/bin/env python3
"""Unit tests for first-party cmux computer-use UI-proof capture backend."""
from __future__ import annotations

import json
import os
import stat
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPTS_DIR = Path(__file__).resolve().parents[1]
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import cmux_cu_capture as cu  # noqa: E402


def _make_fake_cli(tmpdir: Path, log_path: Path, *, enabled: bool = True) -> Path:
    cli = tmpdir / "cmux"
    cli.write_text(
        f"""#!/usr/bin/env python3
import json, os, sys
from pathlib import Path

raw_args = sys.argv[1:]
with open({str(log_path)!r}, "a", encoding="utf-8") as f:
    f.write(json.dumps(raw_args) + "\\n")
want_json = "--json" in raw_args
args = [a for a in raw_args if a != "--json"]

if args[:2] == ["computer-use", "status"]:
    print(json.dumps({{"enabled": {enabled!r}, "mode": "full" if {enabled!r} else "off"}}) if want_json else "status ok")
    sys.exit(0 if {enabled!r} else 1)

if args[:2] == ["computer-use", "screenshot"]:
    out = args[args.index("--out") + 1]
    Path(out).write_bytes(b"\\x89PNG\\r\\n\\x1a\\nFAKEPNG")
    print(json.dumps({{"ok": True, "path": out}}) if want_json else f"saved {{out}}")
    sys.exit(0)

if args[:3] == ["computer-use", "record", "start"]:
    print(json.dumps({{"ok": True, "recording_id": "rec-1"}}) if want_json else "recording started: rec-1")
    sys.exit(0)

if args[:3] == ["computer-use", "record", "stop"]:
    out = args[args.index("--out") + 1]
    Path(out).write_bytes(b"\\x00\\x00\\x00\\x18ftypmp42FAKEVIDEO")
    print(json.dumps({{"ok": True, "path": out}}) if want_json else f"saved {{out}}")
    sys.exit(0)

if args[:2] == ["computer-use", "call"]:
    tool = args[2]
    raw = args[args.index("--args") + 1] if "--args" in args else "{{}}"
    print(json.dumps({{"ok": True, "tool": tool, "args": json.loads(raw)}}) if want_json else f"ok {{tool}}")
    sys.exit(0)

if args[:2] == ["computer-use", "alerts"]:
    if len(args) > 2 and args[2] == "dismiss":
        print(json.dumps({{"ok": True, "dismissed": args[3]}}) if want_json else "dismissed")
    else:
        print(json.dumps({{"alerts": [{{"id": "a1", "title": "Update", "buttons": ["Later"]}}]}}) if want_json else "1 alert")
    sys.exit(0)

sys.exit(2)
""",
        encoding="utf-8",
    )
    cli.chmod(cli.stat().st_mode | stat.S_IXUSR)
    return cli


class TestCmuxCuCapture(unittest.TestCase):
    def test_is_available_and_window_screenshot(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            log = root / "calls.jsonl"
            cli = _make_fake_cli(root, log, enabled=True)
            self.assertTrue(cu.is_available(str(cli)))

            out = root / "shot.png"
            with mock.patch.dict(os.environ, {"CMUX_CAPTURE_ATTENDED": "1"}):
                cu.screenshot_window(str(cli), 4242, out)
            self.assertTrue(out.is_file())
            self.assertTrue(out.read_bytes().startswith(b"\x89PNG"))

            calls = [json.loads(line) for line in log.read_text().splitlines()]
            self.assertIn(["--json", "computer-use", "screenshot", "--window", "4242", "--out", str(out)], calls)

    def test_recorder_uses_display_id_and_writes_mp4(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            log = root / "calls.jsonl"
            cli = _make_fake_cli(root, log, enabled=True)
            rec = cu.CmuxCuRecorder(str(cli), display_id="display-2", max_seconds=45)
            with mock.patch.dict(os.environ, {"CMUX_CAPTURE_ATTENDED": "1"}):
                rid = rec.start(root, "suite_clip")
            self.assertEqual(rid, "rec-1")
            mp4 = rec.stop()
            self.assertTrue(mp4.is_file())
            self.assertIn(b"ftypmp42", mp4.read_bytes())

            calls = [json.loads(line) for line in log.read_text().splitlines()]
            self.assertEqual(
                calls[0],
                ["--json", "computer-use", "record", "start", "--max-seconds", "45", "--display", "display-2"],
            )
            self.assertEqual(calls[1][:4], ["--json", "computer-use", "record", "stop"])

    def test_window_call_sets_delivery_for_background_and_foreground(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            log = root / "calls.jsonl"
            cli = _make_fake_cli(root, log, enabled=True)
            res_bg = cu.window_call(str(cli), 99, "click", {"x": 120, "y": 80})
            self.assertTrue(res_bg["ok"])
            self.assertEqual(res_bg["tool"], "click")
            self.assertEqual(res_bg["args"]["window_id"], "99")
            self.assertEqual(res_bg["args"]["delivery"], "background")
            self.assertNotIn("mode", res_bg["args"])

            res_fg = cu.window_call(str(cli), 99, "click", {"x": 120, "y": 80}, mode="foreground")
            self.assertEqual(res_fg["args"]["delivery"], "foreground")

    def test_alerts_list_and_dismiss(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            log = root / "calls.jsonl"
            cli = _make_fake_cli(root, log, enabled=True)
            alerts = cu.list_alerts(str(cli))
            self.assertEqual(len(alerts), 1)
            self.assertEqual(alerts[0]["id"], "a1")
            res = cu.dismiss_alert(str(cli), "a1", "Later")
            self.assertEqual(res["dismissed"], "a1")

    def test_hot_verify_shooter_falls_back_to_cmux_computer_use(self) -> None:
        import importlib.util
        spec = importlib.util.spec_from_file_location("hot_verify_mod", SCRIPTS_DIR / "hot-verify.py")
        assert spec and spec.loader
        hv = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(hv)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            log = root / "calls.jsonl"
            cli = _make_fake_cli(root, log, enabled=True)
            out = root / "window.png"
            shooter = hv.Shooter()
            failed = mock.Mock(returncode=1, stdout="", stderr="could not create image from window")
            real_run = hv.subprocess.run

            def fake_run(cmd, *args, **kwargs):
                if cmd and cmd[0] == "screencapture":
                    return failed
                return real_run(cmd, *args, **kwargs)

            with (
                mock.patch.dict(os.environ, {"CMUX_CU_CLI": str(cli), "CMUX_CAPTURE_ATTENDED": "1"}),
                mock.patch.object(hv, "window_id", return_value=777),
                mock.patch.object(hv.subprocess, "run", side_effect=fake_run),
            ):
                method = shooter(12345, out)
            self.assertEqual(method, "cmux-computer-use")
            self.assertTrue(out.is_file())
            self.assertTrue(out.read_bytes().startswith(b"\x89PNG"))

    def test_unattended_capture_refused_without_mdm_bypass(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            log = root / "calls.jsonl"
            cli = _make_fake_cli(root, log, enabled=True)
            with mock.patch.dict(os.environ, {"CMUX_CI_JOB_ID": "job-123"}, clear=True):
                with self.assertRaises(cu.CmuxCuError) as ctx:
                    cu.screenshot_window(str(cli), 4242, root / "shot.png")
            self.assertIn("forceBypassScreenCaptureAlert", str(ctx.exception))
            self.assertFalse(log.exists())


if __name__ == "__main__":
    unittest.main()
