#!/usr/bin/env python3
"""Who gets a terminal on a computer paired with a code, on staging, with test accounts, on three real (KVM) computers.

A: the first computer of person 1. B: the new computer, added with the app's own line and code. C: person 2's computer.
Never printed: passwords, tokens, codes, words, addresses. No model is called. Every machine, host, install and team this
run makes is undone at the end; person 2 leaves the team and gets its own selection back.
"""
import base64, hashlib, importlib.util, json, os, re, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request, uuid

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("pair", os.path.join(HERE, "server-pair-e2e.py"))
pair = importlib.util.module_from_spec(spec); spec.loader.exec_module(pair)
Failed, API, STACK = pair.Failed, pair.API, "https://api.stack-auth.com/api/v1"
HUB, WEB = "https://cmux-platform-staging.debussy.workers.dev", "https://cmux-staging.vercel.app"
RUN = f"{os.environ.get('GITHUB_RUN_ID', uuid.uuid4().hex[:8])[-6:]}{os.environ.get('GITHUB_RUN_ATTEMPT', '1')}"
IMAGE = "https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
ACP = "PATH=$HOME/.cmux/bin:$HOME/.local/bin:$PATH acpmux"
lines, began = [], time.time()


def hide(value):
    if isinstance(value, str) and len(value) > 5:
        hidden.add(value)
        if os.environ.get("GITHUB_ACTIONS"):
            print(f"::add-mask::{value}", flush=True)
    return value


hidden = set()


def log(text, mark="-"):
    text = str(text)
    for h in hidden:
        text = text.replace(h, "***")
    text = re.sub(r"c(mj|mm|mxt1)[_.][A-Za-z0-9_.-]{12,}", "***", text)
    lines.append(f"{mark} {text}")
    print(f"{time.strftime('%H:%M:%SZ', time.gmtime())} +{time.time() - began:4.0f}s {text}", flush=True)


def call(method, url, headers, body=None, timeout=60):
    data = json.dumps(body).encode() if body is not None else None
    request = urllib.request.Request(url, data=data, method=method, headers={"content-type": "application/json", "user-agent": pair.AGENT, **headers})
    try:
        with urllib.request.urlopen(request, timeout=timeout) as answer:
            raw, status = answer.read(), answer.status
    except urllib.error.HTTPError as error:
        raw, status = error.read(), error.code
    try:
        got = json.loads(raw or b"{}")
    except ValueError:
        got = {}
    return status, got if isinstance(got, dict) else {"items": got}


class Person(pair.App):
    """A signed-in test account: the app's calls, Stack's and the web's, and the hub's with a cmux access token."""

    def __init__(self, label, email, password):
        self.label, self.email, self.password, self.at, self.tokens, self.install = label, hide(email), hide(password), 0, {}, None
        self.team = None  # the team the app has selected (x-cmux-team); None is the personal one
        self.sign_in()
        self.user = pair.value("user.ensure", *self.op("user.ensure", {})).get("id")
        self.dir = tempfile.mkdtemp(); self.key = f"{self.dir}/k.pem"
        subprocess.run(["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", self.key], check=True)
        der = subprocess.run(["openssl", "ec", "-in", self.key, "-pubout", "-outform", "DER"], check=True, capture_output=True).stdout
        x, y = (base64.urlsafe_b64encode(p).rstrip(b"=").decode() for p in (der[-64:-32], der[-32:]))
        self.install = pair.value("install.register", *self.op("install.register", {
            "public_jwk": {"kty": "EC", "crv": "P-256", "x": x, "y": y}, "kind": "cli", "name": f"pair-who {RUN}", "device_name": "pair-who runner", "platform": "linux"})).get("id")

    def sign_in(self):
        if time.time() - self.at < 300:
            return
        status, body = call("POST", f"{STACK}/auth/password/sign-in", self.stack_headers(False), {"email": self.email, "password": self.password})
        if status != 200 or not body.get("access_token"):
            raise Failed(f"{self.label} could not sign in: HTTP {status}")
        self.access, self.refresh, self.stack_id, self.at = hide(body["access_token"]), hide(body.get("refresh_token")), body.get("user_id"), time.time()
        self.headers = {"authorization": f"Bearer {self.access}"}

    def stack_headers(self, signed=True):
        h = {"x-stack-access-type": "client", "x-stack-project-id": pair.STACK_PROJECT, "x-stack-publishable-client-key": pair.STACK_CLIENT_KEY}
        return {**h, "x-stack-access-token": self.access} if signed else h

    def read(self, *a):
        self.sign_in(); self.select(); return super().read(*a)

    def op(self, *a):
        self.sign_in(); self.select(); return super().op(*a)

    def select(self):
        self.headers = {"authorization": f"Bearer {self.access}", **({"x-cmux-team": self.team} if self.team else {})}

    def stack(self, method, path, body=None):
        self.sign_in(); return call(method, STACK + path, self.stack_headers(), body)

    def web(self, method, path, body=None):
        self.sign_in()
        return call(method, WEB + path, {"authorization": f"Bearer {self.access}", "x-stack-refresh-token": self.refresh, "accept": "application/json", "x-cmux-client": pair.AGENT}, body)

    def hub(self, method, path, body=None, team=None):
        token, until = self.tokens.get(team, ("", 0))
        named = {"x-cmux-team": team} if team else {}
        if time.time() > until - 60:
            s, ch = call("POST", f"{API}/v1/auth/challenge", {}, {"user": self.user, "install": self.install, **({"team": team} if team else {})})
            if s != 200:
                raise Failed(f"{self.label}: auth challenge {pair.said(s, ch)}")
            der = subprocess.run(["openssl", "dgst", "-sha256", "-sign", self.key], input=(ch["message_prefix"] + ch["nonce"]).encode(), check=True, capture_output=True).stdout
            r_len = der[3]; r = der[4:4 + r_len]; rest = der[4 + r_len:]; s_ = rest[2:2 + rest[1]]
            sig = b"".join(p.lstrip(b"\0").rjust(32, b"\0") for p in (r, s_))
            s, tok = call("POST", f"{API}/v1/auth/token", {}, {**({"team": team} if team else {}), "user": self.user, "install": self.install, "nonce": ch["nonce"], "signature": base64.urlsafe_b64encode(sig).rstrip(b"=").decode()})
            if s != 200:
                raise Failed(f"{self.label}: auth token {pair.said(s, tok)}")
            token = hide(tok["access_token"]); self.tokens[team] = (token, time.time() + 240)
            claims = json.loads(base64.urlsafe_b64decode(token.split(".")[1] + "=="))
            if team and claims.get("team") != team:
                raise Failed(f"{self.label}: the access token names another team")
        return call(method, HUB + path, {"authorization": f"Bearer {token}", **named}, body)

    def join_token(self, team, name):
        s, a = self.hub("POST", "/v1/machines/join-tokens", {"label": name, "ttlSeconds": 600}, team)
        if s != 200 or not str(a.get("token", "")).startswith("cmj_"):
            raise Failed(f"{self.label}: no join token: {pair.said(s, a)} {str(a.get('message'))[:200]}")
        return hide(a["token"])


class Computer:
    def __init__(self, root, letter):
        self.letter, self.name = letter, f"pw{RUN}{letter.lower()}"
        self.dir = os.path.join(root, letter); os.makedirs(self.dir)
        self.port, self.login = 2200 + ord(letter), None
        key = open(f"{root}/key.pub").read().strip()
        with open(f"{self.dir}/user-data", "w") as f:
            f.write(f"#cloud-config\nhostname: {self.name}\nmanage_etc_hosts: true\nssh_authorized_keys:\n  - {key}\npackage_update: false\n")
        with open(f"{self.dir}/meta-data", "w") as f:
            f.write(f"instance-id: {self.name}\nlocal-hostname: {self.name}\n")
        subprocess.run(["cloud-localds", f"{self.dir}/seed.img", f"{self.dir}/user-data", f"{self.dir}/meta-data"], check=True)
        subprocess.run(["qemu-img", "create", "-q", "-f", "qcow2", "-F", "qcow2", "-b", f"{root}/base.img", f"{self.dir}/disk.qcow2", "20G"], check=True)
        subprocess.run(["qemu-system-x86_64", "-name", self.name, "-machine", "q35,accel=kvm", "-cpu", "host", "-smp", "2", "-m", "4096",
                        "-drive", f"file={self.dir}/disk.qcow2,if=virtio", "-drive", f"file={self.dir}/seed.img,if=virtio,format=raw",
                        "-netdev", f"user,id=n0,hostfwd=tcp:127.0.0.1:{self.port}-:22", "-device", "virtio-net-pci,netdev=n0",
                        "-display", "none", "-serial", f"file:{self.dir}/serial.log", "-daemonize", "-pidfile", f"{self.dir}/pid"], check=True)
        self.ssh_args = ["ssh", "-i", f"{root}/key", "-p", str(self.port), "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null",
                         "-o", "LogLevel=ERROR", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "ubuntu@127.0.0.1"]

    def sh(self, command, stdin=None, timeout=120):
        try:
            done = subprocess.run([*self.ssh_args, command], input=stdin if stdin is not None else "", capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired:
            return 124, "", f"no end in {timeout} s"
        return done.returncode, done.stdout, done.stderr

    def up(self, seconds=240):
        end = time.time() + seconds
        while time.time() < end:
            if self.sh("cloud-init status --wait >/dev/null 2>&1; true", timeout=120)[0] == 0:
                return
            time.sleep(2)
        raise Failed(f"computer {self.letter} did not come up")

    def log_in(self):
        self.login = subprocess.Popen([*self.ssh_args, "sleep 100000"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def log_out(self):
        if self.login:
            self.login.kill(); self.login.wait(); self.login = None

    def put(self, name, text):
        self.sh(f"cat > ~/{name}", stdin=text)

    def hub(self, *args):
        rc, out, err = self.sh("python3 -I ~/guest_hub.py " + " ".join("'" + a + "'" for a in (HUB, *args)))
        try:
            return json.loads(out)
        except ValueError:
            return {"status": f"exit {rc}", "code": err.strip()[-200:]}

    def open(self, name, limit=45):
        rc, out, err = self.sh(f"python3 -I ~/guest_open.py {name} {name} {limit} 0", timeout=limit + 40)
        try:
            return json.loads(out.splitlines()[0])
        except (IndexError, ValueError):
            return {"event": "not opened", "exit": rc, "screen": (out + err)[-300:]}

    def hold(self, name, seconds):
        child = subprocess.Popen([*self.ssh_args, f"python3 -I ~/guest_open.py {name} {name} 45 {seconds}"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        rows = []

        def read():
            for row in child.stdout:
                try:
                    rows.append((time.time(), json.loads(row)))
                except ValueError:
                    rows.append((time.time(), {"event": "said", "screen": row.strip()[:200]}))
        threading.Thread(target=read, daemon=True).start()
        end = time.time() + 60
        while time.time() < end and not rows and child.poll() is None:
            time.sleep(0.3)
        return child, rows

    def state(self, title):
        rc, out, err = self.sh(r'''
echo "processes: $(ps -u ubuntu -o args= | grep -E 'cmux|acpmux' | grep -vE 'grep|guest_' | sed -E 's#/home/ubuntu#~#g' | cut -c1-110 | sort | uniq -c | sed 's/^ *//' | paste -sd';')"
echo "units: $(systemctl --user list-unit-files --no-legend 2>/dev/null | grep -iE 'cmux' | awk '{print $1"="$2}' | paste -sd' ') active: $(systemctl --user list-units --no-legend 2>/dev/null | grep -iE cmux | awk '{print $1"="$4}' | paste -sd' ')"
echo "linger: $(loginctl show-user ubuntu -p Linger --value 2>/dev/null)"
echo "listens (not loopback): $(sudo ss -Hltnup | awk '$5 !~ /^(127\.|\[::1\]|127)/ {print $1" "$5" "$7}' | grep -E 'cmux|acpmux' | paste -sd';')"
echo "listens (loopback): $(sudo ss -Hltnup | awk '$5 ~ /^(127\.|\[::1\])/ {print $1" "$5" "$7}' | grep -E 'cmux|acpmux' | paste -sd';')"
echo "files: $(ls -d ~/.cmux ~/.acpmux ~/.acpmux/machine-credential.json ~/.config/systemd/user/* ~/.local/bin/* ~/.local/state/cmux ~/.config/cmux* 2>/dev/null | sed 's#/home/ubuntu#~#' | paste -sd' ')"''')
        log(f"{self.letter} {title}")
        for row in out.splitlines():
            log(f"  {row[:900]}", " ")


def add_with_code(person, computer, team, words):
    """The app's line on `computer`, the words compared, person's approval. Answers (host, the box's result)."""
    with open(os.path.join(pair.ROOT, pair.LINE)) as f:
        line = pair.shown_line(f.read(), f"--name {computer.name} --api-origin {API} --json")
    child = subprocess.Popen([*computer.ssh_args, "sh"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    child.stdin.write(line + "\n"); child.stdin.close()
    out, tail, progress, seen = [], [], {}, threading.Event()

    def errors():
        for text in child.stderr:
            try:
                said = json.loads(text)
            except ValueError:
                tail.append(text.strip()[:200]); continue
            if isinstance(said, dict) and said.get("code") and said.get("words"):
                hide(said["code"]); progress.update(said); seen.set()
        seen.set()
    readers = [threading.Thread(target=errors, daemon=True), threading.Thread(target=lambda: out.extend(child.stdout), daemon=True)]
    [r.start() for r in readers]
    seen.wait(240)
    if not progress:
        child.kill(); raise Failed(f"{computer.letter} showed no code: {' | '.join(tail[-5:])}")
    found = pair.value("server.pair.preview", *person.read("server.pair.preview", {"code": progress["code"]}))
    if pair.check_words(str(found.get("thumbprint", "")), words) != list(progress["words"]):
        raise Failed("the check words differ")
    host = pair.value("server.pair.approve", *person.op("server.pair.approve", {"code": progress["code"], "team": team, "name": computer.name})).get("host")
    made["hosts"].append((person, host))
    child.wait(150); [r.join(10) for r in readers]
    result = {}
    for text in out:
        try:
            got = json.loads(text)
            result = got if isinstance(got, dict) else result
        except ValueError:
            pass
    if child.returncode != 0 or result.get("state") != "paired":
        raise Failed(f"{computer.letter} did not end paired (exit {child.returncode}): {' | '.join(tail[-5:])}")
    return host, result


def join(person, computer, team, replace=False):
    """The step `cmux server pair` takes with the token an approval pushes (pairing/machine_join.rs): acpmux host join."""
    token = person.join_token(team, computer.name)
    rc, out, err = computer.sh(f"{ACP} host join --hub {HUB} --name {computer.name} {'--replace' if replace else ''} --json", stdin=token + "\n", timeout=120)
    me = computer.hub("GET", "self").get("machine_id")
    if rc != 0 or not me:
        raise Failed(f"{computer.letter}: acpmux host join ended with {rc}: {(err or out)[-300:]}")
    made["machines"].append((person, team, me))
    return me


def service(computer):
    rc, out, err = computer.sh(f"{ACP} daemon service install", timeout=150)
    log(f"{computer.letter}: `acpmux daemon service install` ended with {rc}: {re.sub(chr(10), ' | ', (out + err).strip())[:400]}")
    computer.state("with the service")


def seen_by(computer, name, seconds=90):
    """The daemon id of `name` in what `computer`'s own credential reads from the hub, or None."""
    end = time.time() + seconds
    while True:
        got = computer.hub("GET", f"/v1/mesh/sessions?host={name}")
        for d in got.get("daemons") or []:
            return d["daemonId"], got
        if time.time() > end:
            return None, got
        time.sleep(4)


def listed(computer):
    rc, out, err = computer.sh(f"{ACP} machine ls 2>&1", timeout=60)
    return re.sub(r"\s+", " ", out)[:500]


def intruder(c, b_name, peer, what):
    """Person 2's computer tries every way: the hub's list, a ticket straight to B's daemon, its own cmux."""
    _, got = seen_by(c, b_name, 20)
    ticket = c.hub("POST", "/v1/mesh/carrier", json.dumps({"peer": peer}))
    own = c.hub("POST", "/v1/mesh/carrier", "{}")
    tried = c.open(b_name, 30)
    log(f"{what}: hub list {got.get('status')} with {len(got.get('daemons') or [])} machines; a ticket straight to B: {ticket['status']} {ticket['code']}; "
        f"its own slot (control): {own['status']}, peers let in {own.get('peers')}; `cmux ssh B --carrier`: {tried['event']} (exit {tried.get('exit')}) {tried.get('screen', '')[-220:]}")
    inside = bool(got.get("daemons")) or ticket["status"] == 200 or tried["event"] == "opened"
    if inside:
        raise Failed(f"FAIL {what}: not refused")
    if own["status"] != 200:
        raise Failed(f"{what}: the control failed, so the refusal proves nothing")
    log(f"PASS {what}: refused every way")


made = {"hosts": [], "machines": [], "team": None, "joined": None}


def journey(one, two, A, B, C, words):
    mine = pair.value("user.teams.list", *one.read("user.teams.list", {})).get("teams") or []
    theirs = pair.value("user.teams.list", *two.read("user.teams.list", {})).get("teams") or []
    both = {t.get("id") for t in mine} & {t.get("id") for t in theirs}
    log(f"two test accounts signed in: person 1 has {len(mine)} teams, person 2 {len(theirs)}, {len(both)} in common")
    s, a = one.web("POST", "/api/teams", {"displayName": f"pair-who {RUN}"})
    stack_team = (a.get("team") or a).get("id") if s in (200, 201) else None
    if not stack_team:
        raise Failed(f"no throwaway team: {pair.said(s, a)} {sorted(a)}")
    made["team"] = stack_team
    team = "team_" + hashlib.sha256(f"stack-team:{pair.STACK_PROJECT}:{stack_team}".encode()).hexdigest()[:20]
    end = time.time() + 90
    while team not in {t.get("id") for t in pair.value("user.teams.list", *one.read("user.teams.list", {})).get("teams") or []}:
        if time.time() > end:
            raise Failed("the throwaway team did not reach the backend")
        time.sleep(3)
    one.team = team
    log("a throwaway team of person 1 alone, selected in person 1's app")

    for person, computer in ((one, A), (one, B)):
        host, result = add_with_code(person, computer, team, words)
        computer.host = host
        machine = result.get("machine") or {}
        log(f"{computer.letter}: added with the app's line and code; machine credential from the approval: {machine.get('state', 'none')} {machine.get('code', '')}")
        if machine.get("state") == "joined":
            computer.machine = machine.get("machine_id"); made["machines"].append((person, team, computer.machine)); computer.by = "the approval"
        else:
            if computer is A:
                A.sh(f"ls -la ~/.cmux/bin")
            computer.machine = join(person, computer, team); computer.by = "the public join route, same `acpmux host join`"
        log(f"{computer.letter}: machine credential by {computer.by}")
    log("B files: " + re.sub(r"\s+", " ", B.sh("ls -la ~/.cmux/bin | awk '{print $9,$10,$11}'")[1])[:400])
    B.state("right after the code, before any service")
    service(A)
    peer, got = seen_by(A, B.name, 25)
    first = A.open(B.name, 25)
    log(f"A -> B before any service on B: {first['event']} (exit {first.get('exit')}) {first.get('screen', '')[-260:]}")
    service(B)
    peer, got = seen_by(A, B.name)
    log(f"A sees B on the hub: {bool(peer)}; A's list: {listed(A)}")
    ticket = A.hub("POST", "/v1/mesh/carrier", json.dumps({"peer": peer or B.machine}))
    log(f"A's ticket to B (control): {ticket['status']} {ticket['code']}")
    for wait in (0, 10, 20, 30):
        time.sleep(wait)
        got = A.open(B.name)
        if got["event"] == "opened":
            break
        log(f"  not yet: exit {got.get('exit')} {got.get('screen', '')[-260:]}", " ")
    log(f"{'PASS' if got['event'] == 'opened' else 'FAIL'} 1: a terminal from A on B: {got['event']} after {got.get('t')} s (exit {got.get('exit')}) {'' if got['event'] == 'opened' else got.get('screen')}")
    works = got["event"] == "opened"
    B.state("with a terminal opened from A")

    rc, out, err = C.sh("ls ~/.cmux/bin 2>/dev/null")
    with open(os.path.join(pair.ROOT, pair.LINE)) as f:
        install = pair.shown_line(f.read(), "status --json")
    C.sh(install, timeout=240)
    own = pair.value("team.policy.get", *two.read("team.policy.get", {})).get("team") or (theirs[0].get("id") if theirs else None)
    join(two, C, own); service(C)
    intruder(C, B.name, peer or B.machine, "2a: another account, in no team with person 1")

    before = {"selected": two.stack("GET", "/users/me")[1].get("selected_team_id")}
    s, a = one.web("POST", f"/api/teams/{stack_team}/invitations", {"emails": [two.email], "role": "member"})
    sent = (a.get("invitations") or [{}])[0].get("id") if s == 200 else None
    if not sent:
        raise Failed(f"no invitation: {pair.said(s, a)}")
    made["joined"] = before
    s, a = two.web("POST", f"/api/teams/invitations/{sent}/accept")
    if s != 200:
        raise Failed(f"the invitation was not accepted: {pair.said(s, a)}")
    end = time.time() + 120
    while team not in {t.get("id") for t in pair.value("user.teams.list", *two.read("user.teams.list", {})).get("teams") or []}:
        if time.time() > end:
            raise Failed("person 2's membership did not reach the backend")
        time.sleep(3)
    s, a = two.hub("GET", "/v1/machines/credentials", None, team)
    rows = [m for m in a.get("machines") or [] if m.get("machineId") == B.machine]
    log(f"person 2 is now a member of the team; the team's machine list answers {s} with {len(a.get('machines') or [])} machines, B among them: {bool(rows)}")
    join(two, C, team, True)
    log("C: service restarted with a credential in the same team: " + str(C.sh("systemctl --user restart acpmux.service; sleep 8; systemctl --user is-active acpmux.service")[1].strip()))
    intruder(C, B.name, peer or B.machine, "2b: another person in the same team")
    s, a = two.hub("POST", f"/v1/machines/credentials/{B.machine}/revoke", {}, team)
    log(f"person 2 (a plain member) tries to remove B: {s} {a.get('code')}")
    if not works:
        raise Failed("1 failed, so 3, 4 and 5 have nothing to stand on")

    # 3. Off on the new computer.
    log("3: Off by a plain shell on B: " + re.sub(r"\s+", " ", " ".join(map(str, B.sh(f"{ACP} machine consent revoke --signed-in-machines")))[:300]))
    child, rows = A.hold(B.name, 45)
    log(f"3: a terminal from A is open: {rows[0][1]['event'] if rows else 'nothing'}")
    off = time.time()
    log("3: Off with sudo on B: " + re.sub(r"\s+", " ", " ".join(map(str, B.sh("sudo env -u ACPMUX_HOME ~/.cmux/bin/acpmux machine consent revoke --signed-in-machines")))[:300]))
    new = A.open(B.name, 20)
    log(f"{'PASS' if new['event'] != 'opened' else 'FAIL'} 3: a new terminal after Off: {new['event']} {new.get('screen', '')[-240:]}")
    child.wait(90)
    after = [(round(t - off, 1), r["event"]) for t, r in rows if t > off]
    still = [t for t, e in after if e == "answers"]
    log(f"{'FAIL' if still and still[-1] > 5 else 'PASS'} 3: the terminal that was open answers until {still[-1] if still else 0} s after Off (watched {after[-1][0] if after else 0} s)")
    log("3: On again: " + re.sub(r"\s+", " ", " ".join(map(str, B.sh("sudo env -u ACPMUX_HOME ~/.cmux/bin/acpmux machine consent grant --signed-in-machines")))[:200]))
    log(f"3: a new terminal after On: {A.open(B.name)['event']}")

    # 5. Logout and restart, first as the service command leaves it, then with lingering as the hub line sets it.
    def reach(what, tries=6):
        for i in range(tries):
            got = A.open(B.name, 25)
            if got["event"] == "opened":
                break
            time.sleep(10)
        log(f"5: {what}: {'reachable' if got['event'] == 'opened' else 'NOT reachable'} {'' if got['event'] == 'opened' else got.get('screen', '')[-200:]}")
        return got["event"] == "opened"
    log("5: lingering now: " + B.sh("loginctl show-user ubuntu -p Linger --value")[1].strip())
    B.log_out(); time.sleep(30)
    reach("everybody logged out of B, no lingering", 2)
    B.log_in(); time.sleep(15)
    rc, out, err = B.sh("loginctl enable-linger \"$(id -un)\"; loginctl show-user ubuntu -p Linger --value")
    log(f"5: `loginctl enable-linger` as the person, no sudo: {out.strip()} {err.strip()[:200]}")
    if out.strip() != "yes":
        B.sh("sudo loginctl enable-linger ubuntu")
    B.log_out(); time.sleep(30)
    reach("everybody logged out of B, with lingering", 3)
    B.sh("sudo systemctl reboot", timeout=20); time.sleep(40)
    reach("B restarted, nobody logged in since", 8)
    B.up(); B.log_in(); B.state("after the restart")

    # 4. Removed in the app.
    child, rows = A.hold(B.name, 45)
    log(f"4: a terminal from A is open: {rows[0][1]['event'] if rows else 'nothing'}")
    gone = time.time()
    s, a = one.op("server.revoke", {"host": B.host})
    log(f"4: removed in the app (server.revoke): {'done' if pair.served(s, a) else pair.said(s, a)}")
    if B.by != "the approval":
        s, a = one.hub("POST", f"/v1/machines/credentials/{B.machine}/revoke", {}, team)
        log(f"4: the machine credential, which server.revoke takes along when the approval made it: {s} {a.get('code') or ''}")
    new = A.open(B.name, 20)
    log(f"{'PASS' if new['event'] != 'opened' else 'FAIL'} 4: a new terminal after the removal: {new['event']} {new.get('screen', '')[-240:]}")
    child.wait(90)
    still = [round(t - gone, 1) for t, r in rows if t > gone and r["event"] == "answers"]
    log(f"4: the terminal that was open answers until {still[-1] if still else 0} s after the removal")
    time.sleep(20)
    B.state("after the removal in the app")
    for command in (f"{ACP} machine leave", "~/.cmux/bin/cmux server unpair", f"{ACP} daemon service uninstall"):
        rc, out, err = B.sh(command, timeout=90)
        log(f"4: `{command.replace(ACP, 'acpmux').replace('~/.cmux/bin/', '')}` ended with {rc}: {re.sub(chr(10), ' | ', (out + err).strip())[:350]}")
        B.state("then")


def undo(one, two):
    for person, team, machine in made["machines"]:
        s, a = person.hub("POST", f"/v1/machines/credentials/{machine}/revoke", {}, team)
        if s not in (200, 204, 404, 409):
            log(f"cleanup: a machine credential stays: {s} {a.get('code')}", "!")
    for person, host in made["hosts"]:
        person.op("server.revoke", {"host": host})
    if made["joined"] is not None:
        s1, _ = two.web("DELETE", f"/api/teams/{made['team']}/members/{two.stack_id}")
        s2, _ = two.stack("PATCH", "/users/me", {"selected_team_id": made["joined"]["selected"]})
        log(f"cleanup: person 2 left the team ({s1}), its selection is back ({s2})")
    if made["team"]:
        s, a = one.web("DELETE", f"/api/teams/{made['team']}")
        log(f"cleanup: the throwaway team is deleted: {s} {a.get('code') or a.get('error') or ''}")
    for person in (one, two):
        if person and person.install:
            person.op("install.revoke", {"install": person.install})


def main():
    env = os.environ.pop
    first = env("CMUX_DOGFOOD_STACK_EMAIL", ""), env("CMUX_DOGFOOD_STACK_PASSWORD", "")
    second = env("CMUX_DOGFOOD_GUEST_STACK_EMAIL", ""), env("CMUX_DOGFOOD_GUEST_STACK_PASSWORD", "")
    with open(os.path.join(pair.ROOT, pair.WORDS)) as f:
        words = f.read().split()
    root, failed, one, two, machines = tempfile.mkdtemp(prefix="who-"), None, None, None, []
    try:
        if not all(first + second):
            raise Failed("a test account's secret is missing")
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", f"{root}/key"], check=True)
        subprocess.run(["curl", "-fsSL", "--retry", "3", "-o", f"{root}/base.img", IMAGE], check=True)
        machines = [Computer(root, letter) for letter in "ABC"]
        with open(os.path.join(HERE, "guest_open.py")) as f, open(os.path.join(HERE, "guest_hub.py")) as g:
            opener, hub = f.read(), g.read()
        for m in machines:
            m.up(); m.log_in()
            m.put("guest_open.py", opener); m.put("guest_hub.py", hub)
            # The installer reports each install to cmux.com; a test's install is not a person's.
            m.sh("sudo tee /usr/local/bin/curl >/dev/null; sudo chmod 755 /usr/local/bin/curl", stdin='#!/bin/sh\ncase "$*" in *install-events*) exit 0 ;; esac\nexec /usr/bin/curl "$@"\n')
        log("three computers are up: A and B are person 1's, C is person 2's")
        one = Person("person 1", *first); two = Person("person 2", *second)
        journey(one, two, *machines, words)
    except (Failed, OSError, KeyError, IndexError, subprocess.SubprocessError) as error:
        failed = f"{type(error).__name__}: {error}"[:900]
        log(f"STOPPED: {failed}", "!")
        for m in machines:
            rc, out, err = m.sh("journalctl --user -u acpmux.service --no-pager -n 25 -o cat 2>/dev/null | cut -c1-260; tail -n 15 ~/.acpmux/daemon.log 2>/dev/null | cut -c1-260", timeout=40)
            log(f"{m.letter} daemon says: {out[-2500:]}", " ")
    finally:
        if one and two:
            try:
                undo(one, two)
            except Exception as error:  # noqa: BLE001 the rest of the cleanup is the VM's end
                log(f"cleanup stopped: {type(error).__name__} {error}", "!")
        for m in machines:
            m.log_out(); subprocess.run(["bash", "-c", f"kill $(cat {m.dir}/pid)"], check=False)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as f:
            f.write("## Who gets a terminal on a paired computer (staging)\n\n" + "\n".join(lines) + "\n")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
