#!/usr/bin/env python3
r"""Capture debug fixtures on a dedicated, already-running Android emulator.

Install the debug app and debug androidTest APKs first. Run from the repository root:

python3 cmux-next-android/scripts/capture-scenes.py --serial emulator-5554
python3 cmux-next-android/scripts/capture-scenes.py --serial emulator-5554 --tag review-7
python3 cmux-next-android/scripts/capture-scenes.py --serial emulator-5554 \
    --scenes workspaces terminal --variants compact wide landscape large-text reduced-motion

Default uses the current display and system settings. Compact is 320 dp wide, wide is
800 dp, large text is 150%, and reduced motion disables all three animation scales.

python3 cmux-next-android/scripts/capture-scenes.py --serial emulator-5554 \
    --record --record-name demo-tour --scenes welcome setup pair chief workspaces

--record needs ffprobe and the matching test APK. It records a real display clip
per batch under ../videos relative to --output. Each adjacent JSON contains the
review.json evidence entries with elapsed seconds. Pass those JSON paths to
scripts/android-parity-report.py --timeline. Review each demo transition before
making any claims about gesture behavior.
Resume only with the same APKs and configuration. A partial video batch is
recorded again in full to preserve a single continuous timeline.
"""

from __future__ import annotations

import argparse
import base64
import contextlib
import hashlib
import io
import json
import os
import re
import runpy
import secrets
import shlex
import shutil
import signal
import subprocess
import sys
import tarfile
from pathlib import Path

ANDROID = Path(__file__).resolve().parents[1]
# Keep package naming in lockstep with the other Android review tooling.  The
# import is deliberately relative to this script so an invocation from any
# checkout directory cannot accidentally resolve a different helper module.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from dev_target import NAMESPACE, package_for

APP = package_for(None)
RUNNER = f"{APP}.test/androidx.test.runner.AndroidJUnitRunner"
VARIANTS = ("default", "compact", "wide", "landscape", "large-text", "reduced-motion")
# Interaction captures reuse SceneCaptureTest's opt-in action method.


# Share the viewer's media checks, including PNG CRCs and ffprobe video durations.
REPORT = runpy.run_path(str(ANDROID.parent / "scripts/android-parity-report.py"))
ERRORS = (RuntimeError, OSError, subprocess.SubprocessError, tarfile.TarError, ValueError)


def recording_command(instrument: list[str], capture_id: str, movie: str, app: str = APP) -> str:
    """Keep the recorder within ActivityScenario's lifetime, even on a failed test."""
    movie_name = movie.rsplit("/", 1)[-1]
    # The observer in SceneCaptureTest is armed before each status message. Start
    # recording only on the matching nonce. A failed/crashed test never publishes
    # a clip. Only signal the specific child started by this command.
    return rf"""
umask 077
{shlex.join(instrument)} | (
    recorder=
    first_frame_watcher=
    watch_script=
    stop_recording() {{
        if [ -n "$first_frame_watcher" ]; then
            kill "$first_frame_watcher" 2>/dev/null
            wait "$first_frame_watcher" 2>/dev/null
            first_frame_watcher=
        fi
        if [ -n "$recorder" ]; then
            kill -INT "$recorder" 2>/dev/null
            wait "$recorder"
            recorder=
        fi
        if [ -n "$watch_script" ]; then
            rm -f "$watch_script" "/data/local/tmp/{capture_id}.marked"
            watch_script=
        fi
    }}
    start_first_frame_watcher() {{
        # screenrecord has no portable first-frame callback. Toybox inotifyd
        # turns MP4 create/modify/close events into a marker without polling.
        # If toybox or its inotifyd applet is unavailable, no marker is made
        # and the existing app-side timeout fails the recording closed.
        if ! command -v toybox >/dev/null 2>&1; then
            return 127
        fi
        watch_script="/data/local/tmp/{capture_id}.first-frame.sh"
        cat > "$watch_script" <<'WATCHER'
#!/system/bin/sh
case "$1" in
    *n*|*c*|*w*) ;;
    *) exit 0 ;;
esac
[ "$3" = "{movie_name}" ] || exit 0
[ -s "$2/$3" ] || exit 0
[ ! -e "/data/local/tmp/{capture_id}.marked" ] || exit 0
if run-as {app} touch files/{capture_id}/first-frame; then
    touch "/data/local/tmp/{capture_id}.marked"
fi
WATCHER
        chmod 700 "$watch_script"
        toybox inotifyd "$watch_script" /data/local/tmp:ncw >/dev/null 2>&1 &
        first_frame_watcher=$!
    }}
    trap stop_recording EXIT
    while IFS= read -r line; do
        case "$line" in
            "INSTRUMENTATION_STATUS: capture={capture_id}-start")
                # Arm the watcher before screenrecord can create or write the movie.
                start_first_frame_watcher
                screenrecord --time-limit 120 --bit-rate 4000000 {movie} </dev/null >/dev/null 2>&1 &
                recorder=$!
                run-as {app} touch files/{capture_id}/start
                ;;
            "INSTRUMENTATION_STATUS: capture={capture_id}-stop")
                stop_recording
                run-as {app} touch files/{capture_id}/stop
                ;;
        esac
        printf '%s\n' "$line"
    done
)
"""


def valid_frame(path: Path) -> bool:
    try:
        if path.is_symlink():
            return False
        REPORT["inspect_media"](path.read_bytes(), ".png")
    except (OSError, ValueError):
        return False
    return True


def _file_sha256(path: Path) -> str:
    with path.open("rb") as handle:
        if hasattr(hashlib, "file_digest"):
            return hashlib.file_digest(handle, "sha256").hexdigest()
        return hashlib.sha256(handle.read()).hexdigest()


def completed_movie(video: Path, frames: list[Path]) -> bool:
    """Accept a resume only when the sidecar and every media byte are valid."""
    try:
        sidecar = json.loads(video.with_suffix(".json").read_text())
        if list(sidecar["evidence"]) != [path.stem for path in frames]:
            return False
        if video.is_symlink() or not video.is_file():
            return False
        video_bytes = video.read_bytes()
        REPORT["inspect_media"](video_bytes, ".mp4")
        hashes = {video.name: hashlib.sha256(video_bytes).hexdigest()}
        for path in frames:
            if path.is_symlink() or not path.is_file():
                return False
            frame_bytes = path.read_bytes()
            REPORT["inspect_media"](frame_bytes, ".png")
            hashes[path.name] = hashlib.sha256(frame_bytes).hexdigest()
        return sidecar["sha256"] == hashes
    except (KeyError, TypeError, OSError, ValueError):
        return False


def publish_movie(video: Path, data: bytes, timeline: str, frames: dict[str, Path]):
    REPORT["inspect_media"](data, ".mp4")
    rows = [line.split() for line in timeline.splitlines()]
    if any(len(row) != 2 for row in rows) or [row[0] for row in rows] != ["start", *frames, "stop"]:
        raise ValueError("Missing or unexpected recording markers")
    marks = [int(row[1]) for row in rows]
    if any(stop <= start for start, stop in zip(marks, marks[1:])):
        raise ValueError("Out-of-order recording markers")
    video.parent.mkdir(exist_ok=True, parents=True)
    temp = video.with_suffix(".pending")
    meta = video.with_suffix(".json.pending")
    try:
        temp.write_bytes(data)
        duration = REPORT["video_duration"](temp)
        # The first route is visible throughout the recorder's initial handoff.
        # Subsequent marks are elapsed device time at each onNewIntent delivery.
        # Do not stretch the timeline to conceal a truncated last scene.
        elapsed = (marks[-1] - marks[0]) / 1000
        if abs(duration - elapsed) > 1.5:
            raise ValueError(f"Recording duration {duration:.2f}s does not match the app timeline {elapsed:.2f}s")
        boundaries = [0, *((t - marks[0]) / 1000 for t in marks[2:-1]), duration]
        evidence = {}
        for frame, start, stop in zip(frames.values(), boundaries, boundaries[1:]):
            if not 0 <= start < stop <= duration:
                raise ValueError(f"Incomplete recording for {frame.stem}")
            evidence[frame.stem] = {"recording": {"key": video.stem, "android": [start, stop]}}
        hashes = {p.name: _file_sha256(p) for p in frames.values()}
        hashes[video.name] = hashlib.sha256(data).hexdigest()
        meta.write_text(json.dumps({"evidence": evidence, "sha256": hashes}, indent=2) + "\n")
        temp.replace(video)
        meta.replace(video.with_suffix(".json"))
    finally:
        temp.unlink(missing_ok=True)
        meta.unlink(missing_ok=True)


def failure_kind(output: bytes) -> str:
    """Keep diagnostics useful without echoing device logs, UI text or Intent data."""
    for token, label in (
        (b"java.lang.VerifyError", "Android bytecode verification failed"),
        (b"Process crashed", "App crashed"),
        (b"No visible app frame", "Requested app frame did not appear"),
        (b"App frame was not submitted", "Render thread did not submit a frame"),
        (b"Frame timed out", "Frame timed out"),
        (b"Recorder did not acknowledge", "Recorder did not acknowledge the request"),
        (b"Unexpected window during recording", "Recording interrupted by a window"),
    ):
        if token in output:
            return label
    return "Capture test failed"


class PartialCapture(RuntimeError):
    def __init__(self, missing: list[Path], output: bytes = b""):
        super().__init__(failure_kind(output) + ". Missing frames: " + ", ".join(p.stem for p in missing))
        self.missing = missing


class Emulator:
    def __init__(self, serial: str, adb: str, app: str = APP):
        self.app = app
        self.runner = f"{app}.test/androidx.test.runner.AndroidJUnitRunner"
        self.command = [adb, "-s", serial]
        if not re.fullmatch(r"emulator-[0-9]+", serial) or not any(
            self.shell("getprop", key) == "1" for key in ("ro.kernel.qemu", "ro.boot.qemu")
        ):
            raise RuntimeError("Use an explicit Android emulator serial")
        for package in (self.app, f"{self.app}.test"):
            if not self.shell("pm", "path", package).startswith("package:"):
                raise RuntimeError(f"Install the debug and androidTest APKs first ({package})")
        self.shell("run-as", self.app, "id")

    def run(self, *parts: str, timeout: int = 30) -> bytes:
        return subprocess.run([*self.command, *parts], capture_output=True, check=True, timeout=timeout).stdout

    def shell(self, *parts: str) -> str:
        return self.run("shell", *parts).decode(errors="replace").strip()

    @contextlib.contextmanager
    def appearance(self, theme: str):
        # The IME runs in another process. Follow the app's capture theme for
        # system surfaces too, then restore this emulator even on interruption.
        target = {"dark": "yes", "light": "no"}[theme]
        current = self.shell("cmd", "uimode", "night")
        match = re.fullmatch(r"Night mode: (no|yes|auto)", current)
        if not match:
            raise RuntimeError("Cannot safely restore this emulator's night mode")
        old = match.group(1)
        if target == old:
            yield
            return
        try:
            if self.shell("cmd", "uimode", "night", target) != f"Night mode: {target}":
                raise RuntimeError("The emulator did not switch to the capture theme")
            yield
        finally:
            if self.shell("cmd", "uimode", "night", old) != f"Night mode: {old}":
                raise RuntimeError("The emulator did not restore its night mode")

    @contextlib.contextmanager
    def configure(self, variant: str):
        # Register the previous value before each change. ExitStack also restores
        # earlier changes if a later command fails or the operator interrupts us.
        with contextlib.ExitStack() as cleanup:
            def setting(table: str, name: str, value: str):
                old = self.shell("settings", "get", table, name)
                if old == value:
                    return
                if old == "null":
                    cleanup.callback(self.shell, "settings", "delete", table, name)
                elif re.fullmatch(r"[0-9]+(?:\.[0-9]+)?", old):
                    cleanup.callback(self.shell, "settings", "put", table, name, old)
                else:
                    raise RuntimeError(f"Unknown original setting for {name}")
                self.shell("settings", "put", table, name, value)
                if float(self.shell("settings", "get", table, name)) != float(value):
                    raise RuntimeError(f"Could not change {name}")

            if variant in ("compact", "wide"):
                size = "640x1280" if variant == "compact" else "1200x1800"
                density = "320" if variant == "compact" else "240"
                for key, value in (("size", size), ("density", density)):
                    current = self.shell("wm", key)
                    pattern = r"\d+x\d+" if key == "size" else r"\d+"
                    if not re.fullmatch(
                        rf"Physical {key}: {pattern}(?:\s+Override {key}: ({pattern}))?", current
                    ):
                        raise RuntimeError(f"Cannot determine the current wm {key} override")
                    old = re.search(rf"Override {key}: ({pattern})", current)
                    cleanup.callback(self.shell, "wm", key, old.group(1) if old else "reset")
                    self.shell("wm", key, value)
                setting("system", "accelerometer_rotation", "0")
                setting("system", "user_rotation", "0")
            elif variant == "landscape":
                setting("system", "accelerometer_rotation", "0")
                setting("system", "user_rotation", "1")
            elif variant == "large-text":
                setting("system", "font_scale", "1.5")
            elif variant == "reduced-motion":
                for name in ("window_animation_scale", "transition_animation_scale", "animator_duration_scale"):
                    setting("global", name, "0")
            yield

    def batch(self, frames: dict[str, Path], theme: str, variant: str, video: Path | None,
              *, interaction: dict | None = None):
        # A few callers construct a shell-only fake with object.__new__ so the
        # capture protocol can be tested without touching adb.
        app = getattr(self, "app", APP)
        runner = getattr(self, "runner", RUNNER)
        if video and video.exists():
            try:
                previous = json.loads(video.with_suffix(".json").read_text())
                matches = list(previous["evidence"]) == [p.stem for p in frames.values()]
            except (KeyError, TypeError, OSError, ValueError):
                matches = False
            if not matches:
                raise RuntimeError(f"Existing recording {video.name} has a different timeline. Pick another name.")
        capture_id = "capture-" + secrets.token_hex(8)
        directory = "files/" + capture_id
        movie = f"/data/local/tmp/{capture_id}.mp4"
        expected = {f"{directory}/{scene}.png": path for scene, path in frames.items()}
        method = "captureInteraction" if interaction else "captureDemoScenes"
        instrument = [
            "am", "instrument", "-w", "-r", "-e", "class", f"{NAMESPACE}.SceneCaptureTest#{method}",
            "-e", "captureId", capture_id, "-e", "theme", theme, "-e", "variant", variant,
        ]
        if interaction:
            if list(frames) != [interaction["id"]] or variant not in VARIANTS:
                raise ValueError("An interaction must target its own frame and a supported variant")
            instrument.extend(["-e", "interactionId", interaction["id"], "-e", "screen", interaction["scene"]])
            if interaction.get("steps"):
                # Keep text, quotes and shell metacharacters inside one opaque argument.
                raw = json.dumps(interaction["steps"], separators=(",", ":")).encode()
                instrument.extend(["-e", "steps", base64.b64encode(raw).decode("ascii")])
            else:
                instrument.extend(["-e", "action", interaction["action"]])
        else:
            instrument.extend(["-e", "scenes", "+".join(frames)])
        if video:
            instrument.extend(["-e", "record", "true"])
        instrument.append(runner)
        command = [recording_command(instrument, capture_id, movie, app)] if video else instrument
        with contextlib.ExitStack() as cleanup:
            cleanup.callback(self.shell, "run-as", app, "rm", "-rf", directory)
            if video:
                cleanup.callback(self.shell, "rm", "-f", movie)
            try:
                result = self.run("shell", *command, timeout=180 if interaction else 60 + 25 * len(frames))
            except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
                # An app crash can return a nonzero adb status after earlier PNGs
                # were committed. Salvage those files, but never publish the clip.
                result = b""
            # adb can return success even for a crashed or failed instrumentation run.
            success = b"OK (1 test)" in result and b"INSTRUMENTATION_CODE: -1" in result
            if interaction and not success:
                # An interrupted action can leave an endpoint image in the archive.
                # Do not let a later still-only resume treat it as a verified step.
                raise RuntimeError(f"Instrumentation failed. {failure_kind(result)}. No interaction was published.")
            data = self.run("exec-out", "run-as", app, "tar", "-cf", "-", directory, timeout=90)
            if not data or (not success and len(data) < 1024):
                raise RuntimeError(f"{failure_kind(result)}. No frames. Check the installed androidTest APK.")
            timeline = ""
            with tarfile.open(fileobj=io.BytesIO(data), mode="r:") as archive:
                for member in archive:
                    if not member.isfile():
                        continue
                    if video and member.name == f"{directory}/timeline":
                        with archive.extractfile(member) as lines:
                            timeline = lines.read().decode("ascii")
                        continue
                    path = expected.get(member.name)
                    if path is None:
                        continue
                    with archive.extractfile(member) as png:
                        frame = png.read()
                    REPORT["inspect_media"](frame, ".png")
                    temp = path.with_suffix(".pending")
                    temp.write_bytes(frame)
                    temp.replace(path)
                    del expected[member.name]
            if expected:
                raise PartialCapture(list(expected.values()), result)
            if not success:
                raise RuntimeError("Instrumentation failed after saving the frames. No clip was published.")
            if video:
                if not timeline:
                    raise RuntimeError("No recorder handoff. Install the matching androidTest APK.")
                publish_movie(video, self.run("exec-out", "cat", movie, timeout=90), timeline, frames)


    def interaction(self, item: dict, theme: str, output: Path, video: Path | None = None, variant: str = "default"):
        """Capture a single action and the resulting frame in the same activity."""
        key = item["id"]
        suffix = theme + (f"-{variant}" if variant != "default" else "")
        self.batch({key: output / f"{key}-{suffix}.png"}, theme, variant, video, interaction=item)


def main() -> int:
    manifest = json.loads((ANDROID / "parity/scenes.json").read_text())
    if not manifest or len(set(manifest)) != len(manifest) or any(
        not re.fullmatch("[a-z][a-z0-9-]{0,65}", scene) for scene in manifest
    ):
        raise ValueError("Invalid fixture manifest")
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--serial", required=True, help="Dedicated emulator serial, e.g. emulator-5554")
    parser.add_argument("--adb", default=os.environ.get("ADB", "adb"))
    parser.add_argument("--tag", help="Optional isolated dev-build tag")
    parser.add_argument("--scenes", nargs="+", default=manifest, metavar="SCENE")
    parser.add_argument("--themes", nargs="+", choices=("dark", "light"), default=["dark", "light"])
    parser.add_argument("--variants", nargs="+", choices=VARIANTS, default=["default"])
    parser.add_argument("--output", type=Path, default=ANDROID.parent / "artifacts/android-parity/screens")
    parser.add_argument(
        "--batch-size", type=int,
        help="Scenes per adb archive (default 48 for screenshots, 24 for recordings)",
    )
    parser.add_argument("--resume", action="store_true", help="Skip valid PNGs or completed video batches")
    parser.add_argument("--keep-going", action="store_true", help="Continue after failed batches and exit nonzero")
    parser.add_argument("--record", action="store_true", help="Record demo transitions to a batch MP4 and JSON")
    parser.add_argument("--record-name", help="Shared iOS and Android clip basename before theme and variant")
    parser.add_argument("--interactions", type=Path, help="Opt-in JSON actions outside parity/scenes.json")
    parser.add_argument("--dry-run", action="store_true", help="Print the plan without connecting to an emulator")
    args = parser.parse_args()
    try:
        app = package_for(args.tag)
    except ValueError as error:
        parser.error(str(error))
    # Amortize archive transfer for stills, keeping recordings within screenrecord's time limit.
    if args.batch_size is None:
        args.batch_size = 24 if args.record else 48
    interactions = None
    if args.interactions:
        try:
            interactions = json.loads(args.interactions.read_text())["interactions"]
            if (not isinstance(interactions, list) or not interactions or any(
                not isinstance(item, dict) or not re.fullmatch(r"[a-z][a-z0-9-]{0,65}", item.get("id", ""))
                or item.get("scene") not in manifest
                or not ((isinstance(item.get("steps"), list) and 1 <= len(item["steps"]) <= 20
                         and all(isinstance(step, dict) and isinstance(step.get("op"), str) for step in item["steps"]))
                        if "steps" in item else re.fullmatch(r"[a-z][a-z0-9-]{0,65}", item["action"]))
                for item in interactions
            )):
                raise ValueError("invalid interaction map")
            keys = [item["id"] for item in interactions]
            if len(set(keys)) != len(keys) or set(keys) & set(manifest):
                raise ValueError("Interaction IDs must be distinct from scene IDs and each other")
        except (OSError, json.JSONDecodeError, KeyError, TypeError, ValueError) as error:
            parser.error(f"Invalid --interactions map: {error}")
    if set(args.scenes) - set(manifest):
        parser.error("Unknown scene. Select names from parity/scenes.json")
    if not re.fullmatch(r"emulator-[0-9]+", args.serial):
        parser.error("Use an explicit emulator serial")
    if not 1 <= args.batch_size <= 64:
        parser.error("Choose a batch size between 1 and 64")
    if args.record and args.batch_size > 24:
        parser.error("Use at most 24 scenes per recording batch")
    if args.record_name is not None and (
        not args.record or not re.fullmatch(r"[a-z][a-z0-9-]{0,65}", args.record_name)
        or (len(interactions) != 1 if interactions else len(args.scenes) > args.batch_size)
    ):
        parser.error("--record-name needs --record, one batch and a short lowercase name")
    if any(len(set(items)) != len(items) for items in (args.scenes, args.themes, args.variants)):
        parser.error("Duplicate captures requested")
    count = len(interactions or args.scenes) * len(args.themes) * len(args.variants)
    print(f"{count} captures → {args.output}", flush=True)
    if args.dry_run:
        return 0
    if args.record and not shutil.which("ffprobe"):
        parser.error("--record requires ffprobe to verify the recorded time ranges")
    emulator = Emulator(args.serial, args.adb, app)
    failures = 0
    args.output.mkdir(exist_ok=True, parents=True)
    for theme in args.themes:
        with emulator.appearance(theme):
            for variant in args.variants:
                with emulator.configure(variant):
                    suffix = theme + (f"-{variant}" if variant != "default" else "")
                    if interactions:
                        for item in interactions:
                            target = args.output / f"{item['id']}-{suffix}.png"
                            video = None
                            if args.record:
                                name = args.record_name or item["id"]
                                video = args.output.parent / "videos" / f"{name}-{suffix}.mp4"
                            if args.resume and (completed_movie(video, [target]) if video else valid_frame(target)):
                                continue
                            try:
                                emulator.interaction(item, theme, args.output, video, variant)
                            except ERRORS as error:
                                if not args.keep_going:
                                    raise
                                failures += 1
                                print(f"{suffix} {item['id']} failed: {error}", file=sys.stderr)
                        continue
                    for start in range(0, len(args.scenes), args.batch_size):
                        batch = args.scenes[start:start + args.batch_size]
                        print(f"{variant} {theme} · {start + 1}–{start + len(batch)} of {len(args.scenes)}", flush=True)
                        frames = {scene: args.output / f"{scene}-{suffix}.png" for scene in batch}
                        video = None
                        if args.record:
                            name = args.record_name or f"demo-{batch[0]}-to-{batch[-1]}"
                            video = args.output.parent / "videos" / f"{name}-{suffix}.mp4"
                            if args.resume and completed_movie(video, list(frames.values())):
                                continue
                        elif args.resume:
                            frames = {k: path for k, path in frames.items() if not valid_frame(path)}
                        while frames:
                            try:
                                emulator.batch(frames, theme, variant, video)
                                break
                            except ERRORS as error:
                                if not args.keep_going:
                                    raise
                                failures += 1
                                print(f"{variant} {theme} · {batch[0]}–{batch[-1]} failed: {error}", file=sys.stderr)
                                if video or not isinstance(error, PartialCapture):
                                    break
                                # The first missing scene stopped the test. Leave it
                                # for --resume and salvage the rest on a fresh launch.
                                frames = {k: path for k, path in frames.items() if path in error.missing[1:]}
    if failures:
        print(f"{failures} failed batches. Retry with --resume after resolving failures.", file=sys.stderr)
    return int(bool(failures))


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    try:
        raise SystemExit(main())
    except ERRORS as error:
        sys.exit(str(error))
