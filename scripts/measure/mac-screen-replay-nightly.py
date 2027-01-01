#!/usr/bin/env python3
"""The newest NEXT NIGHTLY's viewer Decode + Present with no host (goal screen-share-viewer-present).

On one Mac, no sign-in, no peer: download the newest NIGHTLY from the arm64 feed (the same checks as
accounts-nightly-launch.py), launch a private copy in the background (its own state root and control socket,
no activation, a second instance beside any app already running), make a test movie, and play it through a
Screen Sharing tab's own decoder and presenter with `cmux app mac-screen-replay` (cmux#64138). The last line
is `MAC_SCREEN_REPLAY {json}`: the command's report plus the NIGHTLY's build and commit and the movie's
name, which cmuxterm-hq's `screen_share_fast_receipt.py extract --format replay` reads as one replay run.

The movie: `movie=PATH` replays that file (a recording the Screen Sharing toolbar's Record wrote); without
it ffmpeg encodes 10 s of moving test pattern (testsrc2) at 1920x1080, 60 fps, H.264 through VideoToolbox,
the codec and rate a share streams; on a Mac with no ffmpeg, scripts/measure/screen-share-test-movie.swift
(AVFoundation, built with the Mac's own swiftc) writes the same size, rate, codec and bitrate. Arguments are key=value: build=NUMBER, movie=PATH, frames=1-120,
window=default|zoomed (zoomed runs the app's Window > Zoom, `action run zoomWindow`, before the replay, the ceiling's
cut 1: a screen-sized window measured about 6 ms of present against 23 to 41 in a small one; the report's `window`
keeps the mode and each tab's `window_frame_points` so a run says which window it measured).
Everything it makes lives in one mktemp folder it removes at exit.
"""
from __future__ import annotations

import importlib.util
import json
import os
import re
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
FEED = "https://files-next.cmux.com/nightly-next/appcast-arm64.xml"
MARK = "MAC_SCREEN_REPLAY"
# The generated movie: a share's codec and rate, moving content so every frame decodes as new.
TEST_MOVIE = "testsrc2-1920x1080-60fps-h264-10s.mp4"
TEST_SIZE, TEST_FPS, TEST_SECONDS, TEST_BITRATE = "1920x1080", 60, 10, "20M"
FFMPEG = ("/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg")
# The movie with no ffmpeg: the same size, rate, codec and bitrate, drawn and encoded by AVFoundation.
SWIFT_MOVIE = ROOT / "scripts/measure/screen-share-test-movie.swift"
SWIFT_TEST_MOVIE = "cgpattern-1920x1080-60fps-h264-10s.mp4"


def module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    value = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(value)
    return value


def run(argv, **kwargs):
    return subprocess.run(argv, check=True, timeout=kwargs.pop("timeout", 120), **kwargs)


def parse_args(argv: list[str]) -> dict[str, str]:
    args = {}
    for arg in argv:
        key, sep, value = arg.partition("=")
        if key not in ("build", "movie", "frames", "window") or not sep or not value:
            raise RuntimeError("arguments are build=NUMBER, movie=PATH, frames=1-120, window=default|zoomed")
        args[key] = value
    if args.get("window", "default") not in ("default", "zoomed"):
        raise RuntimeError("window is default or zoomed")
    frames = args.get("frames", "120")
    if not frames.isdigit() or not 1 <= int(frames) <= 120:
        raise RuntimeError("frames is 1 to 120 (the app keeps its last 120 frames' timings)")
    return args


def ffmpeg_argv(ffmpeg: str, out: Path, encoder: str = "h264_videotoolbox") -> list[str]:
    return [ffmpeg, "-v", "error", "-y", "-f", "lavfi", "-i", f"testsrc2=size={TEST_SIZE}:rate={TEST_FPS}",
            "-t", str(TEST_SECONDS), "-c:v", encoder, "-b:v", TEST_BITRATE, "-pix_fmt", "yuv420p",
            "-movflags", "+faststart", str(out)]


def swift_movie_argvs(work: Path, out: Path) -> list[list[str]]:
    """Build the AVFoundation encoder with the Mac's swiftc, then run it: the size, rate and length of the ffmpeg movie."""
    tool = work / "screen-share-test-movie"
    width, height = TEST_SIZE.split("x")
    return [["xcrun", "swiftc", "-O", str(SWIFT_MOVIE), "-o", str(tool)],
            [str(tool), str(out), width, height, str(TEST_FPS), str(TEST_SECONDS)]]


def make_swift_movie(work: Path) -> Path:
    out = work / SWIFT_TEST_MOVIE
    for argv in swift_movie_argvs(work, out):
        done = subprocess.run(argv, capture_output=True, text=True, timeout=300)
        if done.returncode != 0:
            tail = (done.stderr or done.stdout).strip().splitlines()[-1:] or ["no output"]
            raise RuntimeError(f"no ffmpeg on this Mac, and the AVFoundation test movie failed: {tail[0]} (pass movie=PATH)")
    if not out.is_file():
        raise RuntimeError("no ffmpeg on this Mac, and the AVFoundation test movie wrote no file (pass movie=PATH)")
    return out


def make_movie(work: Path) -> Path:
    ffmpeg = shutil.which("ffmpeg") or next((p for p in FFMPEG if os.access(p, os.X_OK)), None)
    if not ffmpeg:
        return make_swift_movie(work)
    out = work / TEST_MOVIE
    for encoder in ("h264_videotoolbox", "libx264"):
        if subprocess.run(ffmpeg_argv(ffmpeg, out, encoder), capture_output=True, timeout=180).returncode == 0:
            return out
    raise RuntimeError("ffmpeg could not encode the test movie with h264_videotoolbox or libx264")


def tail(proc: subprocess.CompletedProcess, limit: int = 300) -> str:
    """A command's stderr and stdout ends, one line each, so a failure says what the app answered."""
    parts = [f"{name}={(text or '').strip()[-limit:]}" for name, text in (("stderr", proc.stderr), ("stdout", proc.stdout))
             if (text or "").strip()]
    return " ".join(parts).replace("\n", " ") or "no output"


def tab_from(stdout: str) -> str | None:
    """The tab `tab new-mac-screen --json` names, if it names one.

    With no --device it opens the Screen Sharing home page and carries `tab` only when the app lists the tab it
    opened (scripts/measure/screen-share-replay.sh reads it the same way); NIGHTLY 4624602551001 on a fleet Mac,
    2026-11-29, answered exit 0 with none, and the replay stopped before it played a frame."""
    try:
        value = json.loads(stdout or "")
    except ValueError:
        return None
    tab = value.get("tab") if isinstance(value, dict) else None
    return str(tab) if tab else None


def replay_argv(cli: str, tab: str | None, movie: Path, frames: str) -> list[str]:
    """`app mac-screen-replay`, into the opened tab when the app named it, else the one it picks (mac_screen.replay)."""
    return [cli, "app", "mac-screen-replay", *(["--tab", tab] if tab else []), "--path", str(movie),
            "--frames", frames, "--json"]


def replay_once(cli: str, cli_env: dict, tab: str | None, movie: Path, frames: str):
    """One `app mac-screen-replay` run: its report (a dict; a non-JSON answer as ok false with its output) and process."""
    proc = subprocess.run(replay_argv(cli, tab, movie, frames), env=cli_env, capture_output=True, text=True, timeout=200)
    try:
        report = json.loads(proc.stdout)
    except ValueError:
        report = None
    if isinstance(report, dict):
        return report, proc
    report = {"ok": False, "error": tail(proc)}
    try:
        error = json.loads(proc.stderr)
    except ValueError:
        error = None
    if isinstance(error, dict) and isinstance(error.get("code"), str):
        report["error_code"] = error["code"]
    return report, proc


def tab_refs(row: dict) -> list[str]:
    ids = [row.get(key) for key in ("store_tab", "tab")]
    return list(dict.fromkeys(value for value in ids if isinstance(value, str) and value))


def retry_tabs(report: dict) -> list[str]:
    """The ids to `tab ID focus` before replaying once more, the store tab first: a replay that played into a tab
    but put no frame on glass.

    `tab focus` resolves the store tab id (tab_...), not the page key: every 11-29/11-30 fleet run (three Macs,
    NIGHTLYs 4632599195001 and 4635901076201) focused `local-page:mac-screen:UUID` first, got "no tab
    matches", replayed into a pane nobody drew, and read frames_presented 0 with window_on_primary_display false."""
    if report.get("ok") is True and isinstance(report.get("decode_present_ms"), dict):
        return []
    return tab_refs(report)


def fresh_screen_rows(stdout: str) -> list | None:
    """Return the tabs only when the app supplied a fresh state response."""
    try:
        state = json.loads(stdout or "")
    except ValueError:
        return None
    if not isinstance(state, dict) or state.get("pending") or state.get("cached_age_ms") is not None:
        return None
    rows = state.get("tabs")
    return rows if isinstance(rows, list) else None


def screen_tab_refs(rows: list, tab: str | None) -> list[str]:
    if tab is None and len(rows) != 1:
        return []
    candidates = [
        row for row in rows if isinstance(row, dict)
        and (tab is None or tab in (row.get("tab"), row.get("store_tab")))
    ]
    return tab_refs(candidates[0]) if len(candidates) == 1 else []


def state_retry_tabs(stdout: str, tab: str | None) -> list[str]:
    """A fresh state read can identify the tab when a replay timeout returned no ids."""
    return screen_tab_refs(fresh_screen_rows(stdout) or [], tab)


def resolve_opened_screen_tab(cli_run, opened: subprocess.CompletedProcess, receipt: dict) -> str | None:
    """Verify an acknowledged open with no tab and retry once from a fresh window if needed."""
    tab = tab_from(opened.stdout)
    if tab:
        return tab
    try:
        reply = json.loads(opened.stdout)
    except ValueError:
        return None
    if (not isinstance(reply, dict) or reply.get("action") != "macScreen.open"
            or reply.get("ran") is not True or reply.get("created") != []):
        return None

    def read_rows(key: str) -> list | None:
        screens = cli_run("app", "mac-screens", "--json")
        rows = fresh_screen_rows(screens.stdout) if screens.returncode == 0 else None
        receipt[key] = {"exit": screens.returncode, "fresh_tab_count": len(rows) if rows is not None else None}
        return rows

    rows = read_rows("state")
    if rows == []:
        window = cli_run("app", "new-window", "--json")
        receipt["new_window"] = {"exit": window.returncode, "out": tail(window, 160)}
        if window.returncode != 0:
            raise RuntimeError(f"app new-window exited {window.returncode} after an empty Screen Sharing open: {tail(window)}")
        retried = cli_run("tab", "new-mac-screen", "--json")
        receipt["retry"] = {"exit": retried.returncode, "out": tail(retried)}
        if retried.returncode != 0:
            raise RuntimeError(f"tab new-mac-screen exited {retried.returncode} after creating a window: {tail(retried)}")
        tab = tab_from(retried.stdout)
        if tab:
            return tab
        rows = read_rows("retry_state")
    refs = screen_tab_refs(rows or [], None)
    return refs[0] if refs else None


def window_tab(stdout: str) -> str | None:
    """From `app mac-screens --json`: the first Screen Sharing tab whose pane has a window (one that can present)."""
    try:
        rows = json.loads(stdout or "").get("tabs", [])
    except (ValueError, AttributeError):
        return None
    for row in rows if isinstance(rows, list) else []:
        if isinstance(row, dict) and row.get("window_id") and row.get("tab"):
            return str(row["tab"])
    return None


DIAG_KEYS = ("tab", "window_id", "window_on_primary_display", "window_visible", "window_occluded",
             "window_on_active_space", "window_miniaturized", "app_active")


def diag(stdout: str) -> list[dict]:
    """Why a pane got no present time: each Screen Sharing tab's window facts from `app mac-screens --json`."""
    try:
        rows = json.loads(stdout or "").get("tabs", [])
    except (ValueError, AttributeError):
        return []
    return [{k: r.get(k) for k in DIAG_KEYS} for r in rows if isinstance(r, dict)][:6] if isinstance(rows, list) else []


def window_frames(stdout: str) -> list:
    """Each Screen Sharing tab's window frame from `app mac-screens --json` (which window a run measured)."""
    try:
        rows = json.loads(stdout)
    except ValueError:
        return []
    rows = rows.get("screens", rows.get("tabs", [])) if isinstance(rows, dict) else rows
    return [{"tab": r.get("tab"), "window_frame_points": r.get("window_frame_points")}
            for r in rows if isinstance(r, dict)] if isinstance(rows, list) else []


# Defense-in-depth alongside CMUX_DISABLE_AUTO_UPDATE=1 for older NIGHTLY builds passed via build=N:
# NSUserDefaults argument domain turns Sparkle checks off for this launch alone without writing host defaults.
SELF_UPDATE_OFF_ARGS = ("-SUEnableAutomaticChecks", "NO", "-SUAutomaticallyUpdate", "NO")


def launch_command(app: Path, values: dict[str, str]) -> list[str]:
    """`/usr/bin/open` command for the private NIGHTLY instance with Sparkle/auto-update suppressed."""
    command = ["/usr/bin/open", "-W", "-g", "-n"]
    for key, value in values.items():
        command += ["--env", f"{key}={value}"]
    return command + [str(app), "--args", *SELF_UPDATE_OFF_ARGS]


def launch_values(socket: str, state: Path, config: Path) -> dict[str, str]:
    """Private-instance launch env; CMUX_DISABLE_AUTO_UPDATE keeps Sparkle from updating/quitting mid-replay."""
    return {"CMUX_NEXT_SOCKET_PATH": socket, "CMUX_NEXT_STATE_ROOT": str(state),
            "CMUX_NEXT_CONFIG_FILE": str(config), "CMUX_NEXT_ALLOW_SECOND_INSTANCE": "1",
            "CMUX_NEXT_NO_ACTIVATE": "1", "CMUX_DISABLE_AUTO_UPDATE": "1"}


def result_line(report: dict, selected: dict, movie: str) -> str:
    """The one line the receipt reads: the replay's report with which NIGHTLY and which movie."""
    return f"{MARK} " + json.dumps({**report, "nightly_build": selected.get("build"),
                                    "nightly_commit": selected.get("commit"), "recording": movie},
                                   sort_keys=True)


def detach_mount(mount: Path, attempts: int = 5, base_delay: float = 0.5, runner=subprocess.run, sleeper=time.sleep) -> bool:
    """Detach a mounted DMG with backoff and a final -force fallback.

    macOS Spotlight/MDS or fseventsd can transiently hold a freshly mounted DMG
    busy right after ``ditto`` finishes, causing ``hdiutil detach`` to exit 16
    (Resource busy) even though our process has already closed every handle.
    """
    last_rc = 0
    for idx in range(attempts):
        cmd = ["hdiutil", "detach", str(mount)]
        if idx == attempts - 1:
            cmd = ["hdiutil", "detach", "-force", str(mount)]
        try:
            proc = runner(cmd, capture_output=True, timeout=30)
            last_rc = proc.returncode
        except (OSError, subprocess.TimeoutExpired):
            last_rc = 1
        if last_rc == 0:
            return True
        if idx + 1 < attempts:
            sleeper(base_delay * (2 ** idx))
    return False



def download_cached_dmg(url: str, dest: Path) -> None:
    """Download an immutable versioned NIGHTLY DMG via the shared host cache."""
    cache = module("nightly_dmg_cache", Path(__file__).resolve().parent / "nightly_dmg_cache.py")
    cache.download_cached_dmg(
        url,
        dest,
        fetch=lambda u, target: run(["curl", "-fsSL", "--max-time", "600", "-o", str(target), u], timeout=620),
        log_prefix=MARK,
    )


def main() -> int:
    work = Path(tempfile.mkdtemp(prefix="mac-screen-replay-"))
    status, launcher, owned_pid, mounted, selected = 1, None, None, False, {}
    cli, cli_env = None, None
    tab_open = None
    try:
        args = parse_args(sys.argv[1:])
        launch = module("accounts_nightly_launch", ROOT / "scripts/measure/accounts-nightly-launch.py")
        run(["curl", "-fsSL", "--max-time", "60", "-o", str(work / "feed.xml"), FEED])
        selected = launch.pick_feed((work / "feed.xml").read_bytes(), args.get("build", ""))
        download_cached_dmg(selected["url"], work / "nightly.dmg")
        artifact = module("nightly_artifact", ROOT / "scripts/ci/nightly_next_artifact_check.py")
        selected["sha256"] = artifact.check_dmg(work / "nightly.dmg", selected["length"], selected["signature"])
        mount = work / "mount"
        mount.mkdir()
        run(["hdiutil", "attach", str(work / "nightly.dmg"), "-nobrowse", "-readonly", "-mountpoint", str(mount)],
            stdout=subprocess.DEVNULL)
        mounted = True
        apps = list(mount.glob("*.app"))
        if len(apps) != 1:
            raise RuntimeError("expected exactly one app in the NIGHTLY DMG")
        app = (work / "cmux NIGHTLY.app").resolve()
        run(["ditto", str(apps[0]), str(app)], timeout=300)
        if not detach_mount(mount):
            raise RuntimeError(f"hdiutil detach failed for {mount}")
        mounted = False
        (work / "nightly.dmg").unlink()
        with (app / "Contents/Info.plist").open("rb") as handle:
            meta = plistlib.load(handle)
        if meta.get("CFBundleIdentifier") != "com.cmuxterm.app.nightly" or str(meta.get("CFBundleVersion")) != selected["build"]:
            raise RuntimeError("app identity/build does not match the feed")
        selected["commit"] = meta.get("CMUXCommit")
        run(["codesign", "--verify", "--deep", "--strict", str(app)])
        movie = Path(args["movie"]).expanduser().resolve() if args.get("movie") else make_movie(work)
        if not movie.is_file():
            raise RuntimeError("movie= names no file")
        state = work / "state"
        state.mkdir()
        socket = str(work / "control.sock")
        if len(os.fsencode(socket)) > 103:
            raise RuntimeError("private control socket path exceeds the macOS limit")
        config = work / "cmux-next.json"
        config.write_text("{}\n")
        env = module("app_launch_env", ROOT / "scripts/cmux-next/app_launch_env.py").launch_env(os.environ)
        env = {k: v for k, v in env.items() if not k.startswith(("CMUX_UITEST_", "CMUX_DOGFOOD_", "CMUX_GITHUB_TEST_", "CMUX_AUTH_"))}
        values = launch_values(socket, state, config)
        launcher = subprocess.Popen(launch_command(app, values), env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        cli = str(app / "Contents/Resources/bin/cmux")
        cli_env = {**env, **values, "CMUX_SOCKET_PATH": socket}
        deadline = time.monotonic() + 90
        while time.monotonic() < deadline and owned_pid is None:
            if launcher.poll() is not None:
                raise RuntimeError("NIGHTLY exited before its private socket was ready")
            reply = subprocess.run([cli, "app", "identify", "--json"], env=cli_env, capture_output=True, text=True, timeout=10)
            try:
                identity = json.loads(reply.stdout)
            except ValueError:
                identity = {}
            if identity.get("app_bundle_path") == str(app) and isinstance(identity.get("pid"), int):
                owned_pid = identity["pid"]
            else:
                time.sleep(1)
        if owned_pid is None:
            raise RuntimeError("NIGHTLY did not identify its exact private app path within 90 seconds")

        def cli_run(*argv):
            return subprocess.run([cli, *argv], env=cli_env, capture_output=True, text=True, timeout=30)

        tab = cli_run("tab", "new-mac-screen", "--json")
        tab_open = {"exit": tab.returncode, "out": tail(tab)}
        if tab.returncode != 0:
            raise RuntimeError(f"tab new-mac-screen exited {tab.returncode}: {tail(tab)}")
        tab_id = resolve_opened_screen_tab(cli_run, tab, tab_open)
        mode = args.get("window", "default")
        zoom = None
        if mode == "zoomed":
            if tab_id:
                cli_run("tab", tab_id, "focus")
            got = cli_run("action", "run", "zoomWindow")
            zoom = {"exit": got.returncode, "out": tail(got, 160)}
            time.sleep(2)  # the zoom animates; replay once the window holds its new frame
        report, replay = replay_once(cli, cli_env, tab_id, movie, args.get("frames", "120"))
        again = retry_tabs(report)
        if again or report.get("error_code") == "app_unreachable":
            screens = cli_run("app", "mac-screens", "--json")
            first = {k: report.get(k) for k in ("error", "error_code", "frames_presented", "window_on_primary_display")}
            first["tabs"] = diag(screens.stdout)
            first["state_exit"] = screens.returncode
            if not again and screens.returncode == 0:
                again = state_retry_tabs(screens.stdout, tab_id)
            if not again:
                report["viewer_state_after_error"] = first
        if again:
            # An automation open can leave the tab unselected. Wake the display, select the store tab
            # and replay into a tab with a window. The fresh state read above also covers an unreachable
            # replay response that carried no tab ids.
            subprocess.Popen(["caffeinate", "-u", "-t", "5"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            focus = {}
            for tab_ref in again:
                got = cli_run("tab", tab_ref, "focus")
                focus[tab_ref] = {"exit": got.returncode, "out": tail(got, 160)}
            time.sleep(3)
            into = window_tab(cli_run("app", "mac-screens", "--json").stdout)
            if into is None:
                cli_run("app", "new-window")
                time.sleep(3)
                cli_run("tab", "new-mac-screen", "--json")
                time.sleep(3)
                into = window_tab(cli_run("app", "mac-screens", "--json").stdout)
            report, replay = replay_once(cli, cli_env, into or again[-1], movie, args.get("frames", "120"))
            retry = {"first": first, "focus": focus, "into": into}
            if not (report.get("ok") is True and isinstance(report.get("decode_present_ms"), dict)):
                retry["tabs"] = diag(cli_run("app", "mac-screens", "--json").stdout)
            report.setdefault("retry", retry)
        report.setdefault("tab_open", tab_open)
        screens = cli_run("app", "mac-screens", "--json")
        report["window"] = {"mode": mode, "zoom": zoom, "frames": window_frames(screens.stdout)}
        print(result_line(report, selected, movie.name), flush=True)
        status = 0 if replay.returncode == 0 and isinstance(report, dict) and report.get("ok") is True else 1
    except Exception as error:
        reason = str(error) if type(error) is RuntimeError else f"{type(error).__name__}: {str(error)[:200]}"
        failure = {"ok": False, "error": reason}
        if tab_open is not None:
            failure["tab_open"] = tab_open
        print(result_line(failure, selected, ""), flush=True)
    finally:
        cleanup_ok = True
        if owned_pid and cli and cli_env:
            try:
                check = subprocess.run([cli, "app", "identify", "--json"], env=cli_env, capture_output=True, text=True, timeout=10)
                identity = json.loads(check.stdout)
                if identity.get("pid") == owned_pid and identity.get("app_bundle_path") == cli.rsplit("/Contents/", 1)[0]:
                    os.kill(owned_pid, signal.SIGTERM)  # the private copy this run launched, nothing else
                else:
                    cleanup_ok = False
            except (OSError, subprocess.TimeoutExpired, ValueError):
                cleanup_ok = False
        if launcher:
            try:
                launcher.wait(timeout=30)
            except subprocess.TimeoutExpired:
                cleanup_ok = False
                launcher.terminate()  # only our open -W helper
        if mounted:
            try:
                cleanup_ok &= detach_mount(work / "mount")
            except (OSError, subprocess.TimeoutExpired):
                cleanup_ok = False
        if cleanup_ok:
            shutil.rmtree(work, ignore_errors=True)  # this run alone made this mktemp folder
        else:
            status = status or 1
    return status


if __name__ == "__main__":
    raise SystemExit(main())
