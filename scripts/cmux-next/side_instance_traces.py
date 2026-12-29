#!/usr/bin/env python3
"""What one identity of a side copy leaves outside its data folders, for side-instance.sh stop and remove.

    end BUNDLE               end the copy's own terminal holders
    paths BUNDLE KEY HOME... print the small files and folders it may leave, one exact path per line
    left BUNDLE KEY HOME...  print what is there now, one `holder|process|file ...` per line
    prompt PID SINCE [WAIT]  is macOS still asking to sign in for the copy's app PID, started at SINCE (epoch)?
                             exit 0 no, 1 yes, 2 not known

A holder keeps a session's terminals across daemon restarts, so it ignores TERM, runs under launchd and names no path:
its `--owner <bundle>:<tag>` is the only thing that says whose it is. The bundle must be equal, never a prefix.
Names that hold no bundle id come from the build key as the app makes them: the app daemon's session is
`cmux-app--<FNV-1a 32 of the key>` (cmux-agent-pane-policy build_identity.rs app_session), a Chief's
`cmux-chief-<FNV-1a 32 of its folder>` (cmux-home-rules chief_home/home.rs session_name), and a daemon's browser host has
`bh-<12 hex digits of the SHA-256 of the daemon's socket path>` (cmux-tui-platform browser_host_socket.rs for_daemon).
Tests replace SIDE_INSTANCE_RUNTIME_PARENTS and SIDE_INSTANCE_HOLDER_DIR.
"""
import hashlib
import os
import re
import signal
import subprocess
import sys
import time
from pathlib import Path

UID = os.getuid()
SUPPORT = ("Library/Application Support/cmux-next", "Library/Application Support/cmux")


def output(*argv, timeout=30):
    """Standard output, or None when the command failed or did not answer."""
    try:
        done = subprocess.run(argv, capture_output=True, text=True, errors="replace", timeout=timeout)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return done.stdout if done.returncode == 0 else None


def owned():
    """(pid, program, owner bundle, socket) of this user's cmux processes that name an owner; None when ps gave no answer."""
    listed = output("ps", "-axww", "-o", "pid=,uid=,args=")
    if listed is None:
        return None
    rows = []
    for line in listed.splitlines():
        words = line.split()
        if len(words) < 5 or not (words[0].isdigit() and words[1] == str(UID)):
            continue
        program, args = os.path.basename(words[2]), words[3:]
        if program.startswith("cmux") and "--owner" in args[:-1]:
            sock = args[args.index("--socket") + 1] if "--socket" in args[:-1] else ""
            rows.append((int(words[0]), program, args[args.index("--owner") + 1].split(":", 1)[0], sock))
    return rows


def holders(bundle):
    return [row for row in owned() or [] if row[1] == "cmux-holder" and row[2] == bundle]


def end(bundle):
    folder = os.environ.get("SIDE_INSTANCE_HOLDER_DIR") or f"/tmp/cmux-hd-{UID}"
    for row in holders(bundle):
        pid, _, _, sock = row
        if row not in holders(bundle):  # read again right before the signal: the pid is still this holder
            continue
        print(f"ending the terminal holder {pid} of {bundle}", flush=True)
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        for _ in range(50):
            if row not in holders(bundle):
                break
            time.sleep(0.1)
        if os.path.dirname(sock) == folder and re.fullmatch(r"[0-9a-f]{16}\.sock", os.path.basename(sock)):
            Path(sock).unlink(missing_ok=True)


def fnv1a32(text):
    value = 0x811C9DC5
    for byte in text.encode():
        value = ((value ^ byte) * 0x01000193) & 0xFFFFFFFF
    return f"{value:08x}"


def sessions(key, homes):
    """The daemon sessions of the identity: the app's, and one for each Chief folder it has or had."""
    chiefs = set()
    for home in homes:
        root = Path(home, ".cmux/chief")
        chiefs.add(str(root / key))
        if root.is_dir():
            chiefs.update(str(root / name) for name in os.listdir(root) if name.startswith(key + "@"))
    return ["cmux-app--" + fnv1a32(key)] + sorted("cmux-chief-" + fnv1a32(path) for path in chiefs)


def runtime_dirs():
    """The folders cmux daemons of this user keep their sockets in, `cmux-tui-<uid>[-<scope>]`."""
    if os.environ.get("SIDE_INSTANCE_RUNTIME_PARENTS"):
        parents = os.environ["SIDE_INSTANCE_RUNTIME_PARENTS"].split(":")
    else:
        parents = [(output("getconf", "DARWIN_USER_TEMP_DIR") or os.environ.get("TMPDIR") or "/tmp").strip(), "/tmp"]
    found = []
    for parent in dict.fromkeys(p.rstrip("/") or "/" for p in parents):
        try:
            names = os.listdir(parent)
        except OSError:
            continue
        found += [os.path.join(parent, n) for n in names if re.fullmatch(rf"cmux-tui-{UID}(-[0-9a-f]{{1,16}})?", n)]
    return found


def paths(bundle, key, homes):
    names, runtime = sessions(key, homes), runtime_dirs()
    for home in homes:
        for support in SUPPORT:
            yield f"{home}/{support}/managed-status.{bundle}.json"
            for session in names:
                yield f"{home}/{support}/launch-snapshot-registry.{session}"
        yield f"{home}/Library/Logs/cmux-next/{bundle}-updater.log"
        yield f"{home}/Library/Logs/{bundle}"
        yield f"{home}/Library/Caches/com.apple.nsurlsessiond/Downloads/{bundle}"
        for session in names:
            yield f"{home}/Library/Caches/cmux-home/{session}"
    for session in names:
        for folder in runtime:
            sock = f"{folder}/{session}.sock"
            yield sock
            yield sock + ".spawn-lock"
            host = "bh-" + hashlib.sha256(sock.encode()).hexdigest()[:12]
            for beside in runtime:  # beside the socket, or in /tmp when that path is too long for a socket
                yield f"{beside}/{host}"


# Where a name with the bundle id is looked for, beside the exact paths: a new kind of leftover shows in the count.
LOOK_IN = ("Library/Application Support", *SUPPORT, *(s + "/builds" for s in SUPPORT), "Library/Caches", "Library/Logs",
           "Library/Logs/cmux-next", "Library/HTTPStorages", "Library/WebKit", "Library/Preferences",
           "Library/Saved Application State", ".acpmux/builds", ".cmux/chief")


def left(bundle, key, homes):
    rows = owned()
    if rows is None:
        yield "process list not read (ps gave no answer)"
    for pid, program, owner, _ in rows or []:
        if owner == bundle:
            yield f"{'holder' if program == 'cmux-holder' else 'process'} {pid} ({program})"
    # Not a longer id, and not the copy whose NAME starts with this id's last part.
    ours = re.compile(re.escape(bundle) + r"(?![0-9A-Za-z]|-[a-z0-9-]*[0-9a-f]{6}(?![0-9A-Za-z]))")
    files = {path for path in paths(bundle, key, homes) if os.path.lexists(path)}
    for folder in [os.path.join(home, look) for home in homes for look in LOOK_IN] + runtime_dirs():
        try:
            files.update(os.path.join(folder, name) for name in os.listdir(folder) if ours.search(name))
        except OSError:
            continue
    for path in sorted(files):
        yield f"file {path}"


def prompt(pid, since, wait=60):
    """macOS asks in a window of its own, which stays when the app ends. Its agent holds one connection for each app that
    asks, from the question until it is answered or cancelled, also after the app is gone; the log says when it opened and
    ended. A question counts only while a system prompt is on screen too, so a connection kept for another reason, or a
    prompt of another app alone, stops nothing."""
    if sys.platform != "darwin" and not os.environ.get("SIDE_INSTANCE_LOG"):
        return 0
    listed = output("ps", "-axo", "pid=,comm=")
    if listed is None:
        return 2
    agents = {line.split(None, 1)[0] for line in listed.splitlines() if line.rstrip().endswith("/SafariLaunchAgent")}
    if not agents:
        return 0
    start = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(since - 5))
    said = output(os.environ.get("SIDE_INSTANCE_LOG") or "/usr/bin/log", "show", "--start", start, "--style", "compact", "--predicate",
                  'process == "SafariLaunchAgent" AND subsystem == "com.apple.xpc" AND (eventMessage CONTAINS '
                  f'"SafariLaunchAgent.peer[{pid}]" OR eventMessage CONTAINS "(pid {pid})")', timeout=wait)
    if said is None or not said.strip():  # even an answer with no entry has its header line
        return 2
    asking, seen = set(), False
    for line in said.splitlines():
        found = re.search(r"SafariLaunchAgent\[(\d+):[^]]*\].*\[(0x[0-9a-f]+)\] (activating|invalidated)", line)
        if found and found[1] in agents:
            seen = True
            (asking.add if found[3] == "activating" else asking.discard)((found[1], found[2]))
    if seen and not asking:
        return 0
    shown = output(os.environ.get("SIDE_INSTANCE_OSASCRIPT") or "/usr/bin/osascript", "-l", "JavaScript", "-e",
                   'ObjC.import("CoreGraphics"); ObjC.import("Foundation"); const a = ObjC.deepUnwrap(ObjC.castRefToObject('
                   '$.CGWindowListCopyWindowInfo(1, 0))); a ? a.filter(w => w.kCGWindowOwnerName == "UserNotificationCenter").length : ""')
    if shown is None or not shown.strip().isdigit():
        return 2
    if not int(shown):
        return 0
    return 1 if asking else 2  # on screen, and the log names no app of ours: another app's, or the entry is gone


def main():
    command, args = (sys.argv[1] if len(sys.argv) > 1 else ""), sys.argv[2:]
    if command == "end" and len(args) == 1:
        end(args[0])
    elif command == "paths" and len(args) >= 3:
        print("\n".join(dict.fromkeys(paths(args[0], args[1], args[2:]))))
    elif command == "left" and len(args) >= 3:
        for line in left(args[0], args[1], args[2:]):
            print(line)
    elif command == "prompt" and len(args) in (2, 3):
        return prompt(*map(int, args))
    else:
        print(__doc__, file=sys.stderr)
        return 64
    return 0


if __name__ == "__main__":
    sys.exit(main())
