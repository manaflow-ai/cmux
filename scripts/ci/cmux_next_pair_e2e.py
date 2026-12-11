#!/usr/bin/env python3
"""cmux-next-ios-sim.sh pair-e2e: the iPhone pairs with a Mac, end to end.

Since the Mobile Pairing page and its QR code went (#48532), the phone pairs as a hand-off's does
(cmux-next-ios/scripts/review.sh): the phone app is the Mac's own tag's (`dev.cmux.mobile.<tag>`,
cmux-next-ios-sim.sh pair-e2e), it is launched with the Mac named to focus (`CMUX_MOBILE_FOCUS_MAC`,
the device id on Settings' `iphone` card), and the tagged DEBUG Mac's dev auto-approve
(IPhoneDevAutoApprove) pairs it; the step passes when the Mac logs `phone <id8> paired from the dev
auto-approve`. A ref without the dev auto-approve, or a phone app of another tag, fails: no pairing is
never a pass.

  cmux_next_pair_e2e.py --mac-app APP --ios-app APP --sims SET --udid UDID --bundle-id ID \
      --work DIR --out DIR --summary FILE

The tagged DEBUG cmux NEXT app runs as the e2e rig's Mac does (cmux-next-ios/verify/e2e/mac.py):
its own settings file with iPhone connections on, the DEBUG dev account of CmuxAuthRuntime (a
0600 file, never printed), its own machine id, and NO pairing seed, so only the dev auto-approve
can pair the phone, which is signed in to the same account.

Screens: the Mac's Settings page, the phone's Settings > Devices before and after pairing, and its
scanner sheet (Pair Another Machine invites) with the camera off (needs `axe`).
Then the upload leg (on a ref whose app has UploadProbe): a sparse file of about 150 MB, past the
old 100 MiB cap, with marked pages at its start, middle and end, is streamed by the app's own
`LinkUpload.upload(fileAt:)` over the paired link to the Mac's Chat Folder; it passes when the file
lands in `<folder>/.cmux/attachments/phone-<session>/` with the same size and SHA-256 and the app's
memory footprint grew by less than UPLOAD_FOOTPRINT_LIMIT (a fifth of the file, at least the link's
64 MiB channel buffer plus 16 MiB: no whole-file Data).
Once paired, the theme-file leg: the rig's cmux-next.json names a theme file (`<rig>/themes/pair-e2e.json`),
the phone opens the Mac's terminal, and ten atomic saves alternating two terminal backgrounds are each
timed from the save to the phone's `terminal theme of ... background #hex` log line (with the Mac's
hand-off to hostd and hostd's publish as hops); then a refused value and a half-written file must leave
the phone's background as it was while the Mac's notice names the file.
With CMUX_IOS_CLOUD_PROOF_FILE, also opens a probe-owned real Cloud session on
the paired phone, copies its history, sends a fresh challenge, reads the
assistant reply, and taps an injected notification. That injection proves
routing only; APNs acceptance is a separate receipt. The 0600 input stays on
the runner, is never copied to evidence, and never supplies credentials.
The token is never printed: `t=` is redacted in every log line and file. Ends the Mac app it started (its own PID) and the
tag's daemons (tag_teardown.py), and removes the app's state and its Keychain items.

The app runs under the rig's own file keychain (RigKeychain): a new keychain first in the user's search
list and the default for the run, deleted after it, with the list and default put back as they were.
A fleet step runs with its own empty HOME (build-fleet worker buildEnv: HOME=<job>/home), and the
Security framework finds the user's keychain preferences under $HOME/Library/Preferences: there are
none, so the app has no default keychain, and its first file-keychain write (the iPhone host identity,
SecItemAdd) asks SecurityAgent to create a login keychain (`system.keychain.create.loginkc`, a dialog
nobody answers); hostd never starts and the page stays "preparing" (steps 59c5f9eb, c9c9b027, e2b11b0c,
8703f0e6, 2026-10-28/29). In a step, the list and default the rig sets are the step HOME's own; the
account's keychains and preferences are never read, changed or deleted.

Why the dev Cloud and not loopback: the gate the code must not weaken is the account check, and
that check lives on the Cloud path (the Worker stamps the verified sender's `fromUserId` on every
signal, and hostd refuses a dial whose `fromUserId` is not the Mac's owner); a loopback seam would
have to fake that stamp, so it would test around the very check this proves. The account is the
in-source DEBUG dev credential of the dev Stack project (the one verify/e2e/mac.py uses), not a
production or personal account and not a secret.

A step sent with `cmux-ci run --sign-in agent` carries no email or password: it gets the agent
account's own session instead (CMUX_CI_SIGNIN_FILE, the file scripts/lib/fleet-signin-session.sh
reads for handoff mode). With no email and password set, both apps start signed in from it: the
phone from its DEBUG launch environment (CMUX_MOBILE_STACK_REFRESH_TOKEN, adopted while it holds no
session), the Mac from its own token store file, written before its launch. The refresh token is
never printed, and is in no argv and no artifact.
"""
import argparse, struct, zlib, calendar, glob, hashlib, json, math, os, plistlib, pwd, random, re, secrets, shutil, signal, socket, stat, statistics, subprocess, sys, tempfile, threading, time, traceback

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "../.."))
sys.path.insert(0, os.path.join(ROOT, "scripts/cmux-next"))
from tag_teardown import TagTeardown  # noqa: E402
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from cmux_next_cloud_pair_proof import allowlist_public_cloud_artifact, read_proof, run_cloud_leg  # noqa: E402
from cmux_next_pair_mac_order import mac_order_leg, mac_window_shot  # noqa: E402
from cmux_next_pair_start_on_send import start_on_send_leg  # noqa: E402
from cmux_next_pair_move import move_leg  # noqa: E402

# Settings, whose `iphone` card (`cmux.settings.host.lists`) lists the Mac's device id, its phones and
# their waiting requests (cmux-next-ios/scripts/review_mac.py status).
PAGE = "cmux.settings"
RIG_MAC_NAME = "0 e2e rig Mac"
PAIRED = re.compile(r"phone (\w+) paired from the dev auto-approve")
# The upload leg: past the old 100 MiB cap and not a multiple of LinkUpload's 192 KiB chunk.
UPLOAD_BYTES = (150 << 20) + 12_345
# Every launch into the shell says setup is done. The flag the rig writes before the first launch does not
# last: a fresh install starts signed out, and AccountPreferences.settleSignedOut drops the live keys,
# setupComplete with them, before the auto-login. Every later launch then sat on setup's intro page, and the
# live-terminal, live-screens, live-attach, open-live and size-yield legs never reached a terminal or a chat
# (2026-12-04, phone-pairing.log "setup plan: [intro, ...]" on every launch, base ebc7aaf2 and 985dd1e1).
# Settings > Devices is in the shell too: the pairing launches without it left every held pair's phone on the
# intro (two pair-host minis, pair 1, 2026-12-05), and host.sh passes it to a pair's phone as well.
SETUP_DONE = ["-cmuxMobile.setupComplete", "YES"]
UPLOAD_NAME = "cmux-upload-probe.bin"
# The link holds up to 64 MiB of a channel's bytes before its sender waits (cmux-mobile-link
# CHANNEL_BUFFER_BYTES), whatever the file's size: an upload that streams a chunk at a time may
# still peak near that much. A whole-file read peaks at the file's size (150 MB here) or more.
UPLOAD_LINK_BUFFER = 64 << 20
UPLOAD_FOOTPRINT_SLACK = 16 << 20


def upload_footprint_limit(size):
    """The most the phone's footprint may grow while it streams `size` bytes: a fifth of the file, and
    never less than the link's channel buffer plus slack (the 11-22 app's LinkUpload streams into that
    buffer without its own bound and peaked at +30 MiB on 157 MB, a hair over a fifth; run 47089838351)."""
    return max(size // 5, UPLOAD_LINK_BUFFER + UPLOAD_FOOTPRINT_SLACK)


def redact(text):
    """A pairing code's token (a link's `t=`, a `pairToken`) never reaches a log or the artifact."""
    return re.sub(r'((?<!\w)t=|pair_?token"?\s*[:=]\s*"?)[A-Za-z0-9_-]+', r"\1<redacted>", text, flags=re.I)


def auto_pairs(phone_bundle, mac_tag):
    """Whether this ref's tagged Mac pairs the phone by itself: it has the dev auto-approve
    (IPhoneDevAutoApprove) and the phone app is its own tag's (`dev.cmux.mobile.<tag>`)."""
    path = os.path.join(ROOT, "Packages/macOS/CmuxNext/Sources/CmuxNextMobileHost/IPhoneDevAutoApprove.swift")
    return os.path.exists(path) and phone_bundle.lower() == f"dev.cmux.mobile.{mac_tag}".lower()


def has_upload_probe():
    """Whether this ref's app has the DEBUG upload probe (UploadProbe.swift): the leg runs only there."""
    return os.path.exists(os.path.join(ROOT, "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/UploadProbe.swift"))


def run_attachment_leg(paired, attach, connect_runs, leg):
    """Run an optional attachment leg and return its result for the final verdict."""
    if paired and attach and not connect_runs:
        return bool(leg())
    return True


def sparse_file(path, size):
    """`size` bytes that take no disk, with marked 4 KiB pages at the start, middle and end so a
    lost, shifted or zeroed chunk changes the hash."""
    with open(path, "wb") as f:
        f.truncate(size)
        for mark, at in ((0x11, 0), (0x22, size // 2), (0x33, size - 4096)):
            f.seek(at)
            f.write(bytes([mark]) * 4096)


def has_attach_leg():
    """Whether this ref's app has the DEBUG demo step `live-attach` (DemoDriver.swift)."""
    path = os.path.join(ROOT, "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileShell/DemoDriver.swift")
    return os.path.exists(path) and '"live-attach"' in open(path).read()


ATTACH_BYTES = 8 << 30  # sparse: takes no disk on the host; far more than the link moves before the cancel
ATTACH_NAME = "cmux-attach-e2e.mov"
ATTACH_LINE = re.compile(r"demo step: live-attach (\S+) ?(.*)")


def mac_workspace(app, sock, home, session=None, rpc=None):
    """A terminal workspace on the Mac: "created <id8>, terminal <id8> (how)", or why not.

    First the app's own control socket, `action.run newTab` (New Workspace, with its terminal): the app's daemon
    makes it, wherever its owner listens. The
    CLI (`cmux workspace create`) guessed that socket and missed it: the app runs its owner with a per-build
    CMUX_TUI_STATE_DIR and CMUX_TUI_RUNTIME_SCOPE (DaemonLauncher), so neither TEMP/cmux-tui-UID/SESSION.sock
    nor /tmp's was there, and `daemon ensure` then started a second daemon the phone never saw (run
    45624760704 attempt 2: ids came back, the phone found no terminal). The CLI stays as the fallback."""
    def workspaces():
        topo = (rpc("snapshot.get").get("topology") or {}) if rpc else {}
        return [w for w in topo.get("workspaces") or [] if isinstance(w, dict)]

    if rpc:
        before = {w.get("id") for w in workspaces()}
        # `newTab` is the catalog's New Workspace (cmd-N, cmux-action-catalog workspace.rs) and starts its
        # terminal; `newSurface` only adds a tab to the current workspace, which on a fresh app is its home, and
        # the phone files a `kind` "home" workspace under homeWorkspaces, never its Workspaces list (DaemonTree),
        # so the demos found no terminal (run 45646323695). Only a new, non-home workspace counts.
        asked = rpc("action.run", {"action": "newTab", "args": {"name": "pair-e2e"}}, timeout=60)
        fresh = wait_for(lambda: next((w for w in workspaces()
                                       if w.get("id") not in before and w.get("kind") != "home"), None), 30, every=1)
        if fresh:
            return f"created {str(fresh.get('id'))[:8]} ({len(workspaces())} in the app's topology; app newTab)"
        why = redact(json.dumps(asked))[-200:]
    else:
        why = "no app socket"

    cli = os.path.join(app, "Contents/Resources/bin/cmux")
    env = {"HOME": home, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_SOCKET_PATH": sock, "CMUX_QUIET": "1"}
    # The app starts its terminal daemon with TMPDIR set to the user's Darwin temp folder
    # (DaemonLauncher.userTemporaryDirectory); without the same TMPDIR the CLI looked under /tmp (run 45551555308).
    try:
        temp = subprocess.run(["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"], capture_output=True, text=True,
                              stdin=subprocess.DEVNULL, timeout=10).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        temp = ""
    if temp:
        env["TMPDIR"] = temp
    try:
        # The app names its home daemon session itself (snapshot.get topology.sessions, `session_name`).
        named = ["--session", session] if session else []
        done = subprocess.run([cli, "--json", "--app-socket", sock, *named, "workspace", "create", "--name", "pair-e2e"],
                              env=env, cwd=home, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=60)
        lines = [line for line in done.stdout.splitlines() if line.strip()]
        made = json.loads(lines[-1]) if lines else {}
    except (OSError, ValueError, subprocess.TimeoutExpired) as error:
        return f"NOT created (app newTab: {why}; CLI {type(error).__name__})"
    # Daemon verbs answer {"value": {...}}, agents verbs {"result": {...}} (relaunch_restore_check.unwrap).
    if isinstance(made, dict):
        made = next((made[k] for k in ("value", "result") if isinstance(made.get(k), dict)), made)
    ws, term = (made.get("workspace_id"), made.get("terminal_id")) if isinstance(made, dict) else (None, None)
    if not ws:
        return f"NOT created (app newTab: {why}; CLI exit {done.returncode}: {redact((done.stderr or done.stdout).strip())[-200:]})"
    return f"created {str(ws)[:8]}, terminal {str(term)[:8] if term else 'none'} (CLI; app newTab: {why})"


WEB_PANE = {
    "open": re.compile(r"agent pane: transport\.open connection (\d+) on acpmux"),
    "frame": re.compile(r"agent pane: first acpmux frame on connection (\d+) after (\d+) ms"),
    "loaded": re.compile(r"agent pane: page loaded after (\d+) ms"),
    "composer": re.compile(r"agent pane: composer drawn after (\d+) ms"),
    "failed": re.compile(r"agent pane: (page failed: .*|no composer .*)$"),
}


def web_pane_leg(simctl, udid, bundle_id, ios_app, phone_env, phone_log, phone_shot, note):
    """The Mac's React agent pane on the paired phone, against the rig Mac's real acpmux over the link
    (DEBUG `-cmux-mobile-web-pane`: AgentPaneWebView full screen once acpmux is live). Passes on the
    app's own lines: the page loaded from the app's bundled agent-pane/, a page connection opened an
    acpmux channel, acpmux's first frame (the initialize reply) reached it, and the pane drew its composer."""
    bundled = os.path.isfile(os.path.join(ios_app, "agent-pane", "index.html"))
    note(f"- web pane: agent-pane/ {'bundled in the app' if bundled else 'NOT in the app (no bun on this host?)'}")
    since = time.monotonic()
    subprocess.run(simctl + ["terminate", udid, bundle_id], capture_output=True)
    subprocess.run(simctl + ["launch", udid, bundle_id, "-cmux-mobile-no-restore", "-cmux-mobile-web-pane"] + SETUP_DONE,
                   env=phone_env, check=True, capture_output=True)
    seen = {}
    for step in ("loaded", "open", "frame", "composer"):
        hit = phone_log.wait_at(re.compile(WEB_PANE[step].pattern + "|" + WEB_PANE["failed"].pattern), 120, since=since)
        if not hit or not WEB_PANE[step].search(hit[1].group(0)):
            why = hit[1].group(0) if hit else f"no `{step}` line in 120 s"
            note(f"- web pane: FAIL at {step}: {why}; {phone_shot('web-pane-fail')}")
            return False
        seen[step] = WEB_PANE[step].search(hit[1].group(0))
    time.sleep(2)  # the transcript's first page lands after the composer
    note(f"- web pane: PASSED: page loaded in {seen['loaded'].group(1)} ms, acpmux's first frame "
         f"{seen['frame'].group(2)} ms after transport.open, composer drawn {seen['composer'].group(1)} ms after "
         f"the load began; {phone_shot('web-pane')}")
    return True


def _ui_nodes(udid):
    """The phone's accessibility tree, flat (AXe describe-ui), or [] when it could not be read."""
    try:
        tree = json.loads(subprocess.run(["axe", "describe-ui", "--udid", udid], capture_output=True, text=True,
                                         timeout=60).stdout or "[]")
    except (ValueError, subprocess.TimeoutExpired):
        return []
    nodes, flat = (tree if isinstance(tree, list) else [tree]), []
    while nodes:
        node = nodes.pop()
        if isinstance(node, dict):
            flat.append(node)
            nodes.extend(node.get("children") or [])
    return flat


def _ui_tap(udid, ident, timeout=20):
    """Taps the element whose identifier is `ident` (its frame's middle): True when there was one."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        node = next((n for n in _ui_nodes(udid) if n.get("AXUniqueId") == ident), None)
        f = (node or {}).get("frame") or {}
        if node and f.get("width"):
            x, y = f.get("x", 0) + f.get("width", 0) / 2, f.get("y", 0) + f.get("height", 0) / 2
            subprocess.run(["axe", "tap", "--udid", udid, "-x", f"{x:.1f}", "-y", f"{y:.1f}", "--tap-style", "simulator"],
                           capture_output=True, timeout=25)
            return True
        time.sleep(1)
    return False


TERMINAL_STEPS = ("echo-round-trip", "burst-scrollback", "alt-screen", "ctrl-c", "replay-after-reconnect",
                  "post-reconnect-input")


def terminal_leg(simctl, udid, bundle_id, phone_env, phone_log, phone_shot, out, note, background=8, mark_dir="/tmp"):
    """The phone driving the paired Mac's real terminal, the six steps the old scripts/e2e/ios-e2e-run.sh ran
    against the iroh-paired legacy app (removed with the phone listener, #42780; base runs failed at its
    preflight from 2026-11-26 on). DEBUG `-cmux-mobile-demo live-terminal` opens the Mac's first terminal;
    `-cmux-mobile-terminal-text-probe` exposes the phone's screen rows (`debug.terminal.screenText`). Lines go in
    through the composer (`terminal.composer.field`, typed by AXe, sent with `terminal.composer.send`) and
    keys through the key bar (`terminal.key.ctrl-c`). Each command also writes a file on the Mac, so a pass
    is the Mac's shell running what the phone typed and the phone drawing what the Mac printed."""
    if not shutil.which("axe"):
        note("- terminal: FAIL, axe is not installed on this host (scripts/install-axe-ci.sh)")
        return False
    tok = f"{os.getpid():x}{int(time.time()) % 100000:x}"
    mark = os.path.join(mark_dir, f"cmux-term-e2e-{tok}")
    results = {}

    def launch():
        since = time.monotonic()
        subprocess.run(simctl + ["terminate", udid, bundle_id], capture_output=True)
        subprocess.run(simctl + ["launch", udid, bundle_id, "-cmux-mobile-no-restore", "-cmux-mobile-demo", "live-terminal",
                                 "-cmux-mobile-terminal-e2e", "-cmux-mobile-terminal-text-probe"] + SETUP_DONE,
                       env=phone_env, check=True, capture_output=True)
        hit = phone_log.wait_at(re.compile(r"demo step: live-terminal (shown|no \w+).*"), 240, since=since)
        return hit[1].group(0) if hit else "no `live-terminal` line in 240 s"

    def screen():
        node = next((n for n in _ui_nodes(udid) if n.get("AXUniqueId") == "debug.terminal.screenText"), None)
        return (node or {}).get("AXLabel") or (node or {}).get("AXValue") or ""

    def wait_screen(needle, timeout=45):
        deadline, last = time.monotonic() + timeout, ""
        while time.monotonic() < deadline:
            last = screen()
            if (needle.search(last) if hasattr(needle, "search") else needle in last):
                return True, last
            time.sleep(1)
        return False, last

    def wait_file(path, want, timeout=45):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            try:
                with open(path, encoding="utf-8", errors="replace") as f:
                    text = f.read()
                if want(text):
                    return True
            except OSError:
                pass
            time.sleep(1)
        return False

    def send_line(text):
        if not _ui_tap(udid, "terminal.composer.field", 10):
            _ui_tap(udid, "terminal.key.composer", 5)  # a layout that hides the field behind its key
            if not _ui_tap(udid, "terminal.composer.field", 10):
                raise RuntimeError("no terminal.composer.field on the phone")
        time.sleep(0.5)
        typed = subprocess.run(["axe", "type", text, "--udid", udid], capture_output=True, text=True, timeout=60)
        if typed.returncode != 0:
            raise RuntimeError(f"axe type: {(typed.stderr or typed.stdout).strip()[:200]}")
        time.sleep(0.5)
        if not _ui_tap(udid, "terminal.composer.send", 10):
            raise RuntimeError("no terminal.composer.send on the phone")

    def step(name, ok, why=""):
        results[name] = ok
        note(f"- terminal {name}: {'PASSED' if ok else 'FAIL'}{', ' + why if why else ''}; "
             f"{phone_shot('terminal-' + name)}")
        if not ok:
            with open(os.path.join(out, f"terminal-{name}-screen.txt"), "w", encoding="utf-8") as f:
                f.write(screen())
        return ok

    shown = launch()
    if not shown.startswith("demo step: live-terminal shown"):
        note(f"- terminal: FAIL at preflight: {shown}; {phone_shot('terminal-preflight')}")
        return False
    probe_ok, rows = wait_screen(re.compile(r"\S"), 30)
    if not step("preflight", probe_ok, f"{shown[len('demo step: '):]}" if probe_ok else "the phone shows no screen rows"):
        return False
    try:
        # Each check is on a computed value ($((...))), so the typed line itself never matches it.
        # 1. A line the phone types runs on the Mac; its computed output comes back to the phone.
        send_line(f"echo e2e-{tok}-$((6*7)) | tee {mark}-echo")
        ok, _ = wait_screen(f"e2e-{tok}-42")
        mac = wait_file(f"{mark}-echo", lambda t: f"e2e-{tok}-42" in t, 10)
        step("echo-round-trip", ok and mac, f"phone {'drew' if ok else 'did NOT draw'} e2e-{tok}-42, Mac "
                                           f"{'ran' if mac else 'did NOT run'} the line")
        # 2. A burst far past one screen: the Mac gets every line, the phone catches up to its end.
        send_line(f"seq 1 5000 | tee {mark}-burst | tail -n 2; echo burst-{tok}-$((9-1))")
        ok, _ = wait_screen(f"burst-{tok}-8", 60)
        mac = wait_file(f"{mark}-burst", lambda t: t.count("\n") == 5000 and t.endswith("5000\n"), 10)
        tail = ok and "5000" in screen()
        step("burst-scrollback", ok and tail and mac, f"phone end {'seen' if ok and tail else 'NOT seen'}, Mac "
                                                      f"{'wrote 5000 lines' if mac else 'did NOT write 5000 lines'}")
        # 3. A full-screen program (alternate screen) draws on the phone; `q` from the phone quits it.
        send_line(f"printf 'alt-{tok}-%s\\n' $(seq 1 400) | less")
        ok, _ = wait_screen(f"alt-{tok}-1", 45)
        send_line("q")
        time.sleep(1)
        send_line(f"echo less-{tok}-$((1+1)) | tee {mark}-less")
        back, _ = wait_screen(f"less-{tok}-2", 45)
        step("alt-screen", ok and back, f"less {'drawn' if ok else 'NOT drawn'}, "
                                         f"{'quit back to the shell' if back else 'shell NOT back after q'}")
        # 4. Ctrl-C from the key bar interrupts a running program.
        send_line(f"sleep 600; echo slept-{tok}-$((5*5))")
        time.sleep(2)
        tapped = _ui_tap(udid, "terminal.key.ctrl-c", 10)
        time.sleep(1)
        send_line(f"echo int-{tok}-$((2+1)) | tee {mark}-int")
        ok, rows = wait_screen(f"int-{tok}-3", 30)
        step("ctrl-c", tapped and ok and f"slept-{tok}-25" not in rows,
             "key bar ^C " + ("tapped" if tapped else "NOT found") + (", shell back" if ok else ", shell NOT back"))
        # 5. Output the Mac prints while the phone is gone is on the phone's screen after it comes back.
        send_line(f"sleep {background}; echo away-{tok}-$((3+1)) | tee {mark}-away")
        time.sleep(1)
        subprocess.run(simctl + ["terminate", udid, bundle_id], capture_output=True)
        mac = wait_file(f"{mark}-away", lambda t: f"away-{tok}-4" in t, background + 30)
        shown = launch()
        ok, _ = wait_screen(f"away-{tok}-4", 60) if shown.startswith("demo step: live-terminal shown") else (False, "")
        step("replay-after-reconnect", ok and mac, f"Mac {'printed' if mac else 'did NOT print'} while the phone was "
                                                   f"gone; after the relaunch ({shown[len('demo step: '):][:80]}) the "
                                                   f"phone {'shows' if ok else 'does NOT show'} it")
        # 6. Input after the reconnect still reaches the Mac.
        send_line(f"echo post-{tok}-$((4+1)) | tee {mark}-post")
        ok, _ = wait_screen(f"post-{tok}-5")
        mac = wait_file(f"{mark}-post", lambda t: f"post-{tok}-5" in t, 10)
        step("post-reconnect-input", ok and mac, f"phone {'drew' if ok else 'did NOT draw'}, Mac "
                                                 f"{'ran' if mac else 'did NOT run'} it")
    except (RuntimeError, OSError, subprocess.SubprocessError) as error:
        note(f"- terminal: FAIL ({type(error).__name__}: {redact(str(error))[:300]}); {phone_shot('terminal-error')}")
        return False
    passed = all(results.get(s) for s in TERMINAL_STEPS)
    note(f"- terminal: {'PASSED' if passed else 'FAIL'}: "
         + ", ".join(f"{s} {'ok' if results.get(s) else 'FAIL'}" for s in TERMINAL_STEPS))
    return passed


def attach_leg(simctl,udid, bundle_id, phone_env, phone_log, phone_shot, work, note):
    """A picked 8 GiB video in the paired Mac's first terminal composer (DEBUG demo `live-attach`)
    shows progress on its tile while it uploads to the real Mac's hostd, then is removed mid-send
    and text is sent at once. Screens at each step; passes on the app's own step lines. Link speed
    is whatever the host gives (loopback-class): the leg does not shape it."""
    data = subprocess.run(simctl + ["get_app_container", udid, bundle_id, "data"],
                          check=True, capture_output=True, text=True).stdout.strip()
    source = os.path.join(data, "tmp", ATTACH_NAME)
    os.makedirs(os.path.dirname(source), exist_ok=True)
    sparse_file(source, ATTACH_BYTES)
    image_root = os.path.realpath(tempfile.mkdtemp(prefix="attachment-image-", dir=work))
    for folder in ("picked", "sent"):
        os.mkdir(os.path.join(image_root, folder))
    since = time.monotonic()
    try:
        subprocess.run(simctl + ["terminate", udid, bundle_id], capture_output=True)
        subprocess.run(simctl + ["launch", udid, bundle_id, "-cmux-mobile-no-restore", "-cmux-mobile-demo", "live-attach",
                                 "-CmuxMobileAttachE2EFile", source, "-CmuxMobileAttachE2ERoot", image_root] + SETUP_DONE,
                       env=phone_env, check=True, capture_output=True)
        seen = {}
        image_receipt = None
        for step, shot in (("tile", "attach-1-tile"), ("progress", "attach-2-progress"), ("progress-later", "attach-3-progress-later"),
                           ("cancelled-and-sent", "attach-4-cancelled-typed"), ("image-ready", "attach-5-image-ready"),
                           ("image-sent", "attach-6-image-sent"), ("shown", "attach-7-terminal")):
            hit = phone_log.wait_at(re.compile(r"demo step: live-attach (%s|no \S+)\b ?(.*)" % re.escape(step)), 300, since=since)
            if not hit:
                note(f"- attach: FAIL, no `live-attach {step}` line in 300 s")
                return False
            if hit[1].group(1).startswith("no"):
                note(f"- attach: FAIL, {hit[1].group(0)}")
                phone_shot("attach-fail")
                return False
            seen[step] = hit[1].group(2)
            note(f"- attach {step}: {seen[step]} -> {phone_shot(shot)}")
            try:
                if step == "image-ready":
                    image_receipt = attachment_image_ready(image_root, seen[step])
                    note(f"- attach received image: {json.dumps(image_receipt, sort_keys=True)}")
                elif step == "image-sent":
                    receipt = attachment_image_sent(image_root, seen[step], image_receipt)
                    note(f"- attach received destination image: {json.dumps(receipt, sort_keys=True)}")
            except (ValueError, OSError, subprocess.SubprocessError) as error:
                note(f"- attach: FAIL, receiving Mac image validation: {error}")
                return False
            since = hit[0]
        sent = seen["cancelled-and-sent"]
        ok = "attachments=0" in sent and "uploading=false" in sent and "composerFree=true" in sent and "text=sent" in sent
        note(f"- attach: {'PASSED' if ok else 'FAIL'}: progress on the tile before the cancel ({seen['progress']!r}), "
             f"removed mid-send, composer free at once: {sent}")
        return ok
    finally:
        try:
            os.unlink(source)
        except OSError:
            pass
        shutil.rmtree(image_root)


def attachment_image_receipt(directory, path, original, transferred):
    """Read actual received bytes, refusing an old destination or an unoptimized image."""
    directory, path = os.path.realpath(directory), os.path.realpath(path)
    if os.path.commonpath([directory, path]) != directory or not os.path.isfile(path):
        raise ValueError("image did not land in the expected destination")
    size, digest = sha256(path)
    if not 0 < size == transferred < original:
        raise ValueError("received byte count must match the upload and be smaller than the original")
    result = subprocess.run(["/usr/bin/sips", "-g", "pixelWidth", "-g", "pixelHeight", path],
                            capture_output=True, text=True, check=True, timeout=15)
    dimensions = [int(value) for value in re.findall(r"pixel(?:Width|Height):\s*(\d+)", result.stdout)]
    if len(dimensions) != 2 or not all(0 < value <= 2048 for value in dimensions):
        raise ValueError("received image must decode with both dimensions at most 2048")
    return {"bytes": size, "sha256": digest, "width": dimensions[0], "height": dimensions[1],
            "original": original}


def attachment_image_ready(root, event):
    match = re.fullmatch(r"original=(\d+) payload=(\d+) confirmed=(\d+) sent=(\d+) path=(.+)", event)
    if not match:
        raise ValueError("missing image pretransfer receipt")
    return attachment_image_receipt(os.path.join(root, "picked"), match[5], int(match[1]), int(match[2]))


def attachment_image_sent(root, event, ready):
    match = re.fullmatch(r"readback=image-[A-Fa-f0-9]+ original=(\d+) destination=(.+)", event)
    destination = os.path.join(root, "sent")
    if not match or match[2] != destination or ready is None or int(match[1]) != ready["original"]:
        raise ValueError("missing terminal read-back at the new destination")
    # The host places uploads below .cmux/attachments/phone-<session>, inside this rig-owned folder.
    files = glob.glob(os.path.join(destination, "**", "*.jpg"), recursive=True)
    # glob does not descend into .cmux on Python 3.9.
    files += glob.glob(os.path.join(destination, ".cmux", "attachments", "**", "*.jpg"), recursive=True)
    files = sorted(set(files))
    if len(files) != 1:
        raise ValueError("expected exactly one received image at the new destination")
    receipt = attachment_image_receipt(destination, files[0], ready["original"], ready["bytes"])
    if receipt != ready:
        raise ValueError("destination change altered the optimized image")
    return receipt


def sha256(path):
    digest, total = hashlib.sha256(), 0
    with open(path, "rb") as f:
        while chunk := f.read(1 << 20):
            digest.update(chunk)
            total += len(chunk)
    return total, digest.hexdigest()


def signin_is_shared():
    """The step's agent session is a host's shared one, not the step's own: an ios-live slot run (host.sh's
    _test-run sets CMUX_CI_STEP_KEY=ios-live-SLOT and CMUX_CI_SIGNIN_FILE to the host's signin/agent.json;
    newer host.sh also CMUX_CI_SIGNIN_SHARED=1). Its teardown must not sign it out."""
    if not os.environ.get("CMUX_CI_SIGNIN_FILE"):
        return False
    return os.environ.get("CMUX_CI_SIGNIN_SHARED") == "1" or os.environ.get("CMUX_CI_STEP_KEY", "").startswith("ios-live-")


def signin_session():
    """The step's own agent session ({email, project, refresh_token}) from `cmux-ci run --sign-in agent`
    (CMUX_CI_SIGNIN_FILE), with the checks of scripts/lib/fleet-signin-session.sh; None when the step has
    none. A file that fails them stops the run with the reason, never a value."""
    path = os.environ.get("CMUX_CI_SIGNIN_FILE", "")
    if not path:
        return None
    try:
        info = os.lstat(path)
    except OSError:
        info = None
    if info is None or not stat.S_ISREG(info.st_mode):
        raise SystemExit("the sign-in session file is not a regular file")
    if stat.S_IMODE(info.st_mode) != 0o600 or info.st_uid != os.getuid():
        raise SystemExit(f"the sign-in session file must be this user's, mode 0600 "
                         f"(it is {info.st_uid}, {stat.S_IMODE(info.st_mode):o})")
    try:
        with open(path) as f:
            doc = json.load(f)
    except (OSError, ValueError):
        doc = None
    keys = ("email", "project", "refresh_token")
    values = {k: str(doc.get(k, "")) for k in keys} if isinstance(doc, dict) else {}
    if (not values or doc.get("profile") != "agent" or "@" not in values["email"] or not values["project"]
            or not values["refresh_token"] or any("\n" in v or "\r" in v for v in values.values())):
        raise SystemExit("the sign-in session file is not an agent session (profile, email, project, refresh_token)")
    return values


def dev_credential():
    """The DEBUG dev account: {email, password} from the environment (`CMUX_UITEST_STACK_EMAIL` /
    `CMUX_UITEST_STACK_PASSWORD`, the names the app reads), else from the CI auth profile
    (`~/.secrets/cmuxterm-dev.env`, which ios-e2e.yml materializes from the existing dogfood secrets
    under those same names), else the step's own agent session ({email, project, refresh_token},
    signin_session); the source holds no credential."""
    keys = ("CMUX_UITEST_STACK_EMAIL", "CMUX_UITEST_STACK_PASSWORD")
    found = {k: os.environ.get(k, "") for k in keys}
    profile = os.path.expanduser("~/.secrets/cmuxterm-dev.env")
    if not all(found.values()) and os.path.isfile(profile):
        for line in open(profile):
            k, sep, v = line.rstrip("\n").partition("=")
            if sep and k in keys and not found[k]:
                found[k] = v
    if all(found.values()):
        return {"email": found[keys[0]], "password": found[keys[1]]}
    session = signin_session()
    if session:
        return session
    raise SystemExit("DEBUG dev credential: set CMUX_UITEST_STACK_EMAIL and CMUX_UITEST_STACK_PASSWORD "
                     "(or provide ~/.secrets/cmuxterm-dev.env), or send the step with cmux-ci run --sign-in agent")


def mac_token_store(app, bundle, exe, env, project, home):
    """The tagged Mac app's own token store file for `project` (FileStackTokenStore's credentials.json in
    CloudConfiguration.credentialsDirectory under `home`, the app's FileManager home). The app is signed ad
    hoc (no_data_protection_keychain) and the rig's keychain holds no item of its bundle, so it restores its
    session from this file. The folder's namespace is the Cloud selection the app itself reads at launch
    (its bundled `cmux --json cloud env get`, asked here with the app's own environment and arguments); the
    folder is under the tag's `cmux-next/<bundle>` or `cmux/<bundle>`, which forget_tag removes."""
    cli = os.path.join(app, "Contents/Resources/bin/cmux")
    try:
        got = subprocess.run([cli, "--json", "cloud", "env", "get", "--cache-first", "--launch-args", json.dumps([exe])],
                             env=dict(env, CMUX_BUNDLE_ID=bundle), capture_output=True, text=True,
                             stdin=subprocess.DEVNULL, timeout=60)
        selection = json.loads(got.stdout) if got.returncode == 0 else None
    except (OSError, ValueError, subprocess.TimeoutExpired) as error:
        raise SystemExit(f"the Mac app's Cloud selection: {type(error).__name__}") from None
    if not isinstance(selection, dict):
        raise SystemExit(f"the Mac app's Cloud selection: cmux cloud env get exited {got.returncode}: "
                         f"{redact(got.stderr.strip())[-300:]}")
    if selection.get("bundle_id") != bundle:
        raise SystemExit("the Mac app's Cloud selection belongs to another bundle")
    if selection.get("stack_project_id") != project:
        raise SystemExit("the sign-in session is for another Stack project than the Mac app's Cloud selection "
                         f"({selection.get('name')!r}): the Mac could not use it")
    namespace = selection.get("auth_storage_namespace") if selection.get("legacy_storage") else selection.get("auth_namespace")
    parts = [home, "Library", "Application Support", "cmux-next" if namespace else "cmux", bundle]
    return os.path.join(*parts, *([namespace] if namespace else []), "credentials.json")


def write_mac_session(path, refresh_token):
    """The session's refresh token in the Mac app's token store file (0600 in a 0700 folder), as the app
    writes it; the app trades it for an access token at launch."""
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        json.dump({"refreshToken": refresh_token}, f)


def mac_session_refreshed(path):
    """Whether the Mac app has written an access token beside the refresh token it was given (it signed
    in from the session); reads the file, prints nothing of it."""
    try:
        with open(path) as f:
            return bool(json.load(f).get("accessToken"))
    except (OSError, ValueError, AttributeError):
        return False


def machine_id(bundle_id):
    """This app's own machine id (mac.py rig_machine_id): the phone lists it apart from other builds here."""
    out = subprocess.run(["ioreg", "-rd1", "-c", "IOPlatformExpertDevice"], capture_output=True, text=True).stdout
    uuid = re.search(r'"IOPlatformUUID"\s*=\s*"([0-9A-Fa-f-]+)"', out).group(1).upper()
    return hashlib.sha256(f"cmux-rig-machine-id v1\0{uuid}\0{bundle_id}".encode()).hexdigest()[:32]


class Stream:
    """A child of this script (a `log stream`, or the Mac app itself): its output lines (token redacted
    as they are written, so an interrupted run leaves none on disk) go to `path`; wait() is woken per line."""

    def __init__(self, argv, path, env=None):
        self.lines, self.times, self.cond = [], [], threading.Condition()
        self.file = open(path, "w")
        self.proc = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                                     text=True, errors="replace", env=env)
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for line in self.proc.stdout:
            line = redact(line)
            self.file.write(line)
            self.file.flush()
            with self.cond:
                self.lines.append(line)
                self.times.append(time.monotonic())
                self.cond.notify_all()

    def wait(self, pattern, timeout):
        hit = self.wait_at(pattern, timeout)
        return hit[1] if hit else None

    def wait_at(self, pattern, timeout, since=0.0):
        """(the monotonic time its line arrived, the match) of the first line at or after `since`."""
        deadline = time.monotonic() + timeout
        with self.cond:
            while True:
                for at, line in zip(self.times, self.lines):
                    if at >= since and (m := pattern.search(line)):
                        return at, m
                left = deadline - time.monotonic()
                if left <= 0:
                    return None
                self.cond.wait(left)

    def stop(self):
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(5)
            except subprocess.TimeoutExpired:
                self.proc.kill()


def hold_pair(a, app, sock, tag, mac_bundle, mac_id, phone_id, note):
    """The always-on pair's hold: STATE says the pair is up, then this waits while the Mac app runs. It returns when
    the app exits (the caller's teardown runs and the pair's launchd agent starts a new hold, which pairs again);
    SIGTERM ends it as SystemExit(0). STATE is removed on the way out, so a reader never sees a gone pair as up."""
    state = {"schema": "ios-live.pair.v1", "mac_pid": app.pid, "socket": sock, "tag": tag, "mac_bundle": mac_bundle,
             "mac_id": mac_id, "phone_id": phone_id, "phone_bundle": a.bundle_id, "udid": a.udid, "sims": a.sims,
             "mac_app": a.mac_app, "paired_at": int(time.time()), "rig_pid": os.getpid()}
    tmp = a.hold + ".tmp"
    with open(tmp, "w") as f:
        json.dump(state, f, indent=1)
    os.replace(tmp, a.hold)
    note(f"- hold: pair up (Mac pid {app.pid}, phone {phone_id}); state in {a.hold}")
    try:
        while app.poll() is None:
            time.sleep(2)
        note(f"- hold: the Mac app exited ({app.returncode}); the pair's agent starts it again")
    finally:
        try:
            os.remove(a.hold)
        except OSError:
            pass


def simulator_listed(simctl, udid):
    """False only when `simctl list devices -j` answered and the set has no device `udid`; True when it is listed
    or the list could not be read (an unknown answer is never "gone")."""
    listed = subprocess.run(simctl + ["list", "devices", "-j"], capture_output=True, text=True)
    if listed.returncode != 0:
        return True
    try:
        devices = json.loads(listed.stdout).get("devices") or {}
    except ValueError:
        return True
    return any(isinstance(d, dict) and d.get("udid") == udid for runtime in devices.values() for d in runtime or [])


def app_data_container(simctl, udid, bundle_id, tries=10, every=1.0, sleep=time.sleep):
    """The app's data container right after `simctl install` returned. There, get_app_container once exited 149
    (no such app on the device) with the install done, and the run died on a CalledProcessError before pairing
    (a pair-host mini, 2026-12-05, run 20261205T205828Z-60887). Up to `tries` asks, `every` s apart, asking again only on a
    non-zero exit. A simulator gone from the set ends the run saying so at once; so does the last miss."""
    result = None
    for attempt in range(tries):
        result = subprocess.run(simctl + ["get_app_container", udid, bundle_id, "data"], capture_output=True, text=True)
        if result.returncode == 0:
            return result.stdout.strip()
        if not simulator_listed(simctl, udid):
            raise SystemExit(f"the simulator {udid} is gone from the set (simctl list devices): "
                             f"no data container for {bundle_id}")
        if attempt + 1 < tries:
            sleep(every)
    raise SystemExit(f"simctl get_app_container {udid} {bundle_id} data failed {tries} times, {every:g} s apart "
                     f"(last exit {result.returncode}: {(result.stderr or '').strip()[:200]})")


def wait_for(fn, seconds, every=1.0):
    """Bounded wait on the app's own state (no event reaches this script for it)."""
    deadline = time.monotonic() + seconds
    while True:
        value = fn()
        if value or time.monotonic() > deadline:
            return value
        time.sleep(every)


class MoveLegDone(Exception):
    """The move leg ran (main's `--move`): the phone legs are skipped, the rig tears down as ever."""


def main():
    ap = argparse.ArgumentParser()
    for flag in ("--mac-app", "--ios-app", "--sims", "--udid", "--bundle-id", "--work", "--out", "--summary"):
        ap.add_argument(flag, required=True)
    # The upload leg's shape (cmux-next-ios-sim.sh pair-e2e's upload words): a size other than the gate's
    # sparse ~150 MB, random bytes (a real video's), the phone's relay-only or UDP-blocked link, a longer wait.
    ap.add_argument("--upload-bytes", type=int, default=UPLOAD_BYTES)
    ap.add_argument("--upload-random", action="store_true")
    ap.add_argument("--upload-relay-only", action="store_true")
    ap.add_argument("--upload-block-udp", action="store_true")
    ap.add_argument("--upload-wait", type=int, default=300)
    # The reconnect leg (flows.json reconnect-after-drop, cmux-next-ios-sim.sh's reconnect-drops=10,60): the Mac's
    # link drops for each of these seconds; the phone must reattach by itself.
    ap.add_argument("--reconnect-drops", default="")
    ap.add_argument("--flaps", type=flap_spec, default=None,
                    help="flip the link through a pf anchor (ask-7a463b923d): N flips, or "
                         "duration:S,every:A-B (flips for S s, each block and each gap A..B s, jittered)")
    # The screens leg (the commit's Pair-E2E-Screens: 1 trailer, ask-02dd2cc9ee): with the Mac linked, Home, Workspaces,
    # the terminal, Chief and Chief's settings, each screenshotted, and none may say the Mac is offline.
    ap.add_argument("--screens", action="store_true")
    # The web pane leg (cmux-next-ios-sim.sh pair-e2e's webpane word): only that leg after pairing.
    ap.add_argument("--web-pane", action="store_true")
    # The terminal leg (the pair-e2e terminal word; the iOS E2E workflow's mac-ios-e2e job): only that leg.
    ap.add_argument("--terminal", action="store_true")
    # The mac-order leg (cmux_next_pair_mac_order.py): only that leg after pairing: groups seeded on the Mac, its
    # sidebar beside the phone's list, a live sidebar.move, group folds. Turned on by the commit's
    # `Pair-E2E-Mac-Order: 1` trailer (below), since the step script and the controller's words are reviewed-only.
    ap.add_argument("--mac-order", action="store_true")
    # The start-on-send leg (cmux_next_pair_start_on_send.py): only that leg after pairing: the phone's first message
    # in an agent tab the Mac opened and nobody sent in starts its chat, and the agent replies. On with the commit's
    # `Pair-E2E-Start-On-Send: 1` trailer (below), as for mac-order.
    ap.add_argument("--start-on-send", action="store_true")
    # The move leg (cmux_next_pair_move.py): only that leg, no phone: a second tagged copy of the Mac app as a second
    # hub machine, and a chat moved mid-turn from A to B and back with agent.moveToMachine (cmux#78245). On with the
    # commit's `Pair-E2E-Move: 1` trailer (below), as for mac-order.
    ap.add_argument("--move", action="store_true")
    # The files leg (files_leg): previews, kept copies, a resumed upload. Like mac-order, the commit's
    # `Pair-E2E-Files: 1` trailer asks for it.
    ap.add_argument("--files", action="store_true")
    # The always-on pair (scripts/ios-live pairs): pair, write STATE (JSON: the Mac app's pid, socket, tag and
    # device id, the phone's bundle and udid), then hold both up until the Mac app exits or SIGTERM. No leg runs.
    # The Mac is not signed out at the end: its session is the pair host's own, which the phone shares.
    ap.add_argument("--hold", metavar="STATE", default="")
    a = ap.parse_args()
    drops = [int(x) for x in a.reconnect_drops.split(",") if x.strip()]
    proof_path = os.environ.get("CMUX_IOS_CLOUD_PROOF_FILE")
    proof = read_proof(proof_path, artifact_root=a.out) if proof_path else None
    cloud_ok = proof is None
    screens = os.path.join(a.out, "screens")
    os.makedirs(screens, exist_ok=True)

    def note(line):
        print(line, flush=True)
        with open(a.summary, "a") as f:
            f.write(line + "\n")

    # ---- the Mac app ------------------------------------------------------
    mac_bundle, tag, ls_env = step_tag(a.mac_app)
    acpmux_root, acpmux_why, acpmux_made = choose_acpmux_root(a.hold)
    os.environ[ACPMUX_ROOT_ENV] = acpmux_root  # every later app_acpmux_root() of this run names it
    # Read before anything is written, so nothing it decides leaves state behind.
    pairs = auto_pairs(a.bundle_id, tag)
    note(f"- pairing: {'the Mac' + chr(39) + 's dev auto-approve, phone ' + a.bundle_id + ' of its tag' if pairs else 'NO dev auto-approve for phone ' + a.bundle_id + ' on this ref (FAIL)'}")
    no_data_protection_keychain(a.mac_app)
    sock = ls_env.get("CMUX_SOCKET_PATH") or f"/tmp/cmux-debug-{tag}.sock"
    # The app's Application Support is the account's home (NSHomeDirectory), not a step's $HOME.
    support = os.path.join(pwd.getpwuid(os.getuid()).pw_dir, "Library/Application Support", mac_bundle)
    rig = os.path.join(a.work, "pair-rig")  # written only once cleanup is armed (below)
    rig_started = time.time()  # the start of collect_acpmux's unified-log window
    config = os.path.join(rig, "cmux-next.json")
    account = dev_credential()
    email = account["email"]
    probe = has_upload_probe()
    attach, attach_ok = has_attach_leg(), True
    # The upload leg's Mac folder: a Chat Folder (agents.chats.roots), which hostd shares
    # (CMUX_MOBILE_FILE_ROOTS), so an upload with it as `cwd` lands in its .cmux/attachments.
    upload_root = os.path.join(os.path.realpath(a.work), "pair-rig", "upload-root")
    creds = os.path.join(rig, "dev-auth.env")  # written once cleanup is armed (below)
    # Launched by its binary (its PID is this script's child), with the environment `open`
    # would give it (LSEnvironment) plus the rig's settings. An empty seed trusts no phone.
    env = {k: v for k, v in os.environ.items() if not k.startswith("CMUX")}
    env.update(ls_env)
    env.update(CMUX_NEXT_CONFIG_FILE=config, CMUX_AUTH_CREDENTIALS_FILE=creds, CMUX_NEXT_IPHONE_PAIRING_SEED="",
               CMUX_NEXT_MOBILE_MACHINE_ID=machine_id(mac_bundle), CMUX_NEXT_NO_ACTIVATE="1",
               # The name phones list this Mac by (DEBUG override): the dev account lists 100+ Macs
               # by name, and this one sorts first, so the Devices captures show its row on top
               # (step 423a0bae's showed only other Macs) and name no host.
               CMUX_NEXT_MOBILE_DEVICE_NAME=RIG_MAC_NAME,
               CMUX_NEXT_SOCKET_MODE="automation",
               CMUX_NEXT_ACPMUX_ROOT=app_acpmux_root())
    # The theme-file leg's folder: `themes/` beside the rig's cmux-next.json (ThemeFileSetting).
    themes_dir = os.path.join(rig, "themes")

    def rpc(method, params=None, timeout=30):
        try:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
                conn.settimeout(timeout)
                conn.connect(sock)
                conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
                buf = b""
                while not buf.endswith(b"\n"):
                    chunk = conn.recv(1 << 20)
                    if not chunk:
                        break
                    buf += chunk
            reply = json.loads(buf)
            if not reply.get("ok"):
                return {"error": reply.get("error")}
            return reply["result"] if isinstance(reply.get("result"), dict) else {"result": reply.get("result")}
        except (OSError, ValueError) as error:
            return {"error": str(error)}

    last = {}

    def status():
        """Settings' `iphone` card (review_mac.py status), opening a hidden Settings page while none
        answers, with `connectedPhones`: its phones paired and connected."""
        r = rpc("debug.page", {"page": PAGE, "action": "call", "op": "cmux.settings.host.lists"})
        if "no live page" in str(r.get("error", "")):
            rpc("debug.page", {"page": PAGE, "action": "open"})
            return {}
        value = r.get("value") if isinstance(r.get("value"), dict) else {}
        card = dict(value.get("iphone")) if isinstance(value.get("iphone"), dict) else {}
        if card:
            phones = [p for p in (card.get("phones") or []) if isinstance(p, dict)]
            card["connectedPhones"] = sum(1 for p in phones if p.get("paired") is True and p.get("connected") is True)
            card["host"] = {"pending": card.get("pending") or []}
            if card.get("phase") != last.get("phase"):
                print(f"Mac iPhone card: {card.get('phase')}", flush=True)
            last.clear()
            last.update(card)
        return card

    def mac_shot(name):
        """The Mac's Settings page as rendered (it shows no code or token since #48532)."""
        r = rpc("debug.page", {"page": PAGE, "action": "snapshot", "path": os.path.join(screens, f"{name}.png")})
        return f"screens/{name}.png" if r.get("path") else f"no snapshot ({r.get('error')})"

    simctl = ["xcrun", "simctl", "--set", a.sims]
    if "password" in account:
        phone_env = dict(os.environ, SIMCTL_CHILD_CMUX_MOBILE_STACK_EMAIL=email,
                         SIMCTL_CHILD_CMUX_MOBILE_STACK_PASSWORD=account["password"])
    else:
        # The step's session (handoff mode's launch): the DEBUG app adopts it while it holds no session.
        phone_env = dict(os.environ, SIMCTL_CHILD_CMUX_MOBILE_STACK_REFRESH_TOKEN=account["refresh_token"])

    def phone_launch():
        """cmux on iPhone on Settings > Devices, signed in to the dev account (DEBUG launch environment). Settings is
        in the shell: without SETUP_DONE setup's intro covers it, and a held pair's phone sat on the intro."""
        subprocess.run(simctl + ["terminate", a.udid, a.bundle_id], capture_output=True)
        subprocess.run(simctl + ["launch", a.udid, a.bundle_id, "-cmux-mobile-settings-page", "devices"] + SETUP_DONE,
                       env=phone_env, check=True, capture_output=True)

    def phone_shot(name):
        subprocess.run(simctl + ["io", a.udid, "screenshot", os.path.join(screens, f"{name}.png")], capture_output=True)
        return f"screens/{name}.png"

    def phone_settled(timeout=20.0):
        """Until the phone's screen holds still (3 screenshots in a row the same, 0.5 s apart): the Devices list
        loads from the service after live data starts. Best effort: past TIMEOUT it notes it and goes on."""
        probe = os.path.join(screens, ".settle-probe.png")
        deadline, last, same = time.monotonic() + timeout, None, 0
        try:
            while time.monotonic() < deadline:
                subprocess.run(simctl + ["io", a.udid, "screenshot", probe], capture_output=True)
                try:
                    digest = hashlib.sha256(open(probe, "rb").read()).hexdigest()
                except OSError:
                    digest = None
                same = same + 1 if digest is not None and digest == last else 0
                if same >= 2:
                    return True
                last = digest
                time.sleep(0.5)
            note(f"- phone: the screen never held still in {timeout:.0f} s; capturing it as it is")
            return False
        finally:
            try:
                os.remove(probe)
            except OSError:
                pass

    teardown = TagTeardown(a.mac_app)
    teardown.install()
    streams, app, paired, mac_id, uploaded, theme_ok = [], None, None, None, not probe, True
    # The discovery leg: the phone's Allow request reaches the running Mac in seconds, and a Mac
    # restart with a second identity key beside its Keychain key heals with no action on the phone.
    # CMUX_PAIR_E2E_DISCOVERY=0 leaves it out (a ref before it).
    discovery = os.environ.get("CMUX_PAIR_E2E_DISCOVERY") != "0"
    connect_runs = connect_timeline_runs()
    # The terminal bench (the commit's Pair-E2E-Terminal-Bench trailer): a measurement run, like connect_runs;
    # the legs that restart, freeze or flap the Mac are left out so nothing else moves while it measures.
    bench_profiles = [] if connect_runs else terminal_bench_profiles()
    bench_ok = not bench_profiles
    if bench_profiles:
        note(f"- terminal bench: profiles {', '.join(bench_profiles)}, {terminal_bench_runs()} run(s) each "
             f"(the commit's Pair-E2E-Terminal-Bench trailers); the other legs are skipped")
        discovery, drops, a.flaps = False, [], None
    if connect_runs:
        note(f"- connect timeline: {connect_runs} runs per profile and launch; foreground after "
             f"{connect_timeline_aways()} s away, {connect_timeline_away_runs(connect_runs)} runs each "
             f"(the commit's Connect-Timeline-Runs / -Away / -Away-Runs)")
    ask_ok = restart_ok = not discovery
    # The open-live leg (cmux-next-ios-sim.sh open-live): after pairing, one Claude chat on the Mac and
    # N launches of the phone straight into it, timed to its latest output on screen. 0 leaves it out.
    open_live_runs = 0 if bench_profiles else int(os.environ.get("CMUX_PAIR_E2E_OPEN_LIVE_RUNS") or 0)
    live_ok = not open_live_runs
    size_yield = (os.environ.get("CMUX_PAIR_E2E_SIZE_YIELD") == "1"
                  or commit_trailer("Pair-E2E-Size-Yield") == "1")
    size_yield_ok = not size_yield
    # The read-on-phone leg (`Pair-E2E-Read-On-Phone: 1` or CMUX_PAIR_E2E_READ_ON_PHONE=1; needs `--sign-in agent`):
    # a reply the Mac never showed, read on the phone, draws no "new since" line when the Mac comes back.
    read_on_phone = (os.environ.get("CMUX_PAIR_E2E_READ_ON_PHONE") == "1"
                     or commit_trailer("Pair-E2E-Read-On-Phone") == "1")
    read_on_phone_ok = not read_on_phone
    reconnect_ok = not drops
    flaps_ok = not a.flaps
    # The commit's Pair-E2E-Screens: 1 trailer turns the leg on (cmux-next-ios-sim.sh and the controller's
    # word allowlist are reviewed-only, so a trailer runs it with neither changed).
    a.screens = a.screens or commit_trailer("Pair-E2E-Screens") == "1"
    # The same for the mac-order leg: `Pair-E2E-Mac-Order: 1` on the commit under test.
    a.mac_order = a.mac_order or commit_trailer("Pair-E2E-Mac-Order") == "1"
    a.start_on_send = a.start_on_send or commit_trailer("Pair-E2E-Start-On-Send") == "1"
    a.move = a.move or commit_trailer("Pair-E2E-Move") == "1"
    move_ok, move_ends = None, []
    # A run of one leg after pairing: the theme, upload, attach, reconnect, flap and restart legs are the ordinary runs'.
    a.files = a.files or commit_trailer("Pair-E2E-Files") == "1"
    one_leg = a.web_pane or a.terminal or a.mac_order or a.start_on_send or a.files
    if a.hold:
        # Only pairing: the hold below is the run. Every leg reads as passed and is skipped.
        a.screens, probe, attach, discovery, drops, a.flaps, open_live_runs, connect_runs = (
            False, False, False, False, [], None, 0, 0)
        ask_ok = restart_ok = uploaded = live_ok = reconnect_ok = flaps_ok = True
        signal.signal(signal.SIGTERM, lambda *_: (_ for _ in ()).throw(SystemExit(0)))
    screens_ok = not a.screens
    keychain = RigKeychain(a.mac_app, mac_bundle, tag)
    try:
        note(f"- Keychain: {keychain.start()}")
        os.makedirs(rig, mode=0o700, exist_ok=True)
        # The Mac's look comes from a theme file the theme-file leg saves over (theme A at launch).
        settings = {"mobile": {"allowIPhoneConnections": True}, "appearance": {"themeFile": THEME_FILE_NAME}}
        os.makedirs(themes_dir, mode=0o700, exist_ok=True)
        write_theme_file(themes_dir, theme_file_text(THEME_FILE_LOOKS[0]))
        if probe:
            os.makedirs(upload_root, mode=0o700)
            settings["agents"] = {"chats": {"roots": [upload_root]}}
        with open(config, "w") as f:
            json.dump(settings, f)
        # Every run: the app's agent service refuses a state folder with a writable extended ACL, and an owned
        # worker's step HOME passes one down to each new folder (an owned Mac, step aead92fb).
        note(f"- agent service folder ({acpmux_why}): "
             f"{acpmux_root + ' (kept as it is: a hold)' if a.hold else private_acpmux_root()}")
        if read_on_phone:
            install_test_agent_harness()
        # With a session, the explicit file names no account: the app signs in from no file (not even the
        # account home's ambient ones) and restores the session put in its token store below.
        with os.fdopen(os.open(creds, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
            if "password" in account:
                f.write(f"CMUX_UITEST_STACK_EMAIL={email}\nCMUX_UITEST_STACK_PASSWORD={account['password']}\n")
        if os.path.exists(sock):
            os.unlink(sock)  # this run's own tag
        plist = plistlib.load(open(os.path.join(a.mac_app, "Contents/Info.plist"), "rb"))
        exe = os.path.join(a.mac_app, "Contents/MacOS", plist["CFBundleExecutable"])
        quiet_phone(simctl, a.udid, a.bundle_id)
        if "refresh_token" in account:
            store = mac_token_store(a.mac_app, mac_bundle, exe, env, account["project"],
                                    pwd.getpwuid(os.getuid()).pw_dir)
            write_mac_session(store, account["refresh_token"])
            note("- account: the step's agent session (cmux-ci run --sign-in agent), on the Mac and the phone")
        app_out = Stream([exe], os.path.join(a.out, "mac-app.log"), env=env)
        app = app_out.proc
        streams.append(app_out)
        t0 = time.monotonic()
        if not wait_for(lambda: app.poll() is None and "error" not in rpc("debug.focus", timeout=5), 180):
            try:  # evidence only: a failure here never replaces the error below
                why = no_answer_evidence(app, ls_env, tag, sock, a.out)
            except Exception as error:  # noqa: BLE001
                why = f"no evidence ({type(error).__name__}: {redact(str(error))[:200]})"
            try:
                note(f"- Mac app: no answer on its control socket in 180 s; {why}")
            except OSError:
                pass
            raise SystemExit("the Mac app never answered on its control socket")
        teardown.remember()
        note(f"- Mac app {mac_bundle}: pid {app.pid}, control socket in {time.monotonic() - t0:.0f} s")
        if "refresh_token" in account:
            # Evidence only (the pairing page's own wait judges the run): a Keychain write would empty the file.
            refreshed = wait_for(lambda: mac_session_refreshed(store), 30, every=2)
            note(f"- Mac session: {'an access token from the step session in its token store file' if refreshed else 'no access token in its token store file in 30 s'}")
        if a.move:
            # Only the move leg: two Macs on the hub, no phone. B's daemons and tag files go with the rig's (below).
            def on_b(b_app, b_bundle, b_tag, b_ls_env):
                b_teardown = TagTeardown(b_app)
                move_ends.append((b_app, b_bundle, b_tag, b_ls_env, b_teardown))
                return b_teardown

            def launch_b(argv, path, b_env):
                stream = Stream(argv, path, env=b_env)
                streams.append(stream)
                return stream.proc

            if account:  # the step's agent session, or the CI auth profile's email and password (a VM run)
                move_ok = move_leg(mac_app=a.mac_app, tag=tag, mac_bundle=mac_bundle, sock=sock, rpc=rpc, exe_env=env,
                                   account=account, token_store=mac_token_store, write_session=write_mac_session,
                                   step_root=env["CMUX_NEXT_ACPMUX_ROOT"],
                                   fake_agent=os.path.join(ROOT, "cmux-tui/crates/acpmux/tests/fake_agent.py"),
                                   launch=launch_b, on_b=on_b, home=pwd.getpwuid(os.getuid()).pw_dir, work=a.work,
                                   out=a.out, screens=screens, note=note)
            raise MoveLegDone()
        pairing_logs = f'processID == {app.pid} AND subsystem == "com.cmuxterm.app.next" AND category BEGINSWITH "app.iphone"'
        streams.append(mac_log := Stream(["/usr/bin/log", "stream", "--level", "info", "--style", "compact",
                                          "--predicate", pairing_logs], os.path.join(a.out, "mac-pairing.log")))
        # Signed in, hostd online, iPhone connections on: the card has the Mac's device id, the id the
        # phone is told to focus (review.sh's mac-id). A card still without one at 60 s is sampled once.
        deadline = time.monotonic() + 300
        mac_id = wait_for(lambda: status().get("device_id"), 60, every=2)
        if not mac_id:
            try:  # evidence only: a failure here never replaces the run's own verdict
                why = preparing_evidence(app, a.out, deadline)
            except Exception as error:  # noqa: BLE001
                why = f"no evidence ({type(error).__name__}: {redact(str(error))[:200]})"
            try:
                note(f"- Mac iPhone card: still {last.get('phase') or 'without a status'} at "
                     f"{time.monotonic() - t0:.0f} s; {why}")
            except OSError:
                pass
            left = deadline - time.monotonic()
            mac_id = wait_for(lambda: status().get("device_id"), left, every=2) if left > 0 else None
        note(f"- Mac iPhone card: phase {last.get('phase')}, "
             f"{'device id ' + mac_id[:8] if mac_id else 'NO device id (FAIL)'} in {time.monotonic() - t0:.0f} s; "
             f"{mac_shot('mac-settings')}")
        if mac_id:
            phone_env["SIMCTL_CHILD_CMUX_MOBILE_FOCUS_MAC"] = mac_id
            # A new tag's Mac opens with no workspace, so the phone's live-terminal and live-attach
            # demos found "no terminal" (run 45538405955): one terminal workspace for them to open.
            sessions = (rpc("snapshot.get").get("topology") or {}).get("sessions") or []
            home_session = next((s.get("session_name") for s in sessions
                                 if isinstance(s, dict) and s.get("home") is True), None)
            note(f"- Mac terminal workspace: "
                 f"{mac_workspace(a.mac_app, sock, pwd.getpwuid(os.getuid()).pw_dir, home_session, rpc)}"
                 f" (home session {home_session or 'not reported'})")

        # ---- the phone ------------------------------------------------------
        # A new install, setup marked done (the account's preferences are the live keys until the
        # first sign-in records them), the camera refused: the scanner shows its camera-off state.
        subprocess.run(simctl + ["terminate", a.udid, a.bundle_id], capture_output=True)
        subprocess.run(simctl + ["uninstall", a.udid, a.bundle_id], check=True, capture_output=True)
        subprocess.run(simctl + ["install", a.udid, a.ios_app], check=True, capture_output=True)
        try:
            data = app_data_container(simctl, a.udid, a.bundle_id)
        except SystemExit as stop:
            note(f"- phone install: FAIL ({stop})")
            raise
        prefs = os.path.join(data, "Library/Preferences", f"{a.bundle_id}.plist")
        os.makedirs(os.path.dirname(prefs), exist_ok=True)
        with open(prefs, "wb") as f:
            plistlib.dump({"cmuxMobile.setupComplete": True}, f)
        subprocess.run(simctl + ["privacy", a.udid, "revoke", "camera", a.bundle_id], capture_output=True)
        streams.append(phone_log := Stream(
            simctl + ["spawn", a.udid, "log", "stream", "--level", "info", "--style", "compact",
                      "--predicate", 'subsystem == "dev.cmux.mobile"'], os.path.join(a.out, "phone-pairing.log")))
        asked_from = time.monotonic()
        opened_at = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(time.time() - 1))
        phone_launch()
        live = phone_log.wait(re.compile(r"live data on"), 90)
        if discovery:
            ask_ok = discovery_ask(mac_log, phone_log, asked_from, status, rpc, note)
        phone_settled()  # the Devices list loads from the service after live data starts
        note(f"- phone: {'signed in, live data' if live else 'NO live data in 90 s'}; Settings > Devices "
             f"{phone_shot('phone-devices')}")

        if pairs and mac_id:
            # The first launch named the Mac to focus: its dial asks, and the dev auto-approve answers.
            paired = mac_log.wait_at(PAIRED, 180, since=asked_from)
            paired = paired[1] if paired else None
            took = time.monotonic() - asked_from
            if not paired:  # the stream may have missed it: the store keeps info lines a while
                paired = PAIRED.search(subprocess.run(["/usr/bin/log", "show", "--info", "--start", opened_at, "--style",
                                                       "compact", "--predicate", pairing_logs],
                                                      capture_output=True, text=True).stdout)
            connected = wait_for(lambda: status().get("connectedPhones", 0) >= 1, 60, every=2)
            note(f"- pairing: {'PAIRED, phone ' + paired.group(1) if paired else 'NOT paired'} "
                 f"({took:.0f} s after the phone's launch, by the dev auto-approve: no Allow prompt, no seed); Mac lists "
                 f"{last.get('connectedPhones', 0)} connected phone(s){'' if connected else ' (none in 60 s)'}; "
                 f"phone {phone_shot('phone-paired')}; Mac {mac_shot('mac-pairing-paired')}")
            if not paired:
                note(f"- pairing, why: {phone_dial_evidence(os.path.join(a.out, 'phone-pairing.log'), mac_id)}")
            phone_launch()
            phone_log.wait(re.compile(r"live data on"), 60)
            phone_settled()  # the Devices list loads from the service after live data starts
            note(f"- phone Settings > Devices after pairing: {phone_shot('phone-devices-paired')}")
            if paired and a.hold:
                hold_pair(a, app, sock, tag, mac_bundle, mac_id, paired.group(1), note)
            elif paired and a.terminal:
                # Only the terminal leg: the theme, upload, attach and restart legs are the ordinary runs'.
                uploaded, attach_ok, restart_ok = True, True, True
                try:
                    theme_ok = terminal_leg(simctl, a.udid, a.bundle_id, phone_env, phone_log, phone_shot, a.out, note)
                except Exception as error:  # noqa: BLE001  the leg fails with its reason in the summary
                    theme_ok = False
                    note(f"- terminal: FAIL ({type(error).__name__}: {redact(str(error))[:300]})")
            elif paired and a.web_pane:
                # Only the web pane leg: the theme, upload, attach and restart legs are the ordinary runs'.
                uploaded, attach_ok, restart_ok = True, True, True
                theme_ok = web_pane_leg(simctl, a.udid, a.bundle_id, a.ios_app, phone_env, phone_log, phone_shot, note)
            elif paired and a.start_on_send:
                uploaded, attach_ok, restart_ok = True, True, True
                try:
                    theme_ok = start_on_send_leg(
                        simctl=simctl, udid=a.udid, bundle_id=a.bundle_id, phone_env=phone_env, phone_log=phone_log,
                        rpc=rpc, out=a.out, screens=screens, phone_shot=phone_shot, redact=redact, note=note,
                        mac_shot=lambda path: (mac_window_shot(a.mac_app, sock, pwd.getpwuid(os.getuid()).pw_dir, path),
                                               "screens/" + os.path.basename(path))[1])
                except Exception as error:  # noqa: BLE001  the leg fails; the run still tears down
                    theme_ok = False
                    note(f"- start-on-send: FAIL ({type(error).__name__}: {redact(str(error))[:300]})")
            elif paired and a.files:
                # Only the files leg: the theme, upload, attach and restart legs are the ordinary runs'.
                uploaded, attach_ok, restart_ok = True, True, True
                try:
                    theme_ok = files_leg(simctl, a.udid, a.bundle_id, phone_env, upload_root, RIG_MAC_NAME, a.out,
                                         phone_shot, note)
                except Exception as error:  # noqa: BLE001  the leg fails with its reason in the summary
                    theme_ok = False
                    note(f"- files: FAIL ({type(error).__name__}: {redact(str(error))[:300]})")
            elif paired and a.mac_order:
                # Only the mac-order leg: the theme, upload, attach and restart legs are the ordinary runs'.
                uploaded, attach_ok, restart_ok = True, True, True
                theme_ok = mac_order_leg(simctl=simctl, udid=a.udid, bundle_id=a.bundle_id, phone_env=phone_env,
                                         phone_log=phone_log, rpc=rpc, tag=tag, mac_app=a.mac_app, sock=sock,
                                         home=pwd.getpwuid(os.getuid()).pw_dir, screens=screens, out=a.out,
                                         work=a.work, note=note)
            elif paired and bench_profiles:
                theme_ok, uploaded, ask_ok, restart_ok = True, True, True, True
                try:
                    bench_ok = terminal_bench_leg(simctl, a.udid, a.bundle_id, phone_env, phone_log, phone_shot,
                                                  a.out, bench_profiles, note)
                except Exception as error:  # noqa: BLE001
                    bench_ok = False
                    note(f"- terminal bench: FAIL ({type(error).__name__}: {redact(str(error))[:300]})")
            elif paired and connect_runs:
                # A measurement run (the commit's Connect-Timeline-Runs trailer): only the connect
                # leg; the theme, upload and restart legs are left to the ordinary pair-e2e runs.
                theme_ok, uploaded, ask_ok, restart_ok = True, True, True, True
                theme_ok = connect_timeline_leg(simctl, a.udid, a.bundle_id, phone_env, phone_log, connect_runs,
                                                a.out, note)
            elif paired:
                try:
                    theme_ok = theme_file_leg(simctl, a.udid, a.bundle_id, phone_env, phone_log, mac_log, phone_shot,
                                              rpc, screens, themes_dir, support, a.out, note)
                except Exception as error:  # noqa: BLE001  the leg fails; the legs after it still run
                    theme_ok = False
                    note(f"- theme-file repaint: FAIL ({type(error).__name__}: {redact(str(error))[:300]})")
            if paired and a.screens:
                screens_ok = screens_leg(simctl, a.udid, a.bundle_id, phone_env, phone_log, phone_shot, note)
            if paired and probe and not connect_runs and not bench_profiles and not one_leg:
                # The phone lists this Mac by the rig's device name (CMUX_NEXT_MOBILE_DEVICE_NAME), not the
                # page's MacName: the probe waits for a link to that name (since 2026-10-29 it never matched).
                uploaded, line = upload_leg(simctl, a.udid, a.bundle_id, phone_env, upload_root, RIG_MAC_NAME,
                                            size=a.upload_bytes, random_bytes=a.upload_random, wait=a.upload_wait,
                                            relay_only=a.upload_relay_only, block_udp=a.upload_block_udp)
                note(f"- upload: {line}")
            # Connect-timeline runs measure only connection recovery. Keep the expensive 8 GiB
            # attachment leg out of those runs; ordinary pair-e2e runs still exercise it.
            attach_ok = attach_ok if one_leg else run_attachment_leg(
                paired,
                attach,
                connect_runs or bench_profiles,
                lambda: attach_leg(simctl, a.udid, a.bundle_id, phone_env, phone_log, phone_shot, a.work, note),
            )
            if drops and paired and not connect_runs and not one_leg:
                try:
                    reconnect_ok = reconnect_after_drop(app, drops, simctl, a.udid, a.out, status, phone_log,
                                                        phone_shot, note)
                except Exception as error:  # noqa: BLE001  the leg fails; the restart leg still runs
                    reconnect_ok = False
                    note(f"- reconnect after drop: FAIL ({type(error).__name__}: {redact(str(error))[:300]})")
            if a.flaps and paired and not connect_runs and not one_leg:
                def phone_link_launch(path):
                    """The phone again, its link library logging handshakes to PATH (CMUX_MOBILE_LOG, stderr)."""
                    subprocess.run(simctl + ["terminate", a.udid, a.bundle_id], capture_output=True)
                    subprocess.run(simctl + ["launch", f"--stderr={path}", a.udid, a.bundle_id,
                                             "-cmux-mobile-settings-page", "devices"] + SETUP_DONE,
                                   env=dict(phone_env, SIMCTL_CHILD_CMUX_MOBILE_LOG=FLAP_LINK_LOG),
                                   check=True, capture_output=True)
                try:
                    flaps_ok = flap_leg(app, a.flaps, simctl, a.udid, a.bundle_id, a.out, status, phone_log,
                                        phone_shot, note, phone_link_launch)
                except Exception as error:  # noqa: BLE001  the leg fails; the restart leg still runs
                    flaps_ok = False
                    note(f"- flaps: FAIL ({type(error).__name__}: {redact(str(error))[:300]})")
            if size_yield and paired:
                try:
                    size_yield_ok = size_yield_leg(simctl, a.udid, a.bundle_id, phone_env, rpc, a.out,
                                                   phone_shot, note)
                except Exception as error:  # noqa: BLE001  the leg fails; the legs after it still run
                    size_yield_ok = False
                    note(f"- size-yield: FAIL ({type(error).__name__}: {redact(str(error))[:300]})")
            if read_on_phone and paired:
                try:
                    read_on_phone_ok = read_on_phone_leg(simctl, a.udid, a.bundle_id, phone_env, phone_log, rpc,
                                                         a.out, phone_shot, note, mac_app=a.mac_app,
                                                         project=os.path.join(rig, "read-on-phone"))
                except Exception as error:  # noqa: BLE001  the leg fails; the legs after it still run
                    read_on_phone_ok = False
                    note(f"- read-on-phone: FAIL ({type(error).__name__}: {redact(str(error))[:300]})")
            if open_live_runs and paired:
                try:
                    live_ok = open_live_leg(simctl, a.udid, a.bundle_id, phone_env, phone_log, rpc, a.out,
                                            open_live_runs, note)
                except Exception as error:  # noqa: BLE001  the leg fails; the legs after it still run
                    live_ok = False
                    note(f"- open-live: FAIL ({type(error).__name__}: {redact(str(error))[:300]})")
            if discovery and paired and not connect_runs and not one_leg:  # last: it quits and restarts the Mac
                app, restart_ok = discovery_restart(app, exe, env, a.out, support, status, phone_log, streams,
                                                    phone_shot, note)
        if not a.hold:
            note(f"- scanner sheet: {scanner(a.udid, phone_shot)}")
        if proof is not None:
            if not paired:
                raise SystemExit("Cloud UI proof requires the real pairing to succeed")
            run_cloud_leg(proof, root=ROOT, mac_env=env, email=email, rpc=rpc, phone_log=phone_log,
                          simctl=simctl, udid=a.udid, bundle=a.bundle_id, phone_env=phone_env,
                          rig_name=RIG_MAC_NAME, work=a.work, out=a.out,
                          shot=phone_shot, note=note)
            cloud_ok = True
    except MoveLegDone:
        pass
    finally:
        for b_app, b_bundle, b_tag, b_ls_env, b_teardown in move_ends:
            try:
                b_teardown.end()
                _forget_tag_files(b_app, b_bundle, b_tag, b_ls_env)
                shutil.rmtree(os.path.dirname(b_app), ignore_errors=True)
            except Exception as error:  # noqa: BLE001  A's teardown below still runs
                print(f"move: B's teardown: {type(error).__name__}: {error}", flush=True)
        if app and app.poll() is None and (a.hold or signin_is_shared()):
            # A held pair keeps its session: the next hold signs in with it again. So does a run on an
            # ios-live slot: its session is the host's one agent session, which every slot's phone and the
            # host's pairs use, and signing out revokes it for all of them (2026-12-04: a terminal bench
            # run's teardown left cmux11s with REFRESH_TOKEN_NOT_FOUND).
            app.terminate()
            try:
                app.wait(15)
            except subprocess.TimeoutExpired:
                app.kill()
        if app and app.poll() is None:
            # The app signs itself out first, so it deletes its own tokens wherever its store keeps them
            # (the data-protection Keychain, which `security` can't reach, or its file fallback).
            rpc("debug.cloud.end_session", timeout=30)
            rpc("action.run", {"action": "quitEndSessions"})
            try:
                app.wait(30)
            except subprocess.TimeoutExpired:
                app.terminate()  # the exact PID this script started
                try:
                    app.wait(15)
                except subprocess.TimeoutExpired:
                    app.kill()
        try:
            for s in streams:
                s.stop()
            collect(support, a.out, note)
            if read_on_phone:
                collect_acpmux(a.out, tag, rig_started, note, bundle=mac_bundle)
            teardown.end()
            shutil.rmtree(rig, ignore_errors=True)  # the settings and credential files
            if acpmux_made:
                shutil.rmtree(acpmux_root, ignore_errors=True)  # choose_acpmux_root's folder of this run
            if read_on_phone:
                remove_test_agent_harness()
        finally:  # the account's keychains are put back even when a step above fails
            # cmux-next-ios-sim.sh's EXIT runs it again for a rig cut short. With the keychain and tag read at the
            # start: a pair rebuild replaces the app bundle under a running hold, the Info.plist read again here was
            # missing, and the keychain was never put back (a pair-host mini's pair 1, 2026-12-06 18:13Z: FileNotFoundError in
            # step_tag; every hold after it refused).
            forget_tag(a.mac_app, keychain, (mac_bundle, tag, ls_env))
        if proof is not None:
            # The public archive is an allowlist in Cloud mode. Raw screenshots,
            # pairing/app logs and failure captures remain unavailable to upload.
            allowlist_public_cloud_artifact(a.out)
    if a.move:
        return 0 if move_ok else 1
    if discovery:
        note(f"- discovery: Allow request {'PASS' if ask_ok else 'FAIL'}, restart with a split identity "
             f"{'PASS' if restart_ok else 'FAIL'}")
    if size_yield:
        note(f"- size-yield: {'PASS' if size_yield_ok else 'FAIL'}")
    if read_on_phone:
        note(f"- read-on-phone: {'PASS' if read_on_phone_ok else 'FAIL'}")
        # Like open-live, it judges pairing and its own leg; the other legs are reported, not required.
        if not open_live_runs:
            return 0 if paired and read_on_phone_ok else 1
    if open_live_runs:
        # open-live judges pairing and its own leg (and read-on-phone's when it ran); the other legs are
        # reported, not required.
        return 0 if paired and live_ok and read_on_phone_ok else 1
    return 0 if paired and uploaded and attach_ok and theme_ok and cloud_ok and ask_ok and restart_ok and reconnect_ok and screens_ok and flaps_ok and size_yield_ok and bench_ok else 1


# The connect-timeline leg (RFD 0049's connect rows): the paired phone's own ConnectTimeline marks
# (`timing <attempt> <step> +<ms> (...)`, CmuxMobileModel/ConnectTimeline.swift), per launch and per
# foreground after CONNECT_AWAY seconds in the background, on the direct path ("lan": phone and Mac on
# this one Mac) and forced onto TURN ("relay": -cmuxMobile.dev.relayOnly YES, the Developer toggle).
# A measurement run asks for it with a trailer on the commit under test, since the fleet passes
# pair-e2e no arguments and no environment:  Connect-Timeline-Runs: 20  (1-30).
CONNECT_STEPS = ("dial_start", "link_connected", "first_daemon_response", "workspaces_live")
# Fresh after a foreground: the tree arrived again, or the kept link answered (its list is current).
CONNECT_FRESH = ("workspaces_live", "link_alive", "link_standby_promoted", "link_adopted")
CONNECT_AWAY = 60  # the default away time; `Connect-Timeline-Away: 60,300,600` (seconds, 1-1800) asks for more
CONNECT_BOUND = 30  # seconds one attempt may take before it counts as a miss
TIMING = re.compile(r"timing (\w+) (\w+) \+(\d+)ms(?: \(\d+ms\))? ?(.*)$")


def commit_trailer(key):
    """A trailer of the commit under test ('' when it has none)."""
    try:
        return subprocess.run(["git", "-C", ROOT, "log", "-1", f"--format=%(trailers:key={key},valueonly)"],
                              capture_output=True, text=True, timeout=30).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return ""


def connect_timeline_runs():
    """The commit's Connect-Timeline-Runs trailer (1-30), else 0: the leg is off."""
    got = commit_trailer("Connect-Timeline-Runs")
    return int(got) if got.isdigit() and 1 <= int(got) <= 30 else 0


def connect_timeline_profiles():
    """The commit's Connect-Timeline-Profiles trailer (lan, relay or both, comma-separated; default both),
    so two fleet steps can take one profile each at once."""
    got = [p.strip() for p in commit_trailer("Connect-Timeline-Profiles").split(",") if p.strip()]
    return [p for p in got if p in ("lan", "relay")] or ["lan", "relay"]


def connect_timeline_aways():
    """The commit's Connect-Timeline-Away trailer: away times in seconds (comma-separated, 1-1800; default 60)."""
    got = [p.strip() for p in commit_trailer("Connect-Timeline-Away").split(",") if p.strip()]
    return [int(p) for p in got if p.isdigit() and 1 <= int(p) <= 1800] or [CONNECT_AWAY]


def connect_timeline_away_runs(runs):
    """The commit's Connect-Timeline-Away-Runs trailer (1-30): foreground runs per away time, else `runs`.
    A 600 s away costs 10 minutes a run, so a long one is usually asked for with fewer runs."""
    got = commit_trailer("Connect-Timeline-Away-Runs")
    return int(got) if got.isdigit() and 1 <= int(got) <= 30 else runs


def connect_attempt(phone_log, attempt, since, wanted):
    """{step: ms since the attempt began} for one attempt, until one of `wanted` (or the bound)."""
    marks, details = {}, {}
    deadline = time.monotonic() + CONNECT_BOUND
    with phone_log.cond:
        while True:
            for at, line in zip(phone_log.times, phone_log.lines):
                if at < since:
                    continue
                m = TIMING.search(line.rstrip())
                if m and m.group(1) == attempt and m.group(2) not in marks:
                    marks[m.group(2)] = int(m.group(3))
                    details[m.group(2)] = m.group(4).strip()
            done = [w for w in wanted if w in marks]
            left = deadline - time.monotonic()
            if done or left <= 0:
                return marks, details, (done[0] if done else None)
            phone_log.cond.wait(left)


def connect_timeline_leg(simctl, udid, bundle_id, phone_env, phone_log, runs, out, note):
    """Launch and foreground-after-away connect times, per profile; True when every run ended."""
    rows, ok = [], True
    aways, away_runs = connect_timeline_aways(), connect_timeline_away_runs(runs)
    path = os.path.join(out, "connect-timeline.jsonl")
    profiles = [(p, a) for p, a in (("lan", []), ("relay", ["-" + "cmuxMobile.dev.relayOnly", "YES"]))
                if p in connect_timeline_profiles()]
    for profile, args in profiles:
        launch = simctl + ["launch", udid, bundle_id] + SETUP_DONE + args
        # Launch: a new process each run; the marks count from the process start.
        for run in range(1, runs + 1):
            subprocess.run(simctl + ["terminate", udid, bundle_id], capture_output=True)
            time.sleep(1)
            since = time.monotonic()
            subprocess.run(launch, env=phone_env, capture_output=True)
            marks, details, end = connect_attempt(phone_log, "launch", since, ("workspaces_live",))
            rows.append({"profile": profile, "phase": "launch", "run": run, "end": end, "marks": marks,
                         "transport": details.get("dial_start", ""), "rtt": details.get("link_alive", "")})
        # Foreground after each away time: one process per away time, sent to the background by Settings and back.
        for away in aways:
            subprocess.run(simctl + ["terminate", udid, bundle_id], capture_output=True)
            since = time.monotonic()
            subprocess.run(launch, env=phone_env, capture_output=True)
            connect_attempt(phone_log, "launch", since, ("workspaces_live",))
            for run in range(1, away_runs + 1):
                subprocess.run(simctl + ["launch", udid, "com.apple.Preferences"], capture_output=True)
                time.sleep(away)
                since = time.monotonic()
                subprocess.run(simctl + ["launch", udid, bundle_id] + SETUP_DONE, env=phone_env, capture_output=True)
                marks, details, end = connect_attempt(phone_log, "foreground", since, CONNECT_FRESH)
                rows.append({"profile": profile, "phase": "foreground", "away": away, "run": run, "end": end,
                             "marks": marks, "transport": details.get("dial_start", ""),
                             "rtt": details.get("link_alive", "")})
        subprocess.run(simctl + ["terminate", udid, bundle_id], capture_output=True)
    with open(path, "w") as f:
        for row in rows:
            f.write(json.dumps(row) + "\n")
            print("CONNECTTIMELINE " + json.dumps(row), flush=True)
    note("")
    note("### Connect timeline (ms, p50 / p95, n = runs that reached the end mark)")
    note("")
    note("| profile | phase | interval | p50 | p95 | n |")
    note("| --- | --- | --- | --- | --- | --- |")
    for profile, _ in profiles:
        for phase, away in [("launch", None)] + [("foreground", w) for w in aways]:
            got = [r for r in rows if r["profile"] == profile and r["phase"] == phase and r.get("away") == away]
            label = phase if away is None else f"foreground after {away} s"
            done = [r for r in got if r["end"]]
            if len(done) < len(got):
                ok = False
            intervals = []
            if phase == "launch":
                prev = None
                for step in CONNECT_STEPS:
                    intervals.append((f"{prev or 'process start'} -> {step}",
                                      [r["marks"][step] - (r["marks"][prev] if prev else 0) for r in done
                                       if step in r["marks"] and (prev is None or prev in r["marks"])]))
                    prev = step
            else:
                for step in CONNECT_STEPS:
                    intervals.append((f"foreground -> {step}", [r["marks"][step] for r in done if step in r["marks"]]))
                intervals.append(("foreground -> fresh (first of " + ", ".join(CONNECT_FRESH) + ")",
                                  [r["marks"][r["end"]] for r in done]))
            if phase == "launch":
                intervals.append(("total: process start -> workspaces_live", [r["marks"]["workspaces_live"] for r in done]))
            for name, values in intervals:
                if values:
                    note(f"| {profile} | {label} | {name} | {percentile(values, 0.5):.0f} | {percentile(values, 0.95):.0f} | {len(values)} |")
                else:
                    note(f"| {profile} | {label} | {name} | - | - | 0 |")
            ends = {}
            for r in got:
                ends[r["end"] or "miss"] = ends.get(r["end"] or "miss", 0) + 1
            transports = sorted({r["transport"] for r in got if r["transport"]})
            note(f"| {profile} | {label} | end marks {ends}; transports {transports or ['none dialed']} | | | {len(got)} |")
    note("")
    return ok


# The terminal bench leg: the paired phone's DEBUG demo `terminal-bench`
# (TerminalLatencyBench.swift, -CmuxMobileLatencyTrace) types into the Mac's first terminal and records every
# hop's uptime (TerminalLatencyTrace.swift); this leg pulls Documents/termbench/result.json per profile and
# pairs keys with echoes. A measurement run asks for it with trailers on the commit under test:
#   Pair-E2E-Terminal-Bench: direct,turn,https      (profiles below, each optionally PROFILE/VARIANT, e.g.
#                                                    direct/nohold; the other legs are skipped)
#   Pair-E2E-Terminal-Bench-Runs: 3                 (runs per profile, 1-10; default 1)
#   Pair-E2E-Terminal-Bench-Video: 1                (record the phone during each profile's first run only, so
#                                                    the later runs' numbers carry no encoder load)
TERMBENCH_PROFILES = {
    "direct": [],
    "turn": ["-" + "cmuxMobile.dev.relayOnly", "YES"],
    "turn-tls": ["-" + "cmuxMobile.dev.blockUDP", "YES"],
    "https": ["-" + "cmuxMobile.dev.forceRelay", "YES"],
}
# Variants: launch arguments the app already reads, for an A/B of one switch in one build.
TERMBENCH_VARIANTS = {
    "nohold": ["-CmuxMobileNoBurstHold"],  # TerminalViewController's pacer: no 3-8 ms burst hold before a feed
}
TERMBENCH_END = re.compile(r"demo step: terminal-bench (done|no |needs)(.*)")
TERMBENCH_STAGES = ("drain", "written", "rx", "parsed", "main", "fed", "gparsed", "present")
TERMBENCH_BOUND = 900  # seconds one run may take


def terminal_bench_profiles():
    """The commit's Pair-E2E-Terminal-Bench trailer: the profiles to run, in order ([]: the leg is off)."""
    got = [p.strip() for p in commit_trailer("Pair-E2E-Terminal-Bench").split(",") if p.strip()]
    return [p for p in got if p.partition("/")[0] in TERMBENCH_PROFILES
            and (not p.partition("/")[2] or p.partition("/")[2] in TERMBENCH_VARIANTS)]


def terminal_bench_args(profile):
    """The launch arguments of PROFILE or PROFILE/VARIANT."""
    name, _, variant = profile.partition("/")
    return TERMBENCH_PROFILES[name] + TERMBENCH_VARIANTS.get(variant, [])


def terminal_bench_runs():
    got = commit_trailer("Pair-E2E-Terminal-Bench-Runs")
    return int(got) if got.isdigit() and 1 <= int(got) <= 10 else 1


def _pct(values, fraction):
    return round(percentile(values, fraction), 2) if values else None


def _stats(values):
    """n, p50, p95, max of VALUES (ms), rounded."""
    values = [v for v in values if v is not None]
    return {"n": len(values), "p50": _pct(values, 0.5), "p95": _pct(values, 0.95),
            "max": round(max(values), 2) if values else None}


def _probe_times(events, stage, since, until):
    """The uptime of each probe byte at STAGE within [since, until], one entry per byte, in order."""
    out = []
    for name, at, _bytes, probes, _marks in events:
        if name == stage and since <= at <= until and probes:
            out.extend([at] * probes)
    return out


def _times(events, stage, since=float("-inf"), until=float("inf")):
    return [at for name, at, *_ in events if name == stage and since <= at <= until]


def _first_at_or_after(times, at):
    for t in times:
        if t >= at:
            return t
    return None


def _last_at_or_before(times, at):
    best = None
    for t in times:
        if t > at:
            break
        best = t
    return best


def terminal_bench_keys(events, phase):
    """Per key of an echo phase: {stage: ms since the key}. The k-th key's echo is the k-th probe byte at each
    stage that carries bytes (drain, written, parsed, main, fed); rx is the last chunk received at or before
    the echo was parsed, gparsed the first parse Ghostty finished after it was fed, present the first frame
    presented after that. A key without an echo at some stage (a replay mixed in, a lost key) stops there."""
    start, end, keys = phase["start"], phase["end"] + 5, phase["keys"]
    probe = {s: _probe_times(events, s, start, end) for s in ("drain", "written", "parsed", "main", "fed")}
    rx, gparsed, present = _times(events, "rx", start, end), _times(events, "gparsed", start, end), _times(events, "present", start, end)
    rows = []
    for k, key in enumerate(keys):
        row = {}
        for stage in ("drain", "written", "parsed", "main", "fed"):
            if k < len(probe[stage]) and probe[stage][k] >= key:
                row[stage] = probe[stage][k]
        if "parsed" in row:
            got = _last_at_or_before(rx, row["parsed"])
            if got is not None and got >= row.get("written", key):
                row["rx"] = got
        if "fed" in row:
            got = _first_at_or_after(gparsed, row["fed"])
            if got is not None:
                row["gparsed"] = got
                shown = _first_at_or_after(present, got)
                if shown is not None:
                    row["present"] = shown
        rows.append({stage: round((at - key) * 1000, 3) for stage, at in row.items()})
    return rows


def terminal_bench_hops(rows, pings):
    """Each hop's ms (the previous stage to this one) and the total, over the keys that reached `present`."""
    done = [r for r in rows if "present" in r]
    hops, prev = {}, None
    for stage in TERMBENCH_STAGES:
        label = f"{prev or 'key'} -> {stage}"
        hops[label] = _stats([r[stage] - (r[prev] if prev else 0) for r in done if stage in r and (prev is None or prev in r)])
        prev = stage
    hops["total key -> present"] = _stats([r["present"] for r in done])
    rtt = statistics.median(pings) if pings else None
    wire = [r["rx"] - r["written"] for r in done if "rx" in r and "written" in r]
    if rtt is not None and wire:
        hops["Mac and link beyond one ping (written -> rx minus ping p50)"] = _stats([w - rtt for w in wire])
    return hops, len(done)


def terminal_bench_frames(events, phase, epoch_offset):
    """A marked phase (flood, redraw): frames the Mac printed and the phone presented. `mark -> fed` is from the
    Mac printing a frame to its batch reaching Ghostty (one host, one clock: the simulator's uptime plus
    epoch_offset is the Mac's wall clock); `mark -> present` from printing the newest frame parsed to the
    frame presented that shows it."""
    start, end = phase["start"], phase["end"]
    fed_marks, parsed_marks = [], []
    gparsed = _times(events, "gparsed", start, end)
    for name, at, _bytes, _probes, marks in events:
        if name == "fed" and start <= at <= end:
            for mark in marks:
                fed_marks.append((at, mark))
    presents = _times(events, "present", start, end)
    intervals = [(b - a) * 1000 for a, b in zip(presents, presents[1:])]
    to_fed = [(at + epoch_offset) * 1000 - mark for at, mark in fed_marks]
    to_present = []
    for at, mark in fed_marks:
        done = _first_at_or_after(gparsed, at)
        shown = _first_at_or_after(presents, done) if done is not None else None
        if shown is not None:
            parsed_marks.append((shown, mark))
    newest = {}
    for shown, mark in parsed_marks:
        newest[shown] = max(newest.get(shown, 0), mark)
    to_present = [(shown + epoch_offset) * 1000 - mark for shown, mark in newest.items()]
    main_bytes = sum(b for name, at, b, *_ in events if name == "main" and start <= at <= end)
    marks = [m for _, m in fed_marks]
    span = (max(marks) - min(marks)) / 1000 if len(marks) >= 2 else None
    out = {
        "frames_printed": len(marks), "frames_presented_distinct": len(newest), "presents": len(presents),
        "present_interval_ms": _stats(intervals),
        "long_gaps_over_50ms": sum(1 for i in intervals if i > 50),
        "mark_to_fed_ms": _stats(to_fed), "mark_to_present_ms": _stats(to_present),
        "bytes": main_bytes, "seconds": round(end - start, 3),
    }
    if span:
        out["mac_print_span_s"] = round(span, 3)
    if fed_marks:
        first_mark = min(marks)
        last = max(fed_marks, key=lambda p: p[1])
        out["first_mark_to_last_fed_s"] = round((last[0] + epoch_offset) - first_mark / 1000, 3)
        if out["first_mark_to_last_fed_s"] > 0:
            out["mbit_per_s"] = round(main_bytes * 8 / 1e6 / out["first_mark_to_last_fed_s"], 1)
    return out


def terminal_bench_steps(events, phase):
    """A pager phase: per key, ms to the first output on the main actor, its first frame, and the frame after the
    last parse before the next key (settled)."""
    keys = phase["keys"]
    main, gparsed, present = _times(events, "main", phase["start"]), _times(events, "gparsed", phase["start"]), _times(events, "present", phase["start"])
    rows = []
    for k, key in enumerate(keys):
        nxt = keys[k + 1] if k + 1 < len(keys) else phase["end"]
        first = _first_at_or_after(main, key)
        if first is None or first > nxt:
            rows.append({})
            continue
        done = _first_at_or_after(gparsed, first)
        shown = _first_at_or_after(present, done) if done is not None else None
        last_parse = _last_at_or_before(gparsed, nxt)
        settled = _first_at_or_after(present, last_parse) if last_parse is not None else None
        row = {"main": (first - key) * 1000}
        if shown is not None:
            row["present"] = (shown - key) * 1000
        if settled is not None:
            row["settled"] = (settled - key) * 1000
        rows.append(row)
    return rows


def terminal_bench_report(result):
    """The bench's numbers from one result.json: attach, pings, echo hops per phase, frames, pager, reattach."""
    events = result.get("events") or []
    events.sort(key=lambda e: e[1])
    offset = result.get("epoch_offset") or 0
    pings = result.get("pings") or []
    report = {"path": result.get("path"), "path_after": result.get("path_after"), "ping_ms": _stats(pings),
              "events": len(events)}
    if result.get("attached_at") and result.get("opened_at"):
        report["attach_ms"] = round((result["attached_at"] - result["opened_at"]) * 1000, 1)
        shown = _first_at_or_after(_times(events, "present"), result["attached_at"])
        if shown is not None:
            report["attach_to_first_present_ms"] = round((shown - result["opened_at"]) * 1000, 1)
    phases = {}
    reattach, resizes = [], []
    for phase in result.get("phases") or []:
        name = phase["name"]
        if name in ("idle-echo", "flood"):
            rows = terminal_bench_keys(events, phase)
            hops, done = terminal_bench_hops(rows, pings)
            phases[name] = {"keys": len(phase["keys"]), "echoed": done, "hops": hops}
            if name == "flood":
                phases[name]["frames"] = terminal_bench_frames(events, phase, offset)
        elif name.startswith("redraw"):
            phases[name] = {"frames": terminal_bench_frames(events, phase, offset)}
        elif name.startswith("pager"):
            rows = terminal_bench_steps(events, phase)
            presents = _times(events, "present", phase["start"], phase["end"])
            phases[name] = {
                "keys": len(phase["keys"]),
                "first_output_ms": _stats([r.get("main") for r in rows if r]),
                "first_frame_ms": _stats([r.get("present") for r in rows if r]),
                "settled_ms": _stats([r.get("settled") for r in rows if r]),
                "present_interval_ms": _stats([(b - a) * 1000 for a, b in zip(presents, presents[1:])]),
                "bytes": sum(b for n, at, b, *_ in events if n == "main" and phase["start"] <= at <= phase["end"]),
            }
            if name == "pager-hold" and phase["keys"]:
                last_key = phase["keys"][-1]
                last_present = _last_at_or_before(presents, phase["end"])
                if last_present is not None and last_present > last_key:
                    phases[name]["catch_up_after_last_key_ms"] = round((last_present - last_key) * 1000, 1)
        elif name == "resize":
            main = [(at, b) for n, at, b, *_ in events if n == "main" and phase["start"] <= at <= phase["end"]]
            parsed = _last_at_or_before(_times(events, "gparsed", phase["start"], phase["end"]), phase["end"])
            shown = _first_at_or_after(_times(events, "present", phase["start"]), parsed) if parsed is not None else None
            rx = _times(events, "rx", phase["start"], phase["end"])
            resizes.append({
                "bytes": sum(b for _, b in main),
                "first_rx_ms": (rx[0] - phase["start"]) * 1000 if rx else None,
                "replay_on_main_ms": (main[-1][0] - phase["start"]) * 1000 if main else None,
                "replay_parsed_ms": (parsed - phase["start"]) * 1000 if parsed is not None else None,
                "first_present_after_ms": (shown - phase["start"]) * 1000 if shown is not None else None,
            })
        elif name == "reattach":
            row = {}
            if phase.get("attached"):
                row["attached_ms"] = (phase["attached"] - phase["start"]) * 1000
                shown = _first_at_or_after(_times(events, "present"), phase["attached"])
                if shown is not None:
                    row["first_present_ms"] = (shown - phase["start"]) * 1000
                last = _last_at_or_before(_times(events, "gparsed", phase["start"], phase["end"]), phase["end"])
                if last is not None:
                    row["replay_parsed_ms"] = (last - phase["start"]) * 1000
            row["bytes"] = sum(b for n, at, b, *_ in events if n == "main" and phase["start"] <= at <= phase["end"])
            reattach.append(row)
    if resizes:
        phases["resize"] = {
            "runs": len(resizes),
            "bytes": _stats([r["bytes"] for r in resizes]),
            "first_rx_ms": _stats([r["first_rx_ms"] for r in resizes]),
            "replay_on_main_ms": _stats([r["replay_on_main_ms"] for r in resizes]),
            "replay_parsed_ms": _stats([r["replay_parsed_ms"] for r in resizes]),
            "present_after_replay_ms": _stats([r["first_present_after_ms"] for r in resizes]),
        }
    if reattach:
        phases["reattach"] = {
            "runs": len(reattach),
            "attached_ms": _stats([r.get("attached_ms") for r in reattach]),
            "first_present_ms": _stats([r.get("first_present_ms") for r in reattach]),
            "replay_parsed_ms": _stats([r.get("replay_parsed_ms") for r in reattach]),
            "bytes": _stats([r.get("bytes") for r in reattach]),
        }
    report["phases"] = phases
    return report


def terminal_bench_leg(simctl, udid, bundle_id, phone_env, phone_log, phone_shot, out, profiles, note):
    """Each profile's runs of the phone's `terminal-bench` demo; True when every run wrote its result."""
    runs, video = terminal_bench_runs(), commit_trailer("Pair-E2E-Terminal-Bench-Video") == "1"
    ok, reports = True, []
    data = subprocess.run(simctl + ["get_app_container", udid, bundle_id, "data"],
                          capture_output=True, text=True).stdout.strip()
    result_path = os.path.join(data, "Documents/termbench/result.json") if data else None
    note("")
    note(f"### Terminal bench ({', '.join(profiles)}; {runs} run(s) each; video {'on' if video else 'off'})")
    note("")
    for profile in profiles:
        for run in range(1, runs + 1):
            subprocess.run(simctl + ["terminate", udid, bundle_id], capture_output=True)
            if result_path and os.path.exists(result_path):
                os.remove(result_path)
            rec, clip = None, None
            if video and run == 1:
                clip = os.path.join(out, f"termbench-{profile.replace('/', '-')}-{run}.mp4")
                rec = subprocess.Popen(simctl + ["io", udid, "recordVideo", "--codec=h264", "--force", clip],
                                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                time.sleep(2)  # recordVideo's first frame
            since = time.monotonic()
            try:
                subprocess.run(simctl + ["launch", udid, bundle_id, "-cmux-mobile-no-restore",
                                         "-cmux-mobile-demo", "terminal-bench", "-CmuxMobileLatencyTrace"]
                               + SETUP_DONE + terminal_bench_args(profile),
                               env=phone_env, check=True, capture_output=True)
                hit = phone_log.wait_at(TERMBENCH_END, TERMBENCH_BOUND, since=since)
            finally:
                if rec:
                    rec.send_signal(signal.SIGINT)  # recordVideo writes the file's index on SIGINT
                    try:
                        rec.wait(30)
                    except subprocess.TimeoutExpired:
                        rec.kill()
            took = time.monotonic() - since
            outcome = (hit[1].group(1) + hit[1].group(2)).strip() if hit else f"no end line in {TERMBENCH_BOUND} s"
            shot = phone_shot(f"termbench-{profile.replace('/', '-')}-{run}")
            if not (result_path and os.path.exists(result_path)):
                ok = False
                note(f"- terminal bench {profile} run {run}: NO result ({outcome}, {took:.0f} s); phone {shot}")
                continue
            kept = os.path.join(out, f"termbench-{profile.replace('/', '-')}-{run}.json")
            shutil.copyfile(result_path, kept)
            with open(kept) as f:
                report = terminal_bench_report(json.load(f))
            report.update({"profile": profile, "run": run, "seconds": round(took, 1)})
            reports.append(report)
            print("TERMBENCH " + json.dumps(report), flush=True)
            note(f"- terminal bench {profile} run {run}: {report['path']} -> {report['path_after']}; "
                 f"{report['events']} events in {took:.0f} s; phone {shot}"
                 f"{'; video ' + os.path.basename(clip) if clip and os.path.exists(clip) else ''}")
    subprocess.run(simctl + ["terminate", udid, bundle_id], capture_output=True)
    with open(os.path.join(out, "terminal-bench.json"), "w") as f:
        json.dump(reports, f, indent=1)
    terminal_bench_tables(reports, note)
    return ok and bool(reports)


def terminal_bench_tables(reports, note):
    """SUMMARY.md tables: one row per profile and run."""
    def cell(stats, key="p50"):
        return "-" if not stats or stats.get(key) is None else f"{stats[key]:.1f}"

    note("")
    note("| profile | run | ping p50 | attach | idle echo p50 / p95 | echo under flood p50 / p95 | flood Mbit/s | "
         "redraw presents (interval p50 / p95) | redraw mark->present p50 | pager first frame p50 | resize replay MB, parsed ms p50 | "
         "reattach first frame p50 |")
    note("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |")
    for r in reports:
        ph = r["phases"]
        idle = ph.get("idle-echo", {}).get("hops", {}).get("total key -> present")
        flood = ph.get("flood", {}).get("hops", {}).get("total key -> present")
        redraw = ph.get("redraw", {}).get("frames", {})
        note(f"| {r['profile']} | {r['run']} | {cell(r['ping_ms'])} | {r.get('attach_ms', '-')} | "
             f"{cell(idle)} / {cell(idle, 'p95')} | {cell(flood)} / {cell(flood, 'p95')} | "
             f"{ph.get('flood', {}).get('frames', {}).get('mbit_per_s', '-')} | "
             f"{redraw.get('presents', '-')} ({cell(redraw.get('present_interval_ms'))} / {cell(redraw.get('present_interval_ms'), 'p95')}) | "
             f"{cell(redraw.get('mark_to_present_ms'))} | {cell(ph.get('pager-step', {}).get('first_frame_ms'))} | "
             f"{(ph.get('resize', {}).get('bytes') or {}).get('p50', 0) / 1e6:.1f}, "
             f"{cell(ph.get('resize', {}).get('replay_parsed_ms'))} | "
             f"{cell(ph.get('reattach', {}).get('first_present_ms'))} |")
    for r in reports:
        for name in ("idle-echo", "flood"):
            hops = r["phases"].get(name, {}).get("hops")
            if not hops:
                continue
            note("")
            note(f"{r['profile']} run {r['run']}, {name} hops (ms; n = keys echoed on screen):")
            note("")
            note("| hop | n | p50 | p95 | max |")
            note("| --- | --- | --- | --- | --- |")
            for hop, st in hops.items():
                note(f"| {hop} | {st['n']} | {cell(st)} | {cell(st, 'p95')} | {cell(st, 'max')} |")
    note("")


ASKS = re.compile(r"phone (\w+) asks to pair: (\w+)")
LATEST_OUTPUT = re.compile(r"timing launch chat_latest_output_frame \((\d+)ms\)")
TAB_ID = re.compile(r"^tab_[0-9a-f]{32}$")
OPEN_LIVE_CHAT = re.compile(r"open-live chat (\S+) running (true|false)")


def quiet_phone(simctl, udid, bundle_id, run=subprocess.run):
    """Stop the phone's app before the Mac app starts. A pair's hold (--hold) starts again with the phone
    still running from the hold before (this run's teardown never stops it, and the not-paired branch below
    launches it and leaves it up; the ios-live supervisor relaunches a pair's phone only while pair.json is
    there, and the hold moves that aside first), and that phone reconnects to the new Mac app, whose machine id is the same, while this run waits for the
    Mac's device id: it pairs before this run launches it and before `asked_from`, so the PAIRED line is
    never seen, the run says NOT paired and launchd starts the hold again, over and over (a pair-host mini
    pair 1, base 43b33970, 2026-12-05; terminating the phone by hand between holds let it pair). A run with
    no phone app running loses nothing: the phone is terminated, reinstalled and launched below anyway."""
    run(simctl + ["terminate", udid, bundle_id], capture_output=True)


def phone_dial_evidence(path, mac_id):
    """Why a phone told to focus MAC_ID (CMUX_MOBILE_FOCUS_MAC) never asked it: the phone dials a Mac
    only once its team's Macs list it (LiveCoordinator+PairInvite.swift, steerToInvite), so its
    `macs_loaded` count and team lines say whether the Mac was ever in reach. The not-paired branch
    passed `url`, a name from the pairing-code flow this run no longer has, so a run that did not pair
    died here with NameError instead of saying why (a pair-host mini's hold 1, 2026-12-05)."""
    try:
        with open(path, errors="replace") as f:
            text = f.read()
    except OSError:
        return "no phone log"
    loaded = re.findall(r"timing \w+ macs_loaded \+\d+ms \(\d+ms\) (\d+)", text)
    teams = len(re.findall(r"team \S+ registered, (\d+) Macs", text))
    other = "pairing code for a space this account is not in" in text
    mac = str(mac_id or "")[:8] or "?"
    return (f"phone macs_loaded counts {loaded or 'none logged'}; {teams} team registration line(s); "
            f"{'the code names a space this account is not in; ' if other else ''}"
            f"the Mac {mac}... is dialed only once that list holds it "
            f"(0 Macs: the phone never dials, so hostd never gets a request and no Allow can answer it)")


def _tab_link_id(tab):
    """The tab's public resource id (`tab_` + 32 hex), the id a cmux link carries."""
    value = tab.get("id")  # ControlTabInfo.json puts the public link target here.
    return value if isinstance(value, str) and TAB_ID.fullmatch(value) else None


def _conversation_tabs(snap):
    top = snap.get("topology") or snap
    for ws in top.get("workspaces") or []:
        for screen in ws.get("screens") or [{"panes": ws.get("panes") or []}]:
            for p in screen.get("panes") or []:
                for t in p.get("tabs") or []:
                    if t.get("kind") == "conversation":
                        yield p, t


def open_live_leg(simctl, udid, bundle_id, phone_env, phone_log, rpc, out, runs, note):
    """One Claude chat on the paired Mac, then `runs` launches of the phone straight into it
    (CMUX_MOBILE_OPEN_URL=cmux://tab/<id>, as a tapped link opens it), each timed from the process
    start to `chat_latest_output_frame` (LaunchMarks: the transcript's first frame that shows its
    rows while following its end, so the latest line). Two rows: the chat at rest (idle fixture),
    then the same launches while the chat streams a long reply (duress: a stream running when the
    app opens). The screen is recorded for the whole leg."""
    def pane(action, **params):
        r = rpc("debug.agent_pane", dict({k: v for k, v in params.items() if v is not None}, action=action), timeout=40)
        if isinstance(r, dict) and isinstance(r.get("result"), str):
            try:
                r = dict(r, result=json.loads(r["result"]))
            except ValueError:
                pass
        return r

    before = {t.get("id") for _, t in _conversation_tabs(rpc("snapshot.get"))}
    rpc("action.run", {"action": "workspace.newAtBottom", "args": {}, "focus": True, "origin": "script"})
    opened = rpc("action.run", {"action": "palette.newAgentChat", "args": {}, "focus": True, "origin": "script"})
    found = wait_for(lambda: next(((p, t) for p, t in _conversation_tabs(rpc("snapshot.get"))
                                   if t.get("id") not in before), None), 30, every=1)
    if not found:
        note(f"- open-live: no new agent chat on the Mac in 30 s ({redact(json.dumps(opened))[:200]}) -> FAIL")
        return False
    chat_pane, tab = found
    made = pane("new_chat", pane=chat_pane.get("id"), harness="claude")
    # The reply is {"pane", "result"}: the page's chat state is under result.
    state = wait_for(lambda: (lambda s: s if isinstance(s, dict) and "error" not in s and s.get("connection") else None)(
        (pane("chat_state", pane=chat_pane.get("id")) or {}).get("result")), 60, every=1)
    link_id = _tab_link_id(tab)
    note(f"- open-live: Claude chat on the Mac, tab {'with a link id' if link_id else 'WITHOUT a tab_ link id'}; "
         f"new_chat {redact(json.dumps(made))[:160]}; state {redact(json.dumps(state))[:200]}")
    if not link_id:
        return False
    def chat():
        r = pane("chat_state", pane=chat_pane.get("id"))
        st = r.get("result") if isinstance(r, dict) and isinstance(r.get("result"), dict) else r
        return st if isinstance(st, dict) else {}

    def streaming(st):
        return bool(st.get("isWorking")) or bool((st.get("lastAssistant") or {}).get("streaming"))

    # The idle fixture is a chat at rest after one real reply: wait for that reply, not a fixed time.
    first = pane("send_prompt", pane=chat_pane.get("id"), text="Reply with the single word ready.")
    rest = wait_for(lambda: (lambda st: st if (st.get("lastAssistant") or {}).get("text") and not streaming(st)
                             else None)(chat()), 120, every=1)
    note(f"- open-live: first prompt {redact(json.dumps(first))[:160]}; reply "
         f"{'at rest, ' + repr(((rest or {}).get('lastAssistant') or {}).get('text', '')[:40]) if rest else 'NOT at rest in 120 s'}")
    if not rest:
        return False
    # The phone identifies the linked chat by its public tab ID or the Mac's session ID.
    mine = {v for v in (link_id, rest.get("sessionId")) if isinstance(v, str) and v}

    video = os.path.join(out, "open-live.mp4")
    rec = subprocess.Popen(simctl + ["io", udid, "recordVideo", "--codec", "h264", "--force", video],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(1)  # the recorder's first frame; it has no ready signal
    env = dict(phone_env, SIMCTL_CHILD_CMUX_MOBILE_OPEN_URL=f"cmux://tab/{link_id}")
    long_prompt = "Count from 1 to 3000, one number per line, with no other text."
    rows, ok = {}, True
    try:
        for row in ("idle fixture", "duress"):
            samples, why = [], []
            for i in range(runs):
                if row == "duress" and not streaming(chat()):
                    # Each duress launch opens onto a reply that is streaming now, not one sent earlier
                    # that may have finished: a fresh long prompt whenever the last one is done.
                    sent = pane("send_prompt", pane=chat_pane.get("id"), text=long_prompt)
                    live = wait_for(lambda: streaming(chat()), 60, every=0.5)
                    note(f"- open-live duress launch {i + 1}: long reply {'streaming' if live else 'NOT streaming in 60 s'} "
                         f"({redact(json.dumps(sent))[:120]})")
                subprocess.run(simctl + ["terminate", udid, bundle_id], capture_output=True, timeout=60)
                time.sleep(2)
                since = time.monotonic()
                launched = subprocess.run(simctl + ["launch", udid, bundle_id] + SETUP_DONE, env=env, capture_output=True,
                                          text=True, timeout=60)
                pid_match = re.search(r":\s*(\d+)\s*$", launched.stdout or "")
                pid = pid_match[1] if launched.returncode == 0 and pid_match else None
                # `log stream` delivers lines late, so a line is this launch's only by the process id its
                # chat line names; the mark is the first after that line (the old process is gone by then).
                # No pid (the launch failed or printed none): nothing ties a line to this launch, so the
                # sample is rejected at once rather than read from any chat line that arrives.
                seen = phone_log.wait_at(re.compile(OPEN_LIVE_CHAT.pattern + rf" pid {pid}\b"), 60,
                                         since=since) if pid else None
                hit = phone_log.wait_at(LATEST_OUTPUT, 10, since=seen[0]) if seen else None
                mac_streaming = streaming(chat()) if row == "duress" else None
                shown = seen[1].group(1) if seen else None
                running = seen[1].group(2) == "true" if seen else None
                bad = (f"simctl launch failed or gave no pid (exit {launched.returncode}: "
                       f"{redact((launched.stderr or launched.stdout or '').strip())[:80]})" if not pid else
                       "no chat line from this launch in 60 s" if not seen else
                       "no latest-output mark after its chat line" if not hit else
                       f"showed chat {shown[:12]}, not the linked one" if shown not in mine else
                       "the phone's chat was not running at its frame" if row == "duress" and not running else
                       "the Mac's reply had finished by the frame" if row == "duress" and not mac_streaming else
                       "the phone's chat was still running (not at rest)" if row == "idle fixture" and running else None)
                samples.append(None if bad else int(hit[1].group(1)))
                why.append(bad)
            got = sorted(v for v in samples if v is not None)
            rows[row] = {"samples_ms": samples, "rejected": why}
            if len(got) == runs:
                rows[row].update(p50_ms=percentile(got, 0.5), p95_ms=percentile(got, 0.95))
                note(f"- open-live {row}: launch -> latest output line of the linked chat visible"
                     f"{', its reply streaming on phone and Mac' if row == 'duress' else ', at rest'}, n={runs}: p50 "
                     f"{rows[row]['p50_ms']:.0f} ms, p95 {rows[row]['p95_ms']:.0f} ms (samples {samples})")
            else:
                ok = False
                note(f"- open-live {row}: {runs - len(got)} of {runs} launches not counted (samples {samples}; "
                     f"why {[w for w in why if w]}) -> FAIL")
    finally:
        rec.send_signal(2)  # SIGINT ends the file cleanly
        try:
            rec.wait(30)
        except subprocess.TimeoutExpired:
            rec.kill()
    with open(os.path.join(out, "open-live.json"), "w") as f:
        json.dump({"runs": runs, "rows": rows, "mark": "chat_latest_output_frame",
                   "duress": "each launch opens while the linked chat streams a long Claude reply "
                             "(checked on the phone at its frame and on the Mac after it)"}, f, indent=1)
    note("- open-live: video open-live.mp4, numbers open-live.json")
    return ok


SINCE_STATE = """(() => { const el = document.querySelector('.cv-since'); if (!el) return 'none';
  return { shown: el.hasAttribute('data-shown'), words: (el.innerText || '').replace(/\\s+/g, ' ').trim() }; })()"""
PHONE_SEEN = re.compile(r"seen (\S+) through (\d+)")


def _page_eval(rpc, expr):
    """`expr` in the Mac's agent page (its CEF devtools), or None."""
    for p in (rpc("debug.cef_pages", timeout=30) or {}).get("pages") or []:
        if not str(p.get("origin", "")).startswith("cmux-page://cmux.agent"):
            continue
        r = rpc("debug.cef_page_devtools", {"browser": p["browser"], "method": "Runtime.evaluate",
                                            "params": {"expression": expr, "returnByValue": True}}, timeout=40)
        try:
            value = (json.loads((r or {}).get("result") or "{}").get("result") or {}).get("value")
        except (TypeError, ValueError):
            value = None
        if value is not None:
            return value
    return None


# The read-on-phone leg's agent: the repo's acpmux test agent (cmux-tui/crates/acpmux/tests/fake_agent.py), as a
# harness profile in the run's own config folder (`$XDG_CONFIG_HOME`, else `$HOME/.config`, cmux-next/harnesses:
# acpmux config/profiles.rs reads it below a DEV build's own folder). Written before the Mac app starts, removed
# with the rig.
TEST_AGENT_HARNESS = "pair-e2e-test-agent"


def _test_agent_harness_file(environ=None):
    environ = os.environ if environ is None else environ
    base = environ.get("XDG_CONFIG_HOME") or os.path.join(environ.get("HOME") or os.path.expanduser("~"), ".config")
    return os.path.join(base, "cmux-next", "harnesses", f"{TEST_AGENT_HARNESS}.toml")


def install_test_agent_harness(environ=None):
    path = _test_agent_harness_file(environ)
    agent = os.path.join(ROOT, "cmux-tui", "crates", "acpmux", "tests", "fake_agent.py")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(f'schema = 1\nid = "{TEST_AGENT_HARNESS}"\nname = "Pair e2e test agent"\nprotocol = "acp"\n'
                f'command = "/usr/bin/python3"\nargs = [{json.dumps(agent)}]\n')
    return path


def remove_test_agent_harness(environ=None):
    try:
        os.remove(_test_agent_harness_file(environ))
    except OSError:
        pass


def trust_project_folder(folder, environ=None):
    """Makes `folder` (0700) and trusts it as a person does, in the run HOME's agent files: `~/.claude.json`
    `projects[folder].hasTrustDialogAccepted` and `~/.codex/config.toml` `trust_level = "trusted"` (acpmux trust.rs
    takes the stricter of the two for any other agent). Only these two keys of this run's HOME; returns the folder,
    canonical (acpmux compares canonical paths)."""
    environ = os.environ if environ is None else environ
    home = environ.get("HOME") or pwd.getpwuid(os.getuid()).pw_dir
    os.makedirs(folder, mode=0o700, exist_ok=True)
    folder = os.path.realpath(folder)
    claude = os.path.join(home, ".claude.json")
    doc = {}
    if os.path.exists(claude):
        with open(claude) as f:
            doc = json.load(f)  # a file it cannot read raises: the leg fails, the file is left as it was
        if not isinstance(doc, dict):
            raise ValueError(f"{claude} is not a JSON object; left as it was")
    project = doc.setdefault("projects", {}).setdefault(folder, {})
    if project.get("hasTrustDialogAccepted") is not True:
        project["hasTrustDialogAccepted"] = True
        fd, temp = tempfile.mkstemp(prefix=".claude.json.", dir=home)
        try:
            with os.fdopen(fd, "w") as f:
                json.dump(doc, f)
            if os.path.exists(claude):
                os.chmod(temp, stat.S_IMODE(os.stat(claude).st_mode))
            os.replace(temp, claude)
        except BaseException:
            os.unlink(temp)
            raise
    codex = os.path.join(home, ".codex", "config.toml")
    os.makedirs(os.path.dirname(codex), exist_ok=True)
    header = f"[projects.{json.dumps(folder)}]"
    try:
        with open(codex) as f:
            have = any(line.strip() == header for line in f)
    except FileNotFoundError:
        have = False
    if not have:  # a second table of one name is not TOML: the agent and acpmux would refuse the whole file
        with open(codex, "a") as f:
            f.write(f'\n{header}\ntrust_level = "trusted"\n')
    return folder


def read_on_phone_leg(simctl, udid, bundle_id, phone_env, phone_log, rpc, out, phone_shot, note, mac_app=None,
                      project=None):
    """A reply the Mac never showed is read on the phone; then the Mac comes back to the chat. The phone tells
    the Mac's acpmux it saw it (`_acpmux/seen`), so the Mac's `_acpmux/view` answer on return names no turns
    since (`lastReturn`) and the page draws no "New since you looked" line. Before the fix the phone sent no
    seen, and the Mac drew the line over what was read on the phone. Evidence: the phone's `seen ... through`
    log line, the page's view answers (acp_log), its since-line state, and both screens."""
    def pane(action, **params):
        r = rpc("debug.agent_pane", dict({k: v for k, v in params.items() if v is not None}, action=action), timeout=40)
        if isinstance(r, dict) and isinstance(r.get("result"), str):
            try:
                r = dict(r, result=json.loads(r["result"]))
            except ValueError:
                pass
        return r

    def mac_shot(name):
        path = os.path.join(out, "screens", f"{name}.png")
        os.makedirs(os.path.dirname(path), exist_ok=True)
        r = rpc("debug.window_snapshot", {"path": path}, timeout=60)
        return f"screens/{name}.png" if isinstance(r, dict) and not r.get("error") else f"no Mac snapshot ({r})"

    def workspace_ids():
        top = rpc("snapshot.get")
        return [w.get("id") for w in ((top.get("topology") or top).get("workspaces") or [])]

    def new_tab_in(workspace):
        top = rpc("snapshot.get")
        for ws in (top.get("topology") or top).get("workspaces") or []:
            if ws.get("id") != workspace:
                continue
            for p, t in _conversation_tabs({"workspaces": [ws]}):
                if t.get("id") not in before and _tab_link_id(t):
                    return p, t
        return None

    had = set(workspace_ids())
    before = {t.get("id") for _, t in _conversation_tabs(rpc("snapshot.get"))}
    rpc("action.run", {"action": "workspace.newAtBottom", "args": {}, "focus": True, "origin": "script"})
    workspace = wait_for(lambda: next((w for w in workspace_ids() if w and w not in had), None), 30, every=1)
    # The chat as a person starts one in this workspace, with the repo's acpmux test agent picked, not Claude: a fleet
    # Mac has no Claude sign-in, so a real reply never came (step 8e401ccc). New Agent Chat aimed at the workspace,
    # never `debug.agent_pane new_chat`: that opened a second chat over the tab's that no workspace held, so its
    # start had no folder (path.no_start_folder, "no workspace holds the chat"; step ccc20d04) and each send was
    # refused ("This folder is outside the folders this pane may use"). The workspace's own agent-home folder fills it.
    # The chat's folder goes in New Agent Chat's own arguments (its seed), as the #76176 Mac proof gave it: the page
    # starts the chat at once, so a folder picked after that came too late (step 79a8c9e7 on a fleet mini: the start had
    # no folder, path.no_start_folder, and each send was "Refused by the cmux host"). A trusted project folder of
    # the run starts with no question.
    folder = trust_project_folder(project) if project else None
    args = dict({"harness": TEST_AGENT_HARNESS}, **({"cwd": folder} if folder else {}))
    made = rpc("action.run", {"action": "palette.newAgentChat", "target": f"workspace:{workspace}",
                              "args": args, "focus": True, "origin": "script"}) if workspace else {}
    found = wait_for(lambda: new_tab_in(workspace), 30, every=1) if workspace else None
    if not found:
        note(f"- read-on-phone: no new agent chat with a link id in the new workspace in 30 s "
             f"(workspace {workspace}; {redact(json.dumps(made))[:200]}) -> FAIL")
        return False
    chat_pane, tab = found
    link_id = _tab_link_id(tab)
    # `debug.agent_pane` finds a pane by its layout key, not the topology's public `pane_` id (DebugAgentPane
    # `paneController(key:)`): with the public id every call answered "pane ... shows no agent tab" (steps 919862ac,
    # bc63187f, 3e7dc5b1). Untargeted, it takes the focused pane's agent tab, which the new chat is now (New Agent Chat
    # took focus), and answers that pane's key once its page is up; every later call names it.
    # Shown first: New Agent Chat aimed at a workspace may make the chat without showing that workspace, and the lookup
    # finds only panes on screen ("no pane shows an agent tab", step 4a0e1944).
    def shown_key():
        rpc("action.run", {"action": "tab.focus", "origin": "script", "focus": True, "target": f"tab:{tab.get('id')}",
                           "args": {}}, timeout=60)
        r = pane("chat_state")
        return r.get("pane") if isinstance(r, dict) and not r.get("error") else None

    keyed = wait_for(shown_key, 60, every=1)
    if not keyed:
        note(f"- read-on-phone: the new chat's pane answered no layout key in 60 s "
             f"({redact(json.dumps(pane('chat_state')))[:200]}) -> FAIL")
        return False
    pane_id = keyed
    # The same folder on the folder chip, as a person picks it: a start the page made before the seed reached it
    # starts again there.
    picked = pane("pick_folder", pane=pane_id, cwd=folder) if folder else None

    # The app's own acpmux (`agent.acpmux`: its socket and home), for its daemon log and for `acpmux wait`.
    where = rpc("agent.acpmux")
    where = where if isinstance(where, dict) and where.get("socket_path") else {}

    def chat():
        r = pane("chat_state", pane=pane_id)
        st = r.get("result") if isinstance(r, dict) and isinstance(r.get("result"), dict) else r
        return st if isinstance(st, dict) else {}

    def at_rest(st):
        return (st.get("lastAssistant") or {}).get("text") and not st.get("isWorking") \
            and not (st.get("lastAssistant") or {}).get("streaming")

    wait_for(lambda: chat().get("connection"), 60, every=1)
    sent = pane("send_prompt", pane=pane_id, text="ticking:3:50")
    rest = wait_for(lambda: (lambda st: st if at_rest(st) else None)(chat()), 120, every=1)
    session = (rest or {}).get("sessionId")
    if not rest or not link_id:
        st = chat()
        note(f"- read-on-phone: first reply not at rest in 120 s (link id {'yes' if link_id else 'NO'}; "
             f"new chat {redact(json.dumps(made))[:200]}; folder {redact(json.dumps(picked))[:160]}; send {redact(json.dumps(sent))[:200]}; "
             f"state {redact(json.dumps({k: st.get(k) for k in ('connection', 'isWorking', 'sessionId', 'error', 'lastAssistant')}))[:300]}; "
             f"acpmux daemon.log: {acpmux_daemon_tail(home=where.get('home'))[:1500]}) -> FAIL")
        return False
    # The Mac's person goes to another workspace; the next reply arrives while the Mac does not show the chat.
    # The page's log count is read first: once its workspace is parked, `debug.agent_pane` finds no pane there
    # (it looks only in each window's shown workspace), so neither the chat state nor its log answers until the
    # Mac comes back. The reply is waited for on the app's acpmux instead (`acpmux wait`, the app's own binary).
    # The page log's last `seq`, not a position: acp_log answers a window of the last 400 entries.
    marker = max([e.get("seq", -1) for e in ((pane("acp_log", limit=400) or {}).get("result") or {}).get("entries") or []]
                 or [-1])
    pane("send_prompt", pane=pane_id, text="ticking:20:150")
    rpc("action.run", {"action": "workspace.newAtBottom", "args": {}, "focus": True, "origin": "script"})
    done, why = acpmux_wait_reply(mac_app, where, session, "tick19")
    if not done:
        note(f"- read-on-phone: the second reply did not finish in 120 s ({redact(why)[:400]}) -> FAIL")
        return False
    # The phone opens the chat (as a tapped link does) and reads it at its newest row.
    subprocess.run(simctl + ["terminate", udid, bundle_id], capture_output=True, timeout=60)
    since = time.monotonic()
    env = dict(phone_env, SIMCTL_CHILD_CMUX_MOBILE_OPEN_URL=f"cmux://tab/{link_id}")
    subprocess.run(simctl + ["launch", udid, bundle_id] + SETUP_DONE, env=env, capture_output=True, timeout=60)
    shown = phone_log.wait_at(LATEST_OUTPUT, 60, since=since)
    # This chat's own seen line (the phone's restored chats may send theirs too).
    seen = phone_log.wait_at(re.compile(rf"seen {re.escape(session)} through (\d+)") if session else PHONE_SEEN,
                             20, since=since)
    phone = phone_shot("read-on-phone-1-phone-reads")
    note(f"- read-on-phone: phone opened the chat ({'latest line on screen' if shown else 'NO latest-line mark'}); "
         f"seen sent: {seen[1].group(0) if seen else 'none in 20 s'}; {phone}")
    subprocess.run(simctl + ["terminate", udid, bundle_id], capture_output=True, timeout=60)
    # The Mac comes back to the chat.
    rpc("action.run", {"action": "tab.focus", "origin": "script", "focus": True, "target": f"tab:{tab.get('id')}",
                       "args": {}}, timeout=60)
    def log_after():
        return [e for e in ((pane("acp_log", limit=400) or {}).get("result") or {}).get("entries") or []
                if isinstance(e.get("seq"), int) and e["seq"] > marker]

    # The page's return: its `_acpmux/view` answer comes in, then the since line is drawn or not.
    wait_for(lambda: any("_acpmux/view" in str(e.get("method") or "") and e.get("dir") == "in" for e in log_after()),
             20, every=0.5)
    line = wait_for(lambda: _page_eval(rpc, SINCE_STATE), 20, every=0.5)
    # A line that is drawn shows within its fade-in; watch for it a bounded while before calling it absent.
    if not (isinstance(line, dict) and line.get("shown")):
        line = wait_for(lambda: (lambda v: v if isinstance(v, dict) and v.get("shown") else None)(
            _page_eval(rpc, SINCE_STATE)), 5, every=0.5) or line
    entries = log_after()
    views = [redact(str(e.get("text") or ""))[:300] for e in entries
             if "_acpmux/view" in str(e.get("method") or "") or "lastReturn" in str(e.get("text") or "")]
    mac = mac_shot("read-on-phone-2-mac-returns")
    drawn = isinstance(line, dict) and bool(line.get("shown"))
    # No answer from the page (None) checks nothing on the Mac: a failure, never a pass.
    ok = bool(seen) and line is not None and not drawn
    with open(os.path.join(out, "read-on-phone.json"), "w") as f:
        json.dump({"phone_seen": seen[1].group(0) if seen else None, "since_line": line, "view_traffic": views,
                   "phone_shot": phone, "mac_shot": mac, "pass": ok}, f, indent=1)
    note(f"- read-on-phone: Mac back on the chat: since line {json.dumps(line)[:160]}; view traffic "
         f"{json.dumps(views)[:400]}; {mac} -> {'PASS' if ok else 'FAIL'}")
    return ok


# The size-yield leg (I17, Aziz 2026-12-03: "The Mac still shows the phone size despite me exiting the
# workspace on phone a long while ago"): the paired phone opens the Mac's terminal straight from a link
# (it claims its size, so the Mac's grid narrows to the phone's), then leaves it each way a person does:
# back out to another workspace, the app to the background, the app killed. Each must give the Mac its
# grid back within the size lease (8 s, plus the phone's 1 s release debounce and a margin). Last, the
# phone stays on the terminal and the Mac's person focuses it and types: the Mac takes its grid back at
# once (SIZE_YIELD_RECLAIM), however long the phone keeps its claim fresh. The Mac's
# grid is the app's own topology (`snapshot.get` tab `columns`/`rows`), the phone's screen a simctl
# capture. Asked for with the commit trailer `Pair-E2E-Size-Yield: 1` (or CMUX_PAIR_E2E_SIZE_YIELD=1).
SIZE_YIELD_BOUND = 12.0  # seconds: the 8 s lease, the 1 s debounce, and the topology's own lag
SIZE_YIELD_RECLAIM = 3.0  # seconds: the Mac's own input takes the grid back with the phone still on it
SIZE_YIELD_PATHS = ("back-out", "background", "kill", "mac-types")


def _terminal_tabs(snap):
    top = snap.get("topology") or snap
    for ws in top.get("workspaces") or []:
        for screen in ws.get("screens") or [{"panes": ws.get("panes") or []}]:
            for p in screen.get("panes") or []:
                for t in p.get("tabs") or []:
                    if t.get("kind") == "terminal":
                        yield ws, t


def size_yield_leg(simctl, udid, bundle_id, phone_env, rpc, out, phone_shot, note):
    def found():
        snap = rpc("snapshot.get")
        return next(((ws, t) for ws, t in _terminal_tabs(snap)
                     if ws.get("kind") != "home" and _tab_link_id(t) and t.get("columns")), None)

    hit = wait_for(found, 30, every=1)
    if not hit:
        note("- size-yield: no terminal tab with a link id and a grid on the Mac -> FAIL")
        return False
    workspace, tab = hit
    link = _tab_link_id(tab)
    other = next((w for w in ((rpc("snapshot.get").get("topology") or {}).get("workspaces") or [])
                  if w.get("id") != workspace.get("id")), None)

    def grid():
        snap = rpc("snapshot.get")
        t = next((t for _, t in _terminal_tabs(snap) if _tab_link_id(t) == link), None)
        return (t.get("columns"), t.get("rows")) if t else (None, None)

    def mac_shot(name):
        path = os.path.join(out, "screens", f"{name}.png")
        os.makedirs(os.path.dirname(path), exist_ok=True)
        r = rpc("debug.window_snapshot", {"path": path}, timeout=60)
        return f"screens/{name}.png" if isinstance(r, dict) and not r.get("error") else f"no Mac snapshot ({r})"

    # Read the Mac's own grid with no phone on the terminal. The legs before this one leave the phone open on
    # it (theme-file shows the live terminal), so the grid read then is the phone's claim: run after12
    # (2026-12-04) read 53x37 here while the phone held 53x40 ("resize 53x40" in its log), and every path
    # then waited for a grid narrower than the phone's own 53 columns, so the leg never timed a leave.
    held = grid()
    subprocess.run(simctl + ["terminate", udid, bundle_id], capture_output=True, timeout=60)
    time.sleep(SIZE_YIELD_BOUND)  # a closed phone gives the grid back within the lease
    mac = grid()
    note(f"- size-yield: the Mac's terminal at {mac[0]}x{mac[1]} with no phone on it "
         f"({held[0]}x{held[1]} with the earlier legs' phone still open)")
    video = os.path.join(out, "size-yield.mp4")
    rec = subprocess.Popen(simctl + ["io", udid, "recordVideo", "--codec", "h264", "--force", video],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(1)  # the recorder's first frame; it has no ready signal
    rows, ok = [], True
    env = dict(phone_env, SIMCTL_CHILD_CMUX_MOBILE_OPEN_URL=f"cmux://tab/{link}")
    try:
        for path in SIZE_YIELD_PATHS:
            subprocess.run(simctl + ["terminate", udid, bundle_id], capture_output=True, timeout=60)
            back = wait_for(lambda: grid()[0] == mac[0] or None, 20, every=0.5)
            subprocess.run(simctl + ["launch", udid, bundle_id] + SETUP_DONE, env=env, capture_output=True, timeout=60)
            claimed = wait_for(lambda: (lambda g: g if g[0] and g[0] < mac[0] else None)(grid()), 60, every=0.5)
            if not claimed:
                note(f"- size-yield {path}: the phone never narrowed the Mac's grid in 60 s "
                     f"(still {grid()}; Mac back before: {bool(back)}) -> FAIL")
                ok = False
                continue
            shot_claimed = phone_shot(f"size-yield-{path}-1-claimed")
            mac_claimed = mac_shot(f"size-yield-{path}-1-claimed-mac")
            bound = SIZE_YIELD_BOUND
            if path == "mac-types":
                # The phone stays on the terminal, refreshing its claim; the Mac's person uses the tab.
                time.sleep(SIZE_YIELD_BOUND)  # past the lease: the phone's claim must still hold
                held = grid()
                focus = rpc("action.run", {"action": "tab.focus", "origin": "script", "focus": True,
                                           "target": f"tab:{tab.get('id')}", "args": {}}, timeout=60)
                key = rpc("debug.key", {"key": "a"}, timeout=10)
                how = (f"phone kept {held[0]}x{held[1]} for {SIZE_YIELD_BOUND:.0f} s; Mac focused the tab "
                       f"({'ok' if isinstance(focus, dict) and not focus.get('error') else focus}) and typed "
                       f"({'ok' if isinstance(key, dict) and not key.get('error') else key})")
                bound = SIZE_YIELD_RECLAIM
            elif path == "back-out":
                target = f"cmux://workspace/{other.get('id')}" if other else None
                done = subprocess.run(simctl + ["openurl", udid, target], capture_output=True, timeout=60) \
                    if target else None
                how = f"openurl another workspace (exit {done.returncode if done else 'none'})"
            elif path == "background":
                done = subprocess.run(simctl + ["launch", udid, "com.apple.Preferences"], capture_output=True,
                                      timeout=60)
                how = f"Settings app in front (exit {done.returncode})"
            else:
                done = subprocess.run(simctl + ["terminate", udid, bundle_id], capture_output=True, timeout=60)
                how = f"app terminated (exit {done.returncode})"
            left = time.monotonic()
            restored = wait_for(lambda: grid()[0] == mac[0] or None, 30, every=0.25)
            took = time.monotonic() - left
            shot_after = phone_shot(f"size-yield-{path}-2-left")
            mac_after = mac_shot(f"size-yield-{path}-2-left-mac")
            passed = bool(restored) and took <= bound
            ok &= passed
            rows.append({"path": path, "how": how, "claimed": list(claimed), "mac": list(mac),
                         "restored": bool(restored), "seconds": round(took, 2),
                         "bound_s": bound, "shots": [shot_claimed, shot_after],
                         "mac_shots": [mac_claimed, mac_after]})
            note(f"- size-yield {path}: phone claimed {claimed[0]}x{claimed[1]}; {how}; the Mac's "
                 f"{mac[0]} columns back {'in %.1f s' % took if restored else 'NOT in 30 s'} "
                 f"(bound {bound:.0f} s) -> {'PASS' if passed else 'FAIL'}")
    finally:
        rec.send_signal(2)  # SIGINT ends the file cleanly
        try:
            rec.wait(30)
        except subprocess.TimeoutExpired:
            rec.kill()
    with open(os.path.join(out, "size-yield.json"), "w") as f:
        json.dump({"bound_s": SIZE_YIELD_BOUND, "rows": rows}, f, indent=1)
    note("- size-yield: video size-yield.mp4, numbers size-yield.json")
    return ok


LINK_REFUSED = re.compile(r"mac_identity_changed|bad_mac_proof")


# The theme-file leg: the rig's cmux-next.json names this theme file (`<rig>/themes/<name>.json`), and
# the leg saves looks A and B over it in turn. Each names a built-in Ghostty theme and its own terminal
# colors (`colors` edit that theme), foreground on background well over 4.5:1, so the contrast guard
# keeps them as written.
THEME_FILE_NAME = "pair-e2e"
THEME_FILE_LOOKS = [
    {"appearance.theme": "Nord", "colors": {"background": "#14233a", "foreground": "#e6edf5"}},
    {"appearance.theme": "Nord", "colors": {"background": "#3a1430", "foreground": "#f5e6ef"}},
]
THEME_FILE_SAMPLES = 10
THEME_FILE_WAIT = 30  # seconds for one save to reach the phone
THEME_FILE_HOLD = 5  # seconds a bad save must leave the phone's terminal as it was
PHONE_THEME = re.compile(r"terminal theme of .*background (#[0-9a-fA-F]{6})")


def theme_file_text(look):
    return json.dumps(look, indent=2) + "\n"


def write_theme_file(themes_dir, text):
    """Saves the active theme file as an editor's atomic save does: a new file renamed over it."""
    path = os.path.join(themes_dir, f"{THEME_FILE_NAME}.json")
    temp = path + ".saving"
    with open(temp, "w") as f:
        f.write(text)
        f.flush()
        os.fsync(f.fileno())
    os.replace(temp, path)


def percentile(values, fraction):
    """The median, or the nearest-rank percentile."""
    if fraction == 0.5:
        return statistics.median(values)
    ordered = sorted(values)
    return ordered[max(0, min(len(ordered) - 1, math.ceil(fraction * len(ordered)) - 1))]


def hostd_appearance_lines(support):
    """hostd's `published a changed appearance` lines: (UTC epoch seconds, terminal background, line)."""
    found = []
    for path in glob.glob(os.path.join(support, "**/cmux-mobile-host.log"), recursive=True):
        for line in open(path, errors="replace"):
            if "published a changed appearance" not in line:
                continue
            m = re.match(r"\s*(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d+))?Z", line)
            bg = re.search(r"terminal_background=(\S+)", line)
            if not m:
                continue
            seconds = calendar.timegm(time.strptime(m.group(1), "%Y-%m-%dT%H:%M:%S")) + float("0." + (m.group(2) or "0"))
            found.append((seconds, (bg.group(1) if bg else "none").strip('"').lower(), line))
    return sorted(found)


def terminal_share(bmp_path, colors, tolerance=12):
    """The share of a BMP screenshot's (sampled) pixels within `tolerance` of each `#rrggbb` color."""
    data = open(bmp_path, "rb").read()
    if data[:2] != b"BM":
        return None
    offset = int.from_bytes(data[10:14], "little")
    width = int.from_bytes(data[18:22], "little", signed=True)
    height = abs(int.from_bytes(data[22:26], "little", signed=True))
    bpp = int.from_bytes(data[28:30], "little")
    if bpp not in (24, 32) or width <= 0:
        return None
    step, row = bpp // 8, ((bpp * width + 31) // 32) * 4
    targets = [tuple(int(c[i:i + 2], 16) for i in (1, 3, 5)) for c in colors]
    hits, total = [0] * len(targets), 0
    for y in range(0, height, 6):
        base = offset + y * row
        for x in range(0, width, 6):
            p = base + x * step
            b, g, r = data[p], data[p + 1], data[p + 2]
            total += 1
            for i, (tr, tg, tb) in enumerate(targets):
                if abs(r - tr) <= tolerance and abs(g - tg) <= tolerance and abs(b - tb) <= tolerance:
                    hits[i] += 1
    return [h / total for h in hits] if total else None


SCREENS = ("home", "workspaces", "terminal", "chief", "chief-settings")
SCREEN_LINE = re.compile(r"demo step: live-screens (%s|no \S+|end) ?(.*)" % "|".join(re.escape(n) for n in SCREENS))


def screens_leg(simctl, udid, bundle_id, phone_env, phone_log, phone_shot, note):
    """With the Mac linked, every screen that says whether the Mac is there (DEBUG demo `live-screens`): Home,
    Workspaces, the Mac's terminal, Chief and Chief's settings, a screenshot of each at its
    `demo step: live-screens <name> <presence>` line. Passes when every screen came up with the one Mac state
    (MacPresence) `up` (ask-02dd2cc9ee: "im also getting this in several screens despite my mac being connected")."""
    since = time.monotonic()
    subprocess.run(simctl + ["terminate", udid, bundle_id], capture_output=True)
    subprocess.run(simctl + ["launch", udid, bundle_id, "-cmux-mobile-no-restore", "-cmux-mobile-demo", "live-screens"] + SETUP_DONE,
                   env=phone_env, check=True, capture_output=True)
    seen, missing = {}, []
    while True:
        hit = phone_log.wait_at(SCREEN_LINE, 240, since=since)
        if not hit:
            missing.append("timed out")
            break
        since, match = hit[0] + 1e-6, hit[1]
        name, rest = match.group(1), match.group(2).strip()
        if name == "end":
            break
        if name.startswith("no "):
            missing.append(name)
            if name == "no link":
                break
            continue
        seen[name] = rest
        note(f"- screens: {name} (Mac {rest or '?'}) {phone_shot('screens-' + name)}")
    up = [n for n in SCREENS if seen.get(n) == "up"]
    ok = len(up) == len(SCREENS)
    note(f"- screens: {'PASS' if ok else 'FAIL'}, Mac up on {len(up)} of {len(SCREENS)}"
         f"{'' if not missing else ' (' + ', '.join(missing) + ')'}")
    return ok


def theme_file_leg(simctl, udid, bundle_id, phone_env, phone_log, mac_log, phone_shot, rpc, screens, themes_dir,
                   support, out, note):
    """A theme file saved on the Mac repaints the paired iPhone's terminal (the `appearance` channel):
    the phone opens the Mac's first terminal (DEBUG demo `live-terminal`), then the leg saves looks A
    and B in turn, each timed from the save to the phone's `terminal theme of ... background #hex`
    line, with the Mac's hand-off to hostd and hostd's publish as the hops between. Then a refused
    value and a half-written file: the phone keeps the last good background, and the Mac's notice
    names the file. Returns whether the leg passed."""
    ok = True
    since = time.monotonic()
    subprocess.run(simctl + ["terminate", udid, bundle_id], capture_output=True)
    subprocess.run(simctl + ["launch", udid, bundle_id, "-cmux-mobile-no-restore", "-cmux-mobile-demo", "live-terminal"] + SETUP_DONE,
                   env=phone_env, check=True, capture_output=True)
    shown = phone_log.wait_at(re.compile(r"demo step: live-terminal (shown|no \w+)"), 240, since=since)
    outcome = shown[1].group(1) if shown else "timed out"
    looks = THEME_FILE_LOOKS
    hexes = [look["colors"]["background"] for look in looks]
    first = phone_log.wait_at(re.compile(rf"terminal theme of .*background {hexes[0]}", re.I), THEME_FILE_WAIT, since=since)
    mac = rpc("debug.window_snapshot", {"path": os.path.join(screens, "theme-file-mac-window.png")}, timeout=60)
    mac_line = "screens/theme-file-mac-window.png" if isinstance(mac, dict) and not mac.get("error") else f"no Mac snapshot ({mac.get('error')})"
    note(f"- theme-file: phone live-terminal {outcome}; theme A ({hexes[0]}) on the phone "
         f"{'before the first save' if first else f'NOT seen in {THEME_FILE_WAIT} s'}; Mac {mac_line}")

    samples = []  # (index, hex, write->phone ms, write->Mac sent ms, write->hostd ms)
    current = 0
    for i in range(THEME_FILE_SAMPLES):
        current = (i + 1) % len(looks)
        target = hexes[current]
        mark = time.monotonic()
        t_write = time.time()
        write_theme_file(themes_dir, theme_file_text(looks[current]))
        hit = phone_log.wait_at(re.compile(rf"terminal theme of .*background {target}", re.I), THEME_FILE_WAIT, since=mark)
        if not hit:
            ok = False
            note(f"- theme-file sample {i + 1}: TIMEOUT, no phone terminal theme with background {target} in {THEME_FILE_WAIT} s")
            break
        t_phone = log_time(hit[1].string) or (time.time() - (time.monotonic() - hit[0]))
        sent = mac_log.wait_at(re.compile(rf"appearance to hostd: .*terminal background {target}", re.I), 5, since=mark)
        t_sent = log_time(sent[1].string) if sent else None
        samples.append([i + 1, target, (t_phone - t_write) * 1000, (t_sent - t_write) * 1000 if t_sent else None,
                        None, t_write])
    if samples and ok:
        shot = phone_shot("theme-file-phone")
        bmp = os.path.join(out, "theme-file-phone.bmp")
        subprocess.run(simctl + ["io", udid, "screenshot", "--type=bmp", bmp], capture_output=True)
        share = terminal_share(bmp, [hexes[current], hexes[1 - current]]) if os.path.isfile(bmp) else None
        if os.path.isfile(bmp):
            os.unlink(bmp)
        if share is None:
            note(f"- theme-file last screen: {shot}; background pixels not checked (no BMP screenshot)")
        else:
            matches = share[0] >= 0.05 and share[0] > share[1]
            ok = ok and matches
            note(f"- theme-file last screen: {shot}; {share[0]:.0%} of sampled pixels are {hexes[current]}, "
                 f"{share[1]:.0%} the other look's {hexes[1 - current]}: {'PASS' if matches else 'FAIL'}")

    # hostd's publish of each change (its own log, UTC, read once the samples are in).
    published = hostd_appearance_lines(support)
    with open(os.path.join(out, "hostd-appearance.log"), "w") as f:
        f.writelines(redact(line) for _, _, line in published)
    for sample in samples:
        hop = next((t for t, bg, _ in published if bg == sample[1].lower() and t >= sample[5] - 0.05), None)
        sample[4] = (hop - sample[5]) * 1000 if hop else None
    if samples:
        phone_ms = [s[2] for s in samples]
        note(f"- theme-file repaint: n={len(phone_ms)} min {min(phone_ms):.0f} ms, median "
             f"{percentile(phone_ms, 0.5):.0f} ms, p95 {percentile(phone_ms, 0.95):.0f} ms"
             f"{'' if ok and len(samples) == THEME_FILE_SAMPLES else ' (FAIL)'}")
        for name, column in (("Mac sent to hostd", 3), ("hostd published", 4)):
            values = [s[column] for s in samples if s[column] is not None]
            note(f"- theme-file hop, save to {name}: " + (
                f"n={len(values)} min {min(values):.0f} ms, median {percentile(values, 0.5):.0f} ms, p95 "
                f"{percentile(values, 0.95):.0f} ms" if values else "no timestamps read"))
        note("- theme-file samples (save to Mac sent / hostd published / phone, ms): " + "; ".join(
            f"{s[0]} {s[1]} {'-' if s[3] is None else f'{s[3]:.0f}'}/{'-' if s[4] is None else f'{s[4]:.0f}'}/{s[2]:.0f}"
            for s in samples))
    if not ok:
        return False

    # A refused value, then a half-written file: the phone keeps the last good background, and the
    # Mac's settings notice (its toast) names the theme file.
    good = hexes[current]
    other = re.compile(rf"terminal theme of .*background (?!{good})#[0-9a-fA-F]{{6}}", re.I)
    file_label = f"themes/{THEME_FILE_NAME}.json"
    bad = [("a refused appearance.accent \"purple\"", theme_file_text({**looks[current], "appearance.accent": "purple"})),
           ("a half-written file", theme_file_text(looks[current])[:20])]
    results, fallback_ok, seen = [], True, set()
    # The refusal toast is off by default since #57694 (Leo 2026-11-25: refusals show at their Settings
    # row, not as a popup); this leg turns it on in its own tagged app (Debug Settings'
    # settings.diagnosticToast) so the notice's text can be read, and puts the default back after.
    # The tunable store registers on its first use (Debug Settings or `activate`); a set before it
    # would not reach the toast's read.
    rpc("debug.tunables", {"action": "activate"}, timeout=5)
    toast_on = rpc("debug.tunables", {"action": "set", "key": "settings.diagnosticToast", "value": "untilClosed"}, timeout=5)
    if not (isinstance(toast_on, dict) and toast_on.get("value") == "untilClosed"):
        results.append(f"debug.tunables set settings.diagnosticToast answered {redact(json.dumps(toast_on))[:160]}")
    for what, text in bad:
        mark = time.monotonic()
        write_theme_file(themes_dir, text)
        toasts, others, windows, deadline = set(), set(), 0, time.monotonic() + THEME_FILE_HOLD
        while time.monotonic() < deadline:
            reply = rpc("debug.toast", {}, timeout=5)
            found = (reply.get("windows") or []) if isinstance(reply, dict) else []
            windows = max(windows, len(found))
            for window in found:
                for toast in window.get("toasts") or []:
                    if file_label in str(toast.get("message", "")):
                        toasts.add(str(toast.get("message")))
                    else:
                        others.add(str(toast.get("message", ""))[:120])
            time.sleep(0.5)
        moved = phone_log.wait_at(other, 0, since=mark)
        kept = moved is None
        named = sorted(toasts - seen)  # this save's own notice, not the one before still on screen
        seen |= toasts
        fallback_ok = fallback_ok and kept and bool(named)
        results.append(f"{what}: phone {'kept ' + good if kept else 'MOVED to ' + moved[1].group(0)[-7:]} for "
                       f"{THEME_FILE_HOLD} s; Mac notice {('names it: ' + repr(named[0][:160])) if named else 'NAMES NO FILE'}"
                       # A miss says what the Mac showed instead: no window (a toast waits for a key window) or other toasts.
                       + ("" if named else f" ({windows} window(s); other toasts {redact(str(sorted(others)[:3]))})"))
    write_theme_file(themes_dir, theme_file_text(looks[current]))  # the last good look again
    rpc("debug.tunables", {"action": "set", "key": "settings.diagnosticToast", "value": None}, timeout=5)
    note(f"- theme-file fallback {'PASS' if fallback_ok else 'FAIL'}: " + "; ".join(results))
    return ok and fallback_ok


def log_time(line):
    """The time a compact `log stream` line was logged (both logs come from this host's clock)."""
    m = re.match(r"(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+)", line)
    return time.mktime(time.strptime(m.group(1).split(".")[0], "%Y-%m-%d %H:%M:%S")) + float("0." + m.group(1).split(".")[1]) if m else None


def discovery_ask(mac_log, phone_log, since, status, rpc, note):
    """The phone, signed in and never paired, opened while the Mac runs: hostd sends its pair request
    and the Mac answers it within seconds. Here that answer is the dev auto-approve (its log line), so
    no prompt opens and no row waits; a prompt that opens anyway is a failure. The prompt itself and
    its refusal of a scripted press are review.sh --approve-first's to check."""
    hit = mac_log.wait_at(PAIRED, 60, since=since) or mac_log.wait_at(ASKS, 0, since=since)
    live = phone_log.wait_at(re.compile(r"live data on"), 0, since=since)
    m = hit[1] if hit else None
    # From the logged times, not when `log stream` delivered the lines (it lags by tens of seconds).
    asked_at = log_time(m.string) if m else None
    live_at = log_time(live[1].string) if live else None
    took = asked_at - live_at if asked_at is not None and live_at is not None else None
    dialogs = [d for d in (rpc("debug.dialog").get("dialogs") or []) if d.get("identifier") == "cmux.dialog.iphonePair"]
    approved = bool(m) and PAIRED.search(m.string) is not None
    ok = took is not None and took <= 15 and approved and not dialogs
    note(f"- discovery, pair request: {'phone ' + m.group(1) + (' paired by the dev auto-approve' if approved else ' asked (' + m.group(2) + ')') if m else 'NO request'}"
         f"{f' {took:.1f} s after the phone went live (logged times)' if took is not None else ' (no logged time)' if m else ' in 60 s'}; "
         f"{len(dialogs)} pairing prompt(s) open"
         f" -> {'PASS' if ok else 'FAIL (needs the dev auto-approve within 15 s of the phone going live and no prompt)'}")
    return ok


def host_state_directory(support):
    """The Mac's MobileHostStateDirectory: under the bundle's support folder, or under its account
    namespace's subfolder there (IPhoneHostService stateRoot/<storageNamespace>/cmux-mobile-host), as
    collect() finds paired-devices.json. The one holding paired-devices.json wins; None when absent."""
    found = [d for d in glob.glob(os.path.join(support, "**/cmux-mobile-host"), recursive=True) if os.path.isdir(d)]
    found.sort(key=lambda d: (not os.path.exists(os.path.join(d, "paired-devices.json")), d.count(os.sep), d))
    return found[0] if found else None


def discovery_restart(app, exe, env, out, support, status, phone_log, streams, phone_shot, note):
    """The paired Mac quits; a second identity key is put in its fallback file (what a refused Keychain
    read used to mint) while the phone stays open; the Mac starts again. The phone reconnects by
    itself, the Mac keeps its Keychain key (no `mac_identity_changed`) and sets the file key aside."""
    state = host_state_directory(support)
    if state is None:
        note(f"- discovery, restart: no cmux-mobile-host state directory under {support} -> FAIL")
        return app, False
    app.terminate()  # the exact PID this script started
    try:
        app.wait(30)
    except subprocess.TimeoutExpired:
        app.kill()
        app.wait(15)
    planted = os.path.join(state, "mac-identity")
    with os.fdopen(os.open(planted, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "wb") as f:
        f.write(secrets.token_bytes(32))  # a P-256 private key's raw form: a second identity
    refused_before = len([l for l in phone_log.lines if LINK_REFUSED.search(l)])
    t = time.monotonic()
    restarted = Stream([exe], os.path.join(out, "mac-app-restart.log"), env=env)
    streams.append(restarted)
    connected = wait_for(lambda: status().get("connectedPhones", 0) >= 1, 120, every=1)
    took = time.monotonic() - t
    refused = len([l for l in phone_log.lines if LINK_REFUSED.search(l)]) - refused_before
    aside = os.path.exists(planted + ".superseded") and not os.path.exists(planted)
    ok = bool(connected) and refused == 0 and aside
    note(f"- discovery, restart with a second identity key in the file: phone "
         f"{'reconnected %.0f s after the Mac started' % took if connected else 'NOT reconnected in 120 s'} "
         f"with no action on it; phone refusals mac_identity_changed/bad_mac_proof: {refused}; file key "
         f"{'set aside as mac-identity.superseded' if aside else 'NOT set aside'}; phone {phone_shot('phone-after-restart')}"
         f" -> {'PASS' if ok else 'FAIL'}")
    return restarted.proc, ok


RECONNECT_BOUND = 30  # seconds after the link comes back that the phone may take to reattach


def app_tree(pid):
    """PID and its children (the Mac app and its cmux-mobile-host, which holds the phone's link)."""
    rows = subprocess.run(["/bin/ps", "-A", "-o", "pid=,ppid="], capture_output=True, text=True).stdout.split("\n")
    kids = [int(r.split()[0]) for r in rows if len(r.split()) == 2 and r.split()[1] == str(pid)]
    return [pid] + kids


def reconnect_after_drop(app, drops, simctl, udid, out, status, phone_log, phone_shot, note):
    """cmux#56894's redial, on a phone: for each of DROPS seconds the paired Mac app and its children (hostd)
    are frozen (SIGSTOP: every socket stays open and silent, as a dead Wi-Fi or a stalled relay looks to the
    phone), then resumed. Nothing touches the phone. It passes when, within RECONNECT_BOUND s of the resume,
    the Mac lists the phone connected again and, if the phone began a new dial during the drop, that dial
    reached a fresh mark (CONNECT_FRESH). simctl records the phone's screen for the whole leg."""
    video = os.path.join(out, "reconnect-after-drop.mp4")
    rec = subprocess.Popen(simctl + ["io", udid, "recordVideo", "--codec=h264", "--force", video],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(2)  # recordVideo's first frame
    ok_all = True
    try:
        for seconds in drops:
            before = wait_for(lambda: status().get("connectedPhones", 0) >= 1, 30, every=1)
            pids = app_tree(app.pid)
            t_drop = time.monotonic()
            for pid in pids:
                os.kill(pid, signal.SIGSTOP)  # this script's own Mac app and its children only
            try:
                time.sleep(seconds)
            finally:
                for pid in pids:
                    try:
                        os.kill(pid, signal.SIGCONT)
                    except ProcessLookupError:
                        pass
            t_back = time.monotonic()

            def reattached():
                if status().get("connectedPhones", 0) < 1:
                    return False
                fresh = [m.group(1) for at, line in zip(list(phone_log.times), list(phone_log.lines))
                         if at >= t_drop and (m := TIMING.search(line.rstrip())) and m.group(2) in CONNECT_FRESH]
                started = {m.group(1) for at, line in zip(list(phone_log.times), list(phone_log.lines))
                           if at >= t_drop and (m := TIMING.search(line.rstrip())) and m.group(2) == "dial_start"}
                return not started or bool(started & set(fresh))

            back = wait_for(reattached, RECONNECT_BOUND, every=0.5)
            took = time.monotonic() - t_back
            dials = sorted({m.group(1) for at, line in zip(list(phone_log.times), list(phone_log.lines))
                            if at >= t_drop and (m := TIMING.search(line.rstrip())) and m.group(2) == "dial_start"})
            ok = bool(back)
            ok_all = ok_all and ok
            note(f"- reconnect after a {seconds} s drop (Mac app + hostd SIGSTOP, pids {len(pids)}): connected before "
                 f"{'yes' if before else 'NO'}; phone redials during/after: {', '.join(dials) or 'none (the link held)'}; "
                 f"{'reattached %.1f s after the link came back' % took if ok else 'NOT reattached in %d s' % RECONNECT_BOUND}"
                 f", no tap; phone {phone_shot(f'phone-after-drop-{seconds}s')} -> {'PASS' if ok else 'FAIL'}")
    finally:
        rec.send_signal(signal.SIGINT)  # recordVideo writes the file's index on SIGINT
        try:
            rec.wait(30)
        except subprocess.TimeoutExpired:
            rec.kill()
    note(f"- reconnect recording: {os.path.basename(video) if os.path.exists(video) else 'none (recordVideo failed)'}")
    return ok_all


FLAP_ANCHOR = "com.apple/cmuxflap"  # the stock /etc/pf.conf evaluates anchor "com.apple/*"
FLAP_DWELL = {"udp": 10, "dark": 8}  # seconds each flip keeps the link blocked
FLAP_MODES = {"udp": "UDP blocked (Wi-Fi gone, TCP relay up)", "dark": "all blocked (short outage)"}
# The phone's link library logs each handshake initiation it sends (new, repeated, resent) and each one
# answered at debug (cmux-mobile-link dial/wireguard.rs); answers lost = sent - answered, #63296's terms.
FLAP_LINK_LOG = "info,cmux_mobile_link::dial=debug"
HS_SENT = re.compile(r"WireGuard (sends a handshake initiation|repeats an unanswered handshake initiation"
                     r"|resends its handshake initiation)")
HS_NEW = re.compile(r"WireGuard sends a handshake initiation")
HS_ANSWERED = re.compile(r"WireGuard hears its handshake initiation answered")
HS_TIME = re.compile(r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(\.\d+)?Z")


def flap_spec(text):
    """`--flaps`: N (1-99) flips, or duration:S,every:A-B (S s of flips, each block and gap A..B s)."""
    if re.fullmatch(r"[1-9][0-9]?", text):
        return {"count": int(text)}
    m = re.fullmatch(r"duration:([1-9][0-9]{1,3}),every:([1-9][0-9]?)-([1-9][0-9]?)", text)
    if not m or int(m.group(2)) > int(m.group(3)):
        raise argparse.ArgumentTypeError(f"--flaps wants N or duration:S,every:A-B, got {text!r}")
    return {"duration_s": int(m.group(1)), "every_s": [int(m.group(2)), int(m.group(3))],
            "seed": secrets.randbelow(1 << 31)}


def handshake_events(path):
    """(wall time, "sent" | "new" | "answered") from the phone's link log, in order."""
    events = []
    try:
        with open(path, errors="replace") as f:
            for line in f:
                m = HS_TIME.search(line[:40])
                if not m:
                    continue
                at = calendar.timegm(time.strptime(m.group(1), "%Y-%m-%dT%H:%M:%S")) + float(m.group(2) or 0)
                if HS_SENT.search(line):
                    events.append((at, "sent"))
                    if HS_NEW.search(line):
                        events.append((at, "new"))
                elif HS_ANSWERED.search(line):
                    events.append((at, "answered"))
    except OSError:
        pass
    return events


def handshake_count(events, start, end):
    sent = sum(1 for at, k in events if start <= at < end and k == "sent")
    answered = sum(1 for at, k in events if start <= at < end and k == "answered")
    return {"sent": sent, "answered": answered, "lost": max(0, sent - answered)}


def pf(*args, stdin=None):
    """`sudo -n pfctl ARGS`: (exit code, stdout + stderr). Never prompts: no sudo is a NOT RUN, not a hang."""
    try:
        done = subprocess.run(["/usr/bin/sudo", "-n", "/sbin/pfctl", *args], input=stdin, capture_output=True,
                              text=True, timeout=30, **({} if stdin is not None else {"stdin": subprocess.DEVNULL}))
        return done.returncode, (done.stdout + done.stderr).strip()
    except (OSError, subprocess.TimeoutExpired) as error:
        return 1, f"{type(error).__name__}: {error}"


def phone_pid(simctl, udid, bundle_id):
    """The simulator app's host pid (simulator processes are host processes), from the sim's launchctl."""
    rows = subprocess.run(simctl + ["spawn", udid, "launchctl", "list"], capture_output=True, text=True,
                          stdin=subprocess.DEVNULL, timeout=30).stdout.splitlines()
    for row in rows:
        parts = row.split()
        if len(parts) >= 3 and f"UIKitApplication:{bundle_id}[" in parts[2] and parts[0].isdigit():
            return int(parts[0])
    return None


def sockets(pids):
    """lsof's internet sockets of PIDS: [(proto, local "ip:port", remote "ip:port" or "", state)]."""
    if not pids:
        return []
    rows = subprocess.run(["/usr/sbin/lsof", "-nP", "-a", "-p", ",".join(map(str, pids)), "-i"],
                          capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=30).stdout.splitlines()
    found = []
    for row in rows[1:]:
        parts = row.split()
        if len(parts) < 9 or parts[7] not in ("TCP", "UDP"):
            continue
        name = parts[8]
        local, _, remote = name.partition("->")
        state = parts[9].strip("()") if len(parts) > 9 else ""
        found.append((parts[7].lower(), local, remote, state))
    return found


def split_host(addr):
    host, _, port = addr.rpartition(":")
    return host.strip("[]"), port


def flap_targets(phone, hostd_pids):
    """What one flip blocks: the phone's remote peers (relay, signaling, LAN; not loopback, not the tailnet,
    which also carries this Mac's own fleet link) and the ports hostd listens on or sends UDP from (the
    phone's direct path to the Mac, loopback included)."""
    peers, ports = set(), set()
    for proto, local, remote, state in sockets([phone] if phone else []):
        if remote:
            host, _ = split_host(remote)
            first = host.split(".")
            if host in ("127.0.0.1", "::1") or host.startswith("fe80") or (
                    len(first) == 4 and first[0] == "100" and 64 <= int(first[1]) < 128):
                continue
            peers.add(host)
    for proto, local, remote, state in sockets(hostd_pids):
        _, port = split_host(local)
        if port.isdigit() and (state == "LISTEN" or proto == "udp"):
            ports.add((proto, int(port)))
    return sorted(peers), sorted(ports)


def flap_rules(mode, peers, ports):
    """The anchor's rules for MODE: "udp" drops UDP to and from the peers and hostd's ports (DNS stays up),
    "dark" drops TCP and UDP both."""
    protos = "udp" if mode == "udp" else "{ tcp udp }"
    rules = []
    for host in peers:
        fam = "inet6" if ":" in host else "inet"
        rules.append(f"block drop quick {fam} proto {protos} from any to {host} port != 53")
        rules.append(f"block drop quick {fam} proto {protos} from {host} port != 53 to any")
    for port in sorted({p for _, p in ports}):
        rules.append(f"block drop quick proto {protos} from any to any port {port}")
        rules.append(f"block drop quick proto {protos} from any port {port} to any")
    return "\n".join(rules) + "\n"


def flap_leg(app, spec, simctl, udid, bundle_id, out, status, phone_log, phone_shot, note, relaunch):
    """Leo's flapping Wi-Fi/cellular path, on the real client path (ask-7a463b923d): FLAPS flips, alternating
    "udp" (UDP to the phone's peers and hostd's ports dropped: Wi-Fi gone, the TCP relay is what is left) and
    "dark" (TCP and UDP dropped: a short outage), each held FLAP_DWELL s through the pf anchor FLAP_ANCHOR,
    then lifted. Each row times lift -> the phone attached again, the reconnect leg's test (the Mac lists it
    connected and any dial begun since the block reached a CONNECT_FRESH mark). The pf drop is real packet
    loss on this host; the interface change is not (the simulator shares the Mac's network stack and never
    sees a Wi-Fi -> cellular path change). Writes flaps.json; teardown always flushes the anchor and releases
    the pf enable token. Without `sudo -n pfctl` it is NOT RUN, never a pass.

    SPEC is {"count": N} (block FLAP_DWELL by mode, then wait for a settled link) or {"duration_s": S,
    "every_s": [A, B]} (Leo's flapping path for S s: each block and each gap after it jittered in A..B s,
    seeded; a reattach slower than its gap is still timed in full, the next block waits for it). Each row
    also counts the phone's WireGuard handshake initiations sent and answered from block to reattach (the
    phone relaunched with its link log on: RELAUNCH(path)); "N of M handshake answers lost" sums them."""
    count, duration = spec.get("count"), spec.get("duration_s")
    lo, hi = spec.get("every_s") or (0, 0)
    rng = random.Random(spec.get("seed"))
    report = {"flaps": spec, "anchor": FLAP_ANCHOR, "fault": "real: pf drops this host's packets; simulated: "
              "the Wi-Fi -> cellular interface change (none in the simulator)", "rows": []}
    path = os.path.join(out, "flaps.json")

    def save():
        with open(path, "w") as f:
            json.dump(report, f, indent=2)

    code, info = pf("-s", "info")
    if code != 0:
        report["not_run"] = f"sudo -n pfctl -s info exited {code}: {info[-300:]}"
        save()
        note(f"- flaps: NOT RUN (no root pf on this host: {redact(info)[-200:]})")
        return False
    code, main_rules = pf("-s", "rules")
    if 'anchor "com.apple/*"' not in main_rules:
        report["not_run"] = "the main pf ruleset does not evaluate com.apple/*: " + main_rules[-300:]
        save()
        note("- flaps: NOT RUN (pf's main ruleset has no com.apple/* anchor, a rule there would not apply)")
        return False
    link_log = os.path.join(out, "phone-link.log")
    relaunch(link_log)
    linked = wait_for(lambda: status().get("connectedPhones", 0) >= 1, 90, every=1)
    note(f"- flaps: phone relaunched with its link log ({FLAP_LINK_LOG}), "
         f"{'attached again' if linked else 'NOT attached in 90 s'}")
    code, enabled = pf("-E")
    token = next((line.split(":", 1)[1].strip() for line in enabled.splitlines() if line.startswith("Token")), None)
    video = os.path.join(out, "flaps.mp4")
    rec = None
    if not duration:  # 30 min of video would outgrow the evidence zip
        rec = subprocess.Popen(simctl + ["io", udid, "recordVideo", "--codec=h264", "--force", video],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(2)
    note(f"| flip | mode | dwell s | Mac saw phone drop | phone redials (transport) | escaped to | reattach s | "
         f"handshake answers lost/sent | result |")
    note("|---|---|---|---|---|---|---|---|---|")
    leg_start = time.time()
    end_at = time.monotonic() + duration if duration else None
    i = 0
    try:
        while (time.monotonic() < end_at) if duration else (i < count):
            i += 1
            mode = "udp" if i % 2 == 1 else "dark"
            if duration:
                dwell, gap = round(rng.uniform(lo, hi), 2), round(rng.uniform(lo, hi), 2)
                before = status().get("connectedPhones", 0) >= 1
            else:
                dwell, gap = FLAP_DWELL[mode], None
                before = wait_for(lambda: status().get("connectedPhones", 0) >= 1, 30, every=1)
                time.sleep(3)  # a settled link, not one still finishing the last flip's dial
            hostd = app_tree(app.pid)[1:]
            phone = phone_pid(simctl, udid, bundle_id)
            peers, ports = flap_targets(phone, hostd)
            rules = flap_rules(mode, peers, ports)
            row = {"flip": i, "mode": mode, "dwell_s": dwell, "gap_s": gap, "connected_before": bool(before),
                   "phone_pid": phone, "peers": peers, "hostd_ports": [f"{p}/{n}" for p, n in ports]}
            if not peers and not ports:
                row.update(result="NOT RUN", why="no phone peers and no hostd ports to block")
                report["rows"].append(row)
                note(f"| {i} | {mode} | - | - | - | - | - | - | NOT RUN (nothing to block) |")
                time.sleep(1)
                continue
            code, loaded = pf("-a", FLAP_ANCHOR, "-f", "-", stdin=rules)
            _, listed = pf("-a", FLAP_ANCHOR, "-s", "rules")
            if code != 0 or "block drop" not in listed:
                row.update(result="NOT RUN", why=f"anchor load exited {code}: {loaded[-200:]}")
                report["rows"].append(row)
                note(f"| {i} | {mode} | - | - | - | - | - | - | NOT RUN (anchor did not load) |")
                time.sleep(1)
                continue
            for host in peers:  # pf keeps established states past a new rule; drop theirs
                pf("-k", "0.0.0.0/0" if ":" not in host else "::/0", "-k", host)
                pf("-k", host)
            if ports:
                pf("-k", "127.0.0.1", "-k", "127.0.0.1")
            t_block, w_block = time.monotonic(), time.time()
            seen_low = False
            while time.monotonic() - t_block < dwell:
                if status().get("connectedPhones", 0) < 1:
                    seen_low = True
                time.sleep(0.5)
            pf("-a", FLAP_ANCHOR, "-F", "all")
            t_back = time.monotonic()

            def marks(step):
                return [(m.group(1), m.group(4)) for at, line in zip(list(phone_log.times), list(phone_log.lines))
                        if at >= t_block and (m := TIMING.search(line.rstrip())) and m.group(2) == step]

            def reattached():
                if status().get("connectedPhones", 0) < 1:
                    return False
                fresh = {a for step in CONNECT_FRESH for a, _ in marks(step)}
                started = {a for a, _ in marks("dial_start")}
                return not started or bool(started & fresh)

            back = wait_for(reattached, RECONNECT_BOUND, every=0.25)
            took = time.monotonic() - t_back
            w_back = time.time()
            if gap is not None and (rest := gap - took) > 0:
                time.sleep(rest)  # the link stays up for its jittered gap; a slower reattach ate it
            time.sleep(0.5)  # the log line of an answer at reattach reaches the file
            hs = handshake_count(handshake_events(link_log), w_block, w_back)
            dials = marks("dial_start")
            after_peers, _ = flap_targets(phone_pid(simctl, udid, bundle_id), app_tree(app.pid)[1:])
            escaped = sorted(set(after_peers) - set(peers))
            held = not dials and not seen_low
            ok = bool(back)
            row.update(mac_saw_drop=seen_low, dials=[f"{a} {d}".strip() for a, d in dials], escaped_to=escaped,
                       reattach_s=round(took, 2) if ok else None, held=held, handshakes=hs,
                       gap_overrun=gap is not None and took > gap, result="PASS" if ok else "FAIL")
            report["rows"].append(row)
            save()
            note(f"| {i} | {mode} | {dwell} | {'yes' if seen_low else 'no'} | "
                 f"{'; '.join(f'{a} {d}'.strip()[:60] for a, d in dials) or 'none (link held)'} | "
                 f"{', '.join(escaped) or '-'} | {'%.2f' % took if ok else '>%d' % RECONNECT_BOUND} | "
                 f"{hs['lost']}/{hs['sent']} | "
                 f"{'PASS' if ok else 'FAIL'}{' (held)' if held and ok else ''} |")
    finally:
        pf("-a", FLAP_ANCHOR, "-F", "all")
        if token:
            pf("-X", token)
        if rec:
            rec.send_signal(signal.SIGINT)
            try:
                rec.wait(30)
            except subprocess.TimeoutExpired:
                rec.kill()
        _, left = pf("-a", FLAP_ANCHOR, "-s", "rules")
        report["teardown"] = {"anchor_rules_left": left, "token_released": bool(token)}
        save()
    timed = [r["reattach_s"] for r in report["rows"] if r.get("reattach_s") is not None]
    ran = [r for r in report["rows"] if r.get("result") in ("PASS", "FAIL")]
    for scope, rows in (("all", ran), ("udp", [r for r in ran if r["mode"] == "udp"]),
                        ("dark", [r for r in ran if r["mode"] == "dark"]),
                        ("redialed", [r for r in ran if not r.get("held")])):
        vals = [r["reattach_s"] for r in rows if r.get("reattach_s") is not None]
        if vals:
            report.setdefault("summary", {})[scope] = {"n": len(vals), "p50": round(percentile(vals, 0.5), 2),
                                                        "p95": round(percentile(vals, 0.95), 2), "max": round(max(vals), 2),
                                                        "fails": sum(1 for r in rows if r["result"] == "FAIL")}
        if rows:
            sent = sum(r["handshakes"]["sent"] for r in rows)
            lost = sum(r["handshakes"]["lost"] for r in rows)
            report.setdefault("summary", {}).setdefault(scope, {"n": 0}).update(
                handshakes_sent=sent, handshake_answers_lost=lost)
    events = handshake_events(link_log)
    report["handshakes_leg"] = handshake_count(events, leg_start, time.time())
    report["handshake_log"] = ("counted" if any(k == "new" for _, k in events) else
                               "NOT MEASURED: no 'sends a handshake initiation' line in phone-link.log "
                               "(a build before the counter, or the link log did not start)")
    save()
    hs_ok = report["handshake_log"] == "counted"
    for scope, s in (report.get("summary") or {}).items():
        lost = (f"; {s['handshake_answers_lost']} of {s['handshakes_sent']} handshake answers lost"
                if hs_ok and "handshakes_sent" in s else "")
        if "p50" in s:
            note(f"- flaps {scope}: n {s['n']}, reattach p50 {s['p50']} s, p95 {s['p95']} s, max {s['max']} s, "
                 f"fails {s['fails']}{lost}")
        elif lost:
            note(f"- flaps {scope}: none reattached{lost}")
    leg = report["handshakes_leg"]
    note("- flaps handshakes over the whole leg: " + (f"{leg['lost']} of {leg['sent']} handshake answers lost"
         if hs_ok else report["handshake_log"]))
    note(f"- flaps: {len(ran)}/{count or i} ran" + (f" over {duration} s, blocks and gaps {lo}-{hi} s "
         f"(seed {spec['seed']}), {sum(1 for r in ran if r.get('gap_overrun'))} reattached past their gap"
         if duration else "") + f", {len(timed)} reattached; flaps.json, "
         f"{os.path.basename(video) if os.path.exists(video) else 'no recording'}")
    return len(ran) == (count or len(ran)) and bool(ran) and all(r["result"] == "PASS" for r in ran)


def random_file(path, size):
    """`size` random bytes (incompressible, as a video is), written 1 MiB at a time."""
    with open(path, "wb") as f:
        left = size
        while left:
            f.write(os.urandom(min(left, 1 << 20)))
            left -= min(left, 1 << 20)


def upload_leg(simctl, udid, bundle_id, phone_env, root, mac_name, size=UPLOAD_BYTES, random_bytes=False, wait=300,
               relay_only=False, block_udp=False):
    """The phone streams a sparse ~150 MB file (or `size` random bytes) to the Mac with its own LinkUpload
    (UploadProbe, a DEBUG launch argument), over a relay-only or UDP-blocked link when asked (the app's
    developer options, as launch arguments); (passed, summary line). The stored file must match byte for byte."""
    data = subprocess.run(simctl + ["get_app_container", udid, bundle_id, "data"],
                          check=True, capture_output=True, text=True).stdout.strip()
    source = os.path.join(data, "tmp", UPLOAD_NAME)
    result_path = os.path.join(data, "Documents", "upload-probe.json")
    os.makedirs(os.path.dirname(source), exist_ok=True)
    if os.path.exists(result_path):
        os.unlink(result_path)
    (random_file if random_bytes else sparse_file)(source, size)
    try:
        want = sha256(source)
        args = ["-CmuxMobileUploadProbe", source, "-CmuxMobileUploadProbeCwd", root]
        if mac_name:
            args += ["-CmuxMobileUploadProbeMac", mac_name]
        if relay_only:
            args += ["-cmuxMobile.dev.relayOnly", "YES"]
        if block_udp:
            args += ["-cmuxMobile.dev.blockUDP", "YES"]
        subprocess.run(simctl + ["terminate", udid, bundle_id], capture_output=True)
        subprocess.run(simctl + ["launch", udid, bundle_id] + args, env=phone_env, check=True, capture_output=True)
        # Bounded wait on the app's own result file (no event reaches this script for it).
        if not wait_for(lambda: os.path.exists(result_path), wait, every=2):
            # How far it got: the bytes the Mac holds under the attachments folder (a partial file included).
            held = sum(os.path.getsize(p) for p in glob.glob(os.path.join(root, ".cmux", "**"), recursive=True)
                       if os.path.isfile(p))
            return False, (f"FAIL: no upload-probe.json in {wait} s (the probe waits for a served link to {mac_name!r}); "
                           f"the Mac holds {held:,} of {size:,} bytes under .cmux")
        result = json.load(open(result_path))
    finally:
        os.unlink(source)
    took, grew = result.get("seconds", 0), result.get("footprintPeak", 0) - result.get("footprintBefore", 0)
    if "path" not in result:
        return False, f"FAIL: the Mac refused it: {result.get('error')}: {result.get('message')}"
    stored = result["path"]
    folder = os.path.dirname(stored)
    checks = {
        "in <cwd>/.cmux/attachments/phone-<session>/": os.path.dirname(folder) == os.path.join(root, ".cmux", "attachments")
        and os.path.basename(folder).startswith("phone-"),
        "same size and SHA-256": os.path.isfile(stored) and sha256(stored) == want,
        f"footprint grew < {upload_footprint_limit(size) >> 20} MiB": grew < upload_footprint_limit(size),
    }
    failed = [name for name, ok in checks.items() if not ok]
    return not failed, (f"{'PASSED' if not failed else 'FAIL: ' + ', '.join(failed)}; {size:,} {'random' if random_bytes else 'sparse'} bytes"
                        f"{', relay only' if relay_only else ''}{', UDP blocked' if block_udp else ''}, sha256 "
                        f"{want[1][:16]}..., in {took:.1f} s ({size / max(took, 1e-9) / 1e6:.2f} MB/s); stored at .../{os.path.relpath(stored, root)}; app footprint "
                        f"{result.get('footprintBefore', 0) >> 20} MiB before, +{grew >> 20} MiB at its peak")


FILES_NOTES_BYTES = 5 << 20   # the text file opened twice
FILES_UPLOAD_BYTES = 256 << 20  # the upload cut twice: big enough that a cut lands before it ends on one Mac
FILES_EXTRA = 50              # more files in the folder, for the listing


def _files_png(side=256):
    """A valid RGB PNG (a gradient), built here: the rig has no image file of its own."""
    rows = b"".join(b"\x00" + bytes(v for x in range(side) for v in (x, y, (x + y) // 2)) for y in range(side))

    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", side, side, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def _files_pdf():
    """A valid one-page PDF with one line of text."""
    stream = b"BT /F1 24 Tf 72 720 Td (cmux files leg) Tj ET"
    objects = [b"<< /Type /Catalog /Pages 2 0 R >>", b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
               b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R "
               b"/Resources << /Font << /F1 5 0 R >> >> >>",
               b"<< /Length %d >>\nstream\n" % len(stream) + stream + b"\nendstream",
               b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"]
    out, offsets = b"%PDF-1.4\n", []
    for i, body in enumerate(objects, 1):
        offsets.append(len(out))
        out += b"%d 0 obj\n" % i + body + b"\nendobj\n"
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objects) + 1)
    out += b"".join(b"%010d 00000 n \n" % o for o in offsets)
    return out + b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objects) + 1, xref)


def _files_notes(path, word):
    """FILES_NOTES_BYTES of text lines carrying `word` (two versions of one size differ in every line)."""
    line = (f"{word} " * 16).encode()[:79] + b"\n"
    with open(path, "wb") as f:
        f.write(line * (FILES_NOTES_BYTES // len(line)))


def has_files_probe():
    """Whether this ref's app has the DEBUG files probe (FilesProbe.swift): the leg runs only there."""
    return os.path.exists(os.path.join(ROOT, "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/FilesProbe.swift"))


def files_leg(simctl, udid, bundle_id, phone_env, root, mac_name, out, phone_shot, note, wait=900):
    """The phone's own file code against the paired Mac (FilesProbe, a DEBUG launch argument), over the real link:
    the folder's listing; an image, a PDF and a 5 MB text file previewed; the text opened again (a kept copy:
    no file bytes cross the link), rewritten on the Mac at the same size and opened twice more (read again
    with the new bytes, then kept); a small upload; a 256 MB upload whose link the probe closes at 30% and
    70% (it goes on from what the Mac holds, the stored file matches, no part is left); the sign-out hook,
    after which the text is read from the Mac again. simctl records the phone for the whole leg; the probe's
    steps are files-probe.json in the artifacts."""
    if not has_files_probe():
        note("- files: FAIL, this ref has no FilesProbe.swift")
        return False
    data = subprocess.run(simctl + ["get_app_container", udid, bundle_id, "data"],
                          check=True, capture_output=True, text=True).stdout.strip()
    documents = os.path.join(data, "Documents")
    result_path, mark = os.path.join(documents, "files-probe.json"), os.path.join(documents, "files-probe-changed")
    source = os.path.join(data, "tmp", "files-probe-upload.bin")
    for d in (documents, os.path.dirname(source), root):
        os.makedirs(d, exist_ok=True)
    for stale in (result_path, mark):
        if os.path.exists(stale):
            os.unlink(stale)
    notes = os.path.join(root, "notes.txt")
    _files_notes(notes, "before")
    open(os.path.join(root, "pic.png"), "wb").write(_files_png())
    open(os.path.join(root, "doc.pdf"), "wb").write(_files_pdf())
    for i in range(FILES_EXTRA):
        open(os.path.join(root, f"file-{i:02d}.txt"), "w").write(f"file {i}\n")
    first, png, pdf = sha256(notes), sha256(os.path.join(root, "pic.png")), sha256(os.path.join(root, "doc.pdf"))
    random_file(source, FILES_UPLOAD_BYTES)
    want_upload = sha256(source)
    video = os.path.join(out, "files-leg.mp4")
    rec = subprocess.Popen(simctl + ["io", udid, "recordVideo", "--codec=h264", "--force", video],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(2)  # recordVideo's first frame

    def read():
        try:
            return json.load(open(result_path))
        except (OSError, ValueError):
            return {}
    second = first
    try:
        subprocess.run(simctl + ["terminate", udid, bundle_id], capture_output=True)
        subprocess.run(simctl + ["launch", udid, bundle_id, "-CmuxMobileFilesProbe", root, "-CmuxMobileFilesProbeMac",
                                 mac_name, "-CmuxMobileFilesProbeUpload", source],
                       env=phone_env, check=True, capture_output=True)
        # Bounded waits on the app's own result file (no event reaches this script for it).
        if wait_for(lambda: read().get("phase") in ("change-it", "done"), wait, every=1):
            note(f"- files: the phone after its first opens {phone_shot('files-opened')}")
            _files_notes(notes, "after")
            second = sha256(notes)
            open(mark, "w").write("changed\n")
            wait_for(lambda: read().get("phase") == "done", wait, every=2)
        result = read()
        note(f"- files: the phone at the end {phone_shot('files-done')}")
    finally:
        rec.send_signal(signal.SIGINT)  # recordVideo writes the file's index on SIGINT
        try:
            rec.wait(30)
        except subprocess.TimeoutExpired:
            rec.kill()
        os.unlink(source)
    json.dump(result, open(os.path.join(out, "files-probe.json"), "w"), indent=1)
    steps = {s.get("step"): s for s in result.get("steps", [])}

    def step(name):
        return steps.get(name) or {}

    def opened(name, want, moved):
        s = step(name)
        return (s.get("shown") == "text" and (s.get("size"), s.get("sha256")) == want
                and (s.get("linkBytes", -1) >= want[0] if moved else s.get("linkBytes", -1) == 0))
    small, cut = step("upload-small").get("path", ""), step("upload-cut")
    stored = cut.get("path", "")
    resumed = cut.get("resumedAt") or []
    parts = [os.path.join(d, f) for d, _, fs in os.walk(root) for f in fs if f.endswith(".part")]
    same_folder = [f for f in (os.listdir(os.path.dirname(stored)) if os.path.isfile(stored) else []) if f.startswith("big")]
    checks = {
        "probe finished": result.get("phase") == "done",
        f"listing has the {FILES_EXTRA + 3} files": step("list").get("entries", 0) >= FILES_EXTRA + 3 and not step("list").get("error"),
        "image preview is the Mac's bytes": step("image").get("shown") == "image" and step("image").get("size") == png[0],
        "pdf preview is the Mac's bytes": step("pdf").get("shown") == "pdf" and (step("pdf").get("size"), step("pdf").get("sha256")) == pdf,
        "first open reads the whole text": opened("open-1", first, True),
        "second open moves no file bytes": opened("open-2", first, False),
        "after the Mac's file changed: the new bytes, read again": second != first and opened("open-3-changed", second, True),
        "then kept again": opened("open-4", second, False),
        "small upload stored": os.path.isfile(small) and open(small, "rb").read() == b"a small note from the phone\n",
        "cut upload stored with the same size and SHA-256": os.path.isfile(stored) and sha256(stored) == want_upload,
        "both cuts happened": cut.get("cutsLeft") == 0 and len(resumed) >= 3,
        "each new link went on from what the Mac held": len(resumed) >= 3 and 0 < resumed[1] <= resumed[2] < want_upload[0],
        # A new link starts at what the Mac holds, which is less than the phone had sent: the only steps back.
        "progress went back only where a new link started": cut.get("forward", 99) <= max(len(resumed) - 1, 0),
        "one stored file, no part left": len(same_folder) == 1 and not parts,
        "after the sign-out hook the text is read again": opened("open-after-clear", second, True),
    }
    for name in ("list", "image", "pdf", "open-1", "open-2", "open-3-changed", "open-4", "upload-small", "upload-cut",
                 "open-after-clear"):
        s = step(name)
        extra = (f", {s['entries']} entries in {s.get('bytes', 0):,} bytes" if "entries" in s else
                 f", {s.get('linkBytes', 0):,} file bytes over the link" if "linkBytes" in s else
                 f", went on at {', '.join(f'{r:,}' for r in s.get('resumedAt', []))}" if "resumedAt" in s else "")
        note(f"- files: {name}: {s.get('seconds', 0):.3f} s{extra}"
             + (f"; error {redact(str(s.get('error')))[:200]} {redact(str(s.get('message', '')))[:200]}" if s.get("error") else "")
             if s else f"- files: {name}: did not run")
    failed = [name for name, ok in checks.items() if not ok]
    note(f"- files: {'PASS' if not failed else 'FAIL: ' + '; '.join(failed)} ({len(checks) - len(failed)}/{len(checks)} checks; "
         f"files-probe.json, {os.path.basename(video) if os.path.exists(video) else 'no recording'})")
    return not failed


# A run's own tag: cmux-next-ios-sim.sh's step (`iospair-<sha8>-<pid>`, its PID in it) or an always-on pair's
# (scripts/ios-live host.sh pair_tag, `livepair-<host>-<n>`: one per pair, built and held under that pair's drive lock).
OWN_TAG = re.compile(r"iospair-[0-9a-f]+-\d+|livepair-[a-z0-9-]+-\d+")


def step_tag(app):
    """(bundle id, tag, LSEnvironment) of the run's own tagged Mac app (OWN_TAG), so every path named by the tag or
    bundle id is this run's."""
    info = plistlib.load(open(os.path.join(app, "Contents/Info.plist"), "rb"))
    ls_env = {k: str(v) for k, v in (info.get("LSEnvironment") or {}).items()}
    bundle, tag = info.get("CFBundleIdentifier", ""), ls_env.get("CMUX_TAG", "")
    if not OWN_TAG.fullmatch(tag) or not bundle.startswith("com.cmuxterm.app.debug."):
        raise SystemExit(f"the Mac app is not this step's tagged build ({bundle!r}, CMUX_TAG {tag!r})")
    return bundle, tag, ls_env


def no_data_protection_keychain(app):
    """reload.sh signs the tagged app ad hoc with no entitlements, so it can't reach the data-protection
    Keychain (no application identifier or access group). Its tokens go to the file fallback, and
    the pairing seal and relay secrets are never stored. Everything it can store is then in the file
    Keychain, which `forget_keychain` reaches. An app signed with those entitlements would leave items
    only it can delete, so the run refuses it."""
    out = subprocess.run(["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", app],
                         capture_output=True, text=True).stdout
    for key in ("keychain-access-groups", "com.apple.application-identifier", "com.apple.developer.team-identifier"):
        if key in out:
            raise SystemExit(f"the Mac app is signed with {key}: its data-protection Keychain items would outlive the run")


def forget_tag(app, keychain=None, named=None):
    """Everything the tagged app and reload.sh leave for this tag, by exact path (the one list both cleanup
    paths use): the app's settings, support, auth file fallback, run markers and defaults; the daemon's
    tag state and socket; the isolated Chief home; reload.sh's log and last-socket markers; the debug
    socket and log; the iPhone link journal; the Keychain items. Home paths are tried under $HOME (a step
    runs with its own) and the account home (reload.sh's markers, the app's FileManager home). The rig
    passes its own RigKeychain and step_tag answer (`named`), read before the app ran, so a bundle
    replaced or removed during the run still gets its keychain put back."""
    bundle, tag, ls_env = named or step_tag(app)
    # First, so no later cleanup step (a hung cfprefsd, an error) can keep the account's search list
    # and default keychain changed: the run's own keychain and its items go, the user's list and default back.
    try:
        (keychain or RigKeychain(app, bundle, tag)).end()
    finally:
        _forget_tag_files(app, bundle, tag, ls_env)


def _reload_log_path(tag):
    """reload.sh's log for TAG, as scripts/lib/reload-log-path.sh names it (a folder of this account's own). The
    helper only prints a path (id, tr, sed), so it takes no time limit."""
    try:
        return subprocess.run([os.path.join(ROOT, "scripts/lib/reload-log-path.sh"), tag], capture_output=True,
                              text=True, check=True, stdin=subprocess.DEVNULL).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return ""  # nothing to remove: the folder is this run's account's, and the next reload empties the log


def _forget_tag_files(app, bundle, tag, ls_env):
    """forget_tag's files, folders and defaults domain (see there)."""
    slug = re.sub(r"[^a-z0-9]+", "-", bundle[len("com.cmuxterm.app.debug."):].lower()).strip("-")
    safe = re.sub(r"[^A-Za-z0-9.-]", "_", bundle)  # CrashReportWriter.safe
    homes = {os.path.expanduser("~"), pwd.getpwuid(os.getuid()).pw_dir}
    dirs, files = [], [_reload_log_path(tag), f"/tmp/cmux-debug-{tag}.sock", f"/tmp/cmux-debug-{tag}.log",
                       f"/tmp/cmux-next-irx-journal-{tag}.jsonl", f"/tmp/cmux-dev-{slug}-last-socket-path"]
    sock = ls_env.get("CMUX_SOCKET_PATH", "")
    if tag in os.path.basename(sock):
        files.append(sock)
    for home in homes:
        support = os.path.join(home, "Library/Application Support")
        dirs += [os.path.join(support, bundle), os.path.join(support, "cmux", bundle),
                 os.path.join(support, "cmux-next/tags", tag), os.path.join(support, "cmux/tags", tag),
                 os.path.join(support, "cmux-next", safe),
                 os.path.join(home, ".cmux/chief/isolated", tag)]
        files += [os.path.join(support, f"cmux/cmuxd-dev-{tag}.sock"),
                  os.path.join(support, f"cmux/dev-{slug}-last-socket-path"),
                  os.path.join(home, f".local/state/cmux/dev-{slug}-last-socket-path"),
                  os.path.join(home, "Library/Preferences", f"{bundle}.plist")]
    # Through cfprefsd first, so a cached domain is not written back after the file goes.
    try:
        subprocess.run(["/usr/bin/defaults", "delete", bundle], capture_output=True, stdin=subprocess.DEVNULL, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        pass  # the plist file goes below either way
    for path in dirs:
        shutil.rmtree(path, ignore_errors=True)
    for path in files:
        if os.path.lexists(path):
            try:
                os.unlink(path)
            except OSError:
                pass


def forget_keychain(bundle, keychain):
    """This run's file-Keychain items in the rig's own `keychain` only (never the account's): the Stack
    tokens (`<bundle>.auth`, CloudConfiguration), the iPhone host's identity
    (`<bundle>.iphone-host.identity`, MobileHostMacIdentity) and the device hub's keys
    (`<bundle>.device-hub`, DeviceKeychain), by their exact services; the bundle id is this tag's own.
    Every item of a service goes (one per account). RigKeychain.end() runs it before it deletes the
    keychain, so the items go even if that delete fails."""
    for service in (f"{bundle}.auth", f"{bundle}.iphone-host.identity", f"{bundle}.device-hub"):
        for _ in range(32):  # bounded: delete-generic-password removes one item per call
            try:
                if subprocess.run(["/usr/bin/security", "delete-generic-password", "-s", service, keychain],
                                  capture_output=True, stdin=subprocess.DEVNULL, timeout=30).returncode != 0:
                    break
            except (OSError, subprocess.TimeoutExpired):
                break


class RigKeychain:
    """The run's own file keychain, so no Keychain call of the app reaches the account's keychains or asks
    to create a login keychain (see the module doc). start() records the user domain's search list and
    default keychain in a 0600 state file next to the tagged app (before changing anything), creates
    `rig.keychain-db` there with a random password (in argv only, never in a file or log; the keychain is
    unlocked with no lock timeout and deleted at the end), puts it first in the search list and makes it
    the default. end() is idempotent and runs from forget_tag (the rig's finally, and the sim script's
    EXIT for a run cut short): the list and the default go back as recorded (a default that was unset
    is unset again), the run's items and the keychain are deleted, and the list and default are read
    back; the record is deleted only when they match it, so a failed restore is tried again by the
    next end(). Every call is bounded.

    The rig's own keychain is never the account's: start() leaves its path out of the list and default it
    records, and end() out of a record that holds it. Its folder sits in the app's DerivedData, which a
    rebuild or a clear removes while the HOME's search list still names it; the next start() recorded that
    path as the account's, and end() could never put it back, so every hold after it refused (a pair-host mini's pair
    1, 2026-12-06). A record whose run is gone (no live pid) is ended before a new start() sets one up."""

    NO_DEFAULT = "A default keychain could not be found"

    def __init__(self, app, bundle=None, label=None):
        # The pair rig's tagged app names its own bundle and tag; another fleet step's app (the Cloud MVP
        # readback's side copy, cloud-mvp-nightly-readback.py) passes its bundle id and a label.
        if bundle is None:
            bundle, label, _ = step_tag(app)
        self.bundle = bundle
        self.dir = os.path.join(os.path.dirname(os.path.realpath(app)), f"pair-rig-keychain-{label}")
        self.path = os.path.join(self.dir, "rig.keychain-db")
        self.state = os.path.join(self.dir, "state.json")
        self.held_by = None  # the live pid start() found holding this tag's keychain: end() leaves that run's alone

    @staticmethod
    def _security(*argv):
        """(exit code, stdout, stderr); -1 when it did not run or timed out."""
        try:
            r = subprocess.run(["/usr/bin/security", *argv], capture_output=True, text=True, errors="replace",
                               stdin=subprocess.DEVNULL, timeout=30)
            return r.returncode, r.stdout, r.stderr
        except (OSError, subprocess.TimeoutExpired) as error:
            return -1, "", f"{error}"

    @staticmethod
    def _lines(out):
        """The paths `security` prints, one quoted path a line, canonical (a /tmp path prints as /private/tmp)."""
        return [os.path.realpath(p) for p in (line.strip().strip('"') for line in out.splitlines()) if p]

    @classmethod
    def _search(cls):
        """The user domain's search list, or None when it could not be read."""
        code, out, _ = cls._security("list-keychains", "-d", "user")
        return cls._lines(out) if code == 0 else None

    @classmethod
    def _default(cls):
        """(read, path): the user domain's default keychain; path None only when `security` says there is none."""
        code, out, err = cls._security("default-keychain", "-d", "user")
        paths = cls._lines(out)
        if code == 0 and len(paths) == 1:
            return True, paths[0]
        return (cls.NO_DEFAULT in err or cls.NO_DEFAULT in out), None

    def start(self):
        # Only a step's own HOME (build-fleet buildEnv: HOME=<job>/home, one per run): its keychain
        # preferences are this run's alone, so no other run or person can see or undo what it sets.
        home = os.path.realpath(os.path.expanduser("~"))
        if home == os.path.realpath(pwd.getpwuid(os.getuid()).pw_dir):
            raise SystemExit("the rig's keychain needs the step's own HOME, not the account's: "
                             "run pair-e2e through cmux-ci")
        # The preferences folder of this HOME (a step's own HOME has none): without it `security` reports
        # success for -s and keeps nothing (macOS 27, 2026-10-29), and the app still has no default.
        os.makedirs(os.path.expanduser("~/Library/Preferences"), mode=0o700, exist_ok=True)
        search = self._search()
        read, default = self._default()
        if search is None or not read:  # never record a guess as the account's state
            raise SystemExit("security could not read the user search list or default keychain; "
                             "the rig's keychain is not set up")
        search, default = self._without_own(search, default)
        if os.path.exists(self.state):  # a run of this tag set it up: never record its keychain as the user's
            self.held_by = self._owner()
            if self.held_by:
                raise SystemExit(f"{self.state} exists: the rig's keychain of this tag is held by pid {self.held_by}")
            # Its run is gone (killed, or its teardown failed): put the list and default back as it recorded them.
            if not self.end():
                raise SystemExit(f"{self.state} exists: the rig's keychain of a run that is gone could not be put back")
            search, (read, default) = self._search(), self._default()
            if search is None or not read:
                raise SystemExit("security could not read the user search list or default keychain; "
                                 "the rig's keychain is not set up")
            search, default = self._without_own(search, default)
        os.makedirs(self.dir, mode=0o700, exist_ok=True)
        with os.fdopen(os.open(self.state, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as f:
            json.dump({"search": search, "default": default, "pid": os.getpid()}, f)
        password = secrets.token_urlsafe(24)
        for argv in (("create-keychain", "-p", password, self.path), ("set-keychain-settings", self.path),
                     ("unlock-keychain", "-p", password, self.path),
                     ("list-keychains", "-d", "user", "-s", self.path, *search),
                     ("default-keychain", "-d", "user", "-s", self.path)):
            code, _, _ = self._security(*argv)
            if code != 0:  # names the subcommand only: argv holds the password
                raise SystemExit(f"security {argv[0]} failed ({code}); the rig's keychain is not set up")
        now, (_, now_default) = self._search(), self._default()
        if not now or now[0] != self.path or now_default != self.path:
            raise SystemExit("security took the rig's keychain but does not list it as first and default "
                             f"(HOME {os.path.expanduser('~')}); the app would ask to create a login keychain")
        # The app's own view (no -d: its Security session's domain). A process in the root Security session, as a
        # Tailscale SSH login is, reads the system domain whatever the user list says: the app's every Keychain write
        # then goes to System.keychain and gets errSecWrPerm (-61), and no paired phone is saved (a pair-host mini, 2026-12-06).
        code, out, _ = self._security("default-keychain")
        seen = self._lines(out)
        if code == 0 and seen and seen[0] != self.path:
            raise SystemExit(f"this run's Security session reads another default keychain ({seen[0]}), not the rig's: "
                             "it is the root session (a Tailscale SSH login?), so the Mac app could not save a paired "
                             "phone; start the run in the user's GUI session (ios-live host.sh test_gui_job)")
        return (f"the rig's own (first of {len(search) + 1} in the search list, the default; the account's "
                f"default was {'unset' if default is None else 'set'})")

    def _without_own(self, search, default):
        """The list and default with this rig's own keychain left out: it is never the account's."""
        return [k for k in search if k != self.path], (None if default == self.path else default)

    def _owner(self):
        """The live pid that set this record up (not this process), or None: no record, no pid, or gone."""
        try:
            with open(self.state) as f:
                pid = int(json.load(f).get("pid") or 0)
        except (OSError, ValueError, TypeError, AttributeError):
            return None
        if pid <= 0 or pid == os.getpid():
            return None
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return None
        except OSError:
            pass  # alive, another user's: not ours to end
        return pid

    def end(self):
        """Returns whether the user's list and default are back (or were never changed). `security ... -s`
        with nothing after it changes nothing (macOS 27, 2026-10-29), so an empty list and an unset default
        come back by `delete-keychain`, which takes the keychain out of the list and unsets it as default."""
        if self.held_by:
            return False  # another live run's keychain (start() refused it): not this run's to put back
        try:
            with open(self.state) as f:
                saved = json.load(f)
            saved["search"], saved["default"] = self._without_own(saved["search"], saved.get("default"))
        except FileNotFoundError:
            saved = None
        except (OSError, ValueError, TypeError, KeyError, AttributeError):
            return False  # unreadable record: keep it and the keychain for a look, never guess
        keep, ours = None, True
        if saved is not None:
            now = self._search()
            read, now_default = self._default()
            if now is None or not read:
                return False
            if self.path in now and not os.path.exists(self.path):
                # The list still names this keychain but its file is gone (removed with the app's DerivedData):
                # only delete-keychain takes it out of the list (and unsets it as the default), so make it again.
                os.makedirs(self.dir, mode=0o700, exist_ok=True)
                self._security("create-keychain", "-p", secrets.token_urlsafe(24), self.path)
            # The recorded list, plus any keychain added to it during the run (not the rig's).
            keep = saved["search"] + [k for k in now if k not in saved["search"] and k != self.path]
            if keep:
                self._security("list-keychains", "-d", "user", "-s", *keep)
            ours = now_default in (None, self.path)  # a default someone else set during the run stays theirs
            if ours and saved["default"]:
                self._security("default-keychain", "-d", "user", "-s", saved["default"])
        if os.path.exists(self.path):
            forget_keychain(self.bundle, self.path)
            self._security("delete-keychain", self.path)
        if saved is not None:
            after, (read, after_default) = self._search(), self._default()
            if after != keep or not read or after_default == self.path or (ours and after_default != saved["default"]):
                return False  # the record stays: forget_tag's next run tries again
        shutil.rmtree(self.dir, ignore_errors=True)
        return True


def run_bounded(argv, timeout):
    """An evidence read: its output and errors, or why it gave none; never raises, never waits past `timeout`.
    A tool that writes a report file of its own (`sample` writes one to /tmp) is pointed at /dev/stdout,
    so everything it reports reaches disk only through redact()."""
    try:
        r = subprocess.run(argv, capture_output=True, text=True, errors="replace", timeout=timeout,
                           stdin=subprocess.DEVNULL)
        return r.stdout + r.stderr
    except (OSError, subprocess.TimeoutExpired) as error:
        return f"{argv[0]}: {error}\n"


def save_redacted(out, name, text, lines=400):
    """The last `lines` lines of `text`, token redacted, as `out/name`; returns `name`."""
    with open(os.path.join(out, name), "w") as f:
        f.writelines(redact(line) for line in text.splitlines(keepends=True)[-lines:])
    return name


def preparing_evidence(app, out, deadline):
    """Why the pairing page stays "preparing" (steps 59c5f9eb, c9c9b027, 2026-10-28: a SecurityAgent
    prompt in the console session 2 s after launch, hostd never started, no code in 302 s): which
    thread waits in a Keychain or Authorization call, and from which frame. A 3 s `sample` of the app
    and of its own children (at most 4, cmux-mobile-host first), the Security framework's and
    SecurityAgent's unified log and the app's own subsystem for the last 3 minutes, and the Keychain
    search list and default keychain (preference reads, no keychain is opened). Each read is bounded
    by its own timeout and by the pairing wait's `deadline` (monotonic; a read with no time left is
    skipped), best effort; tokens are redacted. Returns the summary's words."""
    files, waits, skipped = [], [], []

    def run(argv, timeout, what):
        left = deadline - time.monotonic() - 5  # 5 s stay for the wait's own last read
        if left < 1:
            skipped.append(what)
            return None
        return run_bounded(argv, min(timeout, left))

    rows = (run(["/bin/ps", "-A", "-o", "pid=,ppid=,comm="], 10, "ps") or "").splitlines()
    kids, agents = [], []
    for row in rows:
        parts = row.split(None, 2)
        if len(parts) == 3 and parts[0].isdigit() and parts[1].isdigit():
            pid, ppid, comm = int(parts[0]), int(parts[1]), parts[2]
            name = os.path.basename(comm)
            if ppid == app.pid and pid != app.pid:  # the app's own children only, hostd first
                kids.append((name != "cmux-mobile-host", pid, name))
            if name == "SecurityAgent":
                agents.append(pid)
    for _, pid, name in [(False, app.pid, "app")] + sorted(kids)[:4]:
        text = run(["/usr/bin/sample", str(pid), "3", "-file", "/dev/stdout"], 60, f"sample {pid}")
        if text is None:
            continue
        files.append(save_redacted(out, f"preparing-sample-{re.sub(r'[^A-Za-z0-9.-]', '_', name)}-{pid}.txt", text, 3000))
        hits = sorted({m.group(1) for m in re.finditer(
            r"\b(SecItem\w+|SecKeychain\w+|SecTrust\w+|Authorization\w+|SecAccess\w+|LAContext\w*|"
            r"evaluatePolicy\w*|MobileHostMacIdentityStore\.\w+|MobileHostPairingSeal\.\w+|"
            r"KeychainStackTokenStore\.\w+|DeviceKeychain\.\w+)", text)})
        if hits:
            waits.append(f"{name} {pid}: {', '.join(hits[:8])}")
    reads = [("preparing-security.log", 1500, 90,
              ["/usr/bin/log", "show", "--last", "3m", "--info", "--style", "compact", "--predicate",
               'subsystem == "com.apple.securityd" OR process == "SecurityAgent" OR process == "authd" '
               'OR process == "securityd"']),
             ("preparing-app.log", 1500, 90,
              ["/usr/bin/log", "show", "--last", "3m", "--info", "--style", "compact", "--predicate",
               f'processID == {app.pid} AND subsystem == "com.cmuxterm.app.next"']),
             ("preparing-keychains.txt", 40, 10, ["/usr/bin/security", "list-keychains", "-d", "user"]),
             ("preparing-default-keychain.txt", 10, 10, ["/usr/bin/security", "default-keychain", "-d", "user"])]
    for name, lines, timeout, argv in reads:
        text = run(argv, timeout, name)
        if text is not None:
            files.append(save_redacted(out, name, text, lines))
    return (f"SecurityAgent pids {agents or 'none'}; Keychain/Authorization frames: "
            f"{'; '.join(waits) or 'none in the samples'}; {', '.join(files) or 'no files'}"
            f"{'; skipped at the deadline: ' + ', '.join(skipped) if skipped else ''}")


def no_answer_evidence(app, ls_env, tag, sock, out):
    """Why the Mac app did not answer (step 42cdc9d7, 2026-10-27: alive, silent for 180 s, only an
    NSXPCSharedListener 'ClientCallsAuxiliary' line on stderr): the session it runs in, where its main
    thread waits (`sample`), its own unified log and the tail of its debug log, before the teardown
    ends it. Each read is bounded and best effort; tokens are redacted. Returns the summary's words."""
    run = run_bounded

    def save(name, text, lines=400):
        return save_redacted(out, name, text, lines)

    # The worker's rule (build-fleet console_session.go readConsoleUser): IOConsoleUsers' session on the console, not
    # scutil's ConsoleUser, which a Screen Sharing login to another account takes over (bench_launch.console_user).
    from bench_launch import console_user
    console = console_user()
    facts = (f"running {app.poll() is None}, account {pwd.getpwuid(os.getuid()).pw_name}, console user "
             f"{console or 'none'}, launchd {run(['/bin/launchctl', 'managername'], 10).strip()}, "
             f"socket {'present' if os.path.exists(sock) else 'absent'}")
    files = [save("mac-app-sample.txt", run(["/usr/bin/sample", str(app.pid), "3", "-file", "/dev/stdout"], 60), 2000),
             save("mac-app-unified.log", run(["/usr/bin/log", "show", "--last", "5m", "--style", "compact",
                                              "--predicate", f"processID == {app.pid}"], 60))]
    debug_log = ls_env.get("CMUX_DEBUG_LOG") or f"/tmp/cmux-debug-{tag}.log"
    if os.path.isfile(debug_log):
        with open(debug_log, "rb") as f:  # only its last 256 KiB: the tail is what shows where launch stopped
            start = max(0, os.fstat(f.fileno()).st_size - (256 << 10))
            f.seek(start)
            tail = f.read(256 << 10).decode(errors="replace")  # bounded: the live app may still append
        if start:  # a line cut by the seek could start right after `t=`, out of the redactor's reach
            tail = tail.partition("\n")[2]
        files.append(save("mac-debug-log-tail.txt", tail, 200))
    return f"{facts}; {', '.join(files)}"


def scanner(udid, shot):
    """Settings > Devices > "Scan QR on your Mac", by a tap through AXe (the rig's UI driver)."""
    if not shutil.which("axe"):
        return "not captured (axe is not installed on this host: scripts/install-axe-ci.sh)"
    try:
        tree = json.loads(subprocess.run(["axe", "describe-ui", "--udid", udid], capture_output=True, text=True,
                                         timeout=60).stdout or "[]")
    except (ValueError, subprocess.TimeoutExpired) as error:
        return f"not captured (axe describe-ui: {error})"
    nodes = tree if isinstance(tree, list) else [tree]
    while nodes:
        node = nodes.pop()
        if node.get("AXUniqueId") == "settings.scanMacCode":
            f = node.get("frame") or {}
            x, y = f.get("x", 0) + f.get("width", 0) / 2, f.get("y", 0) + f.get("height", 0) / 2
            subprocess.run(["axe", "tap", "--udid", udid, "-x", f"{x:.1f}", "-y", f"{y:.1f}", "--tap-style", "simulator"],
                           capture_output=True, timeout=25)
            time.sleep(2)  # bounded: the sheet's presentation
            return f"camera off, {shot('phone-scanner-camera-off')}"
        nodes.extend(node.get("children") or [])
    return "no \"Scan QR on your Mac\" row (settings.scanMacCode) on this build"


def app_acpmux_root(environ=None):
    """The `~/.acpmux` the rig's Mac app uses (CMUX_NEXT_ACPMUX_ROOT, read by a Debug app): this run's HOME's.

    The app reads `~/.acpmux` from the account's home (FileManager.homeDirectoryForCurrentUser), and the
    daemon it starts reads it from HOME, which is the run's own. Left to that, a run had two acpmux daemons
    for one build: the app's (with hostd and the phone on it) under the account's home, and the daemon's
    under the run's, where every agent chat the Mac starts is made. hostd's side query for such a chat asked
    the app's daemon, which has no such chat, and refused each phone request naming it ("Session exposure
    could not be resolved"): the phone never attached and its first prompt was never sent (#74771's runs 9
    to 16, 2026-12-06). One root makes them one daemon, as on a person's Mac, where HOME is the account's.
    """
    environ = os.environ if environ is None else environ
    if environ.get(ACPMUX_ROOT_ENV):  # choose_acpmux_root's pick for this run
        return environ[ACPMUX_ROOT_ENV]
    home = environ.get("HOME") or pwd.getpwuid(os.getuid()).pw_dir
    return os.path.join(home, ".acpmux")


ACPMUX_ROOT_ENV = "CMUX_PAIR_E2E_ACPMUX_ROOT"
# The rights acpmux's `refuse_writable_extended_acl` (config.rs) refuses in an ACL entry that allows them.
ACL_WRITE_RIGHTS = ("write", "append", "add_file", "add_subdirectory", "delete", "delete_child", "writeattr",
                    "writeextattr", "writesecurity", "chown")


def unsafe_state_ancestor(path, run=subprocess.run, lstat=os.lstat, uid=None):
    """(folder, why) for the first existing folder at or above `path` (and above its real path) that acpmux refuses
    as an ancestor of a state folder, or (None, None). acpmux's `validate_private_state_ancestors` (config.rs) refuses
    each of: an owner other than this user or root; a folder group or other may write that is not sticky; an
    extended ACL entry that allows a write (`ls -lde`). Then the daemon exits before it is ready, ten times, and the
    app's start cap says "it stopped too often". Two fleet layouts did it: an owned worker's step HOME holds a
    writable ACL (an owned Mac, step aead92fb), and an AWS Mac's `/Volumes/ephemeral0` is 0777 without the sticky bit
    (step 07ba98b3)."""
    uid = os.getuid() if uid is None else uid

    def exists(folder):
        try:
            lstat(folder)
            return True
        except OSError:
            return False

    def chain(start):
        probe = os.path.abspath(start)
        while not exists(probe) and probe != os.path.dirname(probe):
            probe = os.path.dirname(probe)
        out = [probe]
        while probe != os.path.dirname(probe):
            probe = os.path.dirname(probe)
            out.append(probe)
        return out

    folders = chain(path)
    folders += [f for f in chain(os.path.realpath(folders[0])) if f not in folders]
    for folder in folders:
        try:
            st = lstat(folder)
        except OSError as error:  # acpmux fails on an ancestor it cannot read, so it is refused here too
            return folder, f"{folder} cannot be read ({error.strerror or error})"
        if st.st_uid not in (uid, 0):
            return folder, f"{folder} is owned by another user (uid {st.st_uid})"
        if stat.S_ISDIR(st.st_mode) and st.st_mode & 0o022 and not st.st_mode & 0o1000:
            return folder, f"{folder} is a non-sticky writable folder ({st.st_mode & 0o7777:04o})"
        listed = run(["/bin/ls", "-lde", folder], capture_output=True, text=True)
        if listed.returncode != 0:  # acpmux refuses an ACL it cannot read
            return folder, f"{folder}'s ACL cannot be read ({(listed.stderr or '').strip()[:120]})"
        for line in (listed.stdout or "").splitlines()[1:]:
            words = set(re.split(r"[\s:,]+", line.strip().lower()))
            if "allow" in words and words & set(ACL_WRITE_RIGHTS):
                return folder, f"{folder} has a writable extended ACL"
    return None, None


def choose_acpmux_root(hold, run=subprocess.run, platform=None, environ=None, mkdtemp=tempfile.mkdtemp,
                       lstat=os.lstat):
    """(root, why, made): the acpmux root this run's Mac app gets (CMUX_NEXT_ACPMUX_ROOT; the app hands its daemon
    ACPMUX_HOME below it, so both use the one root). HOME's `.acpmux` (app_acpmux_root), unless acpmux refuses a
    folder at or above it (unsafe_state_ancestor): no change below HOME fixes a folder above it. That run then gets
    a new 0700 folder under /private/tmp (root-owned and sticky, which acpmux accepts; `made`: the rig removes
    it). A hold keeps HOME's root: its pairs share it across holds."""
    environ = os.environ if environ is None else environ
    platform = sys.platform if platform is None else platform
    home_root = app_acpmux_root({k: v for k, v in environ.items() if k != ACPMUX_ROOT_ENV})
    if hold or platform != "darwin":
        return home_root, "HOME's", False
    blocked, why = unsafe_state_ancestor(home_root, run=run, lstat=lstat)
    if not blocked:
        return home_root, "HOME's (acpmux accepts every folder at or above it)", False
    root = mkdtemp(prefix="pair-acpmux-", dir="/private/tmp")
    os.chmod(root, 0o700)
    return root, f"a new private folder: {why}", True


def private_acpmux_root(root=None, run=subprocess.run, platform=None):
    """Makes the rig Mac's acpmux root (app_acpmux_root) private: mode 0700 and no extended ACL on it or below it.

    acpmux refuses a state folder with a writable extended ACL (config.rs `refuse_writable_extended_acl`). An owned
    worker's step HOME (`/Library/Application Support/cmux-build-worker/work/steps/<id>/home`) holds an inheritable
    one, so each folder the app made below it had it too: `.acpmux/builds has a writable extended ACL`, the daemon
    exited before it was ready ten times, and the app's start cap answered "it stopped too often" (an owned Mac,
    step aead92fb). A root with no ACL passes none down. Returns what it did, for the note."""
    root = app_acpmux_root() if root is None else root
    platform = sys.platform if platform is None else platform
    os.makedirs(root, mode=0o700, exist_ok=True)
    os.chmod(root, 0o700)
    if platform != "darwin":
        return f"{root} (0700)"
    listed = run(["/bin/ls", "-lRde", root], capture_output=True, text=True)
    had = len([l for l in (listed.stdout or "").splitlines() if re.match(r"\s*\d+: ", l)])
    cleared = run(["/bin/chmod", "-R", "-N", root], capture_output=True, text=True)
    if cleared.returncode != 0:
        return f"{root} (0700; its extended ACL could not be removed: {(cleared.stderr or '').strip()[:200]})"
    return f"{root} (0700, {had} ACL entr{'y' if had == 1 else 'ies'} removed)" if had else f"{root} (0700, no ACL)"


def acpmux_wait_reply(mac_app, where, session, text, timeout=120):
    """(done, why): `session`'s transcript holds `text` and its turn ended, on the app's own acpmux (`where`:
    `agent.acpmux`'s socket and home), through the app's bundled `acpmux wait`. It needs no pane on screen."""
    binary = os.path.join(mac_app or "", "Contents", "Resources", "bin", "acpmux")
    if not (mac_app and os.access(binary, os.X_OK)):
        return False, f"no acpmux in the app ({binary})"
    if not (session and where.get("socket_path") and where.get("home")):
        return False, f"no session or app acpmux (session {session!r}, agent.acpmux {json.dumps(where)[:200]})"
    env = dict(os.environ, ACPMUX_SOCKET=where["socket_path"], ACPMUX_HOME=where["home"])
    started = time.monotonic()
    for args in (["--match", text], ["--until", "ready"]):
        left = max(5, int(timeout - (time.monotonic() - started)))
        try:
            r = subprocess.run([binary, "wait", session, "--timeout", str(left), *args], env=env,
                               capture_output=True, text=True, timeout=left + 15)
        except subprocess.TimeoutExpired:
            return False, f"acpmux wait {' '.join(args)}: no answer in {left + 15} s"
        if r.returncode != 0:
            return False, f"acpmux wait {' '.join(args)}: exit {r.returncode}: {(r.stdout + r.stderr).strip()[-300:]}"
    return True, ""


def acpmux_daemon_logs(root=None, bundle=None, home=None):
    """The rig Mac's acpmux `daemon.log`s, newest first: the shared home's (app_acpmux_root), and the build home's of
    this run's app (`builds/<bundle id>*`, or the exact `home`). Never another build's: a HOME shared by slots or runs
    holds theirs too."""
    root = app_acpmux_root() if root is None else root
    found = glob.glob(os.path.join(root, "daemon.log"))
    if home:
        found += glob.glob(os.path.join(home, "daemon.log"))
    if bundle:
        base = glob.escape(os.path.join(root, "builds", bundle))
        found += glob.glob(os.path.join(base, "daemon.log")) + glob.glob(os.path.join(base + "--*", "daemon.log"))
    return sorted(set(found), key=lambda p: os.path.getmtime(p) if os.path.exists(p) else 0, reverse=True)


def acpmux_daemon_tail(lines=12, root=None, home=None):
    """The last lines of the app's acpmux daemon log (`home`'s, else the shared home's), redacted, for a leg's
    note (a chat that never connected names why in SUMMARY.md, not only in the evidence)."""
    for path in acpmux_daemon_logs(root, home=home):
        try:
            with open(path, errors="replace") as f:
                tail = [redact(l.rstrip("\n")) for l in f.readlines()[-lines:]]
        except OSError:
            continue
        return " | ".join(tail)
    return "no acpmux daemon.log"


def collect_acpmux(out, tag, since, note, root=None, keep=600, bundle=None):
    """The rig Mac's agent service evidence: each acpmux daemon log's last `keep` lines (acpmux-daemon*.log) and the
    tagged app's own agent-pane lines from the unified log (mac-acpmux-oslog.log: each daemon start, exit and the
    start cap). Step a49d3275's chat said "cmux couldn't start its agent service: it stopped too often" and its
    evidence held neither, so why the daemon stopped was unknown."""
    root = app_acpmux_root() if root is None else root
    kept = []
    for i, path in enumerate(acpmux_daemon_logs(root, bundle=bundle)):
        try:
            with open(path, errors="replace") as f:
                tail = f.readlines()[-keep:]
        except OSError:
            continue
        name = f"acpmux-daemon{i or ''}.log"
        with open(os.path.join(out, name), "w") as f:
            f.write(f"# {os.path.relpath(path, root)} (last {len(tail)} lines)\n")
            f.writelines(redact(l) for l in tail)
        kept.append(name)
    oslog = "no unified log"
    if tag and since:
        start = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(since))
        predicate = (f'subsystem == "com.cmuxterm.app.next" AND category BEGINSWITH "agent-pane" '
                     f'AND processImagePath CONTAINS "{tag}"')
        try:
            r = subprocess.run(["/usr/bin/log", "show", "--style", "compact", "--info", "--start", start,
                                "--predicate", predicate], capture_output=True, text=True, timeout=180)
            lines = [redact(l) + "\n" for l in r.stdout.splitlines()[-4000:]]
            with open(os.path.join(out, "mac-acpmux-oslog.log"), "w") as f:
                f.writelines(lines)
            oslog = f"mac-acpmux-oslog.log ({len(lines)} lines)"
        except (OSError, subprocess.SubprocessError) as error:
            oslog = f"no unified log ({type(error).__name__})"
    note(f"- evidence, agent service: {', '.join(kept) or 'no acpmux daemon.log'}; {oslog}")


def collect(support, out, note):
    """hostd's pairing lines and the paired phones list, keys redacted."""
    lines = []
    for path in glob.glob(os.path.join(support, "**/cmux-mobile-host.log"), recursive=True):
        lines += [redact(l) for l in open(path, errors="replace")
                  if re.search(r"pair|auth|link (up|down|path)|registered|signaling connected|upload", l)]
    open(os.path.join(out, "hostd-pairing.log"), "w").writelines(lines)
    def scrub(value, key=""):
        if isinstance(value, dict):
            return {k: scrub(v, k) for k, v in value.items()}
        if isinstance(value, list):
            return [scrub(v, key) for v in value]
        if isinstance(value, str) and any(word in key.lower() for word in ("key", "token", "secret")):
            return f"<redacted, {len(value)} chars>"
        if isinstance(value, str) and key.lower() in ("id", "userid"):
            return value[:8] + "..."
        return redact(value) if isinstance(value, str) else value

    found = glob.glob(os.path.join(support, "**/paired-devices.json"), recursive=True)
    for i, path in enumerate(found):
        try:
            doc = scrub(json.load(open(path)))
        except ValueError as error:
            doc = {"unreadable": str(error)}
        json.dump(doc, open(os.path.join(out, f"paired-devices{i or ''}.redacted.json"), "w"), indent=2)
    note(f"- evidence: mac-pairing.log, phone-pairing.log, hostd-pairing.log ({len(lines)} lines), "
         f"{len(found)} paired-devices.json (keys redacted), mac-app.log")


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--forget-tag":  # cmux-next-ios-sim.sh's EXIT: the same list
        forget_tag(sys.argv[2])
        sys.exit(0)
    if sys.argv[1:] == ["--redact"]:  # a filter: cmux-next-ios-sim.sh's app log goes through it
        for line in sys.stdin:
            sys.stdout.write(redact(line))
        sys.exit(0)
    try:
        sys.exit(main())
    except SystemExit as stop:
        # A reason given as text (SystemExit("...")) goes to stderr, which the simulator step's log can
        # lose (a cloud Mac, step 39e3f0d5: exit 1 right after "- pairing:", no reason). Say it on stdout
        # and in SUMMARY.md too, so a failed run names its cause.
        if isinstance(stop.code, str):
            line = f"- FAIL: {stop.code}"
            print(line, flush=True)
            if "--summary" in sys.argv[1:-1]:
                try:
                    with open(sys.argv[sys.argv.index("--summary") + 1], "a") as f:
                        f.write(line + "\n")
                except OSError:
                    pass
        raise
    except Exception:
        traceback.print_exc(file=sys.stdout)  # the same reason: a traceback on stderr alone can be lost
        raise
