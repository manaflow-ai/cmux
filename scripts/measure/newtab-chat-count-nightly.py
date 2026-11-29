#!/usr/bin/env python3
"""How many Cmd-T tabs land as the agent chat view on the published NIGHTLY? (ask-acaf57cddd)

Leo's ask: "the new tab page is sometimes opening as just [the empty chat view] idk some agent chat view?"
The count asked for: "open a new tab 30 times in the nightly with an agent chat tab focused and again with one in
the background, and send me the count of how many land as chat."

One fresh private launch of the newest signed NIGHTLY (crash-notice-nightly.py's fetch). It opens a New Agent Chat
(the chat), then:
  focused:    30 x (newTab from the focused chat, shot, closeTab back to the chat)
  background: newTab once (kept: the chat is in the background now), then 30 x (newTab, shot, closeTab)
The NIGHTLY has no debug.* commands (check-no-bench-hooks.sh), so a shot is classed against two references from
the same launch and window: the chat tab itself (the empty chat view the bug draws) and the kept New Tab tab. The
class is the nearer reference by mean pixel difference over a 64x64 grey thumbnail (sips, no Python imaging).
A shot nearer the chat is counted as "chat". Every shot, its distances and the tab titles (snapshot.get) are kept in
.build/newtab-chat-count/ for a person to check.
Run: cmux-ci run --class exclusive --label measure --display --script scripts/measure/newtab-chat-count-nightly.sh
  --ref SHA --artifact .build/newtab-chat-count/report.tgz
"""
from __future__ import annotations

import importlib.util
import json
import os
from pathlib import Path
import shutil
import signal
import struct
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / ".build/newtab-chat-count"
TRIES = int(os.environ.get("NTCC_TRIES", "30"))


def module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    value = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(value)
    return value


crash = module("crash_notice_nightly", ROOT / "scripts/measure/crash-notice-nightly.py")
hv = module("hot_verify", ROOT / "scripts/cmux-next/hot-verify.py")


def thumb(png: Path) -> list[int] | None:
    """A 64x64 grey thumbnail of `png` (sips to a 24/32-bit BMP, read here); None when sips fails."""
    bmp = png.with_suffix(".bmp")
    done = subprocess.run(["sips", "-z", "64", "64", "-s", "format", "bmp", str(png), "--out", str(bmp)],
                          capture_output=True, timeout=60)
    if done.returncode != 0 or not bmp.exists():
        return None
    data = bmp.read_bytes()
    offset = struct.unpack_from("<I", data, 10)[0]
    width, height = struct.unpack_from("<ii", data, 18)
    bits = struct.unpack_from("<H", data, 28)[0]
    step = bits // 8
    row = (width * step + 3) & ~3
    grey = []
    for y in range(abs(height)):
        for x in range(width):
            b, g, r = data[offset + y * row + x * step: offset + y * row + x * step + 3]
            grey.append((r * 299 + g * 587 + b * 114) // 1000)
    return grey


def distance(a: list[int] | None, b: list[int] | None) -> float | None:
    if not a or not b or len(a) != len(b):
        return None
    return sum(abs(x - y) for x, y in zip(a, b)) / len(a)


def titles(sock: str) -> list[str]:
    topology = hv.rpc(sock, "snapshot.get", timeout=10).get("topology") or {}
    out = []
    for workspace in topology.get("workspaces") or []:
        for screen in (workspace or {}).get("screens") or []:
            for pane in (screen or {}).get("panes") or []:
                for tab in (pane or {}).get("tabs") or []:
                    if isinstance(tab, dict):
                        mark = "*" if tab.get("id") == pane.get("selected_tab") else ""
                        out.append(f"{mark}{tab.get('kind')}:{tab.get('title')}")
    return out


def main() -> int:
    OUT.mkdir(parents=True, exist_ok=True)
    result: dict = {"tries": TRIES}
    work = Path(tempfile.mkdtemp(prefix="ntcc-"))
    launch = None
    try:
        app, selected = crash.fetch(work)
        result.update(build=selected["build"], version=selected.get("version"), commit=selected.get("commit"))
        print("NTCC app " + json.dumps(result), flush=True)
        env = module("app_launch_env", ROOT / "scripts/cmux-next/app_launch_env.py").launch_env(os.environ)
        env = {k: v for k, v in env.items()
               if not k.startswith(("CMUX_UITEST_", "CMUX_DOGFOOD_", "CMUX_GITHUB_TEST_", "CMUX_AUTH_"))}
        (work / "state").mkdir()
        (work / "cmux-next.json").write_text(json.dumps({"browser": {"defaultEngine": "webkit"}}) + "\n")
        launch = crash.Launch(app, work, env)
        sock = launch.values["CMUX_NEXT_SOCKET_PATH"]
        time.sleep(6)

        def act(action: str, args: dict | None = None, settle: float = 2.0) -> dict:
            answer = hv.rpc(sock, "action.run", {"action": action, "focus": True, **({"args": args} if args else {})})
            time.sleep(settle)
            return answer

        def shoot(name: str) -> tuple[Path, list[int] | None]:
            path = OUT / f"{name}.png"
            try:
                hv.Shooter()(launch.pid, path)
            except Exception:  # noqa: BLE001
                subprocess.run(["screencapture", "-x", str(path)], capture_output=True, timeout=30)
            return path, thumb(path)

        act("palette.newAgentChat", settle=4.0)
        _, chat_ref = shoot("ref-chat")
        result["ref_chat_titles"] = titles(sock)

        def loop(mode: str, newtab_ref: list[int] | None) -> dict:
            rows, chat = [], 0
            for index in range(1, TRIES + 1):
                act("newTab", settle=1.5)
                path, grey = shoot(f"{mode}-{index:02d}")
                to_chat, to_newtab = distance(grey, chat_ref), distance(grey, newtab_ref)
                lands_chat = to_chat is not None and to_newtab is not None and to_chat < to_newtab
                chat += lands_chat
                rows.append({"i": index, "shot": path.name, "to_chat": to_chat, "to_newtab": to_newtab,
                             "chat": lands_chat, "tabs": titles(sock)})
                print(f"NTCC {mode} {index} chat={lands_chat} d_chat={to_chat} d_newtab={to_newtab}", flush=True)
                act("closeTab", settle=1.0)
            return {"chat": chat, "of": TRIES, "rows": rows}

        # The New Tab reference: a Cmd-T from the chat, kept; it also puts the chat in the background.
        act("selectSurfaceByNumber", {"index": 1}, settle=1.0)
        act("newTab", settle=3.0)
        _, newtab_ref = shoot("ref-newtab")
        result["ref_newtab_titles"] = titles(sock)
        result["refs_apart"] = distance(chat_ref, newtab_ref)
        result["background"] = loop("background", newtab_ref)
        act("selectSurfaceByNumber", {"index": 1}, settle=1.5)
        result["focused"] = loop("focused", newtab_ref)
        print(f"NTCC COUNT focused={result['focused']['chat']}/{TRIES} background={result['background']['chat']}/{TRIES}"
              f" refs_apart={result['refs_apart']}", flush=True)
    except Exception as error:  # noqa: BLE001
        result["error"] = f"{type(error).__name__}: {error}"[:300]
        print("NTCC error " + result["error"], flush=True)
    finally:
        if launch and launch.launcher.poll() is None:
            launch.end(signal.SIGTERM)
        shutil.rmtree(work, ignore_errors=True)  # this run alone made it
    (OUT / "result.json").write_text(json.dumps(result, indent=2) + "\n")
    return 0 if not result.get("error") else 2


if __name__ == "__main__":
    raise SystemExit(main())
