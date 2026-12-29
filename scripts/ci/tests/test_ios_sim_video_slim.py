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
from unittest import mock
import zipfile

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "scripts/ci/cmux-next-ios-sim.sh"


def _write_exec(path: Path, body: str) -> None:
    path.write_text(body, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def _extract_helpers_and_blocks(script_text: str) -> tuple[str, str, str, str]:
    h_start = script_text.index("pack_evidence_zip() {")
    h_end = script_text.index("\ncleanup() {", h_start)
    v_start = script_text.index('  if [[ -n "$recorder" ]]; then')
    v_end = script_text.index('  if [[ $ui_profile -eq 1 ]]; then', v_start)
    p_start = script_text.index(
        '  if [[ $kit_only_run -eq 0 ]]; then\n    if [[ "${app_log_captured:-0}" -eq 0 ]]; then'
    )
    p_end = script_text.index('\nfi\nif [[ -z "${CMUX_IOS_CLOUD_PROOF_FILE:-}"', p_start)
    c_start = script_text.index('  if [[ -n "${out:-}" && -d "${out:-}" && -n "${work:-}" ]]; then')
    c_end = script_text.index('\n  # A full disk is the host', c_start)
    return (
        script_text[h_start:h_end],
        script_text[v_start:v_end],
        script_text[p_start:p_end],
        script_text[c_start:c_end],
    )


_EXTRACTED_BLOCKS: tuple[str, str, str, str] | None = None
_GIT_ENV_ON = False
_GIT_ENV = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})


def _get_blocks() -> tuple[str, str, str, str]:
    global _EXTRACTED_BLOCKS
    if _EXTRACTED_BLOCKS is None:
        _EXTRACTED_BLOCKS = _extract_helpers_and_blocks(SCRIPT.read_text(encoding="utf-8"))
    return _EXTRACTED_BLOCKS


def setUpModule() -> None:
    global _GIT_ENV_ON
    if _GIT_ENV_ON:
        return
    _GIT_ENV_ON = True
    _GIT_ENV.start()
    _get_blocks()


def tearDownModule() -> None:
    global _GIT_ENV_ON
    if not _GIT_ENV_ON:
        return
    _GIT_ENV_ON = False
    _GIT_ENV.stop()


class IosSimVideoSlimTests(unittest.TestCase):
    def _run_harness(
        self,
        *,
        ui_slim: int,
        ffmpeg_mode: str = "ok",
        shifts_mode: str = "ok",
        extra_env: dict[str, str] | None = None,
        simulate_cleanup_exit: int | None = None,
        extra_out_files: dict[str, bytes] | None = None,
    ) -> tuple[subprocess.CompletedProcess[str], list[dict], Path]:
        helper_block, video_block, pack_block, cleanup_pack_block = _get_blocks()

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
        for rel, data in (extra_out_files or {}).items():
            target = out / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(data)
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
if mode == "vt_fail" and "h264_videotoolbox" in sys.argv[1:]:
    sys.stderr.write("Error while opening encoder h264_videotoolbox\\n")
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
            f"""import json, os, pathlib, sys, time
video = pathlib.Path(sys.argv[1])
with open({str(calls_file)!r}, "a", encoding="utf-8") as f:
    f.write(json.dumps({{"tool": "shifts", "args": sys.argv[1:], "exists": video.is_file()}}) + "\\n")
mode = os.environ.get("FAKE_SHIFTS_MODE", "ok")
if mode == "sleep":
    time.sleep(30)
print("| `" + sys.argv[1] + "` | 10 | 0 | 0 | 0 | 0 | 0 | - | 0.1s |")
""",
            encoding="utf-8",
        )

        cleanup_tail = ""
        if simulate_cleanup_exit is not None:
            cleanup_tail = (
                f"\nresult={simulate_cleanup_exit}\n"
                "cleanup_pack() {\n"
                + cleanup_pack_block
                + "\n}\n"
                "cleanup_pack\n"
            )

        harness = (
            "set -euo pipefail\n"
            f'cd "{root}"\n'
            f'work="{work}"; out="{out}"; summary="$out/SUMMARY.md"; : >"$summary"\n'
            f'app="{app}"; configuration="Debug"; mode="test"\n'
            f'ui_slim={ui_slim}; kit_only_run=0; app_log_captured=1; app_zip_pid=""; ui_products_job=""\n'
            'ui_video_dropped_kb=""\n'
            'note() { printf "%s\\n" "$*" >>"$summary"; }\n'
            + helper_block
            + "\n"
            'true &\n'
            'recorder=$!\n'
            "set +e\n"
            + video_block
            + "\nset -e\n"
            + pack_block
            + cleanup_tail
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

    def test_slim_uses_videotoolbox_fast_flags_and_drops_raw_video(self) -> None:
        proc, calls, out = self._run_harness(
            ui_slim=1,
            extra_env={"CMUX_IOS_SIM_VIDEO_ENCODER": "h264_videotoolbox"},
        )
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)

        ffmpeg_calls = [c["args"] for c in calls if c["tool"] == "ffmpeg"]
        self.assertEqual(len(ffmpeg_calls), 1)
        args = ffmpeg_calls[0]
        self.assertIn("-skip_loop_filter", args)
        self.assertIn("-skip_frame", args)
        self.assertIn("noref", args)
        self.assertEqual(args[args.index("-filter_threads") + 1], "4")
        self.assertIn("fps=15,scale=540:-2:flags=fast_bilinear", args)
        self.assertEqual(args[args.index("-c:v") + 1], "h264_videotoolbox")
        self.assertEqual(args[args.index("-q:v") + 1], "35")
        self.assertEqual(args[args.index("-g") + 1], "150")

        self.assertEqual([c for c in calls if c["tool"] == "shifts"], [])
        self.assertEqual([c for c in calls if c["tool"] == "ditto"], [])

        summary = (out / "SUMMARY.md").read_text(encoding="utf-8")
        self.assertIn("UI test video, small copy: ui-video-small.mp4", summary)
        self.assertIn("h264_videotoolbox", summary)
        self.assertIn("UI test video, raw copy: dropped ui-video.mp4", summary)
        self.assertIn("UI test video, layout shifts: skipped (slim;", summary)
        self.assertFalse((out / "ui-video.mp4").exists())

        with zipfile.ZipFile(out / "evidence.zip") as zf:
            names = set(zf.namelist())
        self.assertIn("ui-video-small.mp4", names)
        self.assertIn("slim.txt", names)
        self.assertIn("screens/launch.png", names)
        self.assertNotIn("ui-video.mp4", names)
        self.assertNotIn("CmuxMobileApp-Debug-simulator.app.zip", names)
        self.assertIn("ui-video.mp4", (out / "slim.txt").read_text(encoding="utf-8"))

    def test_videotoolbox_failure_falls_back_cleanly_to_libx264(self) -> None:
        proc, calls, out = self._run_harness(
            ui_slim=1,
            ffmpeg_mode="vt_fail",
            extra_env={"CMUX_IOS_SIM_VIDEO_ENCODER": "h264_videotoolbox"},
        )
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)

        ffmpeg_calls = [c["args"] for c in calls if c["tool"] == "ffmpeg"]
        self.assertEqual(len(ffmpeg_calls), 2)
        self.assertEqual(ffmpeg_calls[0][ffmpeg_calls[0].index("-c:v") + 1], "h264_videotoolbox")
        self.assertEqual(ffmpeg_calls[1][ffmpeg_calls[1].index("-c:v") + 1], "libx264")
        self.assertIn("veryfast", ffmpeg_calls[1])
        self.assertIn("fps=15,scale=540:-2:flags=fast_bilinear", ffmpeg_calls[1])

        summary = (out / "SUMMARY.md").read_text(encoding="utf-8")
        self.assertIn("UI test video, small copy: ui-video-small.mp4", summary)
        self.assertIn("libx264", summary)
        self.assertFalse((out / "ui-video.mp4").exists())
        with zipfile.ZipFile(out / "evidence.zip") as zf:
            names = set(zf.namelist())
        self.assertIn("ui-video-small.mp4", names)
        self.assertNotIn("ui-video.mp4", names)

    def test_high_fps_disables_skip_frame_noref(self) -> None:
        proc, calls, _ = self._run_harness(
            ui_slim=1,
            extra_env={
                "CMUX_IOS_SIM_VIDEO_ENCODER": "libx264",
                "CMUX_IOS_SIM_VIDEO_SMALL_FPS": "30",
            },
        )
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        ffmpeg_calls = [c["args"] for c in calls if c["tool"] == "ffmpeg"]
        self.assertEqual(len(ffmpeg_calls), 1)
        self.assertIn("-skip_loop_filter", ffmpeg_calls[0])
        self.assertNotIn("-skip_frame", ffmpeg_calls[0])
        self.assertIn("fps=30,scale=540:-2:flags=fast_bilinear", ffmpeg_calls[0])

    def test_slim_omits_raw_video_even_when_ffmpeg_fails(self) -> None:
        proc, calls, out = self._run_harness(
            ui_slim=1,
            ffmpeg_mode="fail",
            extra_env={"CMUX_IOS_SIM_VIDEO_ENCODER": "libx264"},
        )
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertFalse((out / "ui-video-small.mp4").exists())
        self.assertTrue((out / "ui-video.mp4").is_file())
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

    def test_cleanup_failure_exit_preserves_slim_exclusions(self) -> None:
        # Regression test: previously cleanup() re-zipped evidence.zip on non-zero exits
        # without slim exclusions, packing the 1.3 GB raw ui-video.mp4 and *.app.zip on
        # every failing UI test shard.
        proc, _, out = self._run_harness(
            ui_slim=1,
            ffmpeg_mode="fail",
            extra_env={"CMUX_IOS_SIM_VIDEO_ENCODER": "libx264"},
            simulate_cleanup_exit=1,
            extra_out_files={
                "CmuxMobileApp-Debug-simulator.app.zip": b"app-zip-bytes",
                "extra.mov": b"mov-bytes",
            },
        )
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        summary = (out / "SUMMARY.md").read_text(encoding="utf-8")
        self.assertIn("- exit status: 1", summary)
        with zipfile.ZipFile(out / "evidence.zip") as zf:
            names = set(zf.namelist())
        self.assertIn("SUMMARY.md", names)
        self.assertIn("slim.txt", names)
        self.assertNotIn("ui-video.mp4", names)
        self.assertNotIn("CmuxMobileApp-Debug-simulator.app.zip", names)
        self.assertNotIn("extra.mov", names)

    def test_non_slim_drops_raw_video_after_shifts_and_supports_opt_in_and_fallback(self) -> None:
        # Default non-slim: shifts reads ui-video.mp4 first, then redundant raw video is dropped.
        proc, calls, out = self._run_harness(
            ui_slim=0,
            extra_env={"CMUX_IOS_SIM_VIDEO_ENCODER": "libx264"},
        )
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        shifts_calls = [c for c in calls if c["tool"] == "shifts"]
        self.assertEqual(len(shifts_calls), 1)
        self.assertTrue(shifts_calls[0]["exists"])
        self.assertEqual(len([c for c in calls if c["tool"] == "ditto"]), 1)
        self.assertFalse((out / "ui-video.mp4").exists())
        with zipfile.ZipFile(out / "evidence.zip") as zf:
            names = set(zf.namelist())
        self.assertNotIn("ui-video.mp4", names)
        self.assertIn("ui-video-small.mp4", names)
        self.assertIn("ui-video-shifts.md", names)
        self.assertIn("CmuxMobileApp-Debug-simulator.app.zip", names)

        # Opt-in CMUX_IOS_SIM_KEEP_RAW_VIDEO=1 keeps raw ui-video.mp4 in non-slim evidence.zip.
        proc_keep, _, out_keep = self._run_harness(
            ui_slim=0,
            extra_env={
                "CMUX_IOS_SIM_VIDEO_ENCODER": "libx264",
                "CMUX_IOS_SIM_KEEP_RAW_VIDEO": "1",
            },
        )
        self.assertEqual(proc_keep.returncode, 0, proc_keep.stdout + proc_keep.stderr)
        with zipfile.ZipFile(out_keep / "evidence.zip") as zf:
            names_keep = set(zf.namelist())
        self.assertIn("ui-video.mp4", names_keep)
        self.assertIn("ui-video-small.mp4", names_keep)

        # Fallback: when transcode fails in non-slim mode, raw ui-video.mp4 stays in evidence.zip.
        proc_fb, _, out_fb = self._run_harness(
            ui_slim=0,
            ffmpeg_mode="fail",
            extra_env={"CMUX_IOS_SIM_VIDEO_ENCODER": "libx264"},
        )
        self.assertEqual(proc_fb.returncode, 0, proc_fb.stdout + proc_fb.stderr)
        with zipfile.ZipFile(out_fb / "evidence.zip") as zf:
            names_fb = set(zf.namelist())
        self.assertIn("ui-video.mp4", names_fb)
        self.assertNotIn("ui-video-small.mp4", names_fb)

        # Slim opt-in shifts runs on ui-video.mp4 before dropping it.
        proc2, calls2, out2 = self._run_harness(
            ui_slim=1,
            extra_env={
                "CMUX_IOS_SIM_SHIFTS": "1",
                "CMUX_IOS_SIM_VIDEO_ENCODER": "libx264",
            },
        )
        self.assertEqual(proc2.returncode, 0, proc2.stdout + proc2.stderr)
        shifts_calls2 = [c for c in calls2 if c["tool"] == "shifts"]
        self.assertEqual(len(shifts_calls2), 1)
        self.assertTrue(shifts_calls2[0]["exists"])
        self.assertIn(
            "UI test video, layout shifts (ui-video-shifts.md):",
            (out2 / "SUMMARY.md").read_text(encoding="utf-8"),
        )

    def test_ffmpeg_and_shifts_timeouts_are_bounded_and_do_not_retry_vt_timeout(self) -> None:
        t0 = time.monotonic()
        proc, calls, out = self._run_harness(
            ui_slim=0,
            ffmpeg_mode="sleep",
            shifts_mode="sleep",
            extra_env={
                "CMUX_IOS_SIM_VIDEO_ENCODER": "h264_videotoolbox",
                "CMUX_IOS_SIM_FFMPEG_TIMEOUT_S": "1",
                "CMUX_IOS_SIM_SHIFTS_TIMEOUT_S": "1",
            },
        )
        elapsed = time.monotonic() - t0
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertLess(elapsed, 12.0, f"expected bounded timeouts, took {elapsed:.1f}s")
        # Timeout on h264_videotoolbox must not retry with libx264.
        self.assertEqual(len([c for c in calls if c["tool"] == "ffmpeg"]), 1)
        self.assertFalse((out / "ui-video-small.mp4").exists())
        self.assertTrue((out / "ui-video.mp4").is_file())
        with zipfile.ZipFile(out / "evidence.zip") as zf:
            self.assertIn("ui-video.mp4", set(zf.namelist()))
        summary = (out / "SUMMARY.md").read_text(encoding="utf-8")
        self.assertIn("UI test video, small copy: ffmpeg timed out after 1 s, none", summary)
        self.assertIn("UI test video, layout shifts: timed out after 1 s", summary)


def _run_pool_case(item: tuple[str, str]):
    cls_name, method_name = item
    case = globals()[cls_name](method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), r) for t, r in result.skipped],
    )


def _maybe_run_parallel() -> None:
    import multiprocessing as mp  # noqa: PLC0415
    import sys as _sys  # noqa: PLC0415
    import threading as _th  # noqa: PLC0415
    if (
        len(_sys.argv) > 1
        or os.environ.get("TEST_IOS_SIM_VIDEO_SLIM_SERIAL") == "1"
        or _sys.platform == "win32"
        or _th.active_count() != 1
        or mp.current_process().daemon
        or "fork" not in mp.get_all_start_methods()
    ):
        return
    loader = unittest.defaultTestLoader
    items = [(IosSimVideoSlimTests.__name__, m) for m in loader.getTestCaseNames(IosSimVideoSlimTests)]
    workers = min(8, os.cpu_count() or 1, len(items))
    if workers <= 1:
        return
    t0 = time.monotonic()
    setUpModule()
    try:
        ctx = mp.get_context("fork")
        with ctx.Pool(processes=workers) as pool:
            rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    finally:
        tearDownModule()
    dt = time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in fails + errs:
        _sys.stderr.write(f"FAIL/ERROR: {label}\n{tb}\n")
    _sys.stderr.write(f"Ran {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        _sys.stderr.write(f"FAILED (failures={len(fails)}, errors={len(errs)})\n")
        _sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    _sys.stderr.write(f"OK{suffix}\n")
    _sys.exit(0)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
