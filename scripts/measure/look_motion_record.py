#!/usr/bin/env python3
"""Motion clips of two looks' running-turn animations, recorded off a fleet Mac's display at its own frame rate.

  codex look        the composer's Send button morphing into Stop as a turn starts, and back as it ends (cmux#66252:
                    --cmux-motion-morph, 480 ms)
  claude-code look  the running turn's live line counting its tokens as each model call lands
                    (agentPane.display.liveLineTokens = "total", cmux#66383)

The app is a NIGHTLY (or one DMG), launched in a fresh home as tab_switch_frames.App does; its chat runs acpmux's
fake agent (cmux-tui/crates/acpmux/tests/fake_agent.py) with FAKE_CALL_USAGE, so every tick of a "ticking:N:MS"
turn is one model call with its own marked usage, which is what the live line counts. Each look is installed from
this checkout with the app's own `cmux setup install`. CuaDriver records the display (the fleet's granted recorder,
as launch_reveal_record.py), so a clip has every presented frame, not the 1 fps of a screenshot loop.

  cmux-ci run --class exclusive --measurement --label measure --display \
    --script scripts/measure/look_motion_record.py --ref <sha> \
    [--arg=dmg=https://...] --artifact .build/look-motion/report.tgz --timeout 3600

Writes .build/look-motion/{codex-send-stop.mp4, claude-code-live-tokens.mp4, events.json, app.log} and report.tgz.
events.json has each clip's recording start and each prompt's send time (epoch ms), so a reader finds the morph's
frames. Exit 3 when it cannot record (CANNOT ... on stdout), 1 when a step failed.

Leo, 2026-11-27: "and likewise i hope y'all looked at allll the featuresets and animations and whatnot of those apps
to go..."
"""
from __future__ import annotations

import json
import os
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
sys.path.insert(0, str(ROOT / "scripts" / "cmux-next"))

OUT = ROOT / ".build" / "look-motion"
FEED = "https://files-next.cmux.com/nightly-next/appcast-arm64.xml"
# The files host refuses urllib's default agent (403), so every request names this one.
UA = "cmux-look-motion/1"
# The merges the clips show: cmux#66252 (the codex look's Send/Stop morph) and cmux#66383 (liveLineTokens).
NEEDS = {"66252": "689e1b55", "66383": "82ad24d1d"}
AGENT_ID = "look-motion"
FAKE_AGENT = ROOT / "cmux-tui" / "crates" / "acpmux" / "tests" / "fake_agent.py"
LOOKS = {"codex": ("examples/looks/codex/profile", "manaflow-ai/codex-profile"),
         "claude-code": ("examples/looks/claude-code/profile", "manaflow-ai/claude-code-profile")}
EVENTS: dict = {"clips": []}


def say(*parts):
    print("look-motion:", *parts, flush=True)


class Cannot(Exception):
    """Nothing to record with (exit 3)."""


def nightly_dmg(url, into):
    if not url:
        with urllib.request.urlopen(urllib.request.Request(FEED, headers={"Cache-Control": "no-cache", "User-Agent": UA}),
                                    timeout=60) as reply:
            feed = reply.read().decode()
        import re
        found = re.search(r'url="(https://[^"]+-macos-arm64-[0-9]+\.dmg)"', feed)
        if not found:
            raise Cannot("no NIGHTLY DMG in the feed")
        url = found.group(1)
    say("dmg", url)
    EVENTS["dmg"] = url
    path = into / "in.dmg"

    def _fetch(fetch_url: str, target: Path) -> None:
        request = urllib.request.Request(fetch_url, headers={"User-Agent": UA})
        with urllib.request.urlopen(request, timeout=600) as reply, open(target, "wb") as out:
            shutil.copyfileobj(reply, out)

    helper = HERE / "nightly_dmg_cache.py"
    if helper.is_file():
        import importlib.util
        spec = importlib.util.spec_from_file_location("nightly_dmg_cache", helper)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        mod.download_cached_dmg(url, path, fetch=_fetch, log_prefix="look-motion")
    else:
        _fetch(url, path)
    return path


def has_merges(bundle):
    """The bundle's CMUXCommit, and whether it contains both merges (asked of GitHub's compare when this checkout's
    history does not have the commit)."""
    import plistlib
    with open(Path(bundle) / "Contents" / "Info.plist", "rb") as handle:
        commit = plistlib.load(handle).get("CMUXCommit") or ""
    missing = []
    for pr, sha in NEEDS.items():
        known = subprocess.run(["git", "-C", str(ROOT), "merge-base", "--is-ancestor", sha, commit],
                               capture_output=True)
        if known.returncode == 1:
            missing.append(pr)
        elif known.returncode != 0:
            try:
                with urllib.request.urlopen(urllib.request.Request(
                        f"https://api.github.com/repos/manaflow-ai/cmux/compare/{sha}...{commit}",
                        headers={"User-Agent": UA}), timeout=60) as r:
                    status = json.load(r).get("status")
            except OSError as error:
                say(f"cannot tell whether {commit} has #{pr}: {error}")
                continue
            if status not in ("ahead", "identical"):
                missing.append(pr)
    return commit, missing


def agent_wrapper(root):
    """The harness command: acpmux's fake agent with one marked model call's usage after each tick."""
    path = root / "look_motion_agent.py"
    path.write_text("import os, sys\n"
                    "os.environ.setdefault('FAKE_CALL_USAGE', '1500')\n"
                    f"os.execv(sys.executable, [sys.executable, {str(FAKE_AGENT)!r}] + sys.argv[1:])\n")
    return path


class Run:
    def __init__(self, app, bundle, smoke, root):
        import tab_switch_frames as tsf
        self.tsf, self.app, self.bundle, self.root = tsf, app, bundle, root
        bm, icl = tsf.mac_helpers()
        self.acpmux = icl.bundled_acpmux(bundle)
        self.cmux = os.path.join(bundle, "Contents", "Resources", "bin", "cmux")
        self.cli_env = smoke.fresh_env(Path(root), Path(app.socket_path), 2)
        self.cli_env.pop("CMUX_NEXT_LAUNCH_MARKS_FD", None)
        script = agent_wrapper(Path(root))
        for _ in range(6):
            added = app.control.action("agent.harness.add", focus=False, id=AGENT_ID, name=AGENT_ID,
                                       command=sys.executable, args=shlex.quote(str(script)), protocol="acp",
                                       replace="true")
            if "timeout" not in json.dumps(added):
                break
            time.sleep(5)  # test script: the app is still starting; the add goes on, try again
        say("harness", json.dumps(added)[:300])
        socket_path = bm.FakeChats.acpmux_socket(bundle)
        self.env = dict(os.environ, ACPMUX_SOCKET=socket_path)
        read_home = getattr(bm, "acpmux_daemon_home", None)
        home = (read_home(socket_path) if read_home else None) or tsf.daemon_home_for(socket_path,
                                                                                     os.path.join(root, "h"))
        if home:
            self.env["ACPMUX_HOME"] = home
        shown = subprocess.run([self.acpmux, "--help"], capture_output=True, text=True, timeout=60, env=self.env)
        self.new_argvs = tsf.new_session_argvs(shown.stdout + shown.stderr)

    def setup(self, *args):
        done = subprocess.run([self.cmux, "setup", *args], capture_output=True, text=True, timeout=180,
                              env=self.cli_env, cwd=str(ROOT))
        say(f"cmux setup {' '.join(args)}: {done.returncode} {(done.stdout + done.stderr).strip()[-400:]}")
        return done.returncode == 0

    def new(self, text):
        tried = []
        for argv in self.new_argvs:
            made = subprocess.run([self.acpmux, *argv, "-d", "-m", AGENT_ID, text], capture_output=True, text=True,
                                  timeout=180, env=self.env)
            session = self.tsf.session_id(made.stdout)
            if made.returncode == 0 and session:
                return session
            tried.append((made.stdout + made.stderr).strip()[-300:])
        raise RuntimeError("new session: " + " | ".join(tried))

    def open(self, session):
        reply = self.app.control.action("agent.openSessionTab", session=session)
        say("openSessionTab", json.dumps(reply)[:200])

    def clip(self, name, look, prompt, seconds):
        """Install LOOK, open a fresh chat on it, then record SECONDS seconds in which PROMPT starts a turn."""
        path, _ = LOOKS[look]
        if not self.setup("install", str(ROOT / path), "--yes"):
            raise RuntimeError(f"could not install the {look} look")
        time.sleep(3)  # test script: the app applies the installed settings and styles
        session = self.new("hi")
        self.open(session)
        time.sleep(4)  # test script: the chat's first turn ends and its pane settles before the recording
        from tab_switch_capture import CuaSession
        cua = CuaSession()
        cua.open()
        folder = OUT / f"{name}.rec"
        cua.start(str(folder))
        event = {"name": name, "look": look, "prompt": prompt, "record_ms": int(time.time() * 1000)}
        try:
            time.sleep(1.5)  # test script: still frames of the idle composer before the turn
            event["send_ms"] = int(time.time() * 1000)
            sender = subprocess.Popen([self.acpmux, "send", session, prompt], stdout=subprocess.PIPE,
                                      stderr=subprocess.STDOUT, text=True, env=self.env)
            time.sleep(seconds)  # test script: the recording window
            event["stop_ms"] = int(time.time() * 1000)
            video = cua.stop(str(folder))
        finally:
            cua.close()
        try:
            out, _ = sender.communicate(timeout=60)
            event["send"] = (out or "").strip()[-300:]
        except subprocess.TimeoutExpired:
            event["send"] = "still running"
        target = OUT / f"{name}.mp4"
        shutil.move(video, target)
        event["video"] = target.name
        EVENTS["clips"].append(event)
        say("clip", target, json.dumps(event))
        self.setup("remove", LOOKS[look][1], "--yes")


def main(argv):
    if "--in-session" not in argv:
        # The app's window and the recording need the console user's GUI session (as tab-switch.sh runs its harness).
        hop = ROOT / "scripts" / "ci" / "frame-pacing" / "console-session.sh"
        return subprocess.call([str(hop), sys.executable, "-I", str(Path(__file__).resolve()), "--in-session",
                                *argv[1:]])
    args = dict(a.split("=", 1) for a in argv[1:] if "=" in a)
    OUT.mkdir(parents=True, exist_ok=True)
    import tab_switch_frames as tsf
    from tab_switch_capture import CaptureError, preflight
    smoke = tsf.load_smoke()
    root = Path(tempfile.mkdtemp(prefix="lm-", dir="/tmp"))
    app = None
    code = 0
    try:
        preflight()
        dmg = nightly_dmg(args.get("dmg"), root)
        bundle = str(smoke.copy_app_from_dmg(dmg, root))
        commit, missing = has_merges(bundle)
        EVENTS["commit"] = commit
        say("app", bundle, "commit", commit, "missing", missing)
        if missing:
            raise Cannot(f"the app at {commit} lacks {', '.join('#' + m for m in missing)}")
        app = tsf.App(bundle, str(root), smoke)
        app.launch()
        run = Run(app, bundle, smoke, str(root))
        run.clip("codex-send-stop", "codex", "ticking:10:200", 5.0)
        run.clip("claude-code-live-tokens", "claude-code", "ticking:60:200", 15.0)
    except (Cannot, CaptureError, tsf.Unmeasurable) as error:
        print(f"CANNOT {error}", flush=True)
        code = 3
    except Exception as error:  # noqa: BLE001 - the report says which step failed
        print(f"FAILED {type(error).__name__}: {error}", flush=True)
        code = 1
    finally:
        if app is not None:
            app.end()
            try:
                shutil.copy(os.path.join(root, "app.log"), OUT / "app.log")
            except OSError:
                pass
        (OUT / "events.json").write_text(json.dumps(EVENTS, indent=2) + "\n")
        with tarfile.open(OUT / "report.tgz", "w:gz") as tar:
            for item in sorted(OUT.iterdir()):
                if item.suffix in (".mp4", ".json", ".log"):
                    tar.add(item, arcname=item.name)
        shutil.rmtree(root, ignore_errors=True)  # this run's own temp root
    return code


if __name__ == "__main__":
    sys.exit(main(sys.argv))
