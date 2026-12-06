#!/usr/bin/env python3
"""On a GUI host, with a tagged build launched (nx-remote --app-from-fleet: NX_APP_SOCKET, NX_ARTIFACTS):
switches the menu style through every value and reads each back (Debug `menus.style`), then opens the Menu
Style Gallery on each sample menu in dark and light (Debug `menus.gallery`, `menus.galleryAppearance`) and
snapshots its window (debug.window_snapshot). Writes NX_ARTIFACTS/shots/<sample>-<appearance>.png and
NX_ARTIFACTS/shots/report.json."""
import json, os, socket, sys, time

SOCK = os.environ["NX_APP_SOCKET"]
OUT = os.path.join(os.environ.get("NX_ARTIFACTS", "/tmp"), "shots")
os.makedirs(OUT, exist_ok=True)
STYLES = ["current", "liquidGlass", "native", "compact", "spacious", "textOnly", "solid", "tintedGlass", "highContrast"]
SAMPLES = ["workspaceMenu", "groupMenu", "browserMenu", "accountMenu", "pageInfo", "extensions", "chief"]
MOTIONS = ["system", "immediate", "fade", "slide", "grow"]
import subprocess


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


def tunable(key, value):
    return rpc("debug.tunables", {"action": "set", "key": key, "value": value})


def gallery_window():
    listing = rpc("debug.window_list", {})
    windows = listing.get("windows", listing) if isinstance(listing, dict) else listing
    for window in windows or []:
        if isinstance(window, dict) and window.get("title") == "Menu Style Gallery" and window.get("visible"):
            return window.get("id")
    return None


report = {"switch": [], "shots": [], "errors": []}
if not ready(time.time() + 240):
    print("app socket never came up", file=sys.stderr)
    sys.exit(1)
time.sleep(3)  # fixed-wait: let the first window finish restoring before captures
for style in STYLES:
    row = tunable("menus.style", style)
    got = rpc("debug.tunables", {"action": "get", "key": "menus.style"})
    report["switch"].append({"set": style, "row": row, "read_back": got})
tunable("menus.style", "current")
for appearance in ["dark", "light"]:
    tunable("menus.galleryAppearance", appearance)
    for sample in SAMPLES:
        tunable("menus.gallery", sample)
        time.sleep(0.8)  # fixed-wait: one layout and display pass of the rebuilt gallery before the snapshot
        number = gallery_window()
        path = os.path.join(OUT, f"{sample}-{appearance}.png")
        if number is None:
            report["errors"].append(f"no gallery window for {sample} {appearance}")
            continue
        shot = rpc("debug.window_snapshot", {"window": str(number), "path": path, "webviews": False}, timeout=120)
        report["shots"].append({"sample": sample, "appearance": appearance, "window": number, "result": shot})
# The text box variations: the workspace and group menus, idle and searching ("mo"), dark and light.
for compare in ["textBox", "textBoxSearch"]:
    tunable("menus.galleryCompare", compare)
    for appearance in ["dark", "light"]:
        tunable("menus.galleryAppearance", appearance)
        for sample in ["workspaceMenu", "groupMenu"]:
            tunable("menus.gallery", sample)
            time.sleep(0.8)  # fixed-wait: one layout and display pass of the rebuilt gallery before the snapshot
            number = gallery_window()
            path = os.path.join(OUT, f"{compare}-{sample}-{appearance}.png")
            if number is None:
                report["errors"].append(f"no gallery window for {compare} {sample} {appearance}")
                continue
            shot = rpc("debug.window_snapshot", {"window": str(number), "path": path, "webviews": False}, timeout=120)
            report["shots"].append({"compare": compare, "sample": sample, "appearance": appearance, "result": shot})
tunable("menus.galleryCompare", "styles")
# The submenu motions and the search, as the live menu plays them: a screen recording each.
tunable("menus.galleryAppearance", "dark")
tunable("menus.gallery", "workspaceMenu")
time.sleep(0.8)  # fixed-wait: the gallery's first frame before the demos
for demo, motions in [("submenu", MOTIONS), ("search", ["system"])]:
    for motion in motions:
        tunable("menus.submenuMotion", motion)
        tunable("menus.galleryDemo", "off")
        movie = os.path.join(OUT, f"demo-{demo}-{motion}.mov")
        recorder = subprocess.Popen(["screencapture", "-x", "-v", "-V", "6", movie],
                                    stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        time.sleep(0.8)  # fixed-wait: the recording's first frame before the demo starts
        started = tunable("menus.galleryDemo", demo)
        try:
            _, err = recorder.communicate(timeout=30)
        except subprocess.TimeoutExpired:
            recorder.kill()
            _, err = recorder.communicate()
        report["shots"].append({"demo": demo, "motion": motion, "started": started, "movie": movie,
                                "exists": os.path.exists(movie), "recorder": recorder.returncode,
                                "stderr": (err or b"").decode(errors="replace")[-300:]})
tunable("menus.galleryDemo", "off")
tunable("menus.submenuMotion", "system")
tunable("menus.gallery", "off")
tunable("menus.galleryAppearance", "system")
with open(os.path.join(OUT, "report.json"), "w") as f:
    json.dump(report, f, indent=1, default=str)
print(json.dumps({"switch_ok": all("error" not in json.dumps(r["row"]) for r in report["switch"]),
                  "shots": len(report["shots"]), "errors": report["errors"]}))
