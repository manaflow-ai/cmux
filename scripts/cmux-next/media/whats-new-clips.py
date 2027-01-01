#!/usr/bin/env python3
"""Record each What's New item's clip: the feature in use, cropped to where it happens.

    whats-new-clips.py record ID [--sha SHA | --job JOB] [--out FILE]   capture on the fleet, then render
    whats-new-clips.py render ID --capture DIR [--out FILE]             a capture folder to the clip
    whats-new-clips.py publish ID FILE                                  upload it and point the item at it
    whats-new-clips.py check                                            every spec and clip line is valid
    whats-new-clips.py plan --base SHA --head SHA --out PLAN --tours DIR  what the nightly tour records
    whats-new-clips.py write-tours --plan PLAN --tours DIR              a plan's tours, from this checkout
    whats-new-clips.py tours --plan PLAN --role ROLE --dir DIR [--before SHA]  the planned tours of one role
    whats-new-clips.py publish-auto --plan PLAN --results DIR           render those, upload them
    whats-new-clips.py iphone-runs --plan PLAN                          the planned iPhone clips, one per line
    whats-new-clips.py no-build --log LOG --commit SHA                  whether that before's app does not compile
    whats-new-clips.py record-iphone ID --simctl-set DIR --udid U --bundle-id B --app APP --out DIR
                                                                        one on a booted simulator (fleet step)

Leo, 2026-10-24: "I also think the What's New video is kind of, uh, it's like you're not even
showing anything properly off. It's just sort of weird." The nightly reel (reel.py) strings whole
windows of each pull request's tour together; this gives each What's New item (a highlight,
release-notes/next/highlights/ID.md) its own short loop that shows that one feature being used.

A clip's spec is release-notes/next/clips/ID.json:

    {
      "caption": "Right-click a workspace and archive it: it moves to the end of its group.",
      "frameInterval": 0.25,
      "settings": {...}, "launch_args": [...],
      "steps": [{"title": "Three workspaces", "rpc": {...}, "wait": 1},
                {"title": "Archive one", "cmux": [...], "wait": 1.5, "clip": true}],
      "crop": [0, 0, 0.32, 0.62]
    }

- `caption` says what you can now do; it is the clip's alt text and the panel shows it under the
  clip (the highlight's title stays the item's title).
- `settings`, `launch_args`, `env`, `frameInterval` and `steps` are a `cmux-ci capture` state (tour.py's
  step format). Steps without `"clip": true` set the scene up and are not in the clip; the clip runs
  from the first clip step's first frame to the frame the step after the last clip step starts at
  (or the stills), plus the frame before, so the clip opens on the state before the feature acts.
- `crop` is the part of the window that matters, as fractions of its width and height
  (x, y, w, h). Never the whole window: the panel shows a clip a few hundred points wide.
- `menus: true` records the app's open native menus as well (tour.py's `menus`): a popup menu is its own
  window, which a recording of the main window alone leaves out. Only for a clip of a menu.
- `hold` (default HOLD seconds) keeps the last frame up before the loop starts over, and `lead`
  (default LEAD) the first one, so the eye finds the starting state.

`record` runs `cmux-ci capture SHA --state SPEC --video` (the fleet builds the DEV app for SHA,
drives it on a capture mini, and its text recognition reads every frame for private names; nothing
builds or runs on this Mac), then `render`. `render` crops the clip's frames, plays them at their
own pace, and writes an animated WebP that loops (the app shows WebP and no video in the panel,
ReleaseMediaStore). A clip must last MIN_SECONDS to MAX_SECONDS, fit MAX_BYTES, and change: a
clip whose frames are all alike is refused, since an idle window shows nothing. `publish` puts it
on the pr-media branch at whats-new/ID/<sha12>.webp (scripts/pr-media.py's privacy check reads
every frame first) and writes `clip: URL | SHA256` into the highlight, which release-notes.py
carries into the signed notes.

With no person: cmux-next-media.yml's nightly tour (a push to nightly-next) builds the previous
nightly tip and the new one. `plan` (run on Linux by the route job, so a tip whose only change is a
highlight and its spec still gets a Mac) lists the New and Improved highlights that have a spec, no
`clip:` line and a role not published yet (an Improved one with a `clip:` line too, for its before
alone: the line is its after): the ones the new tip adds, then the ones added in the
CLIP_REANNOUNCE_DAYS before it (an earlier tour left them waiting, or their spec came later), and
last the ones whose tour already failed with the same spec (publish-auto's whats-new/ID/
clip-auto-ROLE.failed.json marker), at most PLAN_LIMIT. The tour job writes each spec as a tour.py tour (`write-tours`) and runs them on the
new tip's app (the clip) and, for an improvement, on the app of the commit before its highlight (its
before): the previous tip's for the ones the tip adds, and for the earlier ones one older app they all
share, the newest nightly-next tip a nightly built at or before the parent of the oldest of their
highlight commits (nightly_tips; the parent itself when none is found), which predates every one of their
changes and is known to build (PLAN_EXTRA_BEFORES: one extra app a tour). A row with only a before to
record on a Mac app costs one short tour on an app the tour builds anyway, so it counts against
PLAN_BEFORE_ONLY, not PLAN_LIMIT. `publish-auto` renders each from the tour's capture.mov (or its stills), checks it
and puts it at whats-new/ID/clip-auto-ROLE.webp, where release-notes.py finds it with no write back
to the highlight; a role whose tour never ran (its app did not build) gets no failure marker. Those publish after the nightly is cut, so the highlight rides along with the
next one (release-notes.py late_pictures).

An iPhone highlight has no Mac window to tour: its spec says `"app": "iphone"` and its scene is the
iPhone app's own DEBUG launch arguments and demo drivers (`launch_args`, e.g. `-cmux-mobile-demo`
NAME, and `env`, CMUX_MOBILE_* variables), on mock data. Its steps take only `title`, `wait`, `clip`
and `openurl` (a link the simulator opens), since nothing taps the screen; the demo driver moves it.
`crop` is a part of the phone's screen. `plan` writes no tour for it, and the media workflow plans
only Mac specs (`--app mac`): cmux-next-iphone-clips.yml plans the iPhone ones (`--app iphone`) on
the same nightly push and hands each one to a fleet simulator step (cmux-next-ios-sim.sh clips: the app at
the tip and, for an improvement, at its before commit, one simulator), which runs `record-iphone`:
`simctl io recordVideo` while the app runs the scene, and a tour folder like tour.py's (manifest.json
with each step's time, capture.mp4), so `publish-auto` renders and publishes it the same way.

Encoding needs ffmpeg and img2webp (Homebrew `webp`, apt `webp`).
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from typing import Any

ROOT = Path(__file__).resolve().parents[3]
HIGHLIGHTS = ROOT / "release-notes/next/highlights"
SPECS = ROOT / "release-notes/next/clips"
# pr-capture's last line: "stills: DIR/light.png DIR/dark.png [video: ...]".
STILLS = re.compile(r"stills: (?P<dir>/\S+)/light\.png ")
REPO = "manaflow-ai/cmux"
BRANCH = "pr-media"
URL_PREFIX = f"https://raw.githubusercontent.com/{REPO}/{BRANCH}/whats-new/"
CLIP_LINE = re.compile(r"^clip:\s*(?P<url>\S+)\s*\|\s*(?P<sha256>[0-9a-f]{64})\s*$", re.M)
ID = re.compile(r"[a-z0-9][a-z0-9-]{0,79}")
SPEC_KEYS = {"caption", "frameInterval", "settings", "launch_args", "steps", "crop", "hold", "lead", "app", "env",
             "appearance", "harnessFixture", "menus"}
# What a clip records: the Mac app (a tour.py tour on the media Mac) or the iPhone app (a fleet simulator step).
APPS = ("mac", "iphone")
# An iPhone step: nothing taps the simulator's screen, so a step waits while the demo driver moves the app,
# or opens a link.
IPHONE_STEP_KEYS = {"title", "wait", "clip", "openurl"}
IPHONE_MAX_WAIT = 30
IPHONE_ENV = re.compile(r"CMUX_MOBILE_[A-Z0-9_]+")
# A Mac spec's `env`: the app's CMUX_NEXT_* launch knobs (tour.py `env`).
MAC_ENV = re.compile(r"CMUX_NEXT_[A-Z0-9_]+")
OPENURL = re.compile(r"[a-z][a-z0-9+.-]*://\S+")
# Seconds `simctl io recordVideo` has to say it started before the clip is given up.
RECORD_START_TIMEOUT = 20
MIN_SECONDS, MAX_SECONDS = 3.0, 8.0
# The clip steps' waits a spec may add up to: MAX_SECONDS less a second for the commands themselves.
CLIP_WAITS = MAX_SECONDS - 1
HOLD, LEAD = 1.2, 0.6
# ReleaseMediaStore.maxImageBytes: the app drops a larger picture.
MAX_BYTES = 4 << 20
# Wider than the panel ever shows a clip; a crop narrower than this keeps its own width (never scaled up).
MAX_WIDTH = 960
# Two frames this alike (mean absolute difference of a small gray copy, 0 to 255) count as the same.
SAME = 0.6
QUALITIES = (80, 70, 60, 50)
# At most this many highlights a nightly tour records (each twice for an improvement); the rest wait.
PLAN_LIMIT = 4
# A highlight a tour left waiting is planned again for this long (release-notes.py's CLIP_REANNOUNCE_DAYS,
# the window in which a clip published later rides along with the next build).
CLIP_REANNOUNCE_DAYS = 7
# At most this many apps other than the previous tip's a tour builds for befores: 1 is the one older app every
# waiting before shares (shared_before), 0 leaves the waiting befores for later.
PLAN_EXTRA_BEFORES = 1
# At most this many Mac rows with only a before to record a tour plans besides its PLAN_LIMIT rows: each is
# one tour of about 20 s on an app the tour builds anyway (the previous tip's, or the one shared older app).
# Counted in PLAN_LIMIT, three waiting befores took three of its four slots on 2026-11-16 and three others
# waited behind them.
PLAN_BEFORE_ONLY = 8
# A nightly-next tip's nightly.yml push run starts within minutes of the commit; runs created up to this
# long after the oldest waiting highlight's parent are read for the newest tip at or before it.
NIGHTLY_TIP_LAG = 6 * 3600
# The oldest commit whose app builds with the Xcode the tour selects (the macOS 26 pool's line of
# scripts/ci/xcode-pins.txt, BEFORE_BUILD_FLOOR_XCODE): a before on an older tree is a build the tour
# cannot finish. Xcode 27.2 (#60808, 2026-11-27) refuses every tree before #61522/#61531
# (ActionArgument.curatedThemes nonisolated): run 46266408578 (job 141385838445) built the shared before c6ff12463fb (11-27 04:08Z) for six Improved
# highlights, it failed in SettingDescriptor+Palette.swift:37, and all six befores were lost, as they were
# on every tour of 11-29. Move both when that pin moves (a test holds them together).
BEFORE_BUILD_FLOOR = "12b1f9c79ea9017e8f8543399bfaf172f7e65aa2"
BEFORE_BUILD_FLOOR_XCODE = "27.2"


def _readable(fds, timeout=None):
    """The FDS (fds or objects with fileno()) ready to read within TIMEOUT seconds (None: no limit), as
    select.select's first list. Through poll(): select.select() refuses an fd at or above FD_SETSIZE (1024)."""
    import select
    poller = select.poll()
    for f in fds:
        poller.register(f, select.POLLIN)
    got = {fd for fd, _ in poller.poll(None if timeout is None else min(max(0.0, timeout) * 1000, 2**31 - 1))}
    return [f for f in fds if (f if isinstance(f, int) else f.fileno()) in got]


def build_floor(xcode: str | None) -> str:
    """The before floor for the tour's Xcode (XCODE: a version or an Xcode_<version>.app path, from
    cmux_next_media_runner.py's tour_xcode_app()): BEFORE_BUILD_FLOOR when it is BEFORE_BUILD_FLOOR_XCODE or
    newer, or unknown; none for an older Xcode, which builds those trees. Runs 46407060369 and 46409970234
    (2026-11-30) had 27.2 pinned with no 27.2 gui runner, so the tour takes 26.6, and a before older than the
    floor builds there instead of being dropped."""
    match = re.search(r"([0-9]+(?:\.[0-9]+)*)(?:\.app)?/?$", (xcode or "").strip())
    if not match:
        return BEFORE_BUILD_FLOOR
    key = lambda version: tuple(int(part) for part in version.split("."))
    return BEFORE_BUILD_FLOOR if key(match.group(1)) >= key(BEFORE_BUILD_FLOOR_XCODE) else ""
AUTO_ROLES = ("after", "before")
# Spec step keys only `cmux-ci capture` reads: `clip` marks the clip's steps, `record` where its video starts.
CAPTURE_ONLY_STEP_KEYS = {"clip", "record"}


class ClipError(Exception):
    pass


def run(argv: list[str], **kw: Any) -> subprocess.CompletedProcess:
    done = subprocess.run(argv, capture_output=True, **kw)
    if done.returncode != 0:
        said = done.stderr if isinstance(done.stderr, str) else done.stderr.decode(errors="replace")
        raise ClipError(f"{Path(argv[0]).name} exited {done.returncode}: {said.strip()[-600:]}")
    return done


def load_spec(clip_id: str, specs: Path | None = None) -> dict:
    specs = SPECS if specs is None else specs  # read at call time, so a test can point it elsewhere
    if not ID.fullmatch(clip_id):
        raise ClipError(f"{clip_id!r} is not a highlight id")
    path = specs / f"{clip_id}.json"
    if not path.is_file():
        raise ClipError(f"no spec {path.relative_to(ROOT) if path.is_relative_to(ROOT) else path}")
    spec = json.loads(path.read_text())
    problems = spec_problems(spec)
    if problems:
        raise ClipError(f"{path.name}: " + "; ".join(problems))
    return spec


def spec_problems(spec: Any) -> list[str]:
    if not isinstance(spec, dict):
        return ["a spec is a JSON object"]
    out = [f"unknown key {key!r}" for key in sorted(set(spec) - SPEC_KEYS)]
    caption = spec.get("caption")
    if not isinstance(caption, str) or not caption.strip() or len(caption) > 140:
        out.append("caption: one sentence of what you can now do, at most 140 characters")
    steps = spec.get("steps")
    if not isinstance(steps, list) or not steps or not all(isinstance(s, dict) for s in steps):
        out.append("steps: a list of capture steps")
    elif not any(s.get("clip") is True for s in steps):
        out.append('steps: mark the steps that perform the feature with "clip": true')
    else:
        # The clip spans at least its steps' waits, and each command's own time on top: theme-flourishes'
        # 8 s of waits came to 10.0 s and every run was refused after its whole Mac tour (2026-11-27).
        waits = sum(s.get("wait", 1) for s in steps if s.get("clip") is True
                    and isinstance(s.get("wait", 1), (int, float)) and not isinstance(s.get("wait", 1), bool))
        if waits > CLIP_WAITS:
            out.append(f"steps: the clip steps wait {waits:g} s; at most {CLIP_WAITS:g}, so the clip fits "
                       f"{MAX_SECONDS:g} s with its commands' own time")
    crop = spec.get("crop")
    if not (isinstance(crop, list) and len(crop) == 4 and all(isinstance(v, (int, float)) and not isinstance(v, bool) for v in crop)):
        out.append("crop: [x, y, w, h] as fractions of the window")
    else:
        x, y, w, h = crop
        if not (0 <= x < 1 and 0 <= y < 1 and 0 < w <= 1 and 0 < h <= 1 and x + w <= 1.0001 and y + h <= 1.0001):
            out.append("crop: inside the window, as fractions from 0 to 1")
        elif w * h > 0.75:
            out.append("crop: the part of the window that matters, not the whole window")
    interval = spec.get("frameInterval", 1.0)
    if isinstance(interval, bool) or not isinstance(interval, (int, float)) or not 0.25 <= interval <= 1:
        out.append("frameInterval: 0.25 to 1 seconds")
    for key, default in (("hold", HOLD), ("lead", LEAD)):
        value = spec.get(key, default)
        if isinstance(value, bool) or not isinstance(value, (int, float)) or not 0 <= value <= 3:
            out.append(f"{key}: 0 to 3 seconds")
    app = spec.get("app", "mac")
    if app not in APPS:
        out.append('app: "mac" (the default) or "iphone"')
    elif app == "iphone":
        out += iphone_problems(spec)
    elif "appearance" in spec:
        out.append("appearance: an iPhone spec's (\"app\": \"iphone\")")
    elif not (isinstance(spec.get("env", {}), dict) and all(isinstance(k, str) and MAC_ENV.fullmatch(k) and isinstance(v, str)
                                                            for k, v in spec.get("env", {}).items())):
        # A Mac tour's launch knobs (tour.py `env`: CMUX_NEXT_* only; {repo} is the checkout), e.g. a fixture classic
        # cmux folder (CMUX_NEXT_CLASSIC_IMPORT_DIR) so a first run's scene has something to import.
        out.append("env: a Mac spec's are CMUX_NEXT_* names to strings (the app's launch knobs; an iPhone spec's CMUX_MOBILE_*)")
    if not isinstance(spec.get("menus", False), bool) or (spec.get("menus") and app != "mac"):
        out.append("menus: true or false, a Mac clip's")
    # The acpmux harnesses the tour's daemon starts with (tour.py `harnessFixture`; {repo} is the checkout).
    fixture = spec.get("harnessFixture")
    if fixture is not None and not (app == "mac" and isinstance(fixture, dict) and set(fixture) <= {"harnesses", "health"}
                                    and isinstance(fixture.get("harnesses", {}), dict)):
        out.append('harnessFixture: a Mac tour\'s acpmux harness fixture, {"harnesses": {...}}')
    if app == "mac" and isinstance(steps, list):
        out += settings_problems([s for s in steps if isinstance(s, dict)])
    return out


# The Settings rows (settings-schema.json, generated): a clip opens a row that is there and never has the tour
# set a row agents may not change (`agent_settable` false, a `userOnly` policy) — the app refuses the tour's
# `cmux settings set` as it refuses any agent's, so the clip's step fails on every run.
SETTINGS_SCHEMA = ROOT / "schemas/settings/settings-schema.json"
# Actions that open an internal page tab: over the control socket (`rpc` action.run) the tab opens behind the
# window unless the run asks for `"focus": true` (ActionInvocation.allowsViewChange), so the clip shows none of it.
PAGE_ACTIONS = {"openSettings", "openDebugSettings"}


def settings_rows(schema: Path | None = None) -> dict[str, dict]:
    path = SETTINGS_SCHEMA if schema is None else schema  # read at call time, so a test can point it elsewhere
    try:
        rows = json.loads(path.read_text()).get("rows", [])
    except (OSError, ValueError):
        return {}
    return {row["key"]: row for row in rows if isinstance(row, dict) and isinstance(row.get("key"), str)}


# What the app's openSettings gate accepts (SettingsAnchor(key:), SettingsPageAnchor): a row shown on the page,
# one of the native cards, a section header, an action button or a page-only place. The React page links more
# cards (settingsLinks.ts), but the gate refuses a name it does not know before the page sees it: run 45837430593
# refused card.looksGallery ("no setting card.looksGallery in Settings") and the page_hidden
# updates.installWhenIdleMinutes, both passing the check of the time.
SETTINGS_ANCHOR_SWIFT = ROOT / "Packages/macOS/CmuxNext/Sources/CmuxNextSettingsWindow/SettingsAnchor.swift"


def _swift_enum_cases(text: str, name: str) -> list[tuple[str, str]]:
    """(case, raw value) of `enum NAME`'s `case` lines; a case with no `= "..."` is its own raw value."""
    match = re.search(r"enum " + name + r"\b[^{]*\{(.*?)\n\}", text, re.S)
    out = []
    for line in (match.group(1).splitlines() if match else []):
        if not line.startswith("    case ") or ":" in line or "(" in line.split("=")[0]:
            continue  # a switch's `case .x:` sits deeper; an associated value is not a raw name
        line = line.strip()
        for part in line[len("case "):].split(","):
            label, _, raw = part.partition("=")
            raw = raw.strip().strip('"') if raw.strip() else label.strip()
            if label.strip():
                out.append((label.strip(), raw))
    return out


def settings_cards(schema: Path | None = None, anchors: Path | None = None) -> set[str]:
    """The names openSettings opens besides rows: `card.<id>` or `<id>` for the native cards (SettingsCardID),
    `section.<id>` headers, `action.<section>.<id>` buttons and the page-only places (SettingsPageAnchor)."""
    try:
        text = (SETTINGS_ANCHOR_SWIFT if anchors is None else anchors).read_text()
    except OSError:
        text = ""
    out = set()
    for _, card in _swift_enum_cases(text, "SettingsCardID"):
        out |= {card, f"card.{card}"}
    out |= {raw for _, raw in _swift_enum_cases(text, "SettingsPageAnchor")}
    try:
        data = json.loads((SETTINGS_SCHEMA if schema is None else schema).read_text())
    except (OSError, ValueError):
        return out
    out |= {f"section.{s['id']}" for s in data.get("sections") or [] if isinstance(s, dict) and isinstance(s.get("id"), str)}
    for category in (data.get("page") or {}).get("categories") or []:
        if isinstance(category, dict) and isinstance(category.get("id"), str):
            for action in category.get("actions") or []:
                out |= {action, f"action.{category['id']}.{action}"}
    return out


def settings_target_exists(key: str, rows: dict, places: set[str]) -> bool:
    """The app opens `key`: a row it shows (not page_hidden, read by cmux-next) or a place it knows."""
    row = rows.get(key)
    if row is not None and not row.get("page_hidden") and "cmux-next" in (row.get("consumers") or ["cmux-next"]):
        return True
    return key in places


def settings_problems(steps: list[dict], schema: Path | None = None, anchors: Path | None = None) -> list[str]:
    rows, cards, out = settings_rows(schema), settings_cards(schema, anchors), []
    for step in steps:
        title, rpc, command = step.get("title"), step.get("rpc"), step.get("cmux")
        if isinstance(rpc, dict) and rpc.get("method") == "action.run" and isinstance(rpc.get("params"), dict):
            params = rpc["params"]
            if params.get("action") in PAGE_ACTIONS and params.get("focus") is not True:
                out.append(f'step {title!r}: {params["action"]} over the socket opens its tab behind the window; '
                           'give the rpc params "focus": true')
            arguments = params.get("arguments") or params.get("args") or {}
            key = arguments.get("setting") if isinstance(arguments, dict) else None
            if params.get("action") == "openSettings" and rows and isinstance(key, str) and not settings_target_exists(key, rows, cards) \
                    and not step.get("optional"):
                out.append(f"step {title!r}: Settings has no row or card {key} the app opens (a page_hidden row and a card "
                           "SettingsCardID lacks are refused); open a shown row or section.<id>")
        if isinstance(command, list) and len(command) >= 3 and command[:1] == ["settings"] \
                and command[1] in ("set", "reset") and isinstance(command[2], str):
            row = rows.get(command[2])
            if row is not None and row.get("agent_settable") is False:
                out.append(f"step {title!r}: agents may not change {command[2]} ({row.get('agent_refusal') or 'userOnly'}); "
                           "show its row, the tour cannot flip it")
    return out


def is_iphone(spec: dict) -> bool:
    return spec.get("app", "mac") == "iphone"


def iphone_problems(spec: dict) -> list[str]:
    """What an iPhone spec cannot have: its scene is launch arguments and environment, its steps waits."""
    out = []
    if "settings" in spec:
        out.append("settings: an iPhone spec sets its scene with launch_args and env")
    args = spec.get("launch_args", [])
    if not isinstance(args, list) or not all(isinstance(a, str) and a for a in args):
        out.append("launch_args: a list of the iPhone app's launch arguments")
    env = spec.get("env", {})
    if not isinstance(env, dict) or not all(isinstance(k, str) and IPHONE_ENV.fullmatch(k) and isinstance(v, str)
                                            for k, v in env.items()):
        out.append("env: CMUX_MOBILE_* names to strings")
    if spec.get("appearance", "dark") not in ("dark", "light"):
        out.append('appearance: "dark" or "light"')
    for step in spec.get("steps") if isinstance(spec.get("steps"), list) else []:
        if not isinstance(step, dict):
            continue
        title = step.get("title")
        extra = sorted(set(step) - IPHONE_STEP_KEYS)
        if extra:
            out.append(f"step {title!r}: an iPhone step takes only {sorted(IPHONE_STEP_KEYS)}, not {extra}")
        if not isinstance(title, str) or not title.strip():
            out.append("steps: each has a title")
        wait = step.get("wait", 1)
        if isinstance(wait, bool) or not isinstance(wait, (int, float)) or not 0 <= wait <= IPHONE_MAX_WAIT:
            out.append(f"step {title!r}: wait 0 to {IPHONE_MAX_WAIT} seconds")
        if "openurl" in step and not (isinstance(step["openurl"], str) and OPENURL.fullmatch(step["openurl"])):
            out.append(f"step {title!r}: openurl is one link, scheme://...")
    return out


def capture_state(spec: dict) -> dict:
    """The `cmux-ci capture` steps file: the spec without what only this tool reads."""
    state = {"steps": [{k: v for k, v in step.items() if k != "clip"} for step in spec["steps"]],
             "frameInterval": spec.get("frameInterval", 1.0)}
    for key in ("settings", "launch_args", "env"):
        if key in spec:
            state[key] = spec[key]
    # A spec's harnessFixture (tour.py's, for the nightly tour) names acpmux's test agent; `cmux-ci capture`
    # writes that agent itself from its `fakeHarness` field. Without it, `record` of a chat spec opened no chat
    # ("the chat did not connect to acpmux within 20 s").
    harnesses = (spec.get("harnessFixture") or {}).get("harnesses") or {}
    fake = [name for name, h in harnesses.items()
            if any(str(arg).endswith("fake_agent.py") for arg in (h or {}).get("argv", []))]
    if fake:
        state["fakeHarness"] = {"id": fake[0]}
    return state


def clip_frames(spec: dict, result: dict, frames: list[Path]) -> list[Path]:
    """The frames of the clip steps, from result.json's step frames (pr-capture's driver)."""
    steps = result.get("steps") or []
    if len(steps) != len(spec["steps"]) or any("frame" not in s for s in steps):
        raise ClipError("result.json has no frame per step: record with a cmux-ci capture that writes them (HQ#4314)")
    marked = [i for i, step in enumerate(spec["steps"]) if step.get("clip") is True]
    # An optional step the mini could not run reports "unavailable" and the capture still passes:
    # fine for setting the scene, never for a step the clip shows.
    failed = [s["title"] for i, s in enumerate(steps)
              if s.get("status") == "failed" or (i in marked and s.get("status") != "ok")]
    if failed:
        raise ClipError(f"steps failed: {', '.join(failed)}")
    # A step's frame is the first one taken after its command started, which a quick command has
    # already changed: the frame before it is the state the clip starts from.
    start = max(0, steps[marked[0]]["frame"] - 1)
    after = marked[-1] + 1
    end = steps[after]["frame"] if after < len(steps) else result.get("stillsFrame", len(frames))
    picked = [f for f in frames if start <= frame_number(f) < end]
    if len(picked) < 2:
        raise ClipError(f"the clip steps span {len(picked)} frame(s); give them a longer wait")
    return picked


def frame_number(path: Path) -> int:
    return int(path.stem.rsplit("-", 1)[1])


def size_of(path: Path) -> tuple[int, int]:
    out = run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height",
               "-of", "csv=p=0", str(path)], text=True).stdout.strip()
    width, height = out.split(",")[:2]
    return int(width), int(height)


def crop_filter(crop: list[float], size: tuple[int, int], width: int | None = None) -> str:
    """ffmpeg's crop (even pixels) and, past MAX_WIDTH or a given width, a scale down."""
    fw, fh = size
    x, y, w, h = crop
    cw, ch = max(2, int(fw * w) // 2 * 2), max(2, int(fh * h) // 2 * 2)
    cx, cy = min(int(fw * x), fw - cw), min(int(fh * y), fh - ch)
    target = min(cw, width or MAX_WIDTH)
    scale = f",scale={target}:-2:flags=lanczos" if target < cw else ""
    return f"crop={cw}:{ch}:{cx}:{cy}{scale}"


def gray(path: Path, crop: str) -> bytes:
    return run(["ffmpeg", "-v", "error", "-i", str(path), "-vf", f"{crop},scale=96:-2,format=gray",
                "-f", "rawvideo", "-"]).stdout


def difference(a: bytes, b: bytes) -> float:
    if len(a) != len(b) or not a:
        return 255.0
    return sum(abs(x - y) for x, y in zip(a, b)) / len(a)


def warn_duration(clip_id: str, spec: dict) -> None:
    """The cut includes the steps between the first and last clip marks, even unmarked ones.
    Only count explicit waits. Command time, sampled frames and end holds are known at render time."""
    marked = [i for i, step in enumerate(spec["steps"]) if step.get("clip") is True]
    waits = [step.get("wait") for step in spec["steps"][marked[0]:marked[-1] + 1]]
    seconds = sum(wait for wait in waits if type(wait) in (int, float))
    if seconds >= MAX_SECONDS:
        print(f"::warning title=What's New clip::{clip_id}: declared waits in the cut span {seconds:g} s "
              f"(clip limit {MAX_SECONDS:g} s); check the rendered duration")


def timeline(spec: dict, frames: list[Path], crop: str, still: bool = False) -> list[tuple[Path, float]]:
    """(frame, seconds) at the capture's own pace: runs of alike frames merged, the first frame held
    `lead` and the last `hold`, the whole between MIN_SECONDS and MAX_SECONDS.

    STILL (a before) lets a clip that never changes through as one frame held MIN_SECONDS: an old app
    without the setting a step sets shows the same window throughout, and that window is the before
    (space-button-spacing, 2026-11-27). An after that never changes is still refused."""
    interval = float(spec.get("frameInterval", 1.0))
    runs: list[list[Any]] = []
    workers = min(len(frames), os.cpu_count() or 4, 8)
    if workers > 1:
        with ThreadPoolExecutor(max_workers=workers) as pool:
            grays = list(pool.map(lambda f: gray(f, crop), frames))
    else:
        grays = [gray(frame, crop) for frame in frames]
    previous = None
    for frame, pixels in zip(frames, grays):
        if previous is not None and difference(previous, pixels) <= SAME:
            runs[-1][1] += interval
        else:
            runs.append([frame, interval])
            previous = pixels
    # A one-frame run between two others is a frame caught mid-animation (a ghosted composer, a dot
    # halfway): its time goes to the settled state after it.
    settled = [runs[0]]
    for index, run_ in enumerate(runs[1:], 1):
        if index < len(runs) - 1 and run_[1] <= interval:
            runs[index + 1][1] += run_[1]
        else:
            settled.append(run_)
    runs = settled
    if len(runs) < 2:
        if still and runs:
            return [(runs[0][0], MIN_SECONDS)]
        raise ClipError("every frame of the clip is alike: it shows no change (an idle window); script the feature")
    runs[0][1] = max(runs[0][1], float(spec.get("lead", LEAD)))
    runs[-1][1] = max(runs[-1][1], float(spec.get("hold", HOLD)))
    total = sum(seconds for _, seconds in runs)
    if total > MAX_SECONDS:
        raise ClipError(f"the clip lasts {total:.1f} s; at most {MAX_SECONDS:g} (shorter waits or fewer clip steps)")
    if total < MIN_SECONDS:
        runs[-1][1] += MIN_SECONDS - total
    return [(frame, round(seconds, 3)) for frame, seconds in runs]


def encode(spec: dict, frames: list[Path], out: Path, keep: Path | None = None, still: bool = False) -> dict:
    """Writes the clip to OUT; with KEEP, also the cropped PNG frames it is made of, in order (KEEP/NNNN.png):
    the pictures the privacy check reads, since its Linux OCR cannot decode an animated WebP."""
    size = size_of(frames[0])
    crop = crop_filter(spec["crop"], size)
    plan = timeline(spec, frames, crop, still)
    for width in (MAX_WIDTH, 720, 560):
        with tempfile.TemporaryDirectory(prefix="whats-new-clip-") as tmp:
            argv = ["img2webp", "-loop", "0", "-min_size", "-mixed"]
            vf = crop_filter(spec["crop"], size, width)
            jobs = [(Path(tmp) / f"{index:04d}.png", frame, seconds) for index, (frame, seconds) in enumerate(plan)]
            workers = min(len(jobs), os.cpu_count() or 4, 8)
            def _crop(item: tuple[Path, Path, float]) -> Path:
                cropped_out, src_frame, _ = item
                run(["ffmpeg", "-v", "error", "-y", "-i", str(src_frame), "-vf", vf, str(cropped_out)])
                return cropped_out
            if workers > 1:
                with ThreadPoolExecutor(max_workers=workers) as pool:
                    list(pool.map(_crop, jobs))
            else:
                for item in jobs:
                    _crop(item)
            cropped = jobs[-1][0]
            for cropped_out, _, seconds in jobs:
                argv += ["-d", str(int(seconds * 1000)), str(cropped_out)]
            for quality in QUALITIES:
                run([*argv[:5], "-q", str(quality), *argv[5:], "-o", str(out)])
                if out.stat().st_size <= MAX_BYTES:
                    if keep is not None:
                        shutil.rmtree(keep, ignore_errors=True)
                        keep.mkdir(parents=True)
                        for cropped_frame in sorted(Path(tmp).glob("*.png")):
                            shutil.copy2(cropped_frame, keep / cropped_frame.name)
                    return {"frames": len(plan), "seconds": round(sum(s for _, s in plan), 2),
                            "bytes": out.stat().st_size, "size": list(size_of(cropped)), "quality": quality}
    raise ClipError(f"the clip does not fit {MAX_BYTES} bytes even at {QUALITIES[-1]} quality and 560 px")


def render(clip_id: str, capture: Path, out: Path) -> dict:
    spec = load_spec(clip_id)
    result = json.loads((capture / "result.json").read_text())
    if result.get("privacy"):
        raise ClipError("the capture's text check found a private name; record again with a clean scene")
    read = set(result.get("text") or {})
    frames = sorted(f for f in (capture / "frames").glob("frame-*.png") if f"frames/{f.name}" in read)
    if not frames:
        raise ClipError(f"{capture} has no frames the capture read (record with --video)")
    report = encode(spec, clip_frames(spec, result, frames), out)
    print(json.dumps({"id": clip_id, "out": str(out), **report}))
    return report


def record(clip_id: str, sha: str | None, job: str | None, out: Path) -> dict:
    spec = load_spec(clip_id)
    if is_iphone(spec):
        raise ClipError("an iPhone clip records on a fleet simulator: cmux-ci run --class simulator --script "
                        f"scripts/ci/cmux-next-ios-sim.sh --ref SHA --arg clips --arg id={clip_id} "
                        "--artifact artifacts/ios-sim/whats-new-clips.zip")
    if not os.environ.get("CMUX_HQ"):
        raise ClipError("set CMUX_HQ to a manaflow-ai/cmuxterm-hq checkout (cmux-ci capture needs it)")
    with tempfile.TemporaryDirectory(prefix="whats-new-clip-") as tmp:
        state = Path(tmp) / "state.json"
        state.write_text(json.dumps(capture_state(spec), indent=2))
        argv = ["cmux-ci", "capture", "--state", str(state), "--video"]
        argv += ["--job", job] if job else []
        argv += [sha or run(["git", "-C", str(ROOT), "rev-parse", "HEAD"], text=True).stdout.strip()]
        done = subprocess.run(argv, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    sys.stderr.write(done.stdout)
    # pr-capture names the folder it wrote (~/.cache/pr-capture/SHA8/steps-HASH) on its stills line.
    found = STILLS.search(done.stdout)
    if done.returncode != 0 or not found:
        raise ClipError(f"cmux-ci capture exited {done.returncode} without stills (its log is above)")
    return render(clip_id, Path(found["dir"]), out)


def set_clip_line(text: str, line: str) -> str:
    head, sep, body = text.partition("\n\n")
    kept = [l for l in head.splitlines() if not l.lower().startswith("clip:")]
    return "\n".join([*kept, line]) + sep + body


def publish(clip_id: str, local: Path, highlights: Path = HIGHLIGHTS) -> str:
    load_spec(clip_id)
    highlight = highlights / f"{clip_id}.md"
    if not highlight.is_file():
        raise ClipError(f"no highlight {clip_id}.md")
    data = local.read_bytes()
    # The .webp name too: the privacy check reads a file as media (every frame) by its suffix.
    webp = data[:4] == b"RIFF" and data[8:12] == b"WEBP"
    if local.suffix.lower() != ".webp" or not webp or len(data) > MAX_BYTES:
        raise ClipError(f"{local} is not a .webp of at most {MAX_BYTES} bytes")
    digest = hashlib.sha256(data).hexdigest()
    path = f"whats-new/{clip_id}/{digest[:12]}.webp"
    pr_media = pr_media_module()
    # The shared privacy check (pr_media_privacy.py) reads every frame first; a refusal uploads nothing.
    # Without OCR it would pass a clip unread, so publish wants it (a Mac with Xcode).
    if pr_media.privacy_module().ocr_binary() is None:
        raise ClipError("publish reads every frame with Apple Vision first: run it on a Mac with Xcode")
    pr_media.check_privacy([(path, local)], REPO)
    pr_media.put_file(REPO, BRANCH, path, local, f"What's New clip: {clip_id}", checked=True)
    url = URL_PREFIX + f"{clip_id}/{digest[:12]}.webp"
    highlight.write_text(set_clip_line(highlight.read_text(), f"clip: {url} | {digest}"))
    print(url)
    return url


def pr_media_module():
    """scripts/pr-media.py: the shared privacy check and the pr-media writer."""
    spec = importlib.util.spec_from_file_location("pr_media_tool", ROOT / "scripts/pr-media.py")
    pr_media = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = pr_media
    spec.loader.exec_module(pr_media)
    return pr_media


def auto_url(clip_id: str, role: str) -> str:
    """Where publish-auto puts a clip the nightly tour recorded (release-notes.py clip_auto_url)."""
    return f"{URL_PREFIX}{clip_id}/clip-auto-{role}.webp"


def failed_path(clip_id: str, role: str) -> str:
    """Where publish-auto marks a planned clip whose tour gave no clip: {"tip": SHA, "spec": SHA256}."""
    return f"whats-new/{clip_id}/clip-auto-{role}.failed.json"


def failed_url(clip_id: str, role: str) -> str:
    return URL_PREFIX + failed_path(clip_id, role).removeprefix("whats-new/")


# A before's commit whose iPhone app does not compile is built once. On 2026-12-18 ios-workspace-subtitle's before,
# f82c9dd927d5, failed to compile (CmuxTabsKit), and every nightly built it again: 283 failed simulator steps from
# 12-19 to 12-25, about 10 Mac-hours a day, no clip.
COMPILE_COMMAND = re.compile(r"\t(?:SwiftCompile|SwiftEmitModule|SwiftGeneratePch|CompileC|CompileSwift\w*|EmitSwiftModule) ")
HOST_FAULT = re.compile(r"No space left on device|Input/output error|Killed: 9|Killed|terminated by signal|unable to spawn", re.I)


def no_build_path(commit: str) -> str:
    """Where publish-auto marks a commit whose iPhone app does not compile: {"tip": SHA, "commit": SHA}."""
    return f"whats-new/no-build/{commit}.json"


def no_build_url(commit: str) -> str:
    return URL_PREFIX + no_build_path(commit).removeprefix("whats-new/")


def reported_no_build(results: Path, commit: str) -> bool:
    """Whether the record job reported that a planned before's COMMIT does not compile. COMMIT comes from the plan's
    row, never from a file name in RESULTS, and only a full lowercase SHA is ever a path here: a file in
    RESULTS/no-build that no planned before names marks nothing."""
    return re.fullmatch(r"[0-9a-f]{40}", commit) is not None and (results / "no-build" / commit).is_file()


def does_not_compile(log: str, commit: str) -> bool:
    """Whether a simulator step's LOG says the before app at COMMIT failed to compile: cmux-next-ios-sim.sh prints the
    end of that build and then `- before: no app at COMMIT: ...`. Only a failed compile command counts. A lost host, a
    full disk or a killed compiler says nothing about the commit, so the next nightly builds it again."""
    head, found, _ = log.partition(f"- before: no app at {commit}: ")
    if not found or "** BUILD FAILED **" not in head:
        return False
    if HOST_FAULT.search("\n".join(head.splitlines()[-60:])):
        return False
    failed = head.rpartition("** BUILD FAILED **")[2].partition("The following build commands failed:")[2]
    return any(COMPILE_COMMAND.match(line) for line in failed.splitlines())


def spec_digest(clip_id: str, specs: Path | None = None) -> str:
    """The spec file's SHA-256: a failure marker counts only for the spec it was recorded with, so a repaired
    spec is planned as a new one."""
    path = (SPECS if specs is None else specs) / f"{clip_id}.json"
    return hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() else ""


def failure_marker(url: str) -> dict | None:
    """A failure marker on pr-media, or None when there is none (or it cannot be read: the row then plans as
    never tried, as before markers existed)."""
    import urllib.error
    import urllib.request
    request = urllib.request.Request(url, headers={"User-Agent": "cmux-whats-new-clips/1"})
    try:
        with urllib.request.urlopen(request, timeout=10) as response:
            marker = json.loads(response.read(4096).decode())
    except (urllib.error.URLError, OSError, ValueError):
        return None
    return marker if isinstance(marker, dict) else None


def published(url: str, attempts: int = 3, pause: float = 2.0) -> bool:
    """Whether the media URL answers 200. A 404 is no; any other failure (a 5xx, a
    timeout, a reset: one ended the nightly plan 45160205493 with a traceback, so no
    clip recorded) is retried, then counts as unpublished: recording a clip again
    costs a tour slot, planning none costs the night's clips."""
    import time
    import urllib.error
    import urllib.request
    request = urllib.request.Request(url, method="HEAD", headers={"User-Agent": "cmux-whats-new-clips/1"})
    for attempt in range(attempts):
        try:
            with urllib.request.urlopen(request, timeout=10) as response:
                return response.status == 200
        except urllib.error.HTTPError as error:
            if error.code == 404:
                return False
            problem = f"HTTP {error.code}"
        except (urllib.error.URLError, OSError) as error:
            problem = str(getattr(error, "reason", error))
        if attempt + 1 < attempts:
            time.sleep(pause * (attempt + 1))
    print(f"::warning title=What's New clip::{url}: {problem} after {attempts} tries; planning it as unpublished",
          file=sys.stderr)
    return False


def pr_media_files(get=None) -> set[str] | None:
    """Every whats-new/ path on pr-media, from one GET of its tree (GET, a REST path to its JSON, defaults to
    `gh api`), or None when the tree cannot be read whole. The plan asks this once instead of a HEAD per clip
    on raw.githubusercontent.com, which rate-limits a runner: on 2026-11-25 its HTTP 429s read two published
    clips as unpublished, the plan recorded them again, and iphone-pairs-without-qr waited past PLAN_LIMIT
    (cmux run 45636169467)."""
    if get is None:
        def get(path):
            return json.loads(run(["gh", "api", path], text=True).stdout)
    try:
        # Two plain paths: the root listing names whats-new/'s tree, then that tree whole (410 entries on
        # 2026-11-25; GitHub truncates past 100,000).
        sha = next(e["sha"] for e in get(f"repos/{REPO}/contents?ref={BRANCH}")
                   if isinstance(e, dict) and e.get("name") == "whats-new" and e.get("type") == "dir")
        tree = get(f"repos/{REPO}/git/trees/{sha}?recursive=1")
    except Exception as error:  # ClipError, no gh, a JSON or network error: each clip is asked on its own
        print(f"::warning title=What's New clip::no pr-media tree read ({type(error).__name__}); "
              "asking each clip's URL", file=sys.stderr)
        return None
    entries = tree.get("tree") if isinstance(tree, dict) else None
    if not isinstance(entries, list) or tree.get("truncated"):
        return None
    return {f"whats-new/{e['path']}" for e in entries
            if isinstance(e, dict) and e.get("type") == "blob" and isinstance(e.get("path"), str)}


def pr_media_git_files(remote: str = f"https://github.com/{REPO}.git") -> set[str] | None:
    """Every whats-new/ path on pr-media, read with git (a tree-only fetch of REMOTE's pr-media into a scratch
    bare repository, then ls-tree), or None when that fails. Git over HTTPS does not spend the REST quota that
    `gh api` does: the runners' installation token ran out on 2026-11-29 (cmux run 46235816397, "API rate
    limit exceeded for installation"), pr_media_files read no tree, and the plan fell back to a raw HEAD per
    clip, which rate-limits too. So the plan reads this first and pr_media_files only when it fails. The
    scratch repository leaves the checkout's objects, refs and shallow file alone."""
    ref = "refs/cmux-whats-new/pr-media"
    try:
        with tempfile.TemporaryDirectory(prefix="whats-new-pr-media-") as scratch:
            run(["git", "init", "-q", "--bare", scratch], text=True)
            run(["git", "-C", scratch, "fetch", "-q", "--no-tags", "--depth=1", "--filter=blob:none", remote,
                 f"+refs/heads/{BRANCH}:{ref}"], text=True, timeout=120)
            out = run(["git", "-C", scratch, "ls-tree", "-r", "--name-only", ref, "--", "whats-new/"],
                      text=True).stdout
    except Exception as error:  # ClipError (git failed), a timeout, no git: the REST tree read is next
        print(f"::warning title=What's New clip::no pr-media tree read with git ({type(error).__name__}); "
              "asking the REST API", file=sys.stderr)
        return None
    files = {line for line in out.splitlines() if line.startswith("whats-new/")}
    return files or None


def listed(files: set[str] | None, fallback):
    """An `exists` or `marker` reader for plan: a URL under URL_PREFIX that FILES does not list is not there
    (False, or None for a marker), one it lists (or any URL, when FILES is None) is asked through FALLBACK."""
    if files is None:
        return fallback
    absent = False if fallback is published else None
    def read(url: str):
        if url.startswith(URL_PREFIX):
            path = "whats-new/" + url.removeprefix(URL_PREFIX)
            if path not in files:
                return absent
            if fallback is published:
                return True
        return fallback(url)
    return read


def tour_module():
    spec = importlib.util.spec_from_file_location("media_tour", Path(__file__).with_name("tour.py"))
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def tour_from_spec(spec: dict, title: str) -> dict:
    """The spec as a tour.py tour: the same steps in the same order, with no step shots (a shot stops the
    window for a moment the clip would show), so its manifest's steps line up with the spec's."""
    steps = [{**{k: v for k, v in step.items() if k not in CAPTURE_ONLY_STEP_KEYS}, "shot": False}
             for step in spec["steps"]]
    tour = {"title": title, "steps": steps}
    for key in ("settings", "launch_args", "env", "harnessFixture", "menus"):
        if key in spec:
            tour[key] = spec[key]
    return tour


def front_matter(text: str) -> dict:
    meta = {}
    for line in text.partition("\n\n")[0].splitlines():
        key, sep, value = line.partition(":")
        if sep:
            meta[key.strip().lower()] = value.strip()
    return meta


def highlight_rows(base: str, head: str, root: Path = ROOT, days: int = CLIP_REANNOUNCE_DAYS) -> list[tuple[str, str]]:
    """(path, before) of the highlights a nightly tour may record: the ones base..head adds, before them the
    previous tip, then the ones added on the first-parent line in the DAYS before head (a tour that planned
    more than PLAN_LIMIT left them waiting), oldest first, each before the commit that added it."""
    git = lambda *a: run(["git", "-C", str(root), *a], text=True).stdout
    folder = "release-notes/next/highlights"
    added = sorted(git("diff", "--no-renames", "--diff-filter=A", "--name-only", base, head, "--", folder).split())
    rows = [(path, base) for path in added]
    head_time = int(git("show", "-s", "--format=%ct", head).strip())
    # Newest first; a highlight removed and added again counts from its newest add.
    log = git("log", "--first-parent", "--no-renames", "--diff-filter=A", "--name-only", "--format=commit %H %P",
              f"--since={head_time - days * 86400}", head, "--", folder)
    earlier, parent = {}, ""
    for line in log.splitlines():
        if line.startswith("commit "):
            parts = line.split()
            parent = parts[2] if len(parts) > 2 else ""
        elif line.strip() and parent and line not in added and line not in earlier:
            # A commit with no parent is a root, or a shallow clone's boundary, where every file reads as added.
            earlier[line] = parent
    present = set(git("ls-tree", "-r", "--name-only", head, "--", folder).split())
    rows += [(path, before) for path, before in reversed(earlier.items()) if path in present]
    return rows


def nightly_tips(until: int, get=None) -> list[str]:
    """The nightly-next tips a nightly built, newest first: the head commits of nightly.yml's successful push
    runs on nightly-next created up to UNTIL (seconds since the epoch), one page of 100 (about a day and a
    half of tips). GET (a REST path to its JSON) defaults to `gh api`; a failed read gives none."""
    import time
    if get is None:
        def get(path):
            return json.loads(run(["gh", "api", path], text=True).stdout)
    stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(until))
    path = (f"repos/{REPO}/actions/workflows/nightly.yml/runs?branch=nightly-next&event=push&status=success"
            f"&per_page=100&created=%3C%3D{stamp}")
    try:
        runs = get(path).get("workflow_runs") or []
    except Exception as error:  # ClipError, no gh, a JSON or network error: the parent is used as before
        print(f"::warning title=What's New clip::no nightly tips read ({type(error).__name__}); "
              "the waiting befores use the oldest one's parent")
        return []
    runs = sorted((r for r in runs if isinstance(r, dict) and isinstance(r.get("head_sha"), str)),
                  key=lambda r: r.get("created_at") or "", reverse=True)
    return list(dict.fromkeys(r["head_sha"] for r in runs if re.fullmatch(r"[0-9a-f]{40}", r["head_sha"])))


NOTES_INDEX = "https://files-next.cmux.com/nightly-next/notes/index.json"


def notes_tips(until: int, read=None) -> list[str]:
    """The nightly-next tips a nightly shipped, newest first: the `head` of each build in the public notes
    index (NOTES_INDEX; READ(url) returns its JSON), dated on or before UNTIL's day. Every one built and
    shipped, and reading it spends no GitHub API quota. On 2026-11-29 the runners' installation token ran out
    (cmux run 46257456787: "no nightly tips read (ClipError)"), the befores fell back to the bare parent
    36fa69f1, which does not compile (SettingDescriptor+Palette.swift: main actor-isolated curatedThemes), and
    run 46235816397 lost every before it planned. A failed read gives none, and the plan asks nightly_tips."""
    import time
    if read is None:
        import urllib.request
        def read(url):
            request = urllib.request.Request(url, headers={"User-Agent": "cmux-whats-new-clips/1"})
            with urllib.request.urlopen(request, timeout=15) as response:
                return json.loads(response.read().decode())
    day = time.strftime("%Y-%m-%d", time.gmtime(until))
    try:
        builds = read(NOTES_INDEX).get("builds") or []
    except Exception as error:  # a network or JSON error: the REST read is next
        print(f"::warning title=What's New clip::no notes index read ({type(error).__name__}); "
              "asking the REST API for nightly tips")
        return []
    def number(build):
        return int(build["build"]) if str(build.get("build", "")).isdigit() else 0
    builds = sorted((b for b in builds if isinstance(b, dict) and isinstance(b.get("head"), str)
                     and re.fullmatch(r"[0-9a-f]{40}", b["head"]) and str(b.get("date", "")) <= day),
                    key=number, reverse=True)
    return list(dict.fromkeys(b["head"] for b in builds))


def shipped_tips(until: int) -> list[str]:
    """notes_tips, else nightly_tips (the REST read) when the notes index gives none."""
    return notes_tips(until) or nightly_tips(until)


def plan(base: str, head: str, tours: Path, limit: int = PLAN_LIMIT, exists=published,
         root: Path = ROOT, days: int = CLIP_REANNOUNCE_DAYS, extra_befores: int = PLAN_EXTRA_BEFORES,
         app: str | None = None, marker=None, tips=None, before_only: int = PLAN_BEFORE_ONLY,
         xcode: str | None = None) -> list[dict]:
    """With APP, only the specs that record that app (the media workflow plans "mac", the iPhone clips
    workflow "iphone"; each has its own LIMIT). The highlights the tour records (highlight_rows): New or Improved, a valid spec, no `clip:` line, and
    a role whose clip is not on pr-media yet; an Improved one with a `clip:` line records its before alone (the
    line is its after, and release-notes.py shows the two as a pair). Each row's `before` is the commit its before is recorded on:
    base for the ones base..head adds, and one older commit all the earlier Mac ones share (shared_before), since
    each other before commit is another app the tour builds (EXTRA_BEFORES 0 builds none, and those befores wait).
    Writes each one's tour to TOURS/ID.json.

    MARKER (failure_marker; None reads none) reads a role's failure marker (failed_url): a row whose tour
    already failed with this same spec goes after every row not yet tried, in the same order, so a spec that
    keeps failing never holds a slot a newer highlight needs (four failing specs took all four slots for
    the 7 days, and a highlight added after them shipped with no clip). It still records when slots are left.
    An iPhone row whose before's commit is marked as not compiling (no_build_url) loses its before role: it takes no
    slot and no simulator step for it.

    A Mac row with only its before to record takes one of BEFORE_ONLY slots, not one of LIMIT: it is one short
    tour on an app the tour builds anyway. TIPS (nightly_tips; None reads none) lists the nightly-next tips a
    nightly built, for shared_before."""
    git = lambda *a: run(["git", "-C", str(root), *a], text=True).stdout
    validate = tour_module().load_tour
    specs = root / "release-notes/next/clips"
    fresh, tried = [], []
    for order, (path, before) in enumerate(highlight_rows(base, head, root, days)):
        clip_id = Path(path).stem
        if not path.endswith(".md") or not ID.fullmatch(clip_id):
            continue
        meta = front_matter(git("show", f"{head}:{path}"))
        category = meta.get("category", "new").lower() or "new"
        clip_line = "clip" in meta
        if category not in {"new", "improved"} or (clip_line and category != "improved"):
            continue
        try:
            spec = load_spec(clip_id, specs)
        except ClipError as error:
            if "no spec" not in str(error):
                print(f"::warning title=What's New clip::{clip_id}: {error}")
            continue
        except ValueError as error:  # a spec that is not JSON
            print(f"::warning title=What's New clip::{clip_id}: {error}")
            continue
        if app is not None and spec.get("app", "mac") != app:
            continue
        roles = [role for role in AUTO_ROLES[:2 if category == "improved" else 1]
                 if not (clip_line and role == "after") and not exists(auto_url(clip_id, role))]
        if "before" in roles and is_iphone(spec) and marker is not None \
                and (marker(no_build_url(before)) or {}).get("commit") == before:
            print(f"::notice title=What's New clip::{clip_id}: no before; its app at {before[:12]} does not compile "
                  "(built once, not built again)")
            roles = [role for role in roles if role != "before"]
        if not roles:
            continue
        digest = spec_digest(clip_id, specs)
        failed = marker is not None and any((marker(failed_url(clip_id, role)) or {}).get("spec") == digest
                                            for role in roles)
        (tried if failed else fresh).append((order, clip_id, category, before, spec, meta, roles))
    if tried:
        print(f"::notice title=What's New clip::{len(tried)} whose tour already failed with the same spec go last")
    rows, earlier, waiting, counted, befores = [], [], 0, 0, 0
    for order, clip_id, category, before, spec, meta, roles in fresh + tried:
        iphone = is_iphone(spec)
        # An iPhone clip's before builds on its own simulator step, never in the Mac tour's base slot.
        if not iphone and "before" in roles and before != base and extra_befores < 1:
            roles = [role for role in roles if role != "before"]  # no extra app this tour; a later tour records it
        if not roles:
            continue
        cheap = not iphone and roles == ["before"]
        if (befores >= before_only) if cheap else (counted >= limit):
            waiting += 1
            continue
        if not iphone:
            try:
                tours.mkdir(parents=True, exist_ok=True)
                tour = tours / f"{clip_id}.json"
                tour.write_text(json.dumps(tour_from_spec(spec, meta.get("title") or clip_id), indent=2) + "\n")
                validate(tour)
            except Exception as error:  # tour.py's TourError: the spec has a step tour.py cannot run
                (tours / f"{clip_id}.json").unlink(missing_ok=True)
                print(f"::warning title=What's New clip::{clip_id}: not a tour: {error}")
                continue
        warn_duration(clip_id, spec)
        row = {"id": clip_id, "category": category, "roles": roles}
        if iphone:
            row["app"] = "iphone"
        if "before" in roles:
            row["before"] = before
            if before != base and not iphone:
                earlier.append((order, row))
        rows.append(row)
        if cheap:
            befores += 1
        else:
            counted += 1
    if waiting:
        print(f"::notice title=What's New clip::{waiting} more wait for the next nightly")
    shared_before(earlier, root, tips, floor=build_floor(xcode))
    return [row for row in rows if row["roles"]]


def shared_before(earlier: list[tuple[int, dict]], root: Path = ROOT, tips=None,
                  floor: str | None = None) -> None:
    """Records every earlier Mac row's before (EARLIER: (its place in highlight_rows, oldest first on the
    first-parent line), row)) on one app: the newest nightly-next tip a nightly built (TIPS(until), newest
    first) at or before the parent of the oldest highlight commit among them, else that parent. It predates
    every one of their changes, so each before shows the app as people had it before that change, and the
    tour builds one extra app for all of them. One app per before commit drained them at one a nightly while
    several landed a day, and a highlight aged out of the window with no before (5 befores waited on
    2026-11-16). The bare parent can be a commit that never built: 62da55823d7 failed to compile
    (SetupCardRoute.swift: no JSONValue) on two tours of 2026-11-16 and lost every before both planned.

    FLOOR (BEFORE_BUILD_FLOOR) is the oldest commit that builds with the tour's Xcode: a row whose parent
    predates it loses its before role (no tree before its change builds, and sharing one would cost every
    other row's before too), and the shared app is a tip at or after FLOOR. A FLOOR this checkout does not
    have (shallow) is no answer."""
    if not earlier:
        return
    floor = BEFORE_BUILD_FLOOR if floor is None else floor
    git = lambda *a: subprocess.run(["git", "-C", str(root), *a], capture_output=True, text=True)
    builds = lambda sha: True
    if floor and git("cat-file", "-e", f"{floor}^{{commit}}").returncode == 0:
        builds = lambda sha: sha == floor or git("merge-base", "--is-ancestor", floor, sha).returncode == 0
    old = [(order, row) for order, row in earlier if not builds(row["before"])]
    for _, row in old:
        row["roles"] = [role for role in row["roles"] if role != "before"]
        print(f"::notice title=What's New clip::{row['id']}: no before; its tree "
              f"{row.pop('before')[:12]} predates {floor[:12]}, the oldest that builds with this Xcode")
    earlier = [item for item in earlier if item not in old]
    if not earlier:
        return
    before = min(earlier, key=lambda item: item[0])[1]["before"]
    if tips is not None:
        stamp = git("show", "-s", "--format=%ct", before)
        if stamp.returncode == 0 and stamp.stdout.strip().isdigit():
            for tip in tips(int(stamp.stdout.strip()) + NIGHTLY_TIP_LAG):
                # A tip outside this checkout's history (past its shallow boundary) is no answer.
                if tip == before or git("merge-base", "--is-ancestor", tip, before).returncode == 0:
                    before = tip if builds(tip) else before
                    break
            else:
                print(f"::notice title=What's New clip::no nightly tip at or before {before[:12]}; "
                      "the waiting befores use it as it is")
    for _, row in earlier:
        row["before"] = before


def write_tours(rows: list[dict], tours: Path, root: Path = ROOT) -> list[dict]:
    """Writes the tours of a plan another job made (the route job plans on Linux) from this checkout's
    specs; a row whose spec no longer makes a tour is left out, and so is an iPhone row (the iphone-clips
    job records those on a simulator), so the rows it returns are the Mac tour's."""
    validate = tour_module().load_tour
    kept = []
    for row in rows:
        clip_id = row.get("id", "")
        if row_app(row) == "iphone":
            continue
        try:
            spec = load_spec(clip_id, root / "release-notes/next/clips")
            meta = front_matter((root / "release-notes/next/highlights" / f"{clip_id}.md").read_text())
            tours.mkdir(parents=True, exist_ok=True)
            tour = tours / f"{clip_id}.json"
            tour.write_text(json.dumps(tour_from_spec(spec, meta.get("title") or clip_id), indent=2) + "\n")
            validate(tour)
        except Exception as error:  # ClipError, OSError, tour.py's TourError
            (tours / f"{clip_id}.json").unlink(missing_ok=True) if ID.fullmatch(clip_id) else None
            print(f"::warning title=What's New clip::{clip_id}: {error}")
            continue
        kept.append(row)
    return kept


def row_app(row: dict) -> str:
    return row.get("app", "mac")


def iphone_runs(rows: list[dict]) -> list[str]:
    """One line per planned iPhone clip, `ID ROLES BEFORE` (roles comma-joined, BEFORE `-` when no before
    is planned): the arguments of its simulator step."""
    return [f"{row['id']} {','.join(row['roles'])} {row.get('before', '-') if 'before' in row['roles'] else '-'}"
            for row in rows if row_app(row) == "iphone" and ID.fullmatch(row.get("id", "")) and row.get("roles")]


def record_iphone(clip_id: str, simctl: list[str], udid: str, bundle_id: str, app: Path, out: Path,
                  popen=subprocess.Popen, call=subprocess.run, clock=None, sleep=None, ready=None) -> dict:
    """Records an iPhone spec on a booted simulator: a clean install of APP, the spec's appearance, then
    `simctl io recordVideo` while the app launches into the spec's scene and each step waits (or opens its
    link). Writes OUT/<tour folder>/manifest.json and capture.mp4, the shape tour.py gives a Mac tour, with
    each step's time from the moment the recorder said it started, so publish-auto renders it the same way."""
    import select
    import signal
    import time
    clock = clock or time.monotonic
    sleep = sleep or time.sleep
    ready = ready or (lambda fd, timeout: bool((_readable([fd], timeout), [], [])[0]))
    spec = load_spec(clip_id)
    if not is_iphone(spec):
        raise ClipError(f"{clip_id} is not an iPhone spec (\"app\": \"iphone\")")
    folder = out / tour_module().slug(clip_id)
    folder.mkdir(parents=True, exist_ok=True)
    quiet = {"capture_output": True, "text": True}
    call([*simctl, "terminate", udid, bundle_id], **quiet)
    call([*simctl, "uninstall", udid, bundle_id], **quiet)
    if call([*simctl, "install", udid, str(app)], **quiet).returncode != 0:
        raise ClipError(f"could not install {app.name}")
    # Setup marked complete, as cmux-next-ios-sim.sh shots does: a scene opens on its screen, not onboarding.
    call([*simctl, "spawn", udid, "defaults", "write", bundle_id, "cmuxMobile.setupComplete", "-bool", "YES"], **quiet)
    call([*simctl, "ui", udid, "appearance", spec.get("appearance", "dark")], **quiet)
    video = folder / "capture.mp4"
    recorder = popen([*simctl, "io", udid, "recordVideo", "--codec", "h264", "--force", str(video)],
                     stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    manifest: dict[str, Any] = {"title": clip_id, "app": "iphone", "steps": []}
    try:
        deadline = clock() + RECORD_START_TIMEOUT
        # Raw reads of the pipe's fd: a buffered readline() takes every line one write held, returns the
        # first, and keeps "Recording started" in its buffer, where select() never sees it.
        fd, said = recorder.stderr.fileno(), b""
        while b"Recording started" not in said and clock() < deadline:
            if not ready(fd, max(0.0, deadline - clock())):
                break
            chunk = os.read(fd, 4096)
            if not chunk:
                break
            said += chunk
        started = b"Recording started" in said
        if not started:
            raise ClipError("simctl io recordVideo did not start")
        t0 = clock()
        env = {**os.environ, "SIMCTL_CHILD_CMUX_MOBILE_MOCK_AUTH": "1",
               **{f"SIMCTL_CHILD_{key}": value for key, value in spec.get("env", {}).items()}}
        if call([*simctl, "launch", udid, bundle_id, *spec.get("launch_args", [])], env=env, **quiet).returncode != 0:
            raise ClipError("simctl launch failed")
        for index, step in enumerate(spec["steps"], 1):
            at = round(clock() - t0, 3)
            status = "ok"
            if "openurl" in step and call([*simctl, "openurl", udid, step["openurl"]], **quiet).returncode != 0:
                status = "failed"
            sleep(float(step.get("wait", 1)))
            manifest["steps"].append({"index": index, "title": step["title"], "status": status, "at": at})
    except ClipError as error:
        manifest["error"] = str(error)
    finally:
        # recordVideo finishes the file on SIGINT.
        recorder.send_signal(signal.SIGINT)
        try:
            recorder.wait(timeout=30)
        except subprocess.TimeoutExpired:
            recorder.kill()
            recorder.wait()
            manifest.setdefault("error", "simctl io recordVideo did not finish its file")
        call([*simctl, "terminate", udid, bundle_id], **quiet)
    if "error" not in manifest:
        if not video.is_file() or video.stat().st_size == 0:
            manifest["error"] = "no video"
        else:
            manifest["video"] = video.name
    (folder / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    if "error" in manifest:
        raise ClipError(manifest["error"])
    return manifest


def tour_frames(spec: dict, manifest: dict, tour_dir: Path, scratch: Path) -> list[Path]:
    """The clip steps' frames out of a tour folder: from capture.mov at the spec's frame interval, cut at
    the steps' `at` times, else from the still frames tagged with their step."""
    steps = manifest.get("steps") or []
    if manifest.get("error") or len(steps) != len(spec["steps"]):
        raise ClipError(f"the tour did not run every step: {manifest.get('error') or len(steps)}")
    marked = [i for i, step in enumerate(spec["steps"]) if step.get("clip") is True]
    failed = [s["title"] for i, s in enumerate(steps)
              if s.get("status") == "failed" or (i in marked and s.get("status") != "ok")]
    if failed:
        raise ClipError(f"steps failed: {', '.join(failed)}")
    interval = float(spec.get("frameInterval", 1.0))
    after = marked[-1] + 1
    if manifest.get("video"):
        if any("at" not in step for step in steps):
            raise ClipError("the tour's steps have no times (a tour.py from before step times)")
        # The frame before the first clip step is the state the clip starts from.
        start = max(0.0, steps[marked[0]]["at"] - interval)
        argv = ["ffmpeg", "-v", "error", "-y", "-ss", f"{start:.3f}", "-i", str(tour_dir / manifest["video"])]
        if after < len(steps):
            argv += ["-t", f"{steps[after]['at'] - start:.3f}"]
        run([*argv, "-vf", f"fps=1/{interval}", str(scratch / "frame-%05d.png")])
        picked = sorted(scratch.glob("frame-*.png"))
    else:
        # Still frames carry the 1-based step they were taken in.
        first, last = marked[0] + 1, marked[-1] + 1
        frames = manifest.get("frames") or []
        inside = [i for i, f in enumerate(frames) if first <= f.get("step", 0) <= last]
        if inside and inside[0] > 0:
            inside.insert(0, inside[0] - 1)
        picked, previous = [], None
        for index in inside:
            frame = frames[index]
            if previous is None or frame.get("time", 0) - previous >= interval:
                picked.append(tour_dir / frame["file"])
                previous = frame.get("time", 0)
        ended = manifest.get("frames_ended") or {}
        if inside and first <= ended.get("step", 0) <= last:
            # The window went away in a clip step (a before whose ⌘Q quits at once): the clip ends on its
            # last frame, then on an empty frame for the window that is gone, never on what was behind it.
            last_frame = tour_dir / frames[inside[-1]]["file"]
            if picked[-1] != last_frame:
                picked.append(last_frame)
            picked.append(closed_frame(picked[0], scratch))
    if len(picked) < 2:
        raise ClipError(f"the clip steps span {len(picked)} frame(s); give them a longer wait")
    return picked


# The frame a clip shows once the app's window is gone: a flat gray, like the space a closed window leaves.
CLOSED_COLOR = "0x3a3a3c"


def closed_frame(like: Path, scratch: Path) -> Path:
    """An empty frame the size of LIKE, in SCRATCH."""
    width, height = size_of(like)
    out = scratch / "closed.png"
    run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", f"color=c={CLOSED_COLOR}:s={width}x{height}",
         "-frames:v", "1", str(out)])
    return out


def render_tour(clip_id: str, tour_dir: Path, out: Path, keep: Path | None = None, role: str = "after") -> dict:
    spec = load_spec(clip_id)
    manifest = json.loads((tour_dir / "manifest.json").read_text())
    with tempfile.TemporaryDirectory(prefix="whats-new-clip-") as tmp:
        report = encode(spec, tour_frames(spec, manifest, tour_dir, Path(tmp)), out, keep, still=role == "before")
    print(json.dumps({"id": clip_id, "out": str(out), **report}))
    return report


def publish_auto(rows: list[dict], results: Path, scratch: Path, tip: str = "", specs: Path | None = None) -> list[str]:
    """Renders each planned clip from RESULTS/ROLE/ID (the tour's folders), then checks them all and puts
    them at auto_url. A clip that does not render is left out with a warning; a refusal uploads nothing.
    The check reads each clip's frames as PNGs (the cropped frames the encoder made it from), never the
    animated WebP: the Linux OCR (pr_media_ocr_tesseract.py, Leptonica) reads a .webp as one still and cannot
    decode an animated one, so it refused every clip as unreadable. pr-media-privacy.yml reads the pushed
    clips again with Vision.

    A clip left out gets a failure marker at failed_path ({"tip": TIP, "spec": its spec's SHA-256}), which
    the next plan reads to put that row after the ones not tried yet. A marker that cannot be written is a
    warning: the row then plans as before.

    A before left out because its commit does not compile (the iPhone record job wrote RESULTS/no-build/COMMIT) marks
    the commit instead (no_build_path), never the spec."""
    outcomes = [{"id": row["id"], "role": role, "status": "unpublished",
                 "reason": "publisher stopped before confirming this clip"}
                for row in rows for role in row["roles"]]
    try:
        return _publish_clips(outcomes, results, scratch, tip, specs, {row["id"]: row.get("before", "") for row in rows})
    finally:
        counts = {status: sum(clip["status"] == status for clip in outcomes)
                  for status in ("published", "rejected", "no_tour", "unpublished")}
        receipt = {"kind": "whats-new-clip-delivery", "tip": tip, "counts": {"planned": len(outcomes), **counts},
                   "clips": outcomes}
        # Both publish jobs tee stdout into their step summary. Keep the JSON on one log line for readback.
        print(f"\nWhat's New clips: {counts['published']}/{len(outcomes)} planned roles published, "
              f"{counts['rejected']} rejected, {counts['no_tour']} without a tour, "
              f"{counts['unpublished']} unconfirmed.")
        print("\n```json", json.dumps(receipt), "```", sep="\n")


def _publish_clips(outcomes: list[dict], results: Path, scratch: Path, tip: str, specs: Path | None,
                   befores: dict[str, str]) -> list[str]:
    files, problems, failed, broken = [], [], [], []
    # tour.py names a tour's folder by the slug of its file's name (40 characters at most).
    folder = tour_module().slug
    for clip in outcomes:
        clip_id, role = clip["id"], clip["role"]
        local = scratch / f"{clip_id}-{role}.webp"
        pictures = scratch / f"{clip_id}-{role}-frames"
        tour_dir = results / role / folder(clip_id)
        if not tour_dir.is_dir():
            # The tour never ran: its app did not build ("no app at SHA; its befores wait") or the step
            # ran out of time. Nothing says the spec fails, so no marker: markers put the befores of a
            # commit that does not compile behind every other row, past PLAN_LIMIT (2026-11-16).
            before = befores.get(clip_id) or ""
            if role == "before" and reported_no_build(results, before):  # a full SHA in this plan, or no marker
                broken.append(before)
                clip.update(status="no_tour",
                            reason=f"its app at {before[:12]} does not compile; no later nightly builds it again")
            else:
                clip.update(status="no_tour", reason="its tour did not run; it waits for the next tour")
            problems.append(f"{clip_id} {role}: {clip['reason']}")
            continue
        try:
            render_tour(clip_id, tour_dir, local, pictures, role=role)
            frames = sorted(pictures.glob("*.png"))
            if not frames:
                raise ClipError("the encoder kept no frames to check")
        except (ClipError, OSError, ValueError) as error:
            clip.update(status="rejected", reason=str(error))
            problems.append(f"{clip_id} {role}: {error}")
            if ID.fullmatch(clip_id) and role in AUTO_ROLES:
                failed.append((clip_id, role))
            continue
        files.append((f"whats-new/{clip_id}/clip-auto-{role}.webp", local, clip, frames))
    if files:
        pr_media = pr_media_module()
        if pr_media.privacy_module().ocr_binary() is None:
            raise ClipError("publish-auto reads every frame first, and no OCR is set up")
        # One check for all of them: a refusal names paths and kinds only, and uploads nothing. Each frame is
        # named under its clip's path, so a refusal says which clip and frame.
        pr_media.check_privacy([(f"{path}.frames/{frame.name}", frame)
                                for path, _, _, frames in files for frame in frames], REPO)
        for path, local, clip, _ in files:
            clip_id, role = clip["id"], clip["role"]
            data = local.read_bytes()
            pr_media.put_file(REPO, BRANCH, path, local, f"What's New clip: {clip_id} ({role}, nightly tour)",
                              checked=True)
            clip.pop("reason")
            clip.update(status="published", url=auto_url(clip_id, role), sha256=hashlib.sha256(data).hexdigest(),
                        bytes=len(data))
            print(clip["url"])
    if failed or broken:
        markers = {}
        for commit in dict.fromkeys(broken):
            local = scratch / f"no-build-{commit}.json"
            local.write_text(json.dumps({"tip": tip, "commit": commit}) + "\n")
            markers[no_build_path(commit)] = local
        for clip_id, role in failed:
            local = scratch / f"{clip_id}-{role}.failed.json"
            local.write_text(json.dumps({"tip": tip, "spec": spec_digest(clip_id, specs)}) + "\n")
            markers[failed_path(clip_id, role)] = local
        try:
            # JSON of hex digits only; put_files still reads it through the privacy check.
            pr_media_module().put_files(REPO, BRANCH, markers, f"What's New clips: {len(failed)} tour(s) failed, {len(markers) - len(failed)} commit(s) "
                                        "do not compile (nightly tour)")
        except Exception as error:  # MediaError, a lost push race: the rows plan as never tried
            problems.append(f"failure markers not written: {type(error).__name__}")
    return problems


def check(specs: Path = SPECS, highlights: Path = HIGHLIGHTS) -> list[str]:
    problems = []
    for path in sorted(specs.glob("*.json")) if specs.is_dir() else []:
        if not (highlights / f"{path.stem}.md").is_file():
            problems.append(f"{path.name}: no highlight {path.stem}.md")
        try:
            spec = json.loads(path.read_text())
            errors = spec_problems(spec)
            problems += [f"{path.name}: {p}" for p in errors]
            if not errors:
                warn_duration(path.stem, spec)
        except json.JSONDecodeError as error:
            problems.append(f"{path.name}: {error}")
    for path in sorted(highlights.glob("*.md")):
        head = path.read_text().partition("\n\n")[0]
        lines = [l for l in head.splitlines() if l.lower().startswith("clip:")]
        if not lines:
            continue
        match = CLIP_LINE.match(lines[0])
        if len(lines) > 1 or not match:
            problems.append(f"{path.name}: one line 'clip: URL | SHA256'")
        elif not re.fullmatch(re.escape(f"{URL_PREFIX}{path.stem}/") + r"[0-9a-f]{12}\.webp", match["url"]):
            problems.append(f"{path.name}: the clip lives at {URL_PREFIX}{path.stem}/SHA12.webp")
        if not (specs / f"{path.stem}.json").is_file():
            problems.append(f"{path.name}: a clip needs its spec, clips/{path.stem}.json, so the next one is recorded the same way")
    return problems


def pictureless(base: str, head: str = "HEAD", root: Path = ROOT) -> list[str]:
    """The New or Improved highlights base..head adds that nothing can picture: no spec here (clips/ID.json, which
    the nightly tour records, with its before for an Improved one), no `clip:` or `gallery:` line, and no webviews/
    source or gallery file changed, the files whats-new-gallery.py plan infers a state from. Nothing records those
    (workspace-row-mark-read-unread, #66177, 2026-11-28: a context menu change with none of the four reached the
    nightly with no picture and no before/after). On 2026-11-29, 98 of origin/feat-cmux-next's 337 New or Improved
    highlights were like it, all from before this check."""
    git = lambda *a: run(["git", "-C", str(root), *a], text=True).stdout
    folder = "release-notes/next/highlights"
    added = git("diff", "--no-renames", "--diff-filter=A", "--name-only", base, head, "--", folder).split()
    changed = git("diff", "--no-renames", "--diff-filter=AM", "--name-only", base, head, "--", "webviews").split()
    gallery = any(n.startswith("webviews/") and (re.search(r"\.gallery\.tsx?$", n) or (
        n.startswith("webviews/src/") and not re.search(r"\.test\.tsx?$", n))) for n in changed)
    present = set(git("ls-tree", "-r", "--name-only", head, "--", "release-notes/next/clips").split())
    problems = []
    for path in sorted(added):
        clip_id = Path(path).stem
        if not path.endswith(".md"):
            continue
        meta = front_matter(git("show", f"{head}:{path}"))
        category = meta.get("category", "new").lower() or "new"
        if category not in {"new", "improved"} or "clip" in meta or "gallery" in meta or gallery:
            continue
        if f"release-notes/next/clips/{clip_id}.json" in present:
            continue
        problems.append(f"{clip_id}.md: {'an' if category == 'improved' else 'a'} {category.title()} highlight needs a picture: add "
                        f"release-notes/next/clips/{clip_id}.json (the nightly tour records it"
                        + (", and its before" if category == "improved" else "") + "), or a `gallery:` line")
    return problems


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="command", required=True)
    r = sub.add_parser("record")
    r.add_argument("id")
    r.add_argument("--sha")
    r.add_argument("--job")
    r.add_argument("--out", type=Path)
    d = sub.add_parser("render")
    d.add_argument("id")
    d.add_argument("--capture", type=Path, required=True)
    d.add_argument("--out", type=Path)
    p = sub.add_parser("publish")
    p.add_argument("id")
    p.add_argument("file", type=Path)
    k = sub.add_parser("check")
    k.add_argument("--base", help="also: each New or Improved highlight base..HEAD adds has a picture source")
    n = sub.add_parser("plan")
    n.add_argument("--base", required=True)
    n.add_argument("--head", required=True)
    n.add_argument("--out", type=Path, required=True)
    n.add_argument("--tours", type=Path, required=True)
    n.add_argument("--limit", type=int, default=PLAN_LIMIT)
    n.add_argument("--app", choices=APPS, help="only the specs that record this app")
    n.add_argument("--xcode", help="the tour's Xcode (version or app path); below BEFORE_BUILD_FLOOR_XCODE, no floor")
    w = sub.add_parser("write-tours")
    w.add_argument("--plan", type=Path, required=True)
    w.add_argument("--tours", type=Path, required=True)
    o = sub.add_parser("tours")
    o.add_argument("--plan", type=Path, required=True)
    o.add_argument("--role", choices=AUTO_ROLES, required=True)
    o.add_argument("--dir", type=Path, required=True)
    o.add_argument("--before", help="only the rows whose before is recorded on this commit")
    o.add_argument("--other-befores", action="store_true",
                   help="print the before commits other than --before the plan names, one per line")
    u = sub.add_parser("publish-auto")
    u.add_argument("--plan", type=Path, required=True)
    u.add_argument("--results", type=Path, required=True)
    u.add_argument("--tip", default=os.environ.get("GITHUB_SHA", ""), help="the nightly tip its failure markers name")
    i = sub.add_parser("iphone-runs")
    i.add_argument("--plan", type=Path, required=True)
    b = sub.add_parser("no-build", help="exit 0 when LOG says the before app at COMMIT does not compile, else 1")
    b.add_argument("--log", type=Path, required=True)
    b.add_argument("--commit", required=True)
    c = sub.add_parser("count")
    c.add_argument("--plan", type=Path, required=True)
    c.add_argument("--app", choices=APPS, required=True)
    x = sub.add_parser("record-iphone")
    x.add_argument("id")
    x.add_argument("--simctl-set", type=Path, required=True, help="the step's own simulator device set")
    x.add_argument("--udid", required=True)
    x.add_argument("--bundle-id", required=True)
    x.add_argument("--app", type=Path, required=True)
    x.add_argument("--out", type=Path, required=True, help="the role's folder (RESULTS/ROLE)")
    a = ap.parse_args(argv)
    try:
        if a.command == "iphone-runs":
            for line in iphone_runs(json.loads(a.plan.read_text())):
                print(line)
            return 0
        if a.command == "no-build":
            return 0 if does_not_compile(a.log.read_text(errors="replace"), a.commit) else 1
        if a.command == "count":
            print(sum(1 for row in json.loads(a.plan.read_text()) if row_app(row) == a.app))
            return 0
        if a.command == "record-iphone":
            simctl = ["xcrun", "simctl", "--set", str(a.simctl_set)]
            print(json.dumps(record_iphone(a.id, simctl, a.udid, a.bundle_id, a.app, a.out)))
            return 0
        if a.command == "plan":
            files = pr_media_git_files()
            if files is None:
                files = pr_media_files()
            rows = plan(a.base, a.head, a.tours, a.limit, exists=listed(files, published), app=a.app,
                        marker=listed(files, failure_marker), tips=shipped_tips, xcode=a.xcode)
            a.out.write_text(json.dumps(rows, indent=2) + "\n")
            print(len(rows))
            return 0
        if a.command == "write-tours":
            rows = write_tours(json.loads(a.plan.read_text()), a.tours)
            a.plan.write_text(json.dumps(rows, indent=2) + "\n")
            print(len(rows))
            return 0
        if a.command == "tours":
            rows = json.loads(a.plan.read_text())
            if a.other_befores:
                for sha in dict.fromkeys(r["before"] for r in rows if "before" in r["roles"] and r.get("before") != a.before
                                           and row_app(r) != "iphone"):
                    print(sha)
                return 0
            for row in rows:
                if row_app(row) == "iphone":
                    continue  # recorded on a simulator step, not by the Mac tour
                if a.role in row["roles"] and (a.before is None or a.role != "before" or row.get("before") == a.before):
                    print(a.dir / f"{row['id']}.json")
            return 0
        if a.command == "publish-auto":
            with tempfile.TemporaryDirectory(prefix="whats-new-clips-") as tmp:
                for problem in publish_auto(json.loads(a.plan.read_text()), a.results, Path(tmp), a.tip):
                    print(f"::warning title=What's New clip::{problem}")
            return 0
        if a.command == "check":
            problems = check() + (pictureless(a.base) if a.base else [])
            for problem in problems:
                print(problem, file=sys.stderr)
            return 1 if problems else 0
        if a.command == "publish":
            publish(a.id, a.file)
            return 0
        out = a.out or Path(f"{a.id}.webp")
        if a.command == "record":
            record(a.id, a.sha, a.job, out)
        else:
            render(a.id, a.capture, out)
        return 0
    except (ClipError, subprocess.CalledProcessError) as error:
        print(f"whats-new-clips: {error}", file=sys.stderr)
        return 1
    except Exception as error:  # pr-media.py's PrivacyError: the message names paths and kinds only
        if type(error).__name__ != "PrivacyError":
            raise
        print(f"whats-new-clips: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
