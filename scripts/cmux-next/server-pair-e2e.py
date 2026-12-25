#!/usr/bin/env python3
"""Add Device end to end on staging: the line the app shows, the code, the check words, the approval.

    CMUX_DOGFOOD_STACK_EMAIL=... CMUX_DOGFOOD_STACK_PASSWORD=... server-pair-e2e.py [--phone] [--summary FILE]

1. New computer: runs the app's own line (AddDevicePlatform.swift, macOrLinux) in an empty HOME. It downloads the pinned
   installer from cmux.com, checks its sha256 and installs cmux. Only `server pair` gets two words more: the staging API
   origin and a name.
2. The app's side, as the staging agent test account: the calls CloudPairingSource.swift makes (`server.pair.preview`,
   `server.pair.approve`). The check words the app shows, computed from the key the server holds, must be the words the
   new computer shows. An unknown code must find nothing.
3. New computer: `server pair` ends by itself with `paired`, naming the approved host.
4. Both ends are undone: `server unpair` must answer `signed_out`; when anything fails before it, `server.revoke` removes
   the host. A second approval of the spent code must not add a host again.
5. Nothing stays on the machine it ran on: no process of the test HOME, no new cmux LaunchAgent or user unit.

--phone runs the line the iPhone shows instead (MachineInvite.swift): a Mac's invite, minted here with
`server.pair.invite`, and `cmux pair <invite>` on the new computer. Everything after the code is the same.

Not covered: the app's windows (AddDeviceFlowTests.swift, AddServerFlowTests.swift) and a session opened on the machine.
Never printed: the password, tokens, the code, the words. No model is called.
"""
import argparse
import base64
import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
import uuid

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
LINE = "Packages/macOS/CmuxNext/Sources/CmuxNextServer/AddDevice/AddDevicePlatform.swift"
PHONE_LINE = "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileModel/MachineInvite.swift"
WORDS = "cmux-tui/crates/cmux-server-core/src/pairing/bip39-english.txt"
API = "https://cloud-api-staging.cmux.dev"
STACK_API = "https://api.stack-auth.com/api/v1/auth/password/sign-in"
# The development Stack project staging signs in to; both values are public (scripts/cmux-next/cloud-journey.ts STACK.dev).
STACK_PROJECT = "454ecd03-1db2-4050-845e-4ce5b0cd9895"
STACK_CLIENT_KEY = "pck_xb63160bwe9699vtxfzfj6emmxpafg5mkjrtp6ehzxv5g"
AGENT = "cmux-server-pair-e2e"
CODE_S = 240  # the install and the first code
PAIRED_S = 150  # after the approval; the client's own machine join may take 90 s


class Failed(Exception):
    pass


def shown_line(source, then):
    """The macOrLinux line of AddDevicePlatform.swift, with `then` in place of its last command."""
    sha = re.search(r'installStaticSHA256 = "([0-9a-f]{64})"', source)
    shown = re.search(r'case \.macOrLinux:\s*Self\.pinnedInstall\(then: "([^"]+)"\)', source)
    start = source.find("func pinnedInstall")
    if not sha or not shown or start < 0:
        raise Failed("AddDevicePlatform.swift no longer has the line this test reads (installStaticSHA256, pinnedInstall)")
    if shown[1] != "~/.cmux/bin/cmux server pair":
        raise Failed(f"the app's line now ends with {shown[1]!r}; teach this test its new last command")
    body = source[start:]
    parts = re.findall(r'^\s*(?:return|\+) "(.*)"$', body, re.M)
    line = "".join(parts).replace(r"\(url)", f"https://cmux.com/tui/install-static/{sha[1]}.sh")
    line = line.replace(r"\(installStaticSHA256)", sha[1]).replace(r"\(next)", f"{shown[1]} {then}".strip()).replace(r"\"", '"')
    if "\\(" in line or "server pair" not in line or not line.startswith("("):
        raise Failed("the app's line could not be read whole from AddDevicePlatform.swift")
    return line


def app_line(app, source, then, log=lambda text: None):
    """The macOrLinux line, put together from the strings of a built app, with `then` after its last command.

    One piece is filled in from `source`, the file at the commit the app was built from: a string of 15 bytes or less
    sits inside the code, not among the strings. The whole must be the line of that source."""
    with open(os.path.join(app, "Contents/Frameworks/CmuxNextApp.framework/Versions/A/CmuxNextApp"), "rb") as f:
        texts = {t.decode() for t in re.findall(rb"(?<=\0)[\x20-\x7e]{8,400}(?=\0)", f.read())}

    def one(what, pattern):
        found = [t for t in texts if re.fullmatch(pattern, t)]
        if len(found) != 1:
            raise Failed(f"the app has {len(found)} strings for {what}, not one: {found}")
        return found[0]

    url = one("the installer's address", r"https://cmux\.com/tui/install-static/[0-9a-f]{64}\.sh")
    last = one("the last command", r"~/\.cmux/bin/cmux server pair")
    saved, sha = one("the saved file", r' -o "\$d/install\.sh"'), url.rsplit("/", 1)[1][:-3]
    written = shown_line(source, then)
    missing = written.split(saved, 1)[-1].split(sha, 1)[0]
    if not 0 < len(missing) <= 15:
        raise Failed(f"the piece between the saved file and the sha256 is {len(missing)} bytes: {missing[:60]!r}")
    log(f"filled in from the source of the app's own commit, not from the app: {missing!r}")
    line = "".join((one("the start", r'\(d="\$\(mktemp -d\)" && curl -fsSL '), url, saved, missing, sha,
                    one("the check", r'  \$d/install\.sh" \| .*sha256sum.*'),
                    one("the install", r' && sh "\$d/install\.sh".* && '), f"{last} {then}".strip()))
    if line != written:
        raise Failed(f"the app's line is not the one of its source: {line}")
    return line


def phone_line(source, invite, then):
    """The line the iPhone shows for a new machine (MachineInvite.swift, installLine), with `then` after it."""
    sha = re.search(r'installStaticSHA256 = "([0-9a-f]{64})"', source)
    start = source.find("var installLine: String {")
    if not sha or start < 0 or r'var line: String { "cmux pair \(display)" }' not in source:
        raise Failed("MachineInvite.swift no longer has the line this test reads (installStaticSHA256, installLine, line)")
    parts = re.findall(r'^\s*(?:return|\+) "(.*)"$', source[start:source.index("\n    }", start)], re.M)
    line = "".join(parts).replace(r"\(url)", f"https://cmux.com/tui/install-static/{sha[1]}.sh")
    line = line.replace(r"\(Self.installStaticSHA256)", sha[1]).replace(r"\(line)", f"cmux pair {invite} {then}".strip())
    line = line.replace(r"\"", '"')
    if "\\(" in line or f"cmux pair {invite}" not in line or not line.startswith("("):
        raise Failed("the iPhone's line could not be read whole from MachineInvite.swift")
    return line


def check_words(thumbprint, words):
    """The app's words (PairingWords.swift): 4 x 11 bits of the SHA-256 of the thumbprint's 32 bytes."""
    raw = base64.urlsafe_b64decode(thumbprint + "=" * (-len(thumbprint) % 4))
    if len(raw) != 32 or len(words) != 2048:
        raise Failed("the key's thumbprint is not 32 bytes, or the word list is not 2,048 words")
    bits = int.from_bytes(hashlib.sha256(raw).digest()[:8], "big")
    return [words[(bits >> (64 - 11 * (i + 1))) & 0x7FF] for i in range(4)]


def post(url, body, headers, timeout=60):
    data = json.dumps(body).encode()
    request = urllib.request.Request(url, data=data, method="POST",
                                     headers={"content-type": "application/json", "user-agent": AGENT, **headers})
    try:
        with urllib.request.urlopen(request, timeout=timeout) as answer:
            raw, status = answer.read(), answer.status
    except urllib.error.HTTPError as error:
        raw, status = error.read(), error.code
    try:
        return status, json.loads(raw)
    except ValueError:
        return status, {}


class App:
    """What the signed-in app asks the API, as the test account."""

    def __init__(self, email, password):
        status, body = post(STACK_API, {"email": email, "password": password}, {
            "x-stack-access-type": "client", "x-stack-project-id": STACK_PROJECT,
            "x-stack-publishable-client-key": STACK_CLIENT_KEY})
        token = body.get("access_token")
        if status != 200 or not token:
            raise Failed(f"the test account could not sign in: HTTP {status} {str(body.get('code', ''))[:60]}")
        self.headers = {"authorization": f"Bearer {token}"}

    def read(self, op, params):
        return post(f"{API}/v1/read", {"op": op, "params": params}, self.headers)

    def op(self, op, params, key=None):
        body = {"op": op, "params": params, "idempotency_key": key or str(uuid.uuid4()), "origin": "user"}
        for attempt in range(3):
            status, answer = post(f"{API}/v1/ops", body, self.headers, 120)
            if answer.get("ok") is True or not (answer.get("error") or {}).get("retryable"):
                break
            time.sleep(2 * (attempt + 1))
        return status, answer


def said(status, answer):
    error = answer.get("error")
    code = error.get("code") if isinstance(error, dict) else answer.get("code") or error
    return f"HTTP {status} {str(code or 'no error code')[:80]}"


def served(status, answer):
    """/v1/ops answers {ok, value}; /v1/read answers {value} alone. A refusal carries `ok: false` or an error."""
    return status == 200 and "value" in answer and answer.get("ok") is not False and not answer.get("error")


def value(what, status, answer):
    if not served(status, answer):
        raise Failed(f"{what}: {said(status, answer)}")
    return answer.get("value") or {}


class Computer:
    """The new computer: an empty HOME, and no way to this machine's service manager."""

    def __init__(self, root):
        self.home = os.path.join(root, "home")
        os.makedirs(os.path.join(root, "bin"))
        os.makedirs(self.home)
        # The installer reports each install to cmux.com; a test's install is not a person's.
        curl = os.path.join(root, "bin", "curl")
        with open(curl, "w") as f:
            f.write('#!/bin/sh\ncase "$*" in *install-events*) exit 0 ;; esac\n'
                    'for u in "$@"; do case "$u" in https://*) url=$u ;; esac; done\n'
                    f'echo "$(date +%s.%N) curl begins $url" >>{root}/steps\n'
                    f'{shutil.which("curl")} "$@"; rc=$?\n'
                    f'echo "$(date +%s.%N) curl ends $rc $url" >>{root}/steps; exit $rc\n')
        os.chmod(curl, 0o755)
        # The installer runs traced; its commands go to a file, read when it hangs.
        sh = os.path.join(root, "bin", "sh")
        with open(sh, "w") as f:
            f.write('#!/bin/bash\ncase "$1" in */install.sh)\n'
                    f'  echo "$(date +%s.%N) installer begins" >>{root}/steps\n'
                    f'  /bin/sh -x "$@" 2> >(while IFS= read -r l; do echo "$(date +%s.%N) $l"; done >>{root}/trace); rc=$?\n'
                    f'  echo "$(date +%s.%N) installer ends $rc" >>{root}/steps; exit $rc ;; esac\nexec /bin/sh "$@"\n')
        os.chmod(sh, 0o755)
        self.root, self.began = root, time.time()
        self.env = {"HOME": self.home, "PATH": f"{root}/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": root,
                    "LANG": "C.UTF-8", "SHELL": "/bin/sh"}
        self.cmux = os.path.join(self.home, ".cmux/bin/cmux")
        self.progress, self.tail, self.child = {}, [], None

    def add(self, line):
        self.child = subprocess.Popen(["sh", "-c", line], env=self.env, cwd=self.home, stdin=subprocess.DEVNULL,
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True)
        self.seen = threading.Event()
        self.out = []

        def errors():
            for text in self.child.stderr:
                try:
                    said_now = json.loads(text)
                except ValueError:
                    self.tail.append(text.rstrip()[:200])
                    continue
                if isinstance(said_now, dict) and said_now.get("code") and said_now.get("words"):
                    self.progress = said_now
                    self.seen.set()
                elif not (isinstance(said_now, dict) and (said_now.get("code") or said_now.get("collect_secret"))):
                    self.tail.append(text.rstrip()[:300])  # a refusal, as JSON
            self.seen.set()

        self.readers = [threading.Thread(target=errors, daemon=True),
                        threading.Thread(target=lambda: self.out.extend(self.child.stdout), daemon=True)]
        for reader in self.readers:
            reader.start()

    def steps(self):
        """Every step of the line so far, in seconds from its start."""
        out = []
        if os.path.exists(f"{self.root}/steps"):
            with open(f"{self.root}/steps") as f:
                for row in f:
                    at, _, what = row.rstrip().partition(" ")
                    out.append(f"  +{float(at) - self.began:7.2f} s  {what}")
        return out

    def look(self):
        """Where the line waits: its processes, the open connections, the files it is writing, the last commands."""
        rows = subprocess.run(["ps", "-eo", "pid=,ppid=,pgid=,etimes=,stat=,wchan:24=,args="], capture_output=True, text=True).stdout.splitlines()
        mine = [row for row in rows if row.split()[2] == str(self.child.pid)]
        pids = {row.split()[0] for row in mine}
        out = [f"--- {time.time() - self.began:.0f} s in: processes (pid ppid pgid seconds state waits-in command)"] + [f"  {row.strip()[:260]}" for row in mine]
        ss = subprocess.run(["ss", "-Htinp"], capture_output=True, text=True).stdout.splitlines() if shutil.which("ss") else []
        out.append("--- connections (state, bytes queued, far end, counters)" if ss else "--- no `ss` here")
        for i, row in enumerate(ss):
            if any(f"pid={pid}," in row for pid in pids):
                part = row.split()
                out.append(f"  {part[0]} recv-q {part[1]} send-q {part[2]} to {part[4]} | {ss[i + 1].strip()[:420] if i + 1 < len(ss) else ''}")
        for pid in pids:
            try:
                fds = [os.readlink(f"/proc/{pid}/fd/{fd}") for fd in os.listdir(f"/proc/{pid}/fd")]
                out.append(f"  pid {pid} open: {[fd for fd in fds if not fd.startswith('/dev/')][:8]}")
            except OSError:
                pass
        out.append("--- files being written")
        for d, _, files in os.walk(self.root):
            out += [f"  {os.path.getsize(os.path.join(d, n))} bytes {os.path.join(d, n)[len(self.root):]}" for n in files
                    if not n.startswith(("trace", "steps")) and "/bin" not in d]
        if os.path.exists(f"{self.root}/trace"):
            with open(f"{self.root}/trace") as f:
                out += ["--- the installer's last commands"] + [f"  +{float(t.split(' ', 1)[0]) - self.began:.2f} s {t.split(' ', 1)[1].rstrip()[:200]}" for t in f.readlines()[-12:]]
        return out

    def last_words(self, what):
        """What the line said last on both streams (never the code or the words: those are parsed, not kept)."""
        for reader in self.readers:
            reader.join(5)
        said_out = [t.rstrip()[:200] for t in self.out if t.strip() and '"code"' not in t]
        return f"{what} (exit {self.child.poll()}): " + " | ".join((said_out + self.tail)[-8:])

    def run(self, *args):
        done = subprocess.run([self.cmux, *args, "--json"], env=self.env, cwd=self.home, stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=120)
        try:
            return done.returncode, json.loads(done.stdout or done.stderr)
        except ValueError:
            return done.returncode, {}

    def stop(self):
        if self.child and self.child.poll() is None:
            os.killpg(self.child.pid, 15)
            try:
                self.child.wait(20)
            except subprocess.TimeoutExpired:
                os.killpg(self.child.pid, 9)


def services():
    """The cmux services this account's own service manager has: launchd labels on a Mac, user units on Linux."""
    where = os.path.expanduser("~/Library/LaunchAgents" if sys.platform == "darwin" else "~/.config/systemd/user")
    found = {f for f in (os.listdir(where) if os.path.isdir(where) else []) if "cmux" in f.lower()}
    if sys.platform == "darwin":
        listed = subprocess.run(["launchctl", "list"], capture_output=True, text=True).stdout
        found |= {row.split("\t")[-1] for row in listed.splitlines() if "cmux" in row.lower()}
    return found


def leftovers(root, before):
    rows = subprocess.run(["ps", "-axww", "-o", "pid=,command="], capture_output=True, text=True).stdout.splitlines()
    left = [f"process {row.split()[0]}" for row in rows if f"{root}/" in row]
    return left + [f"service {name}" for name in sorted(services() - before)]


def journey(app, computer, words, log, phone=False, built=None, built_source=None):
    began = time.monotonic()
    name = f"pair-e2e-{os.environ.get('GITHUB_RUN_ID') or uuid.uuid4().hex[:8]}-{os.environ.get('RUN_NUMBER', '1')}"
    more = f"--name {name} --api-origin {API} --json"
    with open(os.path.join(ROOT, PHONE_LINE if phone else LINE)) as f:
        source = f.read()
    ensured = value("user.ensure", *app.op("user.ensure", {}))
    team = value("team.policy.get", *app.read("team.policy.get", {})).get("team") or ensured.get("personal_team")
    if not team:
        raise Failed("the test account has no team to add a computer to")
    log("signed in as the staging test account")

    status, answer = app.read("server.pair.preview", {"code": "00000000"})
    if served(status, answer):
        raise Failed("a code nobody made found a computer")
    log(f"an unknown code finds nothing ({said(status, answer)})")

    if phone:  # the Mac mints the invite its QR carries; the phone that scans it shows the line
        minted = value("server.pair.invite", *app.op("server.pair.invite", {"team": team}))
        line = phone_line(source, minted.get("display"), more)
    elif built:
        with open(built_source) as f:
            line = app_line(built, f.read(), more, log)
        log(f"the line comes out of {os.path.basename(built)}: {line.replace(more, '').strip()}")
    else:
        line = shown_line(source, more)
    computer.began = time.time()
    computer.add(line)
    for limit in (30, 30, 60, 120):
        if computer.seen.wait(limit):
            break
        print("\n".join(computer.look()), flush=True)
    print("\n".join(computer.steps()), flush=True)
    if not computer.progress:
        raise Failed(computer.last_words("the new computer showed no code"))
    code, shown = computer.progress["code"], list(computer.progress["words"])
    log(f"the {'iPhone' if phone else 'app'}'s line installed cmux and showed a code after {time.monotonic() - began:.0f} s")

    found = value("server.pair.preview", *app.read("server.pair.preview", {"code": code}))
    if (found.get("info") or {}).get("name") != name:
        raise Failed("the code found another computer")
    if check_words(str(found.get("thumbprint", "")), words) != shown:
        raise Failed("the app's check words differ from the ones on the new computer")
    log("the app found it by its code; the four check words match")

    host = None
    try:
        key = str(uuid.uuid4())
        params = {"code": code, "team": team, "name": name}
        host = value("server.pair.approve", *app.op("server.pair.approve", params, key)).get("host")
        if not host:
            raise Failed("the approval named no host")
        approved = time.monotonic()
        try:
            computer.child.wait(PAIRED_S)
        except subprocess.TimeoutExpired:
            raise Failed(f"the new computer still waited {PAIRED_S} s after the approval")
        for reader in computer.readers:
            reader.join(10)
        if computer.child.returncode != 0:
            raise Failed(computer.last_words("`server pair` did not end paired"))
        result = {}
        for text in computer.out:  # the installer's lines come first; `server pair --json` prints one object
            try:
                result = json.loads(text)
            except ValueError:
                continue
        _, now = computer.run("server", "pair", "status")
        for what, got in (("`server pair`", result), ("`server pair status`", now)):
            if not isinstance(got, dict) or got.get("state") != "paired" or got.get("host") != host:
                raise Failed(f"{what} does not say paired with the approved host")
        machine = result.get("machine") or {}
        log(f"paired {time.monotonic() - approved:.0f} s after the approval, the same host on both ends "
            f"(machine credential: {machine.get('state', 'none')}{' ' + str(machine['code']) if machine.get('code') else ''})")

        rows = subprocess.run(["ps", "-axww", "-o", "pid=,command="], capture_output=True, text=True).stdout.splitlines()
        serving = [os.path.basename(row.split()[1]) + " " + " ".join(row.split()[2:5]) for row in rows
                   if f"{os.path.dirname(computer.home)}/" in row]
        _, up = computer.run("server", "status")
        log(f"right after pairing: {len(serving)} cmux processes on the new computer {serving}, new services "
            f"{sorted(services() - computer.before)}, `server status` running={up.get('running')!r} "
            f"service={str(up.get('service'))[:200]}")

        again = value("server.pair.approve again", *app.op("server.pair.approve", params, key))
        if again.get("host") != host:
            raise Failed("approving again made another host")
        rc, gone = computer.run("server", "unpair")
        if gone.get("cloud") != "signed_out":
            raise Failed(f"`server unpair` ended with {rc}: cloud {gone.get('cloud')!r}, not signed_out")
        host = None
        log("signed out on both ends")
    finally:
        if host:
            status, answer = app.op("server.revoke", {"host": host})
            log(f"cleanup: server.revoke {'done' if served(status, answer) else said(status, answer)}")


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--phone", action="store_true", help="the line the iPhone shows for a Mac's invite")
    parser.add_argument("--app", help="take the line from this built app, not from the source")
    parser.add_argument("--app-source", help="AddDevicePlatform.swift at the commit --app was built from")
    parser.add_argument("--summary", default=os.environ.get("GITHUB_STEP_SUMMARY"))
    args = parser.parse_args()
    lines = []

    def log(text):
        lines.append(f"- {text}")
        print(f"{time.strftime('%H:%M:%SZ', time.gmtime())} {text}", flush=True)

    email, password = os.environ.pop("CMUX_DOGFOOD_STACK_EMAIL", ""), os.environ.pop("CMUX_DOGFOOD_STACK_PASSWORD", "")
    with open(os.path.join(ROOT, WORDS)) as f:
        words = f.read().split()
    root = tempfile.mkdtemp(prefix="pair-e2e-", dir="/tmp")  # short: a Mac's own temporary path is too long for a socket
    before = services()
    computer, failed = Computer(root), None
    computer.before = before
    log(f"new computer: {platform.system()} {platform.machine()}")
    try:
        if not email or not password:
            raise Failed("CMUX_DOGFOOD_STACK_EMAIL and _PASSWORD are not set: no test account to approve with")
        journey(App(email, password), computer, words, log, args.phone, args.app, args.app_source)
    except (Failed, OSError, subprocess.SubprocessError) as error:
        failed = str(error)[:900]
    finally:
        computer.stop()
        left = leftovers(root, before)
        if left:
            failed = "; ".join(filter(None, [failed, "left on this machine: " + ", ".join(left)]))
        else:
            log("nothing left running, no service added")
        shutil.rmtree(root, ignore_errors=True)
    log(f"FAILED: {failed}" if failed else f"PASSED: {'the iPhone' if args.phone else 'the app'}'s line end to end on staging")
    if failed:
        print(f"::error title=Add Device end to end::{failed}")
    if args.summary:
        with open(args.summary, "a") as f:
            f.write("## Add Device end to end (staging)\n\n" + "\n".join(lines) + "\n")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
