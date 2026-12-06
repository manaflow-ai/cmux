#!/usr/bin/env python3
"""On a GUI host, with a tagged build launched (nx-remote --app-from-fleet: NX_APP_SOCKET, NX_ARTIFACTS):
shoots every toast and prompt and every dialog fixture.

- The Toast Playground once per toast style (Debug `toast.playgroundFocus`), each style's sheet showing every
  kind of toast in light and dark: NX_ARTIFACTS/toasts/playground-<style>.png.
- Real toasts in the main window (`debug.toast show`): NX_ARTIFACTS/toasts/live-<tone>.png.
- Each `debug.dialog` fixture and server card over the main window: NX_ARTIFACTS/dialogs/<fixture>.png.
Writes NX_ARTIFACTS/toasts/report.json."""
import json, os, socket, sys, time

SOCK = os.environ["NX_APP_SOCKET"]
ROOT = os.environ.get("NX_ARTIFACTS", "/tmp")
TOASTS = os.path.join(ROOT, "toasts")
DIALOGS = os.path.join(ROOT, "dialogs")
for path in (TOASTS, DIALOGS):
    os.makedirs(path, exist_ok=True)
STYLES = ["standard", "capsule", "compact", "iconCard", "filledAction", "hoverClose", "progressRing", "trailing",
          "accentTinted", "solid", "flat", "v2", "overlayGlass", "menuLiquidGlass", "menuSpacious", "matchesMenus"]
FIXTURES = ["confirm", "text", "credentials", "save", "long", "choice", "cloudWorkspaceEmpty",
            "cloudWorkspaceRepository", "cloudWorkspaceSized", "cloudCreateBefore", "cloudSetupGitHub"]
CARDS = ["addServer", "pairInvite", "addMachine"]


def rpc(method, params=None, timeout=60):
    conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    conn.settimeout(timeout)
    conn.connect(SOCK)
    conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
    buf = b""
    while not buf.endswith(b"\n"):
        chunk = conn.recv(1 << 22)
        if not chunk:
            break
        buf += chunk
    conn.close()
    reply = json.loads(buf)
    return reply.get("result") if reply.get("ok") else {"error": reply.get("error")}


def ready(deadline):
    while time.time() < deadline:
        try:
            rpc("debug.window_list", {}, timeout=5)
            return True
        except (OSError, ValueError):
            time.sleep(1)  # fixed-wait: the app's socket is not up yet; bounded by the deadline
    return False


def windows():
    listing = rpc("debug.window_list", {})
    found = listing.get("windows", listing) if isinstance(listing, dict) else listing
    return [w for w in found or [] if isinstance(w, dict) and w.get("visible")]


def window_titled(title):
    return next((w.get("id") for w in windows() if w.get("title") == title), None)


def main_window():
    skip = {"Toast Playground", "Menu Style Gallery", "Keycap Playground", "Tooltip Gallery"}
    candidates = [w for w in windows() if w.get("title") not in skip]
    candidates.sort(key=lambda w: -(w.get("frame", {}).get("width", 0) if isinstance(w.get("frame"), dict) else 0))
    return candidates[0].get("id") if candidates else None


def snap(number, path):
    return rpc("debug.window_snapshot", {"window": str(number), "path": path, "webviews": False}, timeout=120)


report = {"playground": [], "live": [], "dialogs": [], "errors": [], "windows": []}
if not ready(time.time() + 240):
    print("app socket never came up", file=sys.stderr)
    sys.exit(1)
time.sleep(3)  # fixed-wait: let the first window finish restoring before captures
report["windows"] = windows()

for style in STYLES:
    report["playground"].append({"style": style, "set": rpc("debug.tunables", {"action": "set", "key": "toast.playgroundFocus", "value": style})})
    opened = rpc("action.run", {"action": "debug.toastPlayground"})
    if isinstance(opened, dict) and opened.get("error"):
        opened = rpc("action.run", {"id": "debug.toastPlayground"})
    time.sleep(1.0)  # fixed-wait: one layout and display pass of the rebuilt playground before the snapshot
    number = window_titled("Toast Playground")
    if number is None:
        report["errors"].append(f"no playground window for {style}: {opened}")
        continue
    report["playground"][-1]["shot"] = snap(number, os.path.join(TOASTS, f"playground-{style}.png"))
rpc("debug.tunables", {"action": "set", "key": "toast.playgroundFocus", "value": "all"})

main = main_window()
if main is None:
    report["errors"].append("no main window")
else:
    for tone, message in [("neutral", "Copied the link to “Release notes”"), ("success", "Saved the layout"),
                          ("warning", "Couldn’t save “notes.md”: the disk is full"), ("error", "No room for another split")]:
        shown = rpc("debug.toast", {"show": {"id": f"capture.{tone}", "message": message, "tone": tone, "seconds": 30}})
        time.sleep(0.8)  # fixed-wait: the toast's arrival before the snapshot
        report["live"].append({"tone": tone, "shown": shown, "shot": snap(main, os.path.join(TOASTS, f"live-{tone}.png"))})
        rpc("debug.toast", {"close": f"capture.{tone}"})
        time.sleep(0.4)  # fixed-wait: the toast's fade before the next one

    # Several at once: the stack of three different kinds (one kind twice would be one question now).
    stack = [("capture.stack.1", "Turn on resume for OpenCode?", "neutral"), ("capture.stack.2", "Saved the layout", "success"),
             ("capture.stack.3", "No room for another split", "error")]
    for sid, message, tone in stack:
        rpc("debug.toast", {"show": {"id": sid, "message": message, "tone": tone, "seconds": 30}})
    time.sleep(0.8)  # fixed-wait: the stack's arrival before the snapshot
    report["live"].append({"stack": True, "shot": snap(main, os.path.join(TOASTS, "live-stack.png"))})
    for sid, _, _ in stack:
        rpc("debug.toast", {"close": sid})
    time.sleep(0.4)  # fixed-wait: the stack's fade before the dialogs

    for fixture in FIXTURES:
        opened = rpc("debug.dialog", {"open": fixture})
        time.sleep(0.8)  # fixed-wait: the dialog's first frame before the snapshot
        shot = snap(main, os.path.join(DIALOGS, f"{fixture}.png"))
        rpc("debug.dialog", {"dismiss": True})
        time.sleep(0.4)  # fixed-wait: the dismissal's fade before the next dialog
        report["dialogs"].append({"fixture": fixture, "opened": str(opened)[:300], "shot": shot})
    for card in CARDS:
        opened = rpc("debug.dialog", {"serverCard": card})
        time.sleep(0.8)  # fixed-wait: the card's first frame before the snapshot
        report["dialogs"].append({"card": card, "opened": str(opened)[:300],
                                  "shot": snap(main, os.path.join(DIALOGS, f"card-{card}.png"))})
        rpc("debug.dialog", {"dismiss": True})
        time.sleep(0.4)  # fixed-wait: the dismissal's fade before the next card

with open(os.path.join(TOASTS, "report.json"), "w") as f:
    json.dump(report, f, indent=1, default=str)
print(json.dumps({"playground": sum(1 for p in report["playground"] if "shot" in p), "live": len(report["live"]),
                  "dialogs": len(report["dialogs"]), "errors": report["errors"]}))
