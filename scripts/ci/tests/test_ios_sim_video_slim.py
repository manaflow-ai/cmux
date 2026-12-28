#!/usr/bin/env python3
"""Hermetic tests for cmux-next-ios-sim.sh UI video post-processing and slim packaging."""

from __future__ import annotations

import json
import os
from pathlib import Path
import stat
import subprocess
import tempfile
import time
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "scripts/ci/cmux-next-ios-sim.sh"


def _write_exec(path: Path, body: str) -> None:
    path.write_text(body, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def _extract_video_and_pack_blocks(script_text: str) -> tuple[str, str]:
    v_start = script_text.index('  if [[ -n "$recorder" ]]; then')
    v_end = script_text.index('  if [[ $ui_profile -eq 1 ]]; then', v_start)
    p_start = script_text.index(
        '  if [[ $kit_only_run -eq 0 ]]; then\n    if [[ "${app_log_captured:-0}" -eq 0 ]]; then'
    )
    p_end = script_text.index('\nfi\nif [[ -z "${CMUX_IOS_CLOUD_PROOF_FILE:-}"', p_start)
    return script_text[v_start:v_end], script_text[p_start:p_end]


class IosSimVideoSlimTests(unittest.TestCase):
    def _run_harness(
        self,
        *,
        ui_slim: int,
        ffmpeg_mode: str = "ok",
        shifts_mode: str = "ok",
        extra_env: dict[str, str] | None = None,
    ) -> tuple[subprocess.CompletedProcess[str], list[dict], Path]:
        script_text = SCRIPT.read_text(encoding="utf-8")
        video_block, pack_block = _extract_video_and_pack_blocks(script_text)

        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        root = Path(td.name)
        bin_dir = root / "bin"
        work = root / "work"
        out = root / "out"
        app = root / "CmuxMobileApp.app"
        shifts_dir = root / "scripts/cmux-next"
        for d in (bin_dir, work, out, app, shifts_dir):
            d.mkdir(parents=True)
        (app / "Info.plist").write_text("plist", encoding="utf-8")
        (out / "ui-video.mp4").write_bytes(b"fake-60fps-video" * 128)
        (out / "screens").mkdir()
        (out / "screens/launch.png").write_bytes(b"\x89PNG\r\n\x1a\nfake")
        calls_file = root / "calls.jsonl"

        _write_exec(
            bin_dir / "ffmpeg",
            f"""#!/usr/bin/env python3
import json, os, pathlib, sys, time
with open({str(calls_file)!r}, "a", encoding="utf-8") as f:
    f.write(json.dumps({{"tool": "ffmpeg", "args": sys.argv[1:]}}) + "\\n")
mode = os.environ.get("FAKE_FFMPEG_MODE", "ok")
out_path = pathlib.Path(sys.argv[-1])
if mode == "sleep":
    out_path.write_bytes(b"partial")
    time.sleep(30)
if mode == "fail":
    sys.stderr.write("Error submitting a packet to the muxer: Not yet implemented in FFmpeg\\n")
    sys.exit(1)
out_path.write_bytes(b"small-mp4-data")
""",
        )

        _write_exec(
            bin_dir / "ditto",
            f"""#!/usr/bin/env python3
import json, pathlib, sys, zipfile
with open({str(calls_file)!r}, "a", encoding="utf-8") as f:
    f.write(json.dumps({{"tool": "ditto", "args": sys.argv[1:]}}) + "\\n")
src, dst = pathlib.Path(sys.argv[-2]), pathlib.Path(sys.argv[-1])
with zipfile.ZipFile(dst, "w") as z:
    for item in src.rglob("*"):
        if item.is_file():
            z.write(item, item.relative_to(src.parent))
""",
        )

        (shifts_dir / "recording-shifts-report.py").write_text(
            f"""import json, os, sys, time
with open({str(calls_file)!r}, "a", encoding="utf-8") as f:
    f.write(json.dumps({{"tool": "shifts", "args": sys.argv[1:]}}) + "\\n")
mode = os.environ.get("FAKE_SHIFTS_MODE", "ok")
if mode == "sleep":
    time.sleep(30)
print("| `" + sys.argv[1] + "` | 10 | 0 | 0 | 0 | 0 | 0 | - | 0.1s |")
""",
            encoding="utf-8",
        )

        harness = (
            "set -euo pipefail\n"
            f'cd "{root}"\n'
            f'work="{work}"; out="{out}"; summary="$out/SUMMARY.md"; : >"$summary"\n'
            f'app="{app}"; configuration="Debug"; mode="test"\n'
            f'ui_slim={ui_slim}; kit_only_run=0; app_log_captured=1; app_zip_pid=""; ui_products_job=""\n'
            'note() { printf "%s\\n" "$*" >>"$summary"; }\n'
            'true &\n'
            'recorder=$!\n'
            "set +e\n"
            + video_block
            + "\nset -e\n"
            + pack_block
            + "\n"
        )
        harness_path = root / "harness.sh"
        harness_path.write_text(harness, encoding="utf-8")

        env = os.environ.copy()
        env["PATH"] = f"{bin_dir}:{env.get('PATH', '')}"
        env["CMUX_CI_CPU_BUDGET"] = "4"
        env["FAKE_FFMPEG_MODE"] = ffmpeg_mode
        env["FAKE_SHIFTS_MODE"] = shifts_mode
        if extra_env:
            env.update(extra_env)

        proc = subprocess.run(
            ["bash", str(harness_path)],
            capture_output=True,
            text=True,
            env=env,
            timeout=30,
        )
        calls = (
            [json.loads(line) for line in calls_file.read_text(encoding="utf-8").splitlines() if line.strip()]
            if calls_file.exists()
            else []
        )
        return proc, calls, out

    def test_slim_skips_shifts_and_app_zip_and_downsamples_to_15fps(self) -> None:
        proc, calls, out = self._run_harness(ui_slim=1)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)

        ffmpeg_calls = [c["args"] for c in calls if c["tool"] == "ffmpeg"]
        self.assertEqual(len(ffmpeg_calls), 1)
        self.assertIn("fps=15,scale=540:-2", ffmpeg_calls[0])
        self.assertIn("veryfast", ffmpeg_calls[0])

        self.assertEqual([c for c in calls if c["tool"] == "shifts"], [])
        self.assertEqual([c for c in calls if c["tool"] == "ditto"], [])

        summary = (out / "SUMMARY.md").read_text(encoding="utf-8")
        self.assertIn("UI test video, small copy: ui-video-small.mp4", summary)
        self.assertIn("UI test video, layout shifts: skipped (slim;", summary)

        with zipfile.ZipFile(out / "evidence.zip") as zf:
            names = set(zf.namelist())
        self.assertIn("ui-video-small.mp4", names)
        self.assertIn("slim.txt", names)
        self.assertIn("screens/launch.png", names)
        self.assertNotIn("ui-video.mp4", names)
        self.assertNotIn("CmuxMobileApp-Debug-simulator.app.zip", names)

    def test_slim_omits_raw_video_even_when_ffmpeg_fails(self) -> None:
        proc, calls, out = self._run_harness(ui_slim=1, ffmpeg_mode="fail")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertFalse((out / "ui-video-small.mp4").exists())
        self.assertEqual([c for c in calls if c["tool"] == "shifts"], [])
        self.assertEqual([c for c in calls if c["tool"] == "ditto"], [])
        self.assertIn(
            "UI test video, small copy: ffmpeg failed, none",
            (out / "SUMMARY.md").read_text(encoding="utf-8"),
        )

        with zipfile.ZipFile(out / "evidence.zip") as zf:
            names = set(zf.namelist())
        self.assertNotIn("ui-video.mp4", names)
        self.assertIn("slim.txt", names)
        self.assertIn("ui-video.mp4", (out / "slim.txt").read_text(encoding="utf-8"))

    def test_non_slim_and_slim_opt_in_run_shifts_and_non_slim_keeps_app_zip(self) -> None:
        proc, calls, out = self._run_harness(ui_slim=0)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(len([c for c in calls if c["tool"] == "shifts"]), 1)
        self.assertEqual(len([c for c in calls if c["tool"] == "ditto"]), 1)
        with zipfile.ZipFile(out / "evidence.zip") as zf:
            names = set(zf.namelist())
        self.assertIn("ui-video.mp4", names)
        self.assertIn("ui-video-small.mp4", names)
        self.assertIn("ui-video-shifts.md", names)
        self.assertIn("CmuxMobileApp-Debug-simulator.app.zip", names)

        proc2, calls2, out2 = self._run_harness(ui_slim=1, extra_env={"CMUX_IOS_SIM_SHIFTS": "1"})
        self.assertEqual(proc2.returncode, 0, proc2.stdout + proc2.stderr)
        self.assertEqual(len([c for c in calls2 if c["tool"] == "shifts"]), 1)
        self.assertIn(
            "UI test video, layout shifts (ui-video-shifts.md):",
            (out2 / "SUMMARY.md").read_text(encoding="utf-8"),
        )

    def test_ffmpeg_and_shifts_timeouts_are_bounded(self) -> None:
        t0 = time.monotonic()
        proc, _, out = self._run_harness(
            ui_slim=0,
            ffmpeg_mode="sleep",
            shifts_mode="sleep",
            extra_env={
                "CMUX_IOS_SIM_FFMPEG_TIMEOUT_S": "1",
                "CMUX_IOS_SIM_SHIFTS_TIMEOUT_S": "1",
            },
        )
        elapsed = time.monotonic() - t0
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertLess(elapsed, 12.0, f"expected bounded timeouts, took {elapsed:.1f}s")
        self.assertFalse((out / "ui-video-small.mp4").exists())
        summary = (out / "SUMMARY.md").read_text(encoding="utf-8")
        self.assertIn("UI test video, small copy: ffmpeg timed out after 1 s, none", summary)
        self.assertIn("UI test video, layout shifts: timed out after 1 s", summary)


if __name__ == "__main__":
    unittest.main()
