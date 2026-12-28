#!/usr/bin/env python3
"""Run cmux-next UI tours against a built app and capture each step.

    tour.py --app "<path>/cmux DEV ci-media.app" --out "$RUNNER_TEMP/media" tours/core.json [...]
    tour.py --stop "<path>/cmux DEV ci-media.app" [--stop ...]

Each tour launches the app fresh on a private control socket (the knobs
scripts/smoke-signed-app-cli.sh uses), drives it only through the bundled
`cmux` CLI (plans/cmux-next/cli.md), and writes <out>/<tour>/:

    manifest.json   steps with their command, status, output and screenshot
    shots/NN-*.png  one screenshot per step (a failed step is captured too)
    capture.mov    continuous window-only video at up to 60 fps
    frames/*.jpg    fastest available stills when no native video route works

A tour is a JSON file with a `title` and `steps`, and optionally `settings`:
the cmux-next.json the app launches with (`CMUX_NEXT_CONFIG_FILE`), a private
file in the tour's work directory, so a tour can show a setting (background
art, a theme) and `cmux settings set` writes there, never to the runner's own
settings. A tour without `settings` gets an empty private file, so every run
starts from the defaults, never from what the last run on the same tag set. `launch_args` are arguments the app launches with (`--showcase`); first-run onboarding is skipped
(`CMUX_NEXT_SKIP_ONBOARDING=1`) unless they include `--onboarding`. `customize: true` gives the launch its own empty customize folder
(`CMUX_CUSTOMIZE_DIR`, `local/customize`'s folder, in the tour's work directory,
which every terminal of the app has too), so a step can write a customize app
there and the daemon installs and reloads it; every tour gets its own folder either
way, so the runner's own customize app never draws itself into a tour's shots.
`{repo}` in a step's `cmux`
words is this checkout; in text typed into a shell (`write --text`) it is filled
in shell-quoted, so write `{repo}/a`, never `"{repo}"/a`. A step has a `title`
and optionally:

    goto      a `cmux ui goto` route, ROUTE[/VARIANT] (`cmux ui routes` lists them): the app opens that
              screen and the step fails unless it shows it; never `optional` (a failed one shoots Chief Home).
              Each shot records the screen it showed (`where`), which scripts/ci/ui_shot_check.py reads
    cmux      argv after `cmux`; app scopes get --app-socket, see `daemon`
    rpc       {"method": ..., "params": {...}}: one app control-socket request
              with no CLI verb (a DEBUG fixture such as debug.home.sidebar_fixture),
              after `cmux`; an error answer, an `error` field or `ok` false fails the step
    daemon    true for a daemon verb (notify, terminal ...): it gets
              --session cmux-app-<tag> instead of the app socket
    wait      seconds to let the UI settle before the screenshot (default 1.5)
    shot      false to skip the screenshot; a capture shot object {"name": ...} names it
    optional  why the step may fail (a feature not ported yet); its failure is
              reported as unavailable and makes the tour degraded, rather than
              letting an incomplete tour look fully verified
    readback  what `cmux-ci capture` reads back from the step's rpc answer:
              {"at": "windows.*.toasts",
              "contains": [...], "absent": [...], "empty": true, "count": 1,
              "within": 15}; a mismatch fails the capture's step. A tour run only
              checks its shape
    expect    app debug RPC postcondition: {"method": "debug.layers",
              "fields": {"field": expected_value}}; mismatches fail required
              steps and make optional steps unavailable
    capture   fixture geometry RPC {"method": ..., "params": {...}, "scale": 2,
              "menu": false}; reads top-left window-point `capture` bounds after
              settling, crops the composited snapshot, and verifies real 2x pixels
    relaunch  true: quit the app alone and open it again on the same socket, before the
              step's `cmux`/`rpc`; its daemon, Chief owner and state stay (what a person's
              quit and reopen keeps)
    hold      true: from this step on, every chat attach waits (the chat stays in its loading state, its
              history not yet arrived), set before the step's relaunch, `cmux` and `rpc`; the step's
              shot waits until an attach is held. false: let them load (the loaded state). Needs a
              debug acpmux (`--acpmux`): release builds have no hold (ACPMUX_TEST_HOLD_ATTACH)
    grow      on a `relaunch` step of a tour with `history`: while the app is closed, the saved chat
              is rewritten with this many turns, so the reopened app's saved copy shows the old
              length and its live page the new one (a chat that grew since the copy was saved)
    collect   a file name (`sidebar-order.png`) for an image the step's `rpc`
              writes itself, as debug.palette.capture does for the palette panel
              the window shot leaves out: `{collect}` in the rpc's params is its
              path, and the image is kept beside the step's shot as a "collected"
              window; an rpc that writes none fails the step

`history` seeds the launch's own acpmux home with one saved chat of real-looking history
before the app opens (webviews/scripts/agent-pane/chat-load/fixture.ts: {"turns": N, "noise":
K, "harness": name}), so a tour shows a chat with N turns, loading and loaded, the same on
every run and on base and head. `{history}` in a step's `cmux` words or `rpc` params is the
chat's session id (`agent.openSessionTab` opens it in a tab), `{history_link}` this build's
link to it (a `link.open` of it asks the person first; synthetic input cannot answer). With `--acpmux BIN`
the app runs that acpmux (a `cargo build -p acpmux` debug binary, CMUX_NEXT_ACPMUX_BIN; DEBUG
apps only), which `hold` needs. The tours in chat-states/ use them; they need that binary, so
they are not in tours/, which the media job runs with a release acpmux.

Screenshots are the DEV app's own drawing of its main window
(`debug.window_snapshot`, which needs no grant), child windows it owns
included, so nothing covering the window (permission prompts, other jobs'
windows) is in them. A build that cannot snapshot falls back to that window
alone by its window server id (`screencapture -l`, run in the console user's
session as the E2E recorder on main does), never the display, so tours on one
Mac never capture each other. The app is never activated: the tour drives it
through its socket, so concurrent tours do not trade focus or the key window.

`--stop` ends what a built app left running and exits: its tagged daemon
through its own socket, then every process whose executable is in the bundle
(the app, the chief host and its acpmux daemon and router), SIGKILL after
STOP_GRACE seconds. The tour job runs it whatever happened before, since a
cancel can land while the app starts and outlive this process's own cleanup.

The manifest records `result` as `pass`, `degraded`, or `failed`. Optional
failures keep the process exit status green for compatibility, but result in a
degraded manifest that publishers and reviewers can distinguish from a full
pass. The media is written either way.
"""

from __future__ import annotations

import argparse
import getpass
import json
import math
import os
from pathlib import Path
import plistlib
import re
import selectors
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
from typing import Any
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass

MAX_SECONDS = 300

STEP_KEYS = {"title", "relaunch", "hold", "grow", "goto", "cmux", "rpc", "daemon", "wait", "shot", "display", "optional", "expect", "windows", "capture",
             "collect",
             # Read by `cmux-ci capture` only (whats-new-clips.py CAPTURE_ONLY_STEP_KEYS): where a clip's
             # steps are and where its video starts. A tour run takes them and does nothing with them.
             "clip", "record",
             # Read by `cmux-ci capture` only (cmuxterm-hq build-fleet/pr_capture/driver.py): the text the step's
             # answer must show. A tour run checks its shape (READBACK_KEYS) and nothing more.
             "readback"}
# A step's `readback` (what `cmux-ci capture` reads back from the step's answer): `at` a dotted path into the
# answer (`*` every item), `contains` and `absent` lists of text, `empty` true, `count` a number of items, and
# `within` seconds to ask a read-only rpc again until it matches.
READBACK_KEYS = {"at", "contains", "absent", "empty", "count", "within"}
# A capture shot object (`cmux-ci capture`'s CuaDriver shot, e.g. text-inputs-glass/states.py) in a tour this script
# also runs: a shot named `name`. tour.py already shoots the other windows and never dismisses, so `with_popups` and
# `dismiss` change nothing here. Rejecting it failed every nightly tour's --check (new-tab-resume.json, 2026-11-21).
SHOT_OBJECT_KEYS = {"name", "with_popups", "dismiss"}
SHOT_NAME = re.compile(r"[a-z0-9][a-z0-9-]{0,47}")
# A `collect` image's file name; it is kept as shots/NN-collect-<name>.png, a shot name publish.py takes.
COLLECT_NAME = re.compile(r"([a-z0-9][a-z0-9-]{0,31})\.png")
# Other windows a step shoots beside the main one (floating panels, popovers,
# sheets), at most this many, each at least this big in points.
MAX_OTHER_WINDOWS = 4
MIN_OTHER_WINDOW = (40, 24)
# All of a step's other-window shots share this many seconds.
OTHER_WINDOWS_BUDGET = 20.0
TOUR_KEYS = {"title", "steps", "settings", "env", "customize", "launch_args", "harnessFixture", "menus", "history"}
# `history`: the saved chat a tour launches with (seed_history): turns 1..HISTORY_MAX_TURNS.
HISTORY_KEYS = {"turns", "noise", "harness"}
HISTORY_MAX_TURNS = 5000
# How long a `hold: true` step waits for an attach to reach the hold before its shot.
HOLD_REACH_TIMEOUT = 30.0
# A directional focus right after a pane close (focus_after_close).
DIRECTIONAL_FOCUS = {"focusLeft", "focusRight", "focusUp", "focusDown"}
# Focus moves that open no pane, so they never undo a close (ActionCatalog+Focus.swift).
FOCUS_MOVES = DIRECTIONAL_FOCUS | {
    "focusPreviousPane", "focusNextPane", "focusPaneByNumber", "pane.focus", "column.focusLeft",
    "column.focusRight", "focusHistoryBack", "focusHistoryForward", "focusHistoryLast"}
PANE_CLOSES = {"closePane", "pane.closeOthers"}
DEFAULT_WAIT = 1.5
STEP_TIMEOUT = 20.0
POSTCONDITION_TIMEOUT = 2.0
SOCKET_TIMEOUT = 60.0
# --stop: seconds a bundle's processes get after SIGTERM before SIGKILL.
STOP_GRACE = 10.0
FRAME_INTERVAL = 1 / 60
# Five minutes of frames; a tour that runs longer keeps its screenshots but its
# video stops here, so a stuck step cannot fill the runner's disk.
MAX_FRAMES = 60 * MAX_SECONDS
WINDOW_TIMEOUT = 20.0
# A window snapshot paints each shown page too, so it can take a few seconds.
SNAPSHOT_TIMEOUT = 20.0
APP_WINDOW_MODE = "app window (debug.window_snapshot)"
# Still-only routes run sequentially, limited by their capture latency (at most 60 Hz).
APP_WINDOW_FRAME_INTERVAL = FRAME_INTERVAL
# scripts/release-media/host_agent.py on main looks in the same places.
HELPER_CANDIDATES = (Path.home() / "Applications/CuaSshScreenCapture.app",
                     Path("/Applications/CuaSshScreenCapture.app"))
# A long tour would make a GIF past the inline limit; split it instead.
MAX_STEPS = 30
# The CMUX_* knobs (not CMUX_NEXT_*) a tour's `env` may set. CMUX_AUTOMATIONS_DIR reaches the app's terminals
# too, so a tour's own store is the one its shells and the app's pages read. CMUX_IN_TREE_PAGES=0 keeps a tour
# that keys a page's own window (`debug.key` `target: page`) on child-window pages (scripts/cmux-next/in_tree_mode.py).
FIXTURE_ENV = frozenset({"CMUX_AUTOMATIONS_DIR", "CMUX_IN_TREE_PAGES"})
# The files a launch's app reads that a step's own CLI writes too (cmux-customize `Roots`): App.environment
# hands the CLI the launch's values, so both name one place.
APP_FILE_ENV = frozenset({"CMUX_CUSTOMIZE_DIR", "CMUX_AUTOMATIONS_DIR"})
READ_ONLY_POSTCONDITION_METHODS = {
    "debug.layers", "debug.surfaces", "debug.focus", "debug.window_list", "debug.windows",
    "debug.pane_chrome", "debug.notifications", "debug.themes", "debug.dialog",
}
# The tour's shells read these rc files, never the runner account's, whose `%n@%m` prompt names the CI
# Mac. A DEBUG app launched with CMUX_CAPTURE_SHELL_HOME (as a PR capture slot is) starts its terminals'
# zsh there (ZDOTDIR; Ghostty's wrapper hands it back before `.zshrc` runs) and names the showcase Mac
# ("Studio Mac") on its panes and its machine picker, so pr-media's privacy check
# (scripts/ci/pr_media_privacy.py) passes the tour's shots.
FIXTURE_ZSHRC = "PROMPT='tour@studio-mac %1~ %# '\nRPROMPT=''\n"
# Inherited caller context a cmux terminal exports. Left in place, a local run
# inside cmux would route the tour's commands at the caller's own workspace, and
# any of LaunchIdentity.otherCmuxMarkers makes the app drop the tour's
# CMUX_NEXT_SOCKET_PATH and CMUX_CAPTURE_SHELL_HOME as another cmux's.
SCRUBBED_ENV = ("CMUX_WORKSPACE_ID", "CMUX_SURFACE_ID", "CMUX_TAB_ID", "CMUX_PANEL_ID",
                "CMUX_SOCKET_PATH", "CMUX_SOCKET_PASSWORD", "CMUX_TUI_SOCKET", "CMUX_TAG",
                "CMUX_BUNDLE_ID", "CMUX_SOCKET", "MUX_AGENT_TOKEN_FILE")


class TourError(Exception):
    pass


def slug(text: str) -> str:
    return re.sub(r"[^a-z0-9]+", "-", text.lower()).strip("-")[:40] or "step"


def fill_collect(value: Any, path: str) -> Any:
    """`value` (an rpc's params) with every `{collect}` in its strings replaced by `path`."""
    if isinstance(value, str):
        return value.replace("{collect}", path)
    if isinstance(value, list):
        return [fill_collect(item, path) for item in value]
    if isinstance(value, dict):
        return {key: fill_collect(item, path) for key, item in value.items()}
    return value


def fill_repo(words: list[str], repo: str, where: str) -> list[str]:
    """`{repo}` in a step's words, filled in with this checkout.

    In text typed into a shell (`terminal ... write --text`) it is filled in
    shell-quoted, so a checkout path holding a space or a quote still reaches the
    command as one word. The tour must not quote it itself: its own quotes around a
    quoted path would run as two words, or end the quoting early.
    """
    typed = words.index("--text") + 1 if "write" in words and "--text" in words else None
    filled = []
    for index, word in enumerate(words):
        if index != typed:
            filled.append(word.replace("{repo}", repo))
            continue
        if re.search(r"""['"]\{repo\}|\{repo\}['"]""", word):
            raise TourError(f"{where}: `{{repo}}` in typed text is filled in quoted; drop the quotes around it")
        filled.append(word.replace("{repo}", shlex.quote(repo)))
    return filled


def load_tour(path: Path) -> dict[str, Any]:
    """The tour in `path`, checked; TourError says what is wrong with it."""
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise TourError(f"{path}: {error}") from error
    if not isinstance(data, dict) or set(data) - TOUR_KEYS:
        raise TourError(f"{path}: a tour is an object with only {sorted(TOUR_KEYS)}")
    steps = data.get("steps")
    if not isinstance(data.get("title"), str) or not data["title"].strip():
        raise TourError(f"{path}: `title` must be a non-empty string")
    if not isinstance(steps, list) or not steps:
        raise TourError(f"{path}: `steps` must be a non-empty list")
    if "settings" in data and not isinstance(data["settings"], dict):
        raise TourError(f"{path}: `settings` must be an object (the cmux-next.json the app launches with)")
    env = data.get("env", {})
    if (not isinstance(env, dict) or not all(isinstance(key, str) and (key.startswith("CMUX_NEXT_") or key in FIXTURE_ENV)
                                             and isinstance(value, str) for key, value in env.items())):
        raise TourError(f"{path}: `env` maps CMUX_NEXT_* names (or {', '.join(sorted(FIXTURE_ENV))}) to strings "
                        "({repo} is the checkout, {workdir} a private folder of the run)")
    if "customize" in data and not isinstance(data["customize"], bool):
        raise TourError(f"{path}: `customize` must be true or false")
    # The acpmux harness catalog the tour's daemon starts with (ACPMUX_HARNESS_FIXTURE, acpmux harness_fixture.rs).
    harness_fixture = data.get("harnessFixture")
    if harness_fixture is not None and (not isinstance(harness_fixture, dict)
                                        or not isinstance(harness_fixture.get("harnesses", {}), dict)):
        raise TourError(f"{path}: `harnessFixture` is an acpmux harness fixture object ({{\"harnesses\": {{...}}}})")
    if not isinstance(data.get("menus", False), bool):
        raise TourError(f"{path}: `menus` must be true or false")
    history = data.get("history")
    if history is not None and (
            not isinstance(history, dict) or set(history) - HISTORY_KEYS
            or type(history.get("turns")) is not int or not 1 <= history["turns"] <= HISTORY_MAX_TURNS
            or type(history.get("noise", 0)) is not int or not 0 <= history.get("noise", 0) <= 50
            or not isinstance(history.get("harness", "fc"), str) or not history.get("harness", "fc").strip()):
        raise TourError(f"{path}: `history` is {{\"turns\": 1..{HISTORY_MAX_TURNS}, \"noise\": 0..50, \"harness\": name}}")
    launch_args = data.get("launch_args", [])
    if not isinstance(launch_args, list) or not all(isinstance(arg, str) for arg in launch_args):
        raise TourError(f"{path}: `launch_args` must be a list of strings (arguments the app launches with)")
    if len(steps) > MAX_STEPS:
        raise TourError(f"{path}: {len(steps)} steps; split tours past {MAX_STEPS}")
    for number, step in enumerate(steps, 1):
        where = f"{path}: step {number}"
        if not isinstance(step, dict):
            raise TourError(f"{where} is not an object")
        unknown = set(step) - STEP_KEYS
        if unknown:
            raise TourError(f"{where} has unknown keys {sorted(unknown)}")
        if not isinstance(step.get("title"), str) or not step["title"].strip():
            raise TourError(f"{where} needs a `title`")
        goto = step.get("goto")
        if goto is not None:
            if not isinstance(goto, str) or not goto.strip() or "cmux" in step or "rpc" in step:
                raise TourError(f"{where}: `goto` is one route name (`cmux ui routes`), with no `cmux` or `rpc`")
            if "optional" in step:
                raise TourError(f"{where}: a `goto` step is never optional: a failed one shoots Chief Home")
            step["cmux"] = ["ui", "goto", goto.strip()]
        command = step.get("cmux")
        if command is not None and (not isinstance(command, list) or not command
                                    or not all(isinstance(word, str) for word in command)):
            raise TourError(f"{where}: `cmux` must be a non-empty list of strings")
        if "windows" in step and not isinstance(step["windows"], bool):
            raise TourError(f"{where}: `windows` must be true or false")
        rpc = step.get("rpc")
        if rpc is not None and (not isinstance(rpc, dict) or set(rpc) - {"method", "params"}
                                or not isinstance(rpc.get("method"), str) or not rpc["method"].strip()
                                or not isinstance(rpc.get("params", {}), dict)):
            raise TourError(f"{where}: `rpc` must be {{\"method\": name, \"params\": object}}")
        collect = step.get("collect")
        if collect is not None:
            if not isinstance(collect, str) or not COLLECT_NAME.fullmatch(collect):
                raise TourError(f"{where}: `collect` is a lowercase file name such as `palette.png`")
            if rpc is None or "{collect}" not in json.dumps(rpc.get("params") or {}):
                raise TourError(f"{where}: `collect` needs an `rpc` whose params name `{{collect}}`")
        if step.get("daemon") and command is None:
            raise TourError(f"{where}: `daemon` needs a `cmux` command")
        capture = step.get("capture")
        if capture is not None:
            if (not isinstance(capture, dict) or set(capture) - {"method", "params", "scale", "menu"}
                    or not isinstance(capture.get("method"), str) or not capture["method"].strip()
                    or not isinstance(capture.get("params", {}), dict)
                    or type(capture.get("scale")) is not int or capture["scale"] != 2
                    or not isinstance(capture.get("menu", False), bool)
                    or step.get("display") or step.get("shot") is False):
                raise TourError(f"{where}: `capture` requires a geometry RPC, scale 2 and an app-window shot")
        wait = step.get("wait", DEFAULT_WAIT)
        if isinstance(wait, bool) or not isinstance(wait, (int, float)) or not 0 <= wait <= 30:
            raise TourError(f"{where}: `wait` must be 0 to 30 seconds")
        for key in ("daemon", "display"):
            if key in step and not isinstance(step[key], bool):
                raise TourError(f"{where}: `{key}` must be true or false")
        shot = step.get("shot", True)
        if not isinstance(shot, bool) and not (
                isinstance(shot, dict) and set(shot) <= SHOT_OBJECT_KEYS
                and isinstance(shot.get("name"), str) and SHOT_NAME.fullmatch(shot["name"])
                and all(isinstance(shot.get(key, False), bool) for key in ("with_popups", "dismiss"))):
            raise TourError(f"{where}: `shot` is true, false or a capture shot object "
                            "{\"name\": lowercase-slug, \"with_popups\": bool, \"dismiss\": bool}")
        if "grow" in step and (type(step["grow"]) is not int or not 1 <= step["grow"] <= HISTORY_MAX_TURNS
                               or not step.get("relaunch") or data.get("history") is None):
            raise TourError(f"{where}: `grow` is the saved chat's new turn count (1 to {HISTORY_MAX_TURNS}), "
                            "on a `relaunch` step of a tour with `history`")
        if "hold" in step and not isinstance(step["hold"], bool):
            raise TourError(f"{where}: `hold` must be true (attaches wait) or false (they load)")
        if "optional" in step and (not isinstance(step["optional"], str) or not step["optional"].strip()):
            raise TourError(f"{where}: `optional` is the reason the step may fail")
        readback = step.get("readback")
        if readback is not None:
            if not isinstance(readback, dict) or not readback or set(readback) - READBACK_KEYS:
                raise TourError(f"{where}: `readback` is an object of {sorted(READBACK_KEYS)}")
            if "at" in readback and (not isinstance(readback["at"], str) or not readback["at"].strip()):
                raise TourError(f"{where}: `readback.at` is a dotted path into the step's answer")
            for key in ("contains", "absent"):
                words = readback.get(key, [])
                if not isinstance(words, list) or not all(isinstance(w, str) and w.strip() for w in words):
                    raise TourError(f"{where}: `readback.{key}` is a list of non-empty strings")
            if "empty" in readback and readback["empty"] is not True:
                raise TourError(f"{where}: `readback.empty` is true or left out")
            if "count" in readback and (type(readback["count"]) is not int or readback["count"] < 0):
                raise TourError(f"{where}: `readback.count` is a whole number of items")
            within = readback.get("within", 0)
            if isinstance(within, bool) or not isinstance(within, (int, float)) or not 0 <= within <= 30:
                raise TourError(f"{where}: `readback.within` is 0 to 30 seconds")
            if rpc is None:
                raise TourError(f"{where}: `readback` needs an `rpc` whose answer it reads")
        expect = step.get("expect")
        if expect is not None:
            if not isinstance(expect, dict) or set(expect) - {"method", "fields"}:
                raise TourError(f"{where}: `expect` must contain only `method` and `fields`")
            if not isinstance(expect.get("method"), str) or not expect["method"].strip():
                raise TourError(f"{where}: `expect.method` must be a non-empty string")
            if (not isinstance(expect.get("fields"), dict) or not expect["fields"]
                    or not all(isinstance(field, str) and field for field in expect["fields"])):
                raise TourError(f"{where}: `expect.fields` must be a non-empty object of field names")
    focus_after_close(path, steps)
    # Launch environment for fixture seams (a fixture browser-import home); {repo} is this checkout.
    repo = str(Path(__file__).resolve().parents[3])
    launch_env = {key: value.replace("{repo}", repo) for key, value in env.items()}
    for number, step in enumerate(steps, 1):
        if step.get("cmux"):
            step["cmux"] = fill_repo(step["cmux"], repo, f"{path}: step {number}")
    # {repo} in the fixture's strings too, so a harness can run a checkout file (acpmux's fake_agent.py).
    if harness_fixture is not None:
        harness_fixture = json.loads(json.dumps(harness_fixture).replace("{repo}", json.dumps(repo)[1:-1]))
    return {"name": slug(path.stem), "title": data["title"].strip(), "steps": steps, "settings": data.get("settings"),
            "env": launch_env, "customize": data.get("customize", False), "launch_args": launch_args,
            "harness_fixture": harness_fixture, "menus": data.get("menus", False), "history": history}


def _action(step: dict[str, Any]) -> str | None:
    """The action id a `cmux action run ID ...` step runs, else None."""
    command = step.get("cmux") or []
    return command[2] if len(command) >= 3 and command[:2] == ["action", "run"] else None


def _keeps_panes(step: dict[str, Any]) -> bool:
    """A step that opens no pane: a wait, a setting, a tunable, or a focus move."""
    command, rpc = step.get("cmux"), step.get("rpc")
    if command is None and rpc is None:
        return True
    if rpc is not None:
        return command is None and rpc["method"] == "debug.tunables"
    action = _action(step)
    return command[0] == "settings" or action in FOCUS_MOVES


def focus_after_close(path: Path, steps: list[dict[str, Any]]) -> None:
    """A directional focus is refused when the last step that changed the panes closed one: the close
    leaves the focus on a neighbour, and when it left one pane the move fails with "no pane left of
    the focused pane", which fails the whole capture (#27839's main-pane tour)."""
    for number, step in enumerate(steps, 1):
        if _action(step) not in DIRECTIONAL_FOCUS:
            continue
        for earlier in reversed(steps[:number - 1]):
            if _action(earlier) in PANE_CLOSES:
                raise TourError(
                    f"{path}: step {number} runs {_action(step)} after {_action(earlier)} with no pane opened "
                    "between: the close already focused a neighbour, and with one pane left the move fails. "
                    "Drop the step, or focus a pane by number (focusPaneByNumber)")
            if not _keeps_panes(earlier):
                break


def command_line(argv: list[str]) -> str:
    return " ".join(word if re.fullmatch(r"[\w@%+=:,./-]+", word) else json.dumps(word) for word in argv)


def on_console() -> tuple[str, str] | None:
    """(user, uid) of the session on the physical display: the IOConsoleUsers entry with kCGSSessionOnConsoleKey
    (`ioreg`, needs no right), or None when the registry names none or cannot be read.

    Not /dev/console's owner: that names whoever logged in last. Since `fleet gui-ci-users` (cmuxterm-hq#13193,
    2026-11-18) logs cmuxci-gui-01..03 in through each GUI mini's Screen Sharing, /dev/console reads cmuxci-gui-03
    while the runner's own user `cmux` is on the display. The tour then hopped to cmuxci-gui-03 through `sudo -n
    launchctl asuser`, which the runner may not do, and every What's New clip failed at launch with "sudo: a password
    is required" (cmux-next-media runs 44661108446, 44677589803, 44686797632). cmuxterm-hq
    docs/handbook/console-user-read-as-last-login.md."""
    try:
        raw = subprocess.run(["ioreg", "-n", "Root", "-d1", "-a"], capture_output=True, timeout=10).stdout
        users = plistlib.loads(raw).get("IOConsoleUsers") or []
    except Exception:  # no ioreg (Linux), or an unreadable registry: the caller falls back to /dev/console
        return None
    for entry in users:
        if isinstance(entry, dict) and entry.get("kCGSSessionOnConsoleKey") and entry.get("kCGSSessionUserNameKey"):
            uid = entry.get("kCGSSessionUserIDKey")
            return str(entry["kCGSSessionUserNameKey"]), "" if uid is None else str(uid)
    return None


class Session:
    """Runs commands in the console user's GUI session.

    `prefix` reaches that session from another user (app launch, kill).
    The app's own window (debug.window_snapshot) needs no grant and shows
    nothing that covers it, such as permission prompts or another job's
    windows, so the screen is only the fallback for an app without it.
    Capture needs Screen Recording, which a job's process may not have, so
    three routes are probed once and the first that writes an image wins:
    screencapture from this process, screencapture through `launchctl
    asuser` (main's E2E recorder; needs passwordless sudo), and an approved
    CuaSshScreenCapture.app (main's scripts/release-media helper backend).
    With none of them, `app_window` is set: the app snapshots its own window.
    """

    def __init__(self) -> None:
        self.prefix: list[str] = []
        self.user = getpass.getuser()
        console, uid = on_console() or (subprocess.run(["stat", "-f", "%Su", "/dev/console"],
                                                       capture_output=True, text=True).stdout.strip(), "")
        asuser: list[str] = []
        if console and console not in ("root", "loginwindow"):
            uid = uid or subprocess.run(["id", "-u", console], capture_output=True, text=True).stdout.strip()
            asuser = ["sudo", "-n", "launchctl", "asuser", uid, "sudo", "-n", "-H", "-u", console]
            if console != self.user:
                self.prefix = asuser
                self.user = console
        self.capture_prefix = self.prefix
        self.capture_mode = "unprobed"
        self.capture_routes = [("direct", self.prefix)] + ([("launchctl asuser", asuser)] if asuser and asuser != self.prefix else [])
        self.helper: Path | None = None
        self.app_window = False

    def run(self, argv: list[str], timeout: float = 15) -> subprocess.CompletedProcess[str]:
        return subprocess.run(self.prefix + argv, capture_output=True, text=True, timeout=timeout)

    def capture(self, argv: list[str], timeout: float = 15) -> subprocess.CompletedProcess[str]:
        return subprocess.run(self.capture_prefix + argv, capture_output=True, text=True, timeout=timeout)

    def probe_once(self) -> None:
        """probe_capture on first use, in a scratch folder that never leaves the runner."""
        if self.capture_mode != "unprobed":
            return
        probe = Path(tempfile.mkdtemp(prefix="cmux-tour-probe.", dir="/tmp"))
        try:
            self.probe_capture(self.shareable(probe))
        finally:
            # The probe captured the whole display.
            shutil.rmtree(probe, ignore_errors=True)

    def probe_capture(self, scratch: Path) -> None:
        """Pick the capture route that writes a display image; notes every attempt."""
        notes = []
        for mode, prefix in self.capture_routes:
            image = scratch / f"probe-{len(notes)}.jpg"
            try:
                done = subprocess.run(prefix + ["/usr/sbin/screencapture", "-x", "-t", "jpg", "-D", "1", str(image)],
                                      capture_output=True, text=True, timeout=15)
                said = (done.stderr or done.stdout).strip() or f"exit {done.returncode}"
            except (OSError, subprocess.SubprocessError) as error:
                said = str(error)
            if image.is_file() and image.stat().st_size > 0:
                self.capture_prefix, self.capture_mode = prefix, mode
                return
            notes.append(f"{mode}: {said}")
        for helper in HELPER_CANDIDATES:
            if not helper.is_dir():
                continue
            image = scratch / "probe-helper.png"
            if self.helper_capture(helper, ["desktop"], image) is None:
                self.helper, self.capture_mode = helper, "helper"
                return
            notes.append(f"{helper.name}: wrote no image (not approved for Screen Recording?)")
        if not any(helper.is_dir() for helper in HELPER_CANDIDATES):
            notes.append("no CuaSshScreenCapture.app")
        # The app's own window needs no grant; a build without the debug verb
        # reports its error on every shot instead.
        print("no screen capture route (" + "; ".join(notes) + ")", flush=True)
        self.app_window = True
        self.capture_mode = APP_WINDOW_MODE

    def helper_capture(self, helper: Path, what: list[str], path: Path) -> str | None:
        """One helper capture (`desktop` or `window <id>`) to a PNG; None on success."""
        try:
            path.unlink(missing_ok=True)
            done = subprocess.run(self.prefix + ["/usr/bin/open", "-g", "-n", "-W", str(helper), "--args", *what, str(path)],
                                  capture_output=True, text=True, timeout=60)
        except (OSError, subprocess.SubprocessError) as error:
            return str(error)
        if path.is_file() and path.stat().st_size > 0:
            return None
        return (done.stderr or done.stdout).strip() or "the helper wrote no image"

    def window_id(self, pid: int, size: tuple[int, int] | None = None) -> int | None:
        """The window server id of `pid`'s on-screen normal window of this size (the main window's), else its
        largest on-screen one, from the window list (ids and bounds need no Screen Recording grant)."""
        width, height = size or (0, 0)
        script = ('ObjC.import("CoreGraphics");'
                  'var list = ObjC.deepUnwrap(ObjC.castRefToObject($.CGWindowListCopyWindowInfo('
                  '$.kCGWindowListOptionOnScreenOnly | $.kCGWindowListExcludeDesktopElements, 0))) || [];'
                  f'var mine = list.filter(function (w) {{ return w.kCGWindowOwnerPID === {int(pid)} && w.kCGWindowLayer === 0; }});'
                  'function area(w) { return w.kCGWindowBounds.Width * w.kCGWindowBounds.Height; }'
                  f'var sized = mine.filter(function (w) {{ return Math.abs(w.kCGWindowBounds.Width - {int(width)}) <= 1'
                  f' && Math.abs(w.kCGWindowBounds.Height - {int(height)}) <= 1; }});'
                  'var pick = (sized.length ? sized : mine).sort(function (a, b) { return area(b) - area(a); });'
                  'pick.length ? String(pick[0].kCGWindowNumber) : ""')
        try:
            done = self.capture(["osascript", "-l", "JavaScript", "-e", script])
        except (OSError, subprocess.SubprocessError):
            return None
        text = done.stdout.strip()
        return int(text) if text.isdigit() else None

    def shareable(self, path: Path) -> Path:
        """A directory the session's user can write when that user is someone else."""
        path.mkdir(parents=True, exist_ok=True)
        if self.prefix or self.capture_prefix:
            path.chmod(0o777)
        return path


class Screen:
    """Screenshots of the app's main window through `app` (debug.window_snapshot),
    or, after use_display(), of that window alone by its window server id
    (`screencapture -l`), which shows the window even when another covers it."""

    def __init__(self, session: Session, scratch: Path | None = None, app: App | None = None) -> None:
        self.session = session
        self.scratch = scratch or Path(tempfile.gettempdir())
        self.app = app
        self.rect: tuple[int, int, int, int] | None = None
        self.pid: int | None = None
        self.window_id: int | None = None

    @property
    def mode(self) -> str:
        return APP_WINDOW_MODE if self.app else self.session.capture_mode

    def use_display(self, pid: Any) -> None:
        """Capture the app's window through the window server from now on; follow() again after."""
        self.app = None
        self.rect = None
        self.pid = pid if isinstance(pid, int) else None

    def follow(self, frame: list[float] | None) -> None:
        """Aim at a window frame (NSWindow coordinates: bottom-left origin on the primary screen)."""
        # Without a usable window frame (none, gone, too small) nothing is captured.
        self.rect = None
        if not frame or len(frame) != 4 or frame[2] < 50 or frame[3] < 50:
            return
        self.rect = tuple(int(value) for value in frame)
        if not self.app:
            # The on-screen window of the main window's size (main_window_frame); child windows (Chromium
            # pages, overlay panels) are separate windows this route leaves out, so it is the last resort
            # for builds that cannot snapshot themselves.
            self.window_id = self.session.window_id(self.pid, (self.rect[2], self.rect[3])) if self.pid else None

    def capture(self, path: Path, kind: str = "png") -> str | None:
        """Write a screenshot of the app's window; None on success, else what went wrong.

        Never the display: the runner's console is shared with other jobs'
        windows, and these images are published.
        """
        if not self.rect:
            return "no app window on screen to capture"
        if self.app:
            return self.app_window_capture(path, kind)
        if self.window_id is None:
            return "no window server id for the app's window"
        if self.session.helper:
            return self.helper_capture(path, kind)
        argv = ["/usr/sbin/screencapture", "-x", "-o", "-t", kind, f"-l{self.window_id}", str(path)]
        try:
            done = self.session.capture(argv)
        except subprocess.TimeoutExpired:
            return "screencapture timed out"
        if path.is_file() and path.stat().st_size > 0:
            return None
        return (done.stderr or done.stdout or f"screencapture exited {done.returncode}").strip()

    def helper_capture(self, path: Path, kind: str) -> str | None:
        """The app's window through the helper (`window <id>`), as PNG or JPEG."""
        raw = path if kind == "png" else self.scratch / f"helper-{threading.get_ident()}.png"
        problem = self.session.helper_capture(self.session.helper, ["window", str(self.window_id)], raw)
        if problem or raw == path:
            return problem
        done = subprocess.run(["sips", "-s", "format", "jpeg", str(raw), "--out", str(path)],
                              capture_output=True, text=True)
        raw.unlink(missing_ok=True)
        if path.is_file() and path.stat().st_size > 0:
            return None
        return (done.stderr or done.stdout).strip() or "sips wrote no image"

    def app_window_capture(self, path: Path, kind: str) -> str | None:
        """The app's main window as it draws it (debug.window_snapshot), as PNG or JPEG."""
        # The app writes PNG; a JPEG starts in scratch and sips converts it.
        raw = path if kind == "png" else self.scratch / f"window-{threading.get_ident()}.png"
        try:
            raw.unlink(missing_ok=True)
            result = self.app.request("debug.window_snapshot", {"kind": "main", "path": str(raw)},
                                      timeout=SNAPSHOT_TIMEOUT)
        except (OSError, ValueError, TourError) as error:
            return f"debug.window_snapshot: {error}"
        if not isinstance(result, dict) or result.get("error"):
            problem = result.get("error") if isinstance(result, dict) else "no result"
            raw.unlink(missing_ok=True)
            return f"debug.window_snapshot: {problem}"
        if not raw.is_file() or raw.stat().st_size == 0:
            return "debug.window_snapshot wrote no image"
        if raw == path:
            return None
        done = subprocess.run(["sips", "-s", "format", "jpeg", str(raw), "--out", str(path)],
                              capture_output=True, text=True)
        raw.unlink(missing_ok=True)
        if path.is_file() and path.stat().st_size > 0:
            return None
        return (done.stderr or done.stdout).strip() or "sips wrote no image"


def frame_interval(mode: str) -> float:
    """Seconds between video frames for the session's capture route."""
    return APP_WINDOW_FRAME_INTERVAL if mode == APP_WINDOW_MODE else FRAME_INTERVAL


class WindowVideo:
    """capture.mov of the app's largest window (record-window.swift). With `menus`, every window of the app
    cut to that window's frame, so an open native menu (its own window) is in the video too."""

    def __init__(self, session, pid: int | None, directory: Path, scratch: Path, menus: bool = False):
        self.session, self.pid = session, pid
        self.menus = menus
        self.path = directory / "capture.mov"
        self.scratch = scratch
        self.process = None
        self.log = None
        self.reason = ""
        self.log_path = self.scratch / "record-window.log"

    def start(self) -> bool:
        if sys.platform != "darwin" or self.pid is None:
            self.reason = "ScreenCaptureKit requires macOS and an app PID"
            return False
        binary = self.scratch / "record-window"
        source = Path(__file__).with_name("record-window.swift")
        try:
            built = subprocess.run(["xcrun", "swiftc", "-parse-as-library", str(source), "-o", str(binary)],
                                   capture_output=True, text=True, timeout=120)
            if built.returncode:
                self.reason = "ScreenCaptureKit helper unavailable: " + built.stderr[-500:]
                return False
            # Both existing console routes can have different Screen Recording grants.
            for mode, prefix in self.session.capture_routes:
                self.path.unlink(missing_ok=True)
                self.log = self.log_path.open("w+")
                self.process = subprocess.Popen(prefix + [str(binary), str(self.pid), str(self.path)] + (["--menus"] if self.menus else []),
                                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.log,
                                                text=True)
                with selectors.DefaultSelector() as ready:
                    ready.register(self.process.stdout, selectors.EVENT_READ)
                    if ready.select(timeout=30) and self.process.stdout.readline().strip() == "READY":
                        return True
                self.stop()
                self.reason = f"ScreenCaptureKit unavailable through {mode}: " + self.log_path.read_text()[-500:].strip()
        except (OSError, subprocess.SubprocessError) as error:
            self.reason = str(error)
            self.stop()
        self.path.unlink(missing_ok=True)
        return False

    def stop(self) -> bool:
        if self.process is None:
            return False
        process, self.process = self.process, None
        try:
            process.communicate(input="\n", timeout=20)
        except (OSError, subprocess.TimeoutExpired):
            process.kill()
            process.communicate()
        finally:
            if self.log:
                self.log.close()
                self.log = None
        return process.returncode == 0 and self.path.is_file() and self.path.stat().st_size > 0


class Recorder(threading.Thread):
    """Frames of the app's window about every `interval` seconds, tagged with the step."""

    def __init__(self, screen: Screen, directory: Path) -> None:
        super().__init__(daemon=True)
        self.screen = screen
        self.directory = directory
        self.step = 0
        self.frames: list[dict[str, Any]] = []
        self.error: str | None = None
        # The window's frames stopped for good while the tour ran (the app quit or closed its window):
        # {"step", "time", "reason"} of the first failed capture after the last frame, None while frames come.
        self.ended: dict[str, Any] | None = None
        self.stopping = threading.Event()
        self.lock = threading.Lock()
        self.interval = frame_interval(screen.mode)
        self.started = 0.0
        self.elapsed = 0.0

    def run(self) -> None:
        self.started = time.monotonic()
        while not self.stopping.is_set() and time.monotonic() - self.started < MAX_SECONDS:
            started = time.monotonic()
            with self.lock:
                if self.stopping.is_set():
                    break
                if len(self.frames) >= MAX_FRAMES:
                    self.error = f"the video stops at {MAX_FRAMES} frames"
                    break
                path = self.directory / f"frame-{len(self.frames):05d}.jpg"
            problem = self.screen.capture(path, "jpg")
            with self.lock:
                if self.stopping.is_set():
                    path.unlink(missing_ok=True)
                    break
                if problem:
                    self.error = problem
                    if self.frames and self.ended is None:
                        self.ended = {"step": self.step, "time": round(started - self.started, 3), "reason": problem}
                else:
                    self.ended = None
                    self.frames.append({"file": f"frames/{path.name}", "step": self.step,
                                        "time": started - self.started})
            self.stopping.wait(max(0.0, self.interval - (time.monotonic() - started)))

    def stop(self) -> list[dict[str, Any]]:
        """Stop recording; the frames kept, which nothing appends to afterwards."""
        with self.lock:
            self.stopping.set()
            self.elapsed = min(MAX_SECONDS, time.monotonic() - self.started) if self.started else 0.0
            frames = list(self.frames)
        if self.is_alive():
            # A capture in flight is bounded (60 s for the helper); its frame is dropped.
            self.join(timeout=65)
        return frames


def clean_tag(tag: Any) -> str:
    """The tag as DaemonLauncher.sessionName reduces it to one path component."""
    return re.sub(r"[^A-Za-z0-9_.-]", "-", str(tag or "")).strip("-.")


class App:
    """One launch of the app on a private socket, driven through its bundled CLI."""

    def __init__(self, app_path: Path, session: Session, workdir: Path, *, fresh_state: bool = False,
                 settings: dict[str, Any] | None = None, launch_env: dict[str, str] | None = None,
                 launch_args: list[str] | None = None) -> None:
        self.app_path = app_path
        # Extra environment knobs and app arguments for one launch (the nightly
        # visual gate's states launch with --showcase, for example).
        self.launch_env = dict(launch_env or {})
        self.launch_args = list(launch_args or [])
        self.session = session
        self.fresh_state = fresh_state
        self.cli_path = app_path / "Contents/Resources/bin/cmux"
        with (app_path / "Contents/Info.plist").open("rb") as plist:
            info = plistlib.load(plist)
        self.executable = app_path / "Contents/MacOS" / info["CFBundleExecutable"]
        self.bundle_tag = clean_tag((info.get("LSEnvironment") or {}).get("CMUX_TAG"))
        # sun_path holds 104 bytes, so the socket lives in a short private directory.
        self.workdir = workdir
        self.socket_path = session.shareable(workdir) / "s.sock"
        self.log_path = workdir / "app.log"
        # The run's own settings file: the tour's `settings`, else empty. Never the tagged app's own file, which
        # outlives the run: a1422's tour ended on `settings set appearance.density spacious`, its next run on the
        # same tag started at Spacious, and its Default shots read as "density does nothing" (2026-12-03).
        self.settings_path: Path = session.shareable(workdir) / "cmux-next.json"
        self.settings_path.write_text(json.dumps(settings or {}, indent=2) + "\n", encoding="utf-8")
        if session.prefix:
            self.settings_path.chmod(0o666)
        self.process: subprocess.Popen[bytes] | None = None
        self.identity: dict[str, Any] = {}
        # The attach hold's file (ACPMUX_TEST_HOLD_ATTACH, set by run_tour when a step holds): while it exists,
        # the debug acpmux answers no chat attach; it writes `<file>.reached` when one waits.
        self.hold_path: Path | None = None
        # The acpmux the app runs and the home it was seeded in (`history`), so cleanup ends that daemon.
        self.acpmux_bin: Path | None = None
        self.acpmux_env: dict[str, str] = {}
        self.history: dict[str, Any] = {}

    def hold_attach(self, on: bool) -> None:
        """`hold: true` makes every chat attach wait; false lets them load."""
        if self.hold_path is None:
            raise TourError("`hold` needs the tour's attach hold (run_tour sets it)")
        reached = Path(f"{self.hold_path}.reached")
        if on:
            reached.unlink(missing_ok=True)
            self.hold_path.write_text("hold\n", encoding="utf-8")
        else:
            self.hold_path.unlink(missing_ok=True)

    def attach_held(self, timeout: float = HOLD_REACH_TIMEOUT) -> bool:
        """Whether an attach reached the hold within `timeout` (the chat shows its loading state)."""
        reached = Path(f"{self.hold_path}.reached")
        deadline = time.monotonic() + timeout
        while not reached.exists() and time.monotonic() < deadline:
            time.sleep(0.1)
        return reached.exists()

    def stop_acpmux(self) -> None:
        """End the acpmux daemon of the tour's own seeded home (`history`), which outlives the app."""
        if self.hold_path is not None:
            self.hold_path.unlink(missing_ok=True)
        if not self.acpmux_env:
            return
        binary = self.acpmux_bin or self.app_path / "Contents/Resources/bin/acpmux"
        try:
            subprocess.run(self.session.prefix + ["env", *[f"{k}={v}" for k, v in self.acpmux_env.items()],
                                                  str(binary), "daemon", "shutdown"],
                           capture_output=True, text=True, timeout=30)
        except (OSError, subprocess.SubprocessError) as error:
            safe_print(f"acpmux daemon shutdown: {error}", flush=True)

    def environment(self) -> dict[str, str]:
        """The steps' and the bundled CLI's environment: the caller's, scrubbed, with the files this launch's
        app reads (its settings file, customize folder, automations store), so a command that writes them
        itself (`cmux theme install`, `cmux customize ...`) writes what the app shows, never the runner's own
        ~/.config/cmux-next. Media run 45937441993's theme-flourishes installed its theme there while the tagged
        DEV app read its own files, and all 367 frames of its clip were one unthemed window."""
        env = {key: value for key, value in os.environ.items() if key not in SCRUBBED_ENV}
        env.update({key: value for key, value in self.launch_env.items() if key in APP_FILE_ENV})
        env["CMUX_NEXT_CONFIG_FILE"] = str(self.settings_path)
        return env

    def clear_leftovers(self) -> None:
        """Stop a copy of this bundle and its daemon a cancelled run left behind."""
        for pattern in (f"{self.app_path}/Contents/Resources/bin/", str(self.executable)):
            self.session.run(["pkill", "-f", re.escape(pattern)])

    def state_directory(self) -> Path | None:
        """DaemonLauncher.tagStateDirectory: where a tagged build keeps its workspaces."""
        if not self.bundle_tag:
            return None
        home = Path(os.path.expanduser(f"~{self.session.user}"))
        return home / "Library/Application Support/cmux-next/tags" / self.bundle_tag / "tui"

    def stop_daemon(self) -> None:
        """End the tagged build's daemon and its terminals through its own socket.

        The daemon outlives the app and writes its workspaces back to the state
        directory, so deleting that directory under a live daemon changes nothing.
        An untagged build's session is the user's own, so it is never stopped.
        """
        if self.bundle_tag:
            self.cli(["server", "stop", "--end-terminals"], daemon=True, timeout=20)

    def clear_state(self) -> None:
        """Start from no workspaces, not the ones an earlier tour on this tag left."""
        directory = self.state_directory()
        if self.fresh_state and directory:
            # And an older build's in classic's cmux/tags, which a new build adopts at launch.
            old = directory.parents[3] / "cmux/tags" / directory.parent.name / "tui"
            self.session.run(["rm", "-rf", str(directory), str(old)])
            print(f"fresh state: cleared {directory}", flush=True)

    def write_shell_home(self) -> Path:
        """The tour's own zsh startup folder (FIXTURE_ZSHRC), readable by the session's user."""
        home = self.session.shareable(self.workdir / "shell-home")
        rc = home / ".zshrc"
        rc.write_text(FIXTURE_ZSHRC, encoding="utf-8")
        rc.chmod(0o644)
        return home

    def launch(self) -> None:
        self.stop_daemon()
        self.clear_leftovers()
        self.clear_state()
        self.start()

    def relaunch(self, grow: int | None = None) -> None:
        """Quit the app alone and open it again: its daemon and state stay, as a person's quit and reopen.
        `grow`: while the app is closed, the saved chat is rewritten with that many turns (its daemon ended
        first, so the reopened app's copy shows the old length and its live page the new one)."""
        pid = self.pid()
        if isinstance(pid, int):
            self.session.run(["kill", str(pid)])
            deadline = time.monotonic() + 15
            while self.session.run(["kill", "-0", str(pid)]).returncode == 0 and time.monotonic() < deadline:
                time.sleep(0.25)
            self.session.run(["kill", "-9", str(pid)])
        if self.process and self.process.poll() is None:
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                pass
        self.identity = {}
        if grow is not None:
            held = self.hold_path is not None and self.hold_path.exists()
            self.stop_acpmux()
            seed_history(self.session, Path(self.acpmux_env["ACPMUX_HOME"]), {**self.history, "turns": grow})
            if held:
                self.hold_attach(True)
        self.start()

    def start(self) -> None:
        """Opens the app on this tour's socket and waits for its first answer."""
        # CMUX_NEXT_NO_ACTIVATE: the app refuses every activation, so tours side by side on one Mac never take
        # focus or the key window from each other; debug.key and the CLI work on a window that is never key.
        knobs = [f"CMUX_NEXT_SOCKET_PATH={self.socket_path}", "CMUX_NEXT_SOCKET_MODE=allowAll", "CMUX_NEXT_NO_ACTIVATE=1",
                 f"CMUX_CAPTURE_SHELL_HOME={self.write_shell_home()}"]
        knobs.append(f"CMUX_NEXT_CONFIG_FILE={self.settings_path}")
        # A fresh profile shows first-run onboarding (Chief's "Meet Chief" sheet) over the window, which hid
        # every tour's subject; a tour that shows onboarding itself launches with `--onboarding`.
        if "--onboarding" not in self.launch_args and "CMUX_NEXT_ONBOARDING" not in self.launch_env:
            knobs.append("CMUX_NEXT_SKIP_ONBOARDING=1")
        knobs += [f"{key}={value}" for key, value in sorted(self.launch_env.items())]
        argv = self.session.prefix + ["env", *knobs, str(self.executable), "-ApplePersistenceIgnoreState", "YES",
                                      *self.launch_args]
        with self.log_path.open("wb") as log:
            self.process = subprocess.Popen(argv, stdout=log, stderr=subprocess.STDOUT,
                                            env=self.environment(), start_new_session=True)
        deadline = time.monotonic() + SOCKET_TIMEOUT
        while True:
            if self.process.poll() is not None:
                raise TourError(f"the app exited ({self.process.returncode}) before answering: {self.log_tail()}")
            if self.socket_path.exists() and self.cli(["app", "ping"], timeout=5).returncode == 0:
                break
            if time.monotonic() > deadline:
                raise TourError(f"no answer on {self.socket_path} within {SOCKET_TIMEOUT:.0f}s: {self.log_tail()}")
            time.sleep(0.5)
        done = self.cli(["--json", "app", "identify"])
        try:
            self.identity = json.loads(done.stdout)
        except ValueError:
            self.identity = {}

    def pid(self) -> int | None:
        """The app's process id: from identify, else the newest process running this build's executable."""
        pid = self.identity.get("pid")
        if isinstance(pid, int):
            return pid
        if not self.session.prefix and self.process is not None:
            return self.process.pid  # `env` execs the app in place
        found = self.session.run(["pgrep", "-n", "-f", re.escape(str(self.executable))]).stdout.strip()
        return int(found) if found.isdigit() else None

    def daemon_session(self) -> str:
        """DaemonLauncher.sessionName: cmux-app, or cmux-app-<cleaned tag>."""
        cleaned = clean_tag(self.identity.get("tag")) or getattr(self, "bundle_tag", "")
        return f"cmux-app-{cleaned}" if cleaned else "cmux-app"

    def cli(self, args: list[str], *, daemon: bool = False, timeout: float = STEP_TIMEOUT) -> subprocess.CompletedProcess[str]:
        scope = ["--session", self.daemon_session()] if daemon else ["--app-socket", str(self.socket_path)]
        # Global flags (--json) stay in front of the scope flags.
        leading = [word for word in args[:1] if word in ("--json", "--jsonl", "--quiet")]
        argv = [str(self.cli_path), *leading, *scope, *args[len(leading):]]
        try:
            return subprocess.run(argv, capture_output=True, text=True, timeout=timeout, env=self.environment())
        except subprocess.TimeoutExpired as expired:
            return subprocess.CompletedProcess(argv, 124, expired.stdout or "", f"timed out after {timeout:.0f}s")

    def request(self, method: str, params: dict[str, Any] | None = None, timeout: float = 10) -> Any:
        """One control-socket request with no CLI verb (debug.layers has none).

        Each request has its own connection, so the recorder thread and the
        steps never share one.
        """
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
            connection.settimeout(timeout)
            connection.connect(str(self.socket_path))
            connection.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
            reply = b""
            while not reply.endswith(b"\n"):
                chunk = connection.recv(65536)
                if not chunk:
                    break
                reply += chunk
        answer = json.loads(reply.decode() or "{}")
        if not answer.get("ok"):
            raise TourError(f"{method}: {answer.get('error')}")
        return answer.get("result")

    def main_window_frame(self) -> list[float] | None:
        try:
            windows = (self.request("debug.layers") or {}).get("windows") or []
        except (OSError, ValueError, TourError):
            return None
        frames = [window.get("frame") for window in windows if isinstance(window, dict)]
        frames = [frame for frame in frames if isinstance(frame, list) and len(frame) == 4]
        return max(frames, key=lambda frame: frame[2] * frame[3]) if frames else None

    def alive(self) -> bool:
        pid = self.identity.get("pid")
        if isinstance(pid, int):
            return self.session.run(["kill", "-0", str(pid)]).returncode == 0
        return self.process is not None and self.process.poll() is None

    def log_tail(self, lines: int = 30) -> str:
        try:
            return "\n".join(self.log_path.read_text(errors="replace").splitlines()[-lines:])
        except OSError:
            return ""

    def stop(self) -> None:
        pid = self.identity.get("pid")
        if isinstance(pid, int):
            self.session.run(["kill", str(pid)])
        if self.process:
            # The group, whatever its leader's state: an exited leader can leave a child running in it (cmux#41767
            # review F1). The group keeps the leader's pid as its id while any member lives.
            for sig in (signal.SIGTERM, signal.SIGKILL):
                try:
                    os.killpg(self.process.pid, sig)
                except ProcessLookupError:
                    break
                except PermissionError:
                    pass
                if sig == signal.SIGTERM:
                    try:
                        self.process.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        pass
        if isinstance(pid, int):
            self.session.run(["kill", "-9", str(pid)])
        # The app leaves its daemon running by design; this tour started it.
        self.stop_daemon()
        self.stop_acpmux()
        self.clear_leftovers()
        self.clear_state()


def _postcondition_field(state: Any, field: str) -> tuple[bool, Any]:
    """Read a dotted field from a JSON object, allowing numeric list indexes."""
    current = state
    for part in field.split("."):
        if isinstance(current, dict) and part in current:
            current = current[part]
        elif isinstance(current, list) and part.isdigit() and int(part) < len(current):
            current = current[int(part)]
        else:
            return False, None
    return True, current


def check_postcondition(app: App, step: dict[str, Any]) -> tuple[str, str]:
    """Run a declared app-owned debug RPC and compare its expected fields."""
    expect = step.get("expect")
    if expect is None:
        return "skipped", "not configured"
    method = expect["method"]
    if method not in READ_ONLY_POSTCONDITION_METHODS:
        status = "unavailable" if step.get("optional") else "failed"
        return status, f"{method}: not an allowed read-only debug method"
    deadline = time.monotonic() + POSTCONDITION_TIMEOUT
    last_detail = "no state observed"
    while time.monotonic() < deadline:
        if not app.alive():
            status = "unavailable" if step.get("optional") else "failed"
            return status, f"{method}: app exited before postcondition"
        try:
            remaining = max(0.1, min(2.0, deadline - time.monotonic()))
            state = app.request(method, {"after": "sync"}, timeout=remaining)
        except (OSError, ValueError, TourError, socket.timeout) as error:
            status = "unavailable" if step.get("optional") else "failed"
            return status, f"{method}: {error}"
        mismatches = []
        observed = {}
        for field, expected in expect["fields"].items():
            found, actual = _postcondition_field(state, field)
            if found:
                observed[field] = actual
            if not found:
                mismatches.append(f"{field} missing (expected {json.dumps(expected, sort_keys=True)})")
            elif not _json_equal(actual, expected):
                mismatches.append(
                    f"{field}={json.dumps(actual, sort_keys=True)} (expected {json.dumps(expected, sort_keys=True)})"
                )
        if not mismatches:
            fields = ", ".join(expect["fields"])
            return "passed", f"{method}: matched {fields}; observed={json.dumps(observed, sort_keys=True)}"
        last_detail = f"{method}: " + "; ".join(mismatches)
        time.sleep(0.05)
    return ("unavailable" if step.get("optional") else "failed"), last_detail


def _json_equal(actual: Any, expected: Any) -> bool:
    """Compare JSON values without Python's bool-is-an-int coercion."""
    if type(actual) is not type(expected):
        return False
    if isinstance(actual, dict):
        return actual.keys() == expected.keys() and all(_json_equal(actual[key], expected[key]) for key in actual)
    if isinstance(actual, list):
        return len(actual) == len(expected) and all(_json_equal(a, e) for a, e in zip(actual, expected))
    return actual == expected


def display_capture(app: App, screen: Screen, path: Path) -> str | None:
    """The window's rect from the screen, so the shot shows a menu or popover
    (its own window, which the main window's snapshot leaves out)."""
    app.session.probe_once()
    if app.session.app_window:
        return "no screen capture route for a display shot"
    display = Screen(app.session, screen.scratch)
    display.use_display(app.pid())
    display.follow(app.main_window_frame())
    return display.capture(path)


def shoot_other_windows(app: App, main_shot: Path) -> tuple[list[dict[str, Any]], str | None]:
    """Every other visible window of the app beside the main window's shot: a
    floating panel, popover or sheet is its own window, which the main window's
    snapshot leaves out unless it is a child window. `debug.window_list` names
    them and `debug.window_snapshot` takes any window's number. A child window
    of another window (a Chromium page, the overlay panel) is skipped: the
    main shot composites it. A sheet is shot. An app without the list (an
    older base build) gets no extra shots and no error. The shots share
    OTHER_WINDOWS_BUDGET seconds and stop at the first failure past it."""
    deadline = time.monotonic() + OTHER_WINDOWS_BUDGET
    try:
        listed = app.request("debug.window_list", timeout=min(SNAPSHOT_TIMEOUT, OTHER_WINDOWS_BUDGET))
    except TourError as error:
        text = str(error).lower()
        unknown = "unknown method" in text or "method_not_found" in text
        return [], None if unknown else f"debug.window_list: {error}"
    except (OSError, ValueError) as error:
        return [], f"debug.window_list: {error}"
    windows = listed.get("windows") if isinstance(listed, dict) else None
    shots: list[dict[str, Any]] = []
    problems: list[str] = []
    for window in windows if isinstance(windows, list) else []:
        if len(shots) >= MAX_OTHER_WINDOWS:
            break
        if not isinstance(window, dict) or window.get("kind") == "main" or window.get("visible") is not True:
            continue
        if window.get("parent") is not None and window.get("kind") != "sheet":
            continue
        number, frame, alpha = window.get("id"), window.get("frame") or {}, window.get("alpha", 1)
        if not isinstance(number, int) or isinstance(number, bool) or number <= 0 or not isinstance(frame, dict):
            continue
        if not isinstance(alpha, (int, float)) or alpha <= 0:
            continue
        width, height = frame.get("width", 0), frame.get("height", 0)
        if not all(isinstance(v, (int, float)) for v in (width, height)) \
                or width < MIN_OTHER_WINDOW[0] or height < MIN_OTHER_WINDOW[1]:
            continue
        left = deadline - time.monotonic()
        if left <= 1:
            problems.append("out of time for the other windows")
            break
        path = main_shot.with_name(f"{main_shot.stem}--w{number}.png")
        try:
            done = app.request("debug.window_snapshot", {"window": number, "path": str(path)},
                               timeout=min(SNAPSHOT_TIMEOUT, left))
        except (OSError, ValueError, TourError) as error:
            problems.append(f"window {number}: {error}")
            continue
        if not isinstance(done, dict) or done.get("error") or not path.is_file() or path.stat().st_size == 0:
            path.unlink(missing_ok=True)
            problems.append(f"window {number}: {done.get('error') if isinstance(done, dict) else 'no image'}")
            continue
        shots.append({"id": number, "kind": str(window.get("kind") or "window")[:40], "shot": f"shots/{path.name}"})
    return shots, "; ".join(problems)[:500] or None


def step_label(result: dict[str, Any]) -> str:
    """A step's status as reports show it: "unchecked" for an ok step whose shot no `expect` checked."""
    if result.get("status") == "ok" and result.get("shot") and result.get("checked") is False:
        return "unchecked"
    return str(result.get("status", ""))


def png_size(path: Path) -> tuple[int, int]:
    """Read pixel dimensions without adding an image-library dependency to capture hosts."""
    with path.open("rb") as image:
        header = image.read(24)
    if len(header) != 24 or header[:8] != b"\x89PNG\r\n\x1a\n" or header[12:16] != b"IHDR":
        raise TourError("capture is not a PNG with dimensions")
    return int.from_bytes(header[16:20], "big"), int.from_bytes(header[20:24], "big")


def capture_fixture(app: App, path: Path, config: dict[str, Any]) -> str | None:
    """Crop only fixture-owned bounds; never upscale or silently omit a native menu.

    Geometry comes from the fixture after its menu has opened: `capture` is an
    integral top-left rectangle in window points; `window` is the full window's
    point size. A menu capture additionally requires `menuVisible` and a window
    server composite that includes a floating window. Failed evidence is deleted.
    """
    raw = path.with_name(path.stem + "-raw.png")
    try:
        geometry = app.request(config["method"], config.get("params", {}))
        if not isinstance(geometry, dict) or geometry.get("error"):
            raise TourError(f"fixture geometry unavailable: {geometry}")
        rect, window = geometry.get("capture"), geometry.get("window")
        if not isinstance(rect, dict) or not isinstance(window, dict):
            raise TourError("fixture omitted capture/window geometry")
        values = [rect.get(key) for key in ("x", "y", "width", "height")]
        values += [window.get(key) for key in ("width", "height")]
        if any(type(v) not in (int, float) or not math.isfinite(v) or int(v) != v for v in values):
            raise TourError("fixture capture geometry must use finite integral window points")
        x, y, width, height, full_width, full_height = map(int, values)
        if (min(x, y) < 0 or min(width, height, full_width, full_height) <= 0
                or max(full_width, full_height) > 16384
                or x + width > full_width or y + height > full_height):
            raise TourError("fixture capture is outside the window bounds")
        if geometry.get("scale") != 2:
            raise TourError("fixture did not request 2x capture")
        menu = config.get("menu", False)
        if menu and geometry.get("menuVisible") is not True:
            raise TourError("fixture menu is not visible")
        raw.unlink(missing_ok=True)
        snapshot = app.request("debug.window_snapshot", {"kind": "main", "path": str(raw), "webviews": False},
                               timeout=SNAPSHOT_TIMEOUT)
        if not isinstance(snapshot, dict) or snapshot.get("error"):
            raise TourError(f"composited snapshot unavailable: {snapshot}")
        if menu and (snapshot.get("method") != "composited"
                     or not isinstance(snapshot.get("floating_windows"), int)
                     or snapshot["floating_windows"] < 1):
            raise TourError("snapshot did not include the native menu overlay")
        pixels = png_size(raw)
        if pixels != (full_width * 2, full_height * 2):
            raise TourError(f"expected a true 2x snapshot {(full_width * 2, full_height * 2)}, got {pixels}; no upscaling")
        done = subprocess.run(["sips", "--cropToHeightWidth", str(height * 2), str(width * 2),
                               "--cropOffset", str(y * 2), str(x * 2), str(raw), "--out", str(path)],
                              capture_output=True, text=True, timeout=30)
        if done.returncode:
            raise TourError((done.stderr or done.stdout).strip() or "sips crop failed")
        if png_size(path) != (width * 2, height * 2):
            raise TourError("cropped image dimensions do not match the fixture's 2x bounds")
        return None
    except (OSError, ValueError, TourError, subprocess.SubprocessError) as error:
        path.unlink(missing_ok=True)
        return str(error)
    finally:
        raw.unlink(missing_ok=True)


def where_now(app: App) -> dict[str, str] | None:
    """The screen the app says it shows ({top_page, selected_page}: "home" is Chief Home), or None on a build that
    cannot say (debug.update_surfaces is a debug build's)."""
    try:
        state = app.request("debug.update_surfaces", {"action": "state"}, timeout=5)
    except (TourError, OSError, ValueError):
        return None
    if not isinstance(state, dict) or "topPage" not in state:
        return None
    return {"top_page": str(state.get("topPage") or ""), "selected_page": str(state.get("selectedPage") or "")}


def run_step(app: App, screen: Screen, step: dict[str, Any], index: int, shots: Path) -> dict[str, Any]:
    started = time.monotonic()
    result: dict[str, Any] = {"index": index, "title": step["title"], "status": "ok"}
    # Before the relaunch: a relaunch held from its first attach shows its loading state (the reopened copy).
    if "hold" in step:
        try:
            app.hold_attach(step["hold"])
        except (OSError, TourError) as problem:
            result["status"] = "failed"
            result["detail"] = f"hold: {problem}"
    if step.get("relaunch") and result["status"] == "ok":
        result["command"] = "relaunch"
        try:
            app.relaunch(step.get("grow"))
            if screen.pid is not None:
                screen.pid = app.pid()
        except TourError as problem:
            result["status"] = "failed"
            result["detail"] = f"relaunch: {problem}"
    command = step.get("cmux")
    if command and result["status"] == "ok":
        result["command"] = "cmux " + command_line(command)
        done = app.cli(command, daemon=bool(step.get("daemon")))
        output = (done.stdout.strip() + "\n" + done.stderr.strip()).strip()
        result["output"] = output[-1500:]
        if done.returncode != 0:
            result["status"] = "unavailable" if step.get("optional") else "failed"
            result["detail"] = f"exited {done.returncode}"
            # The command's own last line ("no terminal is ...", "... can't be split") goes in the
            # job log too, so a failed step reads without downloading the run's artifact.
            last = next((line.strip() for line in reversed(output.splitlines()) if line.strip()), "")
            if last:
                result["detail"] += f" ({last[:200]})"
            if step.get("optional"):
                result["detail"] += f" ({step['optional']})"
    rpc = step.get("rpc")
    collected = shots / f"{index:02d}-collect-{step['collect'][:-4]}.png" if step.get("collect") else None
    windows: list[dict[str, Any]] = []
    if rpc and result["status"] == "ok":
        result["rpc"] = rpc["method"]
        params = rpc.get("params") or {}
        if collected:
            collected.unlink(missing_ok=True)
            params = fill_collect(params, str(collected))
        try:
            answer = app.request(rpc["method"], params)
            error = answer.get("error") if isinstance(answer, dict) else None
            # A method that answers but could not do it says so in its own `ok` (a bool, or
            # "false" from a method whose answer is all strings, as debug.hover_cards {gallery}).
            if not error and isinstance(answer, dict) and answer.get("ok") in (False, "false"):
                error = "answered ok: false"
            if not error and collected:
                if collected.is_file() and collected.stat().st_size > 0:
                    windows.append({"kind": "collected", "shot": f"shots/{collected.name}"})
                else:
                    error = f"wrote no image for `collect` {step['collect']}"
            result["output"] = json.dumps(answer)[-1500:]
        except (OSError, ValueError, TourError, socket.timeout) as problem:
            error = str(problem)
        if error:
            result["status"] = "unavailable" if step.get("optional") else "failed"
            result["detail"] = f"{rpc['method']}: {error}"
            if step.get("optional"):
                result["detail"] += f" ({step['optional']})"
    if step.get("hold") and result["status"] == "ok" and not app.attach_held():
        result["status"] = "failed"
        result["detail"] = (f"no chat attach reached the hold within {HOLD_REACH_TIMEOUT:.0f}s "
                            "(a release acpmux has no hold: run with --acpmux)")
    time.sleep(step.get("wait", DEFAULT_WAIT))
    postcondition_status, postcondition_detail = check_postcondition(app, step)
    result["postcondition"] = {
        "method": (step.get("expect") or {}).get("method"),
        "expected": (step.get("expect") or {}).get("fields"),
        "status": postcondition_status,
        "detail": postcondition_detail,
    }
    # Whether an `expect` read the app's state and matched it. A step without one reports "ok" once
    # it ran, whatever its shot shows, so its shot is unchecked (see `step_label`).
    result["checked"] = postcondition_status == "passed"
    if postcondition_status in ("failed", "unavailable"):
        result["status"] = postcondition_status
        result["detail"] = (result.get("detail", "") + " " + postcondition_detail).strip()
        if postcondition_status == "unavailable" and step.get("optional") and step["optional"] not in result["detail"]:
            result["detail"] += f" ({step['optional']})"
    if not app.alive():
        result["status"] = "failed"
        result["detail"] = (result.get("detail", "") + " the app is no longer running").strip()
    screen.follow(app.main_window_frame())
    if step.get("shot", True) or result["status"] == "failed":
        suffix = "-failed" if result["status"] == "failed" else ""
        shot = step.get("shot")
        name = shot["name"] if isinstance(shot, dict) else slug(step["title"])
        path = shots / f"{index:02d}-{name}{suffix}.png"
        if step.get("capture"):
            problem = capture_fixture(app, path, step["capture"])
        else:
            problem = display_capture(app, screen, path) if step.get("display") else screen.capture(path)
        if problem:
            result["shot_error"] = problem
            if step.get("capture"):
                result["status"] = "unavailable" if step.get("optional") else "failed"
                result["detail"] = problem
        else:
            result["shot"] = f"shots/{path.name}"
            seen = where_now(app)
            if seen:
                result["where"] = seen
            if screen.app and step.get("windows", not step.get("display") and not step.get("capture")):
                others, problem = shoot_other_windows(app, path)
                windows += others
                if problem:
                    result["windows_error"] = problem
    if windows:
        result["windows"] = windows
    result["seconds"] = round(time.monotonic() - started, 2)
    return result


def link_scheme(app_path: Path) -> str:
    """The build's own URL scheme (`cmux-dev-<tag>` for a tagged DEV app), from its Info.plist."""
    with (app_path / "Contents/Info.plist").open("rb") as plist:
        info = plistlib.load(plist)
    for kind in info.get("CFBundleURLTypes") or []:
        for scheme in kind.get("CFBundleURLSchemes") or []:
            if scheme.startswith("cmux"):
                return scheme
    raise TourError(f"{app_path.name} declares no cmux URL scheme")


def seed_history(session: Session, home: Path, history: dict[str, Any]) -> str:
    """Writes one saved chat of `history["turns"]` turns into the acpmux home `home` before launch
    (webviews/scripts/agent-pane/chat-load/fixture.ts, deterministic), as the app's user; its session id."""
    repo = Path(__file__).resolve().parents[3]
    fixture = repo / "webviews/scripts/agent-pane/chat-load/fixture.ts"
    bun = shutil.which("bun") or next((str(p) for p in (Path.home() / ".bun/bin/bun", Path.home() / ".local/bin/bun",
                                                 Path("/opt/homebrew/bin/bun"))
                                       if p.is_file()), None)
    if bun is None:
        raise TourError("`history` needs bun (webviews' fixture.ts)")
    done = session.run([bun, str(fixture), "--home", str(home), "--turns", str(history["turns"]),
                        "--noise", str(history.get("noise", 0)), "--harness", history.get("harness", "fc")],
                       timeout=300)
    try:
        return str(json.loads(done.stdout)["sessions"][0]["id"])
    except (ValueError, KeyError, IndexError, TypeError) as error:
        raise TourError(f"history fixture: exit {done.returncode}: {(done.stderr or done.stdout)[-400:]}") from error


def run_tour(app_path: Path, tour: dict[str, Any], out: Path, session: Session, *,
             fresh_state: bool = False, acpmux: Path | None = None) -> dict[str, Any]:
    directory = out / tour["name"]
    if directory.exists():
        shutil.rmtree(directory)
    shots = session.shareable(directory / "shots")
    frames = session.shareable(directory / "frames")
    workdir = Path(tempfile.mkdtemp(prefix="cmux-tour.", dir="/tmp"))
    launch_env = dict(tour.get("env") or {})
    # `{workdir}` in an `env` value is a folder of this run the app's user can write, so state the app
    # and its terminals keep through a CMUX_* knob (CMUX_AUTOMATIONS_DIR) starts empty and is never
    # the runner's own.
    if any("{workdir}" in value for value in launch_env.values()):
        state = str(session.shareable(workdir / "env"))
        launch_env = {key: value.replace("{workdir}", state) for key, value in launch_env.items()}
    # Every tour gets its own customize folder, named or not: with no CMUX_CUSTOMIZE_DIR the daemon
    # falls back to the runner's own ~/.config/cmux/customize, so one personal extension there would
    # draw itself into every tour's shots. The daemon reads CMUX_* from the app's environment
    # (TerminalEnvironment), never a CMUX_NEXT_* knob.
    customize = workdir / "customize"
    # `customize: true` says a step writes an app there, so the folder is made, and made writable
    # by the console user when that is someone else. A plain tour only names the path: nothing
    # creates it, so the launch sees an empty customize folder either way.
    launch_env["CMUX_CUSTOMIZE_DIR"] = str(session.shareable(customize) if tour.get("customize")
                                           else customize)
    if tour.get("harness_fixture") is not None:
        # In a folder the app's user can read when that user is someone else (session.shareable).
        fixture = session.shareable(workdir / "harness") / "fixture.json"
        fixture.write_text(json.dumps(tour["harness_fixture"]), encoding="utf-8")
        fixture.chmod(0o644)
        launch_env["ACPMUX_HARNESS_FIXTURE"] = str(fixture)
    if acpmux is not None:
        launch_env["CMUX_NEXT_ACPMUX_BIN"] = str(acpmux)
    acpmux_env: dict[str, str] = {}
    steps = tour["steps"]
    if tour.get("history") is not None:
        # The tour's own acpmux home with the saved chat in it, and its own socket (sun_path is short).
        acpmux_env = {"ACPMUX_HOME": str(session.shareable(workdir / "acpmux")),
                      "ACPMUX_SOCKET": str(session.shareable(workdir) / "a.sock")}
        launch_env.update(acpmux_env)
        session_id = seed_history(session, Path(acpmux_env["ACPMUX_HOME"]), tour["history"])
        link = f"{link_scheme(app_path)}://agent/{tour['history'].get('harness', 'fc')}/{session_id}"
        steps = json.loads(json.dumps(steps).replace("{history_link}", link).replace("{history}", session_id))
    hold_path = None
    if any("hold" in step for step in steps):
        hold_path = session.shareable(workdir / "hold") / "attach"
        launch_env["ACPMUX_TEST_HOLD_ATTACH"] = str(hold_path)
    app = App(app_path, session, workdir, fresh_state=fresh_state, settings=tour.get("settings"),
              launch_env=launch_env, launch_args=tour.get("launch_args"))
    app.hold_path, app.acpmux_bin, app.acpmux_env = hold_path, acpmux, acpmux_env
    app.history = tour.get("history") or {}
    screen = Screen(session, session.shareable(workdir / "raw"), app)
    recorder = Recorder(screen, frames)
    video = WindowVideo(session, None, session.shareable(directory), screen.scratch, menus=bool(tour.get("menus")))
    video_started = False
    # When the recording (video or stills) began: each step's `at` is its start on that clock, which
    # whats-new-clips.py's render-tour uses to cut a step range out of capture.mov.
    clock: float | None = None
    manifest: dict[str, Any] = {"name": tour["name"], "title": tour["title"], "steps": [], "frames": [],
                                "frame_interval": recorder.interval, "console_user": session.user,
                                "capture_mode": screen.mode}
    try:
        try:
            app.launch()
        except (TourError, OSError, subprocess.SubprocessError) as error:
            manifest["error"] = f"launch: {error}"
            manifest["steps"].append({"index": 0, "title": "Launch", "status": "failed", "detail": str(error)[:1500]})
            return manifest
        manifest["app"] = {key: app.identity.get(key) for key in ("app", "version", "build", "bundle_id", "tag")}
        # Frames and shots cover the window only, so the recording starts once it is on screen.
        deadline = time.monotonic() + WINDOW_TIMEOUT
        while screen.rect is None and time.monotonic() < deadline:
            screen.follow(app.main_window_frame())
            if screen.rect is None:
                time.sleep(0.5)
        probe = screen.scratch / "probe-window.png"
        if screen.rect is not None and screen.capture(probe):
            # No window snapshot from this build: the display, if a route works.
            session.probe_once()
            if not session.app_window:
                screen.use_display(app.pid())
                screen.follow(app.main_window_frame())
        probe.unlink(missing_ok=True)
        recorder.interval = frame_interval(screen.mode)
        manifest["capture_mode"], manifest["frame_interval"] = screen.mode, recorder.interval
        print(f"[{tour['name']}] screen capture: {screen.mode}", flush=True)
        if screen.rect is None:
            manifest["frames_error"] = f"no app window on screen within {WINDOW_TIMEOUT:.0f}s"
        else:
            video.pid = app.pid()
            video_started = video.start()
            clock = time.monotonic()
            if video_started:
                manifest["video_mode"] = ("ScreenCaptureKit window with the app's menus" if video.menus
                                          else "ScreenCaptureKit window") + ", requested 60 fps"
            else:
                manifest["video_fallback"] = video.reason
                print(f"[{tour['name']}] still-only video fallback: {video.reason}", flush=True)
                recorder.start()
        for index, step in enumerate(steps, 1):
            recorder.step = index
            step_started = time.monotonic()
            result = run_step(app, screen, step, index, shots)
            if clock is not None:
                result["at"] = round(step_started - clock, 3)
            manifest["steps"].append(result)
            print(f"[{tour['name']}] {index:02d} {step_label(result):<11} {step['title']}"
                  + (f": {result['detail']}" if result.get("detail") else ""), flush=True)
            if not app.alive():
                manifest["error"] = "the app exited during the tour: " + app.log_tail()
                break
    finally:
        # A second signal must not cut the cleanup short.
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        # No frame after this point: once the app is gone, the rect shows
        # whatever was behind it on the shared console.
        with recorder.lock:
            recorder.stopping.set()
        # Finalize video while its window still exists. Never capture what is behind a closed app.
        video_ok = video.stop()
        if video_started:
            if video_ok:
                manifest["video"] = "capture.mov"
            else:
                manifest["frames_error"] = "window video could not be finalized"
        manifest["frames"] = recorder.stop() if recorder.ident else []
        if manifest["frames"] and recorder.elapsed:
            manifest["frame_interval"] = recorder.elapsed / len(manifest["frames"])
            manifest["capture_fps"] = len(manifest["frames"]) / recorder.elapsed
        # Then the app: a leftover app or daemon would serve the next run on this Mac.
        app.stop()
        if recorder.error and not manifest["frames"]:
            manifest.setdefault("frames_error", recorder.error)
        if recorder.ended and manifest["frames"]:
            # whats-new-clips.py shows a clip whose window went away (a before whose ⌘Q quits) ending on it.
            manifest["frames_ended"] = recorder.ended
        manifest["capture_rect"] = screen.rect
        if not screen.app:
            manifest["capture_window"] = screen.window_id
        if app.log_path.exists():
            shutil.copy(app.log_path, directory / "app.log")
        shutil.rmtree(workdir, ignore_errors=True)
        manifest["result"] = classify_result(manifest)
        (directory / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    return manifest


_ORIG_SUBPROCESS_RUN = subprocess.run


def _pgrep_is_system() -> bool:
    which = shutil.which("pgrep")
    return which is not None and os.path.realpath(which) in ("/usr/bin/pgrep", "/bin/pgrep")


def running_from(session: Session, bundle: Path) -> list[int]:
    """Processes whose executable is in the bundle: the command starts with its path."""
    if (sys.platform == "linux" and not getattr(session, "prefix", None)
            and type(session).run is Session.run and subprocess.run is _ORIG_SUBPROCESS_RUN
            and _pgrep_is_system()):
        prefix_b = f"{bundle}/Contents/".encode("utf-8", "surrogateescape")
        my_pid = os.getpid()
        pids: list[int] = []
        try:
            with os.scandir("/proc") as it:
                for entry in it:
                    name = entry.name
                    if not name.isdigit():
                        continue
                    pid = int(name)
                    if pid == my_pid:
                        continue
                    fd = -1
                    try:
                        fd = os.open(f"/proc/{name}/cmdline", os.O_RDONLY)
                        raw = os.read(fd, 65536)
                    except OSError:
                        continue
                    finally:
                        if fd >= 0:
                            try:
                                os.close(fd)
                            except OSError:
                                pass
                    if raw.startswith(prefix_b):
                        pids.append(pid)
        except OSError:
            return []
        pids.sort()
        return pids
    found = session.run(["pgrep", "-f", "^" + re.escape(f"{bundle}/Contents/")]).stdout.split()
    return [int(pid) for pid in found if pid.isdigit()]


def stop_apps(bundles: list[Path], session: Session) -> bool:
    """End what each built app left running; False when something outlived SIGKILL.

    A cancel can land while the app starts: run 39199091515's chief host started
    a minute after its capture step was cancelled, and with its parent gone it
    held cmux10s's DerivedData open for days. Only the command's start is
    matched, so a process that merely names the bundle in its arguments stays.
    """
    clean = True
    for bundle in bundles:
        if not (bundle / "Contents/Info.plist").is_file():
            safe_print(f"{bundle}: no app here; nothing to stop", flush=True)
            continue
        workdir = Path(tempfile.mkdtemp(prefix="cmux-tour-stop.", dir="/tmp"))
        try:
            App(bundle, session, workdir).stop_daemon()
        except (OSError, ValueError, KeyError) as error:
            # A half-built bundle (no CLI, a bad Info.plist) still gets its processes ended.
            safe_print(f"{bundle.name}: could not stop its daemon ({error})", flush=True)
        finally:
            shutil.rmtree(workdir, ignore_errors=True)
        pattern = "^" + re.escape(f"{bundle}/Contents/")
        left = running_from(session, bundle)
        if left:
            session.run(["pkill", "-f", pattern])
            deadline = time.monotonic() + STOP_GRACE
            while (left := running_from(session, bundle)) and time.monotonic() < deadline:
                time.sleep(0.5)
        if left:
            session.run(["pkill", "-9", "-f", pattern])
            time.sleep(1)
            left = running_from(session, bundle)
        safe_print(f"{bundle.name}: " + (f"still running {left}" if left else "nothing left running"), flush=True)
        clean = clean and not left
    return clean


def terminated(signum: int, frame: Any) -> None:
    raise SystemExit(128 + signum)


def passed(manifest: dict[str, Any]) -> bool:
    return "error" not in manifest and all(step["status"] != "failed" for step in manifest["steps"])


def classify_result(manifest: dict[str, Any]) -> str:
    """Classify the evidence without treating optional gaps as full coverage."""
    if manifest.get("error") or any(step.get("status") == "failed" for step in manifest.get("steps", [])):
        return "failed"
    if manifest.get("frames_error") or any(
        step.get("status") == "unavailable" or step.get("shot_error")
        for step in manifest.get("steps", [])
    ):
        return "degraded"
    return "pass"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("tours", nargs="*", type=Path, help="tour JSON files or directories of them")
    parser.add_argument("--app", type=Path, help="the built app bundle")
    parser.add_argument("--out", type=Path, help="where each tour's folder goes")
    parser.add_argument("--check", action="store_true", help="only validate the tour files")
    parser.add_argument("--fresh-state", action="store_true",
                        help="delete the tagged build's saved workspaces before and after each tour")
    parser.add_argument("--acpmux", type=Path,
                        help="the acpmux the app runs (a debug build, for `hold`; DEBUG apps only)")
    parser.add_argument("--stop", type=Path, action="append", default=[], metavar="APP",
                        help="end what this built app left running, then exit (repeatable)")
    args = parser.parse_args(argv)
    if args.stop:
        return 0 if stop_apps(args.stop, Session()) else 1
    if not args.tours:
        parser.error("give tour files, or --stop")
    files: list[Path] = []
    for path in args.tours:
        files.extend(sorted(path.glob("*.json")) if path.is_dir() else [path])
    try:
        tours = [load_tour(path) for path in files]
    except TourError as error:
        print(f"error: {error}", file=sys.stderr)
        return 2
    names = [tour["name"] for tour in tours]
    if len(set(names)) != len(names):
        print(f"error: tour names collide: {names}", file=sys.stderr)
        return 2
    if args.check:
        print(f"ok: {len(tours)} tour(s), {sum(len(t['steps']) for t in tours)} steps")
        return 0
    if not args.app or not args.out:
        parser.error("--app and --out are required unless --check")
    # A cancelled job gets SIGINT, then SIGTERM; both unwind through
    # run_tour's cleanup, so the app and its daemon do not outlive the job.
    signal.signal(signal.SIGTERM, terminated)
    session = Session()
    args.out.mkdir(parents=True, exist_ok=True)
    ok = True
    for tour in tours:
        signal.signal(signal.SIGINT, signal.default_int_handler)
        signal.signal(signal.SIGTERM, terminated)
        manifest = run_tour(args.app, tour, args.out, session, fresh_state=args.fresh_state,
                            acpmux=args.acpmux.resolve() if args.acpmux else None)
        manifest["result"] = classify_result(manifest)
        (args.out / tour["name"] / "manifest.json").write_text(
            json.dumps(manifest, indent=2) + "\n", encoding="utf-8"
        )
        print(f"[{tour['name']}] result={manifest['result']}", flush=True)
        ok = passed(manifest) and ok
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
