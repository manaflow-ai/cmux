"""ios-terminal-scroll: the iPhone terminal scrolled while output streams into it.

Harness: scripts/ci/cmux-next-ios-sim.sh `test ui=TerminalScrollWhileStreamingUITests` on a fleet simulator Mac
(cmux-next-ios/verify/terminal-scroll-flood.md). Each case runs the flood bench with a scroll script (a look at
the last screen, flings up and down, Jump to bottom, under the flood and after it) or a finger, and prints one line

    SCROLL_BENCH <case> {"scroll":{"phases":{"<phase>[+flood]":{..}},"gestures":{..},"counters":{..}}, ..}

and `ingest` turns each into rows labelled case, phase (following, reading, interacting) and flood (yes, no):

  blank_frames        committed frames that showed the page's background where rows belong (the bar is 0)
  misplaced_frames    frames whose scrollback rows were not the pixels first seen for those rows (the bar is 0)
  reader_moved_frames frames in which the rows a reader scrolled to moved on screen (the bar is 0)
  reader_moved_pt     the farthest they moved
  wrong_state_steps   gestures that left the page in another state than a person expects (per case; the bar is 0)
  hitch_ms_per_s      hitch time per second (a display-link interval over 1.5 frames)
  worst_frame_ms      the longest interval
  frame_p99_ms        its 99th percentile
  follow_lag_rows_p95 how far the page was behind the newest row while it followed
  process_cpu_ms_per_s, main_cpu_ms_per_s   CPU of every thread, and of the main thread
  frames              frames measured (better=none: the size of the sample)

The simulator's display link is not a 120 Hz screen and its frame times vary with the host's load, so the
intervals are for a before and after on one host; the counts do not depend on the host's speed.

`--arg only=testScrollingWhileABusyAgentStreams` runs one case; `--arg video=1` records the simulator.
`cmux-bench ios-terminal-scroll --import FILE` reads the step's evidence.zip, its folder, its console or a phone's
`Documents/flood-bench.json` (the case is then the file's name).
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import zipfile
from pathlib import Path
from typing import Any

from benchlib.bench import Bench, BenchError, Context

SCRIPT = "scripts/ci/cmux-next-ios-sim.sh"
ARTIFACT = "artifacts/ios-sim/evidence.zip"
SUITE = "TerminalScrollWhileStreamingUITests"
LINE = re.compile(r"SCROLL_BENCH ([A-Za-z0-9_-]+) (\{.*\})\s*$")
ATTACHMENT = "scroll-bench-result-"
TEXT_SUFFIXES = (".txt", ".log", ".json", ".md")
PHASE_METRICS = (
    ("blank_frames", "blankFrames", "count", "lower"),
    ("misplaced_frames", "misplacedFrames", "count", "lower"),
    ("reader_moved_frames", "readerMovedFrames", "count", "lower"),
    ("reader_moved_pt", "readerMovedMaxPt", "pt", "lower"),
    ("hitch_ms_per_s", "hitchMsPerS", "ms", "lower"),
    ("worst_frame_ms", "intervalMaxms", "ms", "lower"),
    ("frame_p99_ms", "intervalP99ms", "ms", "lower"),
    ("follow_back_frames", "followBackFrames", "count", "lower"),
    ("follow_back_pt", "followBackMaxPt", "pt", "lower"),
    ("follow_lag_rows_p95", "followLagRowsP95", "count", "lower"),
    ("process_cpu_ms_per_s", "processCPUmsPerS", "ms", "lower"),
    ("main_cpu_ms_per_s", "mainCPUmsPerS", "ms", "lower"),
    ("frames", "frames", "count", "none"),
)


_ORIG_PATH_RGLOB = Path.rglob


def _rglob_is_real() -> bool:
    return Path.rglob is _ORIG_PATH_RGLOB


def _scan_text_files(root_dir: Path) -> dict[str, bytes]:
    found: list[tuple[tuple[str, ...], str, str]] = []
    stack: list[tuple[str, tuple[str, ...]]] = [(str(root_dir), ())]
    while stack:
        cur_dir, rel_parts = stack.pop()
        try:
            with os.scandir(cur_dir) as it:
                for entry in it:
                    name = entry.name
                    try:
                        if entry.is_dir(follow_symlinks=True):
                            stack.append((entry.path, (*rel_parts, name)))
                            continue
                    except OSError:
                        continue
                    if not name.endswith(TEXT_SUFFIXES):
                        continue
                    try:
                        if entry.is_file(follow_symlinks=True):
                            parts = (*rel_parts, name)
                            found.append((parts, "/".join(parts), entry.path))
                    except OSError:
                        continue
        except OSError:
            continue
    found.sort(key=lambda item: item[0])
    out: dict[str, bytes] = {}
    for _, rel_str, fpath in found:
        with open(fpath, "rb") as fh:
            out[rel_str] = fh.read()
    return out


def _num(value: Any) -> float | None:
    return float(value) if isinstance(value, (int, float)) and not isinstance(value, bool) else None


class IosTerminalScroll(Bench):
    name = "ios-terminal-scroll"
    summary = "iPhone terminal scrolled while output streams: blank and misplaced frames, a reader's rows, hitches, CPU"
    units = "count, pt, ms"
    owner = "cmux-next iOS (Aziz)"
    hosts = ("fleet",)
    harness = SCRIPT
    version = "1"
    # The counts are judged against an absolute bar (none): any is a regression.
    thresholds = {"hitch_ms_per_s": 25.0, "worst_frame_ms": 25.0, "frame_p99_ms": 25.0, "follow_lag_rows_p95": 25.0,
                  "process_cpu_ms_per_s": 20.0, "main_cpu_ms_per_s": 20.0}
    floors = {"blank_frames": 1.0, "misplaced_frames": 1.0, "reader_moved_frames": 1.0, "reader_moved_pt": 0.5,
              "wrong_state_steps": 1.0, "hitch_ms_per_s": 5.0, "worst_frame_ms": 17.0, "frame_p99_ms": 8.0,
              "follow_lag_rows_p95": 4.0, "process_cpu_ms_per_s": 50.0, "main_cpu_ms_per_s": 20.0}
    nightly = False

    def run(self, ctx: Context) -> None:
        only = ctx.arg("only")
        if only and not re.fullmatch(r"[A-Za-z0-9_]+", only):
            raise BenchError(f"ios-terminal-scroll: --arg only={only}: one test method name")
        args = ["test", f"ui={SUITE}/{only}" if only else f"ui={SUITE}"]
        if ctx.arg("video") == "1":
            args.append("video")
        res = ctx.fleet_step(SCRIPT, args, ARTIFACT, step_class="simulator", labels=(),
                             timeout=int(ctx.arg("timeout") or 3600), ref=ctx.arg("ref") or ctx.build.get("sha"))
        path = res.artifact_path
        if path is None and res.job_id:
            # A case that failed fails the step, and a failed step's artifact comes only with --failed:
            # its measurements are the point of the run.
            out = ctx.workdir / "evidence-failed.zip"
            got = subprocess.run(["cmux-ci", "artifact", "--failed", res.job_id, str(out)], text=True, capture_output=True)
            if got.returncode == 0 and out.exists():
                path = out
                ctx.notes.append(f"step {res.job_id} failed; its measurements come from the failed-step evidence")
        self.ingest(ctx, path or res.log_path)

    def ingest(self, ctx: Context, path: Path) -> None:
        cases = self.cases(path)
        if not cases:
            raise BenchError(f"ios-terminal-scroll: no SCROLL_BENCH lines in {path} (did the suite build and run?)")
        for case, record in sorted(cases.items()):
            scroll = record.get("scroll") or {}
            steps = _num(scroll.get("unexpectedSteps"))
            if steps is not None:
                ctx.row("wrong_state_steps", steps, "count", better="lower", labels={"case": case})
            for key, phase in sorted((scroll.get("phases") or {}).items()):
                name, _, flood = key.partition("+")
                labels = {"case": case, "phase": name, "flood": "yes" if flood else "no"}
                for metric, field, unit, better in PHASE_METRICS:
                    value = _num(phase.get(field))
                    if value is not None:
                        ctx.row(metric, value, unit, better=better, labels=labels)
                for field in ("blankFrames", "misplacedFrames", "readerMovedFrames", "followBackFrames"):
                    if (_num(phase.get(field)) or 0) > 0:
                        ctx.notes.append(f"{case} {key}: {field} {phase[field]}")

    @staticmethod
    def cases(path: Path) -> dict[str, dict[str, Any]]:
        """Every bench summary in a file, a zip of the step's evidence, or a folder (the last one per case wins).

        A summary is a `SCROLL_BENCH <case> {json}` console line, a test attachment named `scroll-bench-result-<case>`
        (ui-attachments/manifest.json maps it to its exported file: the step's console export can be empty), or a
        phone's flood-bench.json (`{"summary": {..}}`)."""
        texts: list[str] = []
        files: dict[str, bytes] = {}
        if path.is_dir():
            if _rglob_is_real():
                files = _scan_text_files(path)
            else:
                files = {str(p.relative_to(path)): p.read_bytes() for p in sorted(path.rglob("*"))
                         if p.is_file() and p.suffix in TEXT_SUFFIXES}
        elif zipfile.is_zipfile(path):
            with zipfile.ZipFile(path) as z:
                files = {n: z.read(n) for n in z.namelist() if n.endswith(TEXT_SUFFIXES)}
        else:
            files = {path.name: path.read_bytes()}
        cases: dict[str, dict[str, Any]] = {}
        for name, data in files.items():
            if name.endswith("manifest.json"):
                folder = name[: -len("manifest.json")]
                try:
                    manifest = json.loads(data)
                except ValueError:
                    continue
                for test in manifest if isinstance(manifest, list) else []:
                    for att in test.get("attachments") or []:
                        label = str(att.get("suggestedHumanReadableName", ""))
                        if not label.startswith(ATTACHMENT):
                            continue
                        body = files.get(folder + str(att.get("exportedFileName", "")))
                        try:
                            record = json.loads(body) if body else None
                        except ValueError:
                            continue
                        if isinstance(record, dict) and isinstance(record.get("scroll"), dict):
                            cases[label[len(ATTACHMENT):].split("_0_")[0]] = record
                continue
            if name.endswith(".json"):
                # A phone's result file: the summary under "summary".
                try:
                    record = json.loads(data)
                except ValueError:
                    record = None
                summary = record.get("summary") if isinstance(record, dict) else None
                if isinstance(summary, dict) and isinstance(summary.get("scroll"), dict):
                    cases[Path(name).stem] = summary
                    continue
            if b"SCROLL_BENCH " in data:
                texts.append(data.decode("utf-8", errors="replace"))
        search = LINE.search
        for text in texts:
            for line in text.splitlines():
                if "SCROLL_BENCH " not in line:
                    continue
                m = search(line)
                if not m:
                    continue
                try:
                    record = json.loads(m.group(2))
                except ValueError:
                    continue
                if isinstance(record, dict) and isinstance(record.get("scroll"), dict):
                    cases[m.group(1)] = record
        return cases


BENCH = IosTerminalScroll()
