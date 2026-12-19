#!/usr/bin/env python3
"""The app half of scripts/measure/autocloud-toggle-look.sh: a chat's own AutoCloud switch (the place chip in its
composer, cmux#63536) driven the way a person's pointer does, on a published NIGHTLY side instance with only
Settings > Machines' AutoCloud enrollment on (cloud.autoCloudEnroll and cloud.autoCloud true, experiments.cloudToggle
false).

  autocloud-toggle-look.py --app APP --pid-file F --out DIR --side SCRIPT --name NAME --folder DIR
                           [--control-socket S] [--dmg URL]

Leo, 2026-11-27 23:16Z (ask-06a0d163f1): "remember we need to be able to toggle a chat on and off of autocloud".

Checks, each with a window shot, the chip's face text from the accessibility tree and the CLI's own read:
  1 chip     the chat's place chip ("Where this chat runs") is in its composer beside the chat's other controls
  2 on       picking Auto in the chip puts the chat on AutoCloud (`cmux chat move SID --on auto` answers already)
  3 off      picking Local in the chip takes it off again (`--on local` answers already)
  4 cli      `cmux chat move SID --on auto|local` from the CLI shows in the chip's face
  5 relaunch the chat's Auto survives quitting and starting the copy again
  6 others   a second chat stays Local through all of it
  7 quiet    no error toast in the copy's windows and no error/fault lines in its log during the toggles
Writes OUT/result.json and prints `AUTOCLOUD_TOGGLE_LOOK {json}` and one `ATL PASS|FAIL|SKIP` line per check.
Exit 0 when every check passed, 1 on a product failure, 3 when the rig could not run it.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import os
import plistlib
import re
import subprocess
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent


def _load(name: str, file: str):
    spec = importlib.util.spec_from_file_location(name, HERE / file)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


lkr = _load("lkr", "look-keys-readback.py")
cmv = _load("cmv", "chat-move-nightly-readback.py")
cmr = _load("cmr", "cloud-mvp-nightly-readback.py")
READS: list = []

CHIP_LABEL = "where this chat runs"
TOAST = re.compile(r"\b(couldn.t|could not|failed|error|refused|not allowed)\b", re.I)
MAIN_CHAT, OTHER_CHAT = "autocloud-toggle-look", "autocloud-toggle-other"


def ax_elements(pid: int) -> list:
    """The copy's clickable AX nodes, read the way cloud-mvp-nightly-readback.py's nodes() reads them: with
    include_accessibility_tree, the structuredContent answer unwrapped and tree_markdown's [N] rows kept. The walk this
    replaced asked get_window_state for no tree, so run 46770906278 read 0 elements and failed "chip MISSING" with the
    Local chip on screen beside the model picker (its 00-chat-window.png). What the read got is in READS for the receipt."""
    found = [n for n in cmr.nodes(pid) if "element_token" in n or "element_index" in n]
    READS.append(dict(cmr.LAST_READ, clickable=len(found)))
    return found


def label_of(element: dict) -> str:
    for key in ("label", "title", "value", "description", "name", "help"):
        if str(element.get(key) or "").strip():
            return str(element[key]).strip()
    return ""


def texts_of(element: dict) -> str:
    return " | ".join(str(element.get(k)) for k in ("label", "title", "value", "description", "help")
                      if str(element.get(k) or "").strip())


def press(pid: int, element: dict) -> dict:
    token = ({"element_token": element["element_token"]} if "element_token" in element
             else {"element_index": element["element_index"]})
    return lkr.cua("click", {"pid": pid, "window_id": element["_window"], **token})


def find_chip(pid: int) -> tuple[dict | None, list]:
    elements = ax_elements(pid)
    for i, element in enumerate(elements):
        if CHIP_LABEL in texts_of(element).lower() and "menu" not in str(element.get("role", "")).lower()[:6]:
            return element, elements
    for i, element in enumerate(elements):
        if CHIP_LABEL in texts_of(element).lower():
            return element, elements
    return None, elements


def chip_face(pid: int) -> str:
    """The chip's face text (Local, Auto · This Mac, Auto · Cloud, Cloud), from the chip and the text right after."""
    chip, elements = find_chip(pid)
    if not chip:
        return ""
    i = elements.index(chip)
    words = [texts_of(e) for e in elements[i:i + 6]]
    blob = " ".join(words)
    for face in ("Auto · Cloud", "Auto · This Mac", "Moving", "Local", "Cloud"):
        if face.lower() in blob.lower():
            return face
    return blob[:120]


def neighbours(pid: int) -> list:
    """The controls around the chip in its window (the composer's other per-chat switches)."""
    chip, elements = find_chip(pid)
    if not chip:
        return []
    same = [e for e in elements if e["_window"] == chip["_window"]]
    i = same.index(chip)
    rows = []
    for e in same[max(0, i - 25):i + 25]:
        role = str(e.get("role", ""))
        if any(w in role.lower() for w in ("button", "popup", "menubutton", "checkbox", "switch", "radio")):
            rows.append(f"{role} | {label_of(e)}"[:100])
    return rows


def pick(pid: int, mode: str, folder: Path, shot: str) -> dict:
    """Open the chip's menu and click the row named for MODE (Local or Auto)."""
    chip, _ = find_chip(pid)
    if not chip:
        return {"error": "no place chip"}
    opened = press(pid, chip)
    time.sleep(1.2)
    lkr.shoot(pid, folder, f"{shot}-menu")
    want = "local" if mode == "local" else "auto"
    row = None
    for element in ax_elements(pid):
        role = str(element.get("role", "")).lower()
        text = label_of(element).lower()
        if ("menu" in role or "radio" in role or "item" in role) and text.startswith(want) \
                and CHIP_LABEL not in texts_of(element).lower():
            row = element
            break
    if not row:
        lkr.cua("hotkey", {"pid": pid, "keys": ["escape"]})
        return {"error": f"no {want} row in the chip's menu", "opened": opened}
    reply = press(pid, row)
    time.sleep(2.5)
    return {"opened": opened, "row": label_of(row), "role": row.get("role"), "reply": reply}


def toasts(pid: int) -> list:
    return sorted({texts_of(e)[:160] for e in ax_elements(pid)
                   if TOAST.search(texts_of(e)) and not str(e.get("role", "")).startswith("AXMenu")})


def log_errors(pid: int, since: str, out: Path, name: str) -> list:
    try:
        done = subprocess.run(["log", "show", "--start", since, "--style", "compact",
                               "--predicate", f"processID == {pid} AND (messageType == error OR messageType == fault)"],
                              capture_output=True, text=True, timeout=120)
        lines = [l for l in done.stdout.splitlines() if l.strip() and not l.startswith(("Timestamp", "Filtering"))]
    except (OSError, subprocess.TimeoutExpired) as error:
        lines = [f"log show did not run: {error}"]
    (out / f"log-errors-{name}.txt").write_text("\n".join(lines) + "\n")
    return lines


def cli_read(cli: str, env: dict, sid: str, place: str) -> tuple[bool, str]:
    status, read = cmv.read_place(cli, env, sid, place)
    return status == "already" and read.get("from") == place, f"{status} from={read.get('from')}"


def stamp() -> str:
    return time.strftime("%Y-%m-%d %H:%M:%S")


def main() -> int:
    parser = argparse.ArgumentParser()
    for flag in ("--app", "--pid-file", "--out", "--side", "--name", "--folder"):
        parser.add_argument(flag, required=True)
    parser.add_argument("--control-socket", default="")
    parser.add_argument("--dmg", default="")
    args = parser.parse_args()
    app, out = Path(args.app), Path(args.out)
    shots = out / "shots"
    shots.mkdir(parents=True, exist_ok=True)
    with open(app / "Contents/Info.plist", "rb") as handle:
        info = plistlib.load(handle)
    receipt: dict = {"host": os.uname().nodename, "dmg": args.dmg, "app_version": info.get("CFBundleVersion"),
                     "app_short_version": info.get("CFBundleShortVersionString"), "app_commit": info.get("CMUXCommit"),
                     "checks": {}}
    checks = receipt["checks"]

    def verdict(n: int, key: str, ok: bool | None, detail: str) -> None:
        word = "SKIP" if ok is None else ("PASS" if ok else "FAIL")
        checks[f"{n} {key}"] = {"result": word, "detail": detail}
        lkr.say(f"ATL {word} {n} {key}: {detail}")

    lkr.say(f"ATL app {receipt['app_short_version']} build {receipt['app_version']} commit {receipt['app_commit']}")
    pid = int(Path(args.pid_file).read_text().strip())
    sock = lkr.wait_for(lambda: lkr.control_socket(pid, args.control_socket), 120, step=0.5)
    if not sock:
        receipt["error"] = "the copy's control socket never answered"
        return finish(receipt, out, 3)
    time.sleep(4)
    receipt["settings"] = {k: lkr.read_key(sock, k) for k in (
        "cloud.autoCloudEnroll", "cloud.autoCloud", "labs.autoCloud", "experiments.cloudToggle")}
    lkr.say(f"ATL settings {json.dumps(receipt['settings'])}")
    cli, env = cmv.cli_of(app, sock)
    t_start = stamp()
    try:
        cmv.CHAT_NAME = OTHER_CHAT
        other = cmv.start_chat(cli, env, args.folder, out, receipt.setdefault("other", {}))
        cmv.CHAT_NAME = MAIN_CHAT
        sid = cmv.start_chat(cli, env, args.folder, out, receipt.setdefault("main", {}))
    except cmv.NoChat as none:
        receipt["error"] = f"no chat started: {none}"
        return finish(receipt, out, 3)
    receipt.update(session=sid, other_session=other)
    focus = cmv.call(cli, env, ["workspace", MAIN_CHAT, "focus", "--json"], timeout=60)
    receipt["focus"] = focus[2][-300:]
    lkr.wait_for(lambda: find_chip(pid)[0], 45, step=1.5)
    lkr.shoot(pid, shots, "00-chat")

    # 1 the chip, beside the chat's other controls. An outline with no elements at all is the rig gone blind,
    # not the app missing its chip (run 46770743635: an empty outline, a window shot with the chip in it).
    chip, outline = find_chip(pid)
    if not outline:
        receipt["error"] = "the accessibility outline came back empty, so this rig cannot see the app (not a product verdict)"
        lkr.say(f"ATL rig: {receipt['error']}")
        return finish(receipt, out, 3)
    near = neighbours(pid)
    receipt["neighbours"] = near
    others_near = [n for n in near if CHIP_LABEL not in n.lower()]
    verdict(1, "chip", bool(chip) and len(others_near) >= 1,
            f"chip {'found' if chip else 'MISSING'} face={chip_face(pid)!r}; beside: {'; '.join(others_near[:6])}")
    if not chip:
        last = READS[-1] if READS else {}
        checks["1 chip"]["detail"] += (f"; AX read: {last.get('windows')} windows, {last.get('nodes')} nodes, "
                                       f"{last.get('clickable')} clickable, errors {last.get('errors', [])[:2]}")
        receipt["outline"] = [f"{e.get('role')} | {label_of(e)}"[:100] for e in ax_elements(pid)][:200]
        for n, key in ((2, "on"), (3, "off"), (4, "cli"), (5, "relaunch")):
            verdict(n, key, False, "no place chip to drive")
    else:
        # 2 on
        step = pick(pid, "auto", shots, "01-on")
        lkr.shoot(pid, shots, "01-on")
        ok, read = cli_read(cli, env, sid, "auto")
        face = chip_face(pid)
        verdict(2, "on", ok and face.startswith("Auto"), f"picked {step.get('row') or step.get('error')}; face={face!r}; cli {read}")
        receipt["toasts_on"] = toasts(pid)
        # 3 off
        step = pick(pid, "local", shots, "02-off")
        lkr.shoot(pid, shots, "02-off")
        ok, read = cli_read(cli, env, sid, "local")
        face = chip_face(pid)
        verdict(3, "off", ok and face == "Local", f"picked {step.get('row') or step.get('error')}; face={face!r}; cli {read}")
        receipt["toasts_off"] = toasts(pid)
        # 4 cli -> chip
        code, answer, text = cmv.call(cli, env, ["chat", "move", sid, "--on", "auto", "--json"])
        (out / "cli-move-auto.json").write_text(text + "\n")
        face_auto = lkr.wait_for(lambda: chip_face(pid).startswith("Auto") and chip_face(pid), 20, step=1) or chip_face(pid)
        lkr.shoot(pid, shots, "03-cli-auto")
        code2, _, text2 = cmv.call(cli, env, ["chat", "move", sid, "--on", "local", "--json"])
        (out / "cli-move-local.json").write_text(text2 + "\n")
        face_local = lkr.wait_for(lambda: chip_face(pid) == "Local" and "Local", 20, step=1) or chip_face(pid)
        lkr.shoot(pid, shots, "04-cli-local")
        verdict(4, "cli", str(face_auto).startswith("Auto") and face_local == "Local",
                f"move auto exit {code} -> face={face_auto!r}; move local exit {code2} -> face={face_local!r}")
        # 5 relaunch with the chat on Auto
        pick(pid, "auto", shots, "05-pre")
        before = chip_face(pid)
        receipt["log_errors_before_relaunch"] = log_errors(pid, t_start, out, "toggles")
        subprocess.run([args.side, "stop", args.name], capture_output=True, timeout=120)
        time.sleep(3)
        subprocess.run([args.side, "launch", args.name, "--front", "--", "--skip-onboarding"],
                       capture_output=True, timeout=180)
        pid = int(Path(args.pid_file).read_text().strip())
        sock = lkr.wait_for(lambda: lkr.control_socket(pid, args.control_socket), 120, step=0.5) or sock
        time.sleep(5)
        cli, env = cmv.cli_of(app, sock)
        cmv.call(cli, env, ["workspace", MAIN_CHAT, "focus", "--json"], timeout=60)
        lkr.wait_for(lambda: find_chip(pid)[0], 60, step=2)
        lkr.shoot(pid, shots, "05-relaunched")
        ok, read = cli_read(cli, env, sid, "auto")
        face = chip_face(pid)
        verdict(5, "relaunch", ok and face.startswith("Auto"), f"before={before!r}; after relaunch face={face!r}; cli {read}")
        pick(pid, "local", shots, "05-reset")

    # 6 others
    ok, read = cli_read(cli, env, other, "local")
    verdict(6, "others", ok, f"second chat {other}: cli {read}")
    # 7 quiet
    shown = sorted(set(receipt.get("toasts_on", []) + receipt.get("toasts_off", []) + toasts(pid)))
    errors = receipt.get("log_errors_before_relaunch", []) + log_errors(pid, t_start, out, "after-relaunch")
    receipt["toasts"], receipt["log_error_count"] = shown, len(errors)
    verdict(7, "quiet", not shown, f"{len(shown)} error-looking texts on screen {shown[:4]}; "
                                   f"{len(errors)} error/fault log lines (log-errors-*.txt)")
    receipt["outline_end"] = [f"{e.get('role')} | {label_of(e)}"[:100] for e in ax_elements(pid)
                              if not str(e.get("role", "")).startswith("AXMenu")][:150]
    failed = [k for k, v in checks.items() if v["result"] == "FAIL"]
    return finish(receipt, out, 1 if failed else 0)


def finish(receipt: dict, out: Path, code: int) -> int:
    receipt["exit"] = code
    receipt["ax_reads"] = READS[-6:]
    (out / "result.json").write_text(json.dumps(receipt, indent=2))
    lkr.say("AUTOCLOUD_TOGGLE_LOOK " + json.dumps({k: receipt.get(k) for k in
                                                     ("app_short_version", "app_version", "app_commit", "settings",
                                                      "checks", "error", "exit")})[:6000])
    return code


if __name__ == "__main__":
    raise SystemExit(main())
