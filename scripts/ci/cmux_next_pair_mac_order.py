"""pair-e2e's mac-order leg: the paired phone's Workspaces list beside the Mac's sidebar, both real, from groups and
loose workspaces seeded through the tagged Mac's daemon. On with the trailer `Pair-E2E-Mac-Order: 1` on the commit
under test (`cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --sign-in agent --arg pair-e2e
--ref SHA`); the step script and the controller's pair-e2e words are reviewed-only, as for `Pair-E2E-Screens`.

1. Seed, on the Mac's own daemon (its socket from the app's `debug.daemon`): two loose workspaces, a group
   "Ship" (open) and a group "Docs" (folded in the Mac's sidebar), two workspaces in each.
2. Capture the Mac's window (`cmux window screenshot`, the app's own capture) and the phone's Workspaces
   list, and one picture of the two side by side (screens/mac-order-<step>.png).
3. A live `sidebar.move` on the Mac (the first loose workspace to the end of the machine's section), then
   capture again. Each capture writes the phone's order of the seeded rows and the Mac's `sidebar.get` order
   to mac-order.json and SUMMARY.md: reported here, not judged (the Mac-order work judges it).
4. A group's fold is each device's own (Aziz, 2026-12-04: "they're independent and are just modes of viewing
   the same data"), each a check:
   - the phone folds Ship: the Mac's Ship stays open;
   - the Mac folds Ship: the phone's Ship stays open;
   - the phone opens Docs (folded on the Mac, so folded on the phone at first sight), then a relaunch: the
     phone still shows Ship and Docs open, the Mac still has both folded.
   The phone's screen is recorded through these (screens/mac-order-folds.mp4).

Passes when the seed and the three fold checks pass. The phone is driven with AXe (`axe describe-ui`, `axe
tap`), as the rig's scanner capture is.
"""
import glob
import json
import os
import re
import secrets
import shutil
import signal
import socket
import subprocess
import time
import sys  # noqa: E402
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

PROTOCOL = "cmux.protocol/2"
SEED_LOOSE = ("mo-loose-a", "mo-loose-b")
SEED_GROUPS = (("Ship", "green", False, ("mo-ship-a", "mo-ship-b")),
               ("Docs", "purple", True, ("mo-docs-a", "mo-docs-b")))
# Side by side: the Mac's window cropped to its left part (the sidebar and a little of the content), then
# the phone, both scaled to one height.
MAC_CROP = 0.42
SBS_SWIFT = r"""
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let a = CommandLine.arguments
func load(_ p: String) -> CGImage? {
    guard let s = CGImageSourceCreateWithURL(URL(fileURLWithPath: p) as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(s, 0, nil)
}
guard a.count >= 5, var mac = load(a[1]), let phone = load(a[2]), let crop = Double(a[4]) else { exit(1) }
if crop > 0, crop < 1, let part = mac.cropping(to: CGRect(x: 0, y: 0, width: Int(Double(mac.width) * crop), height: mac.height)) { mac = part }
let h = 1400.0, gap = 48.0
let mw = Double(mac.width) * h / Double(mac.height), pw = Double(phone.width) * h / Double(phone.height)
let w = Int(mw + pw + gap * 3), hh = Int(h + gap * 2)
guard let ctx = CGContext(data: nil, width: w, height: hh, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { exit(2) }
ctx.setFillColor(CGColor(srgbRed: 0.5, green: 0.5, blue: 0.52, alpha: 1))
ctx.fill(CGRect(x: 0, y: 0, width: w, height: hh))
ctx.interpolationQuality = .high
ctx.draw(mac, in: CGRect(x: gap, y: gap, width: mw, height: h))
ctx.draw(phone, in: CGRect(x: gap * 2 + mw, y: gap, width: pw, height: h))
guard let image = ctx.makeImage(),
      let out = CGImageDestinationCreateWithURL(URL(fileURLWithPath: a[3]) as CFURL, UTType.png.identifier as CFString, 1, nil) else { exit(3) }
CGImageDestinationAddImage(out, image, nil)
exit(CGImageDestinationFinalize(out) ? 0 : 4)
"""


class LegError(Exception):
    pass


class Daemon:
    """The Mac app's own daemon, on its session socket: control lines (`cmd`) and protocol 2 requests."""

    def __init__(self, path):
        self.path = path
        self.n = 0
        self.key = secrets.token_hex(4)

    def _send(self, message, want):
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.settimeout(30)
            conn.connect(self.path)
            conn.sendall(json.dumps(message).encode() + b"\n")
            buf = b""
            while True:
                chunk = conn.recv(1 << 20)
                if not chunk:
                    raise LegError(f"the daemon closed the connection before answering {want}")
                buf += chunk
                while b"\n" in buf:
                    line, buf = buf.split(b"\n", 1)
                    try:
                        reply = json.loads(line)
                    except ValueError:
                        continue
                    if reply.get("id") == want:
                        return reply

    def cmd(self, name, **params):
        self.n += 1
        reply = self._send({"id": self.n, "cmd": name, **params}, self.n)
        if not reply.get("ok"):
            raise LegError(f"{name}: {json.dumps(reply)[:300]}")
        return reply.get("data")

    def op(self, operation, params=None, mutate=False):
        self.n += 1
        rid = f"mo-{self.n}"
        envelope = {"protocol": PROTOCOL, "type": "request", "id": rid, "operation": operation,
                    "params": {"machine": "current", "session": "current", **(params or {})}}
        if mutate:
            envelope["idempotency_key"] = f"mac-order-{self.key}-{self.n}"
        reply = self._send(envelope, rid)
        if not reply.get("ok"):
            raise LegError(f"{operation}: {json.dumps(reply.get('error') or reply)[:300]}")
        return reply.get("result")


def daemon_socket(rpc, tag):
    """The daemon the app is connected to (`debug.daemon`'s pid, its `--socket`), else its session socket by name."""
    state = rpc("debug.daemon", timeout=10) or {}
    pid = state.get("pid")
    if pid:
        args = subprocess.run(["ps", "-o", "args=", "-p", str(int(pid))], capture_output=True, text=True).stdout
        found = re.search(r"--socket[ =](\S+)", args)
        if found and os.path.exists(found.group(1)):
            return found.group(1)
    temp = subprocess.run(["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"], capture_output=True, text=True).stdout.strip()
    for root in (temp, "/tmp", os.environ.get("TMPDIR", "")):
        if not root:
            continue
        hits = glob.glob(os.path.join(root, f"cmux-tui-{os.getuid()}", "**", f"cmux-app-{tag}.sock"), recursive=True)
        if hits:
            return hits[0]
    raise LegError(f"no daemon socket (debug.daemon: {json.dumps(state)[:200]})")


def seed(daemon):
    """The groups and loose workspaces; {name: workspace id}, {group name: group id}, this machine's registry id."""
    local = (daemon.cmd("identify") or {}).get("registry_id")
    ids, groups = {}, {}
    names = list(SEED_LOOSE) + [n for _, _, _, members in SEED_GROUPS for n in members]
    for name in names:
        # A workspace as a person makes one (the CLI's default): the daemon refuses a create that names no
        # initial content ("validation.invalid: initial_content required").
        made = daemon.op("workspace.create", {"name": name, "initial_content": "terminal"}, mutate=True) or {}
        ws = (made.get("value") or made).get("workspace_id")
        if not ws:
            raise LegError(f"workspace.create {name}: no workspace_id in {json.dumps(made)[:200]}")
        ids[name] = ws
    for group, color, folded, members in SEED_GROUPS:
        # A folded group is made folded, so the phone (already linked, listening) first sees it folded.
        params = {"name": group, "color": color, **({"collapsed": True} if folded else {})}
        made = daemon.op("workspace_group.create", params, mutate=True) or {}
        gid = (made.get("value") or made).get("id")
        if not gid:
            raise LegError(f"workspace_group.create {group}: no id in {json.dumps(made)[:200]}")
        groups[group] = gid
        for name in members:
            daemon.op("workspace.place", {"workspace": ids[name], "group": gid}, mutate=True)
    for group, _, folded, _ in SEED_GROUPS:
        if folded and not mac_folds(daemon, {group: groups[group]}).get(group):
            daemon.op("workspace_group.update", {"workspace_group": groups[group], "collapsed": True}, mutate=True)
    return ids, groups, local


def mac_folds(daemon, groups):
    """{group name: the Mac's `collapsed`} from its personal order (`list-personal`)."""
    data = daemon.cmd("list-personal") or {}
    by_id = {g.get("id"): bool(g.get("collapsed")) for g in data.get("groups") or [] if isinstance(g, dict)}
    return {name: by_id.get(gid) for name, gid in groups.items()}


def mac_order(daemon, ids, groups, local):
    """The seeded rows in the Mac's sidebar order (`sidebar.get`, this machine's section): names, a group as [Name]."""
    doc = daemon.op("sidebar.get") or {}
    items = [i for i in doc.get("items") or [] if isinstance(i, dict)]
    names = {v: k for k, v in ids.items()}
    group_names = {v: k for k, v in groups.items()}

    def label(item):
        body = item.get("body") or {}
        if body.get("type") == "workspace":
            ref = body.get("ref") or {}
            return names.get(ref.get("workspace_id")) or names.get((ref.get("extra") or {}).get("workspace_ref"))
        if body.get("type") == "group":
            gid = body.get("group_id") or body.get("id") or (body.get("ref") or {}).get("group_id")
            name = group_names.get(gid) or (body.get("name") if body.get("name") in groups else None)
            return f"[{name}]" if name else None
        return None

    def kids(parent):
        return sorted((i for i in items if i.get("parent") == parent), key=lambda i: (i.get("order", 0), i.get("id")))

    section = f"sec_m_{local}"
    top = sorted((i for i in items if i.get("section") == section and not i.get("parent")),
                 key=lambda i: (i.get("order", 0), i.get("id")))
    out = []
    for item in top:
        name = label(item)
        if name:
            out.append(name)
        if (item.get("body") or {}).get("type") == "group":
            out += [n for n in (label(k) for k in kids(item.get("id"))) if n]
    return out, section, top


def axe_on_path():
    """Puts AXe on PATH (scripts/install-axe-ci.sh: the pinned, checksummed archive, signed ad hoc), the way the
    scanner capture's runner jobs do. A fleet host need not have it installed: one cloud Mac had none (step
    fd96cfc7, 2026-12-04), and every `axe` call then raised FileNotFoundError before the first check."""
    if shutil.which("axe"):
        return
    script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "install-axe-ci.sh")
    done = run_bounded(["bash", script], capture_output=True, text=True, timeout=300)
    home = done.stdout.strip().splitlines()[-1] if done.returncode == 0 and done.stdout.strip() else ""
    if not home or not os.path.exists(os.path.join(home, "axe")):
        raise LegError(f"AXe could not be installed (install-axe-ci.sh exit {done.returncode}: "
                       f"{(done.stderr or done.stdout).strip()[-200:]})")
    os.environ["PATH"] = home + os.pathsep + os.environ.get("PATH", "")


class Phone:
    """The paired phone, driven with AXe."""

    def __init__(self, simctl, udid, bundle_id, phone_env, phone_log):
        self.simctl, self.udid, self.bundle_id, self.env, self.log = simctl, udid, bundle_id, phone_env, phone_log
        # Each seeded group's name by its id: a header the tree gives no identifier is found by its name.
        self.group_names = {}
        # The last tree read (`nodes`), kept for the failure's evidence.
        self.last_raw = ""

    def launch(self, appearance="light"):
        """Relaunches the app on Workspaces. `-cmuxMobile.setupComplete YES` pins setup as done (the UI tests'
        argument): the sign-in made the account's preferences live, which hold no setup flag yet, so a plain
        relaunch opened setup's first page and the list never showed (step 510d75d6, 2026-12-04)."""
        since = time.monotonic()
        subprocess.run(self.simctl + ["terminate", self.udid, self.bundle_id], capture_output=True)
        subprocess.run(self.simctl + ["launch", self.udid, self.bundle_id, "-cmux-mobile-no-restore",
                                      "-cmuxMobile.setupComplete", "YES",
                                      "-cmux-mobile-tab", "workspaces", "-cmuxMobile.settings.appearance", appearance],
                       env=self.env, check=True, capture_output=True)
        self.log.wait_at(re.compile(r"live data on"), 60, since=since)

    def nodes(self):
        try:
            done = run_bounded(["axe", "describe-ui", "--udid", self.udid], capture_output=True, text=True, timeout=60)
            raw = done.stdout or "[]"
            # AXe's own words when it printed no tree (exit status and stderr), for the failure's evidence.
            self.last_raw = done.stdout or json.dumps({"axe_exit": done.returncode, "stderr": done.stderr[-2000:]})
            tree = json.loads(raw)
        except (ValueError, subprocess.TimeoutExpired):
            return []
        out, stack = [], list(tree if isinstance(tree, list) else [tree])
        while stack:
            node = stack.pop()
            out.append(node)
            stack.extend(node.get("children") or [])
        return out

    @staticmethod
    def frame(node):
        f = node.get("frame") or {}
        return f.get("x", 0), f.get("y", 0), f.get("width", 0), f.get("height", 0)

    def header(self, gid, nodes=None):
        """A group's header on screen: by its identifier (`workspace.group.<id>`), else by its name, which no
        seeded row's name starts with (the tree of a hosted SwiftUI cell need not carry the identifier)."""
        nodes = nodes or self.nodes()
        found = next((n for n in nodes if n.get("AXUniqueId") == f"workspace.group.{gid}" and self.frame(n)[3] > 0), None)
        name = self.group_names.get(gid)
        if found or not name:
            return found
        return next((n for n in nodes if self.frame(n)[3] > 0 and Phone.named(n.get("AXLabel") or "", name)), None)

    @staticmethod
    def named(label, name):
        return label == name or label.startswith(name + ",") or label.startswith(name + " ")

    def summary(self, nodes):
        """What the tree held, for a failure: its node count and the labelled or identified nodes on screen."""
        seen = [f"{n.get('AXUniqueId') or '-'}:{(n.get('AXLabel') or '')[:40]}" for n in nodes
                if (n.get("AXUniqueId") or n.get("AXLabel")) and self.frame(n)[3] > 0]
        return f"{len(nodes)} nodes; " + " | ".join(seen[:40])

    def rows(self, names, nodes=None):
        """The seeded rows on screen, by name."""
        found = {}
        for n in nodes or self.nodes():
            label = n.get("AXLabel") or ""
            for name in names:
                if Phone.named(label, name) and self.frame(n)[3] > 0:
                    found.setdefault(name, n)
        return found

    def tap(self, node):
        x, y, w, h = self.frame(node)
        run_bounded(["axe", "tap", "--udid", self.udid, "-x", f"{x + w / 2:.1f}", "-y", f"{y + h / 2:.1f}",
                        "--tap-style", "simulator"], capture_output=True, timeout=25)

    def wait(self, pred, seconds):
        deadline = time.monotonic() + seconds
        while True:
            nodes = self.nodes()
            if pred(nodes):
                return True
            if time.monotonic() > deadline:
                return False
            time.sleep(0.5)

    def order(self, ids, groups, nodes=None):
        """The seeded rows and group headers top to bottom: names, a group as [Name]."""
        nodes = nodes or self.nodes()
        seen = []
        for name, gid in groups.items():
            h = self.header(gid, nodes)
            if h:
                seen.append((self.frame(h)[1], f"[{name}]"))
        for name, node in self.rows(list(ids), nodes).items():
            seen.append((self.frame(node)[1], name))
        return [n for _, n in sorted(seen)]

    def record(self, path):
        return subprocess.Popen(self.simctl + ["io", self.udid, "recordVideo", "--codec=h264", "--force", path],
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)


def mac_window_shot(mac_app, sock, home, path):
    """The Mac app's window as on screen (`cmux window screenshot`, the app's own capture: no Screen Recording grant)."""
    cli = os.path.join(mac_app, "Contents/Resources/bin/cmux")
    temp = subprocess.run(["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"], capture_output=True, text=True).stdout.strip()
    env = {"HOME": home, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_SOCKET_PATH": sock, "CMUX_QUIET": "1"}
    if temp:
        env["TMPDIR"] = temp
    try:
        os.remove(path)
    except OSError:
        pass
    done = run_bounded([cli, "window", "screenshot", "--out", path], env=env, cwd=home, capture_output=True,
                          text=True, stdin=subprocess.DEVNULL, timeout=60)
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline and not (os.path.exists(path) and os.path.getsize(path) > 0):
        time.sleep(0.5)
    if not (os.path.exists(path) and os.path.getsize(path) > 0):
        raise LegError(f"no Mac window screenshot (exit {done.returncode}: {(done.stderr or done.stdout).strip()[-200:]})")


def side_by_side_tool(work):
    """The side-by-side compositor, compiled once (swiftc); None when it can't be built."""
    src, exe = os.path.join(work, "mac-order-sbs.swift"), os.path.join(work, "mac-order-sbs")
    if os.path.exists(exe):
        return exe
    with open(src, "w") as f:
        f.write(SBS_SWIFT)
    done = run_bounded(["xcrun", "swiftc", "-O", "-o", exe, src], capture_output=True, text=True, timeout=300)
    return exe if done.returncode == 0 and os.path.exists(exe) else None


def mac_order_leg(*, simctl, udid, bundle_id, phone_env, phone_log, rpc, tag, mac_app, sock, home, screens, out,
                  work, note):
    axe_on_path()
    phone = Phone(simctl, udid, bundle_id, phone_env, phone_log)
    record = {"captures": [], "checks": {}}
    sbs = side_by_side_tool(work)
    video = None

    def capture(step, ids, groups, daemon, local):
        nodes = phone.nodes()
        phone_png = os.path.join(screens, f"mac-order-{step}-phone.png")
        mac_png = os.path.join(screens, f"mac-order-{step}-mac.png")
        subprocess.run(simctl + ["io", udid, "screenshot", phone_png], capture_output=True)
        try:
            mac_window_shot(mac_app, sock, home, mac_png)
        except LegError as error:
            mac_png = None
            note(f"- mac-order {step}: {error}")
        pair = None
        if sbs and mac_png:
            pair = os.path.join(screens, f"mac-order-{step}.png")
            if run_bounded([sbs, mac_png, phone_png, pair, str(MAC_CROP)], capture_output=True, timeout=60).returncode:
                pair = None
        mac_rows, _, _ = mac_order(daemon, ids, groups, local)
        phone_rows = phone.order(ids, groups, nodes)
        entry = {"step": step, "mac": mac_rows, "phone": phone_rows, "mac_folds": mac_folds(daemon, groups),
                 "phone_png": os.path.relpath(phone_png, out), "mac_png": mac_png and os.path.relpath(mac_png, out),
                 "side_by_side": pair and os.path.relpath(pair, out)}
        record["captures"].append(entry)
        # The phone lists a folded group's header with no rows: compare the rows the phone shows.
        mac_shown = [r for r in mac_rows if r in phone_rows or r.startswith("[")]
        note(f"- mac-order {step}: Mac {' '.join(mac_rows) or '(none)'}; phone {' '.join(phone_rows) or '(none)'}"
             f" ({'same order' if mac_shown == phone_rows else 'order differs'}); "
             f"{entry['side_by_side'] or entry['phone_png']}")
        return entry

    def check(name, ok, detail):
        record["checks"][name] = {"ok": bool(ok), "detail": detail}
        note(f"- mac-order fold check, {name}: {'PASS' if ok else 'FAIL'} ({detail})")
        return bool(ok)

    def folded_on_phone(gid, members):
        nodes = phone.nodes()
        header = phone.header(gid, nodes)
        value = (header or {}).get("AXValue") or ""
        if value:
            return value.startswith("Collapsed")
        return not phone.rows(members, nodes)

    passed = False
    try:
        path = daemon_socket(rpc, tag)
        daemon = Daemon(path)
        ids, groups, local = seed(daemon)
        note(f"- mac-order seed: {len(ids)} workspaces, groups {', '.join(f'{n} ({g[:10]})' for n, g in groups.items())} "
             f"on daemon {os.path.basename(path)}; Mac folds {mac_folds(daemon, groups)}")
        ship, docs = groups["Ship"], groups["Docs"]
        ship_rows, docs_rows = SEED_GROUPS[0][3], SEED_GROUPS[1][3]

        phone.group_names = {gid: name for name, gid in groups.items()}
        phone.launch("light")
        listed = phone.wait(lambda n: phone.header(ship, n) and phone.header(docs, n) and phone.rows(SEED_LOOSE, n), 60)
        if not listed:
            # The tree the leg read last, as evidence: what the phone's accessibility said it showed.
            with open(os.path.join(out, "mac-order-fail-ax.json"), "w") as f:
                f.write(phone.last_raw)
            nodes = phone.nodes()
            raise LegError("the phone never listed the seeded groups and rows in 60 s (mac-order-fail-ax.json: "
                           f"{phone.summary(nodes)})")
        time.sleep(1.5)
        capture("seed", ids, groups, daemon, local)

        # The Mac moves its first loose seeded workspace to the end of its machine section.
        _, section, top = mac_order(daemon, ids, groups, local)
        mover = next((i for i in top if ((i.get("body") or {}).get("ref") or {}).get("workspace_id") == ids[SEED_LOOSE[0]]),
                     None)
        if mover:
            daemon.op("sidebar.move", {"items": [mover["id"]], "to": {"section": section, "index": len(top) - 1}},
                      mutate=True)
            time.sleep(4)
            capture("moved", ids, groups, daemon, local)
        else:
            note(f"- mac-order moved: no sidebar item for {SEED_LOOSE[0]} in {section}; not moved")

        # Folds: each device's own.
        video = phone.record(os.path.join(screens, "mac-order-folds.mp4"))
        time.sleep(1)
        start_folds = mac_folds(daemon, groups)
        header = phone.header(ship)
        if not header:
            raise LegError("no Ship header on the phone")
        phone.tap(header)
        folded = phone.wait(lambda n: not phone.rows(ship_rows, n), 10)
        time.sleep(3)
        after = mac_folds(daemon, groups)
        ok_a = check("the phone folds Ship, the Mac's Ship stays open",
                     folded and after.get("Ship") is False,
                     f"phone folded: {folded}; Mac Ship collapsed {start_folds.get('Ship')} -> {after.get('Ship')}")
        capture("phone-folded", ids, groups, daemon, local)
        phone.tap(phone.header(ship) or header)
        phone.wait(lambda n: len(phone.rows(ship_rows, n)) == len(ship_rows), 10)

        daemon.op("workspace_group.update", {"workspace_group": ship, "collapsed": True}, mutate=True)
        mac_has = mac_folds(daemon, groups).get("Ship")
        time.sleep(4)
        still = len(phone.rows(ship_rows)) == len(ship_rows) and not folded_on_phone(ship, ship_rows)
        ok_b = check("the Mac folds Ship, the phone's Ship stays open", mac_has is True and still,
                     f"Mac Ship collapsed {mac_has}; phone shows Ship's rows: {still}")
        capture("mac-folded", ids, groups, daemon, local)

        # Docs is folded on the Mac: the phone shows it as it first saw it (folded), and the phone opens it.
        first_sight = folded_on_phone(docs, docs_rows)
        header = phone.header(docs)
        if header and first_sight:
            phone.tap(header)
        opened = phone.wait(lambda n: len(phone.rows(docs_rows, n)) == len(docs_rows), 10)
        time.sleep(2)
        phone.launch("light")
        relisted = phone.wait(lambda n: phone.header(ship, n) and phone.header(docs, n), 60)
        time.sleep(2)
        kept = (relisted and len(phone.rows(ship_rows)) == len(ship_rows)
                and len(phone.rows(docs_rows)) == len(docs_rows))
        mac_now = mac_folds(daemon, groups)
        ok_c = check("the phone opens Docs, a relaunch keeps the phone's folds",
                     opened and kept and mac_now.get("Docs") is True and mac_now.get("Ship") is True,
                     f"Docs folded at first sight on the phone: {first_sight}; opened: {opened}; after the relaunch "
                     f"the phone shows Ship and Docs open: {kept}; Mac folds {mac_now}")
        capture("relaunched", ids, groups, daemon, local)
        phone.launch("dark")
        phone.wait(lambda n: phone.header(ship, n) and phone.header(docs, n), 60)
        time.sleep(2)
        capture("relaunched-dark", ids, groups, daemon, local)
        passed = ok_a and ok_b and ok_c
    except Exception as error:  # noqa: BLE001  the leg fails with its reason; the rig tears down as usual
        note(f"- mac-order: FAIL ({type(error).__name__}: {str(error)[:300]})")
        try:
            subprocess.run(simctl + ["io", udid, "screenshot", os.path.join(screens, "mac-order-fail-phone.png")],
                           capture_output=True)
        except OSError:
            pass
    finally:
        if video:
            video.send_signal(signal.SIGINT)
            try:
                video.wait(20)
            except subprocess.TimeoutExpired:
                video.kill()
        record["passed"] = passed
        with open(os.path.join(out, "mac-order.json"), "w") as f:
            json.dump(record, f, indent=2)
    note(f"- mac-order: {'PASSED' if passed else 'FAILED'} (mac-order.json, screens/mac-order-*.png)")
    return passed
