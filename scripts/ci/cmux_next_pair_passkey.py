"""pair-e2e's passkey leg: a page in the paired Mac's Chromium asks for a passkey, the phone makes the answer. On
with the trailer `Pair-E2E-Passkey: 1` on the commit under test (`cmux-ci run --class simulator --script
scripts/ci/cmux-next-ios-sim.sh --sign-in agent --arg pair-e2e --cef sha256:ENGINE --ref SHA`, ENGINE with
CMUX_CEF_API_VERSION 45 or later).

The site is this script, on http://localhost (a secure context, RP ID `localhost`). It gives each request a new
challenge and checks the answer as a site does: client data, RP ID hash, flags, and the P-256 signature.

1. create: a click on the page (`debug.mouse`), the phone's sheet, Create Passkey, Face ID (simulated): the site keeps the public key.
2. sign-in: the same with `get`; the signature must verify with that key.
3. declined: Don't Allow on the phone; the page gets NotAllowedError.
4. navigated: the page leaves while the phone's sheet is up; the sheet goes with no tap.
5. phone-gone: the phone app ends while its sheet is up; the page gets NotAllowedError, long before its own timeout.

The Mac's own dialog answers only to a person, never to the control socket, so this DEBUG launch presses "Use iPhone"
itself (`CMUX_NEXT_PASSKEY_E2E`, CEFWebAuthnPrompts). The simulator has no Secure Enclave: its key is in software.
"""
import base64
import hashlib
import http.server
import json
import os
import re
import secrets
import shutil
import subprocess
import tempfile
import threading
import time

MAC_ENV = {"CMUX_NEXT_PASSKEY_E2E": "use-iphone"}
PHONE_ARGS = ["-devswitch.passkeys.testKeys", "on"]
STEPS = ("create", "sign-in", "declined", "navigated", "phone-gone")

PAGE = """<!doctype html><title>Passkey test site</title>
<style>html,body,button{margin:0;width:100vw;height:100vh;font:28px system-ui;border:0}</style>
<button id=b>click</button><script>
const q=new URLSearchParams(location.search), op=q.get('op'), n=q.get('n');
const say=(o)=>fetch('/result',{method:'POST',body:JSON.stringify({n,...o})});
b.textContent=op; let busy=false;
b.onclick=async()=>{ if(busy) return; busy=true;
  try{ const r=await (await fetch('/options?op='+op)).json();
    if(op=='navigated') setTimeout(()=>{location='/gone?n='+n},8000);
    const c=op=='create'
      ? await navigator.credentials.create({publicKey:PublicKeyCredential.parseCreationOptionsFromJSON(r)})
      : await navigator.credentials.get({publicKey:PublicKeyCredential.parseRequestOptionsFromJSON(r)});
    await say({op,credential:c.toJSON()});
  }catch(e){ await say({op,error:e.name,message:String(e.message)}) } };
say({op,ready:true});
</script>"""

# NIST P-256, enough to verify one signature.
P = 2**256 - 2**224 + 2**192 + 2**96 - 1
N = 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551
B = 0x5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B
G = (0x6B17D1F2E12C4247F8BCE6E563A440F277037D812DEB33A0F4A13945D898C296,
     0x4FE342E2FE1A7F9B8EE7EB4A7C0F9E162BCE33576B315ECECBB6406837BF51F5)


def _add(p, q):
    if p is None or q is None:
        return p or q
    if p[0] == q[0]:
        if (p[1] + q[1]) % P == 0:
            return None
        m = (3 * p[0] * p[0] - 3) * pow(2 * p[1], -1, P) % P
    else:
        m = (q[1] - p[1]) * pow(q[0] - p[0], -1, P) % P
    x = (m * m - p[0] - q[0]) % P
    return x, (m * (p[0] - x) - p[1]) % P


def _times(k, p):
    out = None
    while k:
        if k & 1:
            out = _add(out, p)
        p, k = _add(p, p), k >> 1
    return out


def _der_ints(der):
    if der[0] != 0x30 or der[1] != len(der) - 2 or der[2] != 2:
        raise ValueError("not a DER signature")
    end = 4 + der[3]
    if der[end] != 2 or end + 2 + der[end + 1] != len(der):
        raise ValueError("not a DER signature")
    return int.from_bytes(der[4:end], "big"), int.from_bytes(der[end + 2:], "big")


def es256_verifies(key, message, signature):
    """Whether `signature` (DER) is ES256 of `message` by the public point `key`."""
    x, y = key
    r, s = _der_ints(signature)
    if (y * y - x**3 + 3 * x - B) % P or not (0 < r < N and 0 < s < N):
        return False
    e, w = int.from_bytes(hashlib.sha256(message).digest(), "big"), pow(s, -1, N)
    at = _add(_times(e * w % N, G), _times(r * w % N, key))
    return at is not None and at[0] % N == r


def unb64(text):
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


def b64(data):
    return base64.urlsafe_b64encode(data).decode().rstrip("=")


class Site:
    """The site (its relying party): the page, new challenges, and what the page posted."""

    def __init__(self):
        self.lock = threading.Condition()
        self.results, self.challenge, self.credential = [], None, None
        site = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def reply(self, body, kind="application/json"):
                self.send_response(200)
                self.send_header("Content-Type", kind)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                if self.path.startswith("/options"):
                    return self.reply(json.dumps(site.options(self.path.rsplit("=", 1)[-1])).encode())
                if not self.path.startswith("/gone"):
                    return self.reply(PAGE.encode(), "text/html")
                site.add({"n": self.path.rsplit("=", 1)[-1], "left": True})
                self.reply(b"<title>gone</title>gone", "text/html")

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                self.reply(b"{}")
                site.add(body)

            def log_message(self, *_):
                pass

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.origin = f"http://localhost:{self.server.server_port}"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def options(self, op):
        self.challenge = secrets.token_bytes(32)
        if op == "create":
            return {"challenge": b64(self.challenge), "rp": {"id": "localhost", "name": "Test"},
                    "user": {"id": b64(b"e2e-user"), "name": "e2e@localhost", "displayName": "E2E"},
                    "pubKeyCredParams": [{"type": "public-key", "alg": -7}], "timeout": 110000,
                    "authenticatorSelection": {"residentKey": "required", "userVerification": "preferred"}}
        return {"challenge": b64(self.challenge), "rpId": "localhost", "timeout": 110000, "userVerification": "preferred",
                "allowCredentials": [{"type": "public-key", "id": self.credential[0]}] if self.credential else []}

    def add(self, result):
        with self.lock:
            self.results.append(result)
            self.lock.notify_all()

    def has(self, want):
        with self.lock:
            return any(map(want, self.results))

    def wait(self, want, seconds):
        """The first posted result `want` accepts, taken out of the list."""
        with self.lock:
            self.lock.wait_for(lambda: any(map(want, self.results)), seconds)
            hit = next((r for r in self.results if want(r)), None)
            if hit:
                self.results.remove(hit)
            return hit

    def judge(self, op, credential):
        """Why a site refuses `credential`, or "" when it takes it. Keeps the key of a new one."""
        response = credential["response"]
        client, data = unb64(response["clientDataJSON"]), unb64(response.get("authenticatorData") or "")
        said = json.loads(client)
        if said.get("type") != ("webauthn.create" if op == "create" else "webauthn.get"):
            return f"client data type {said.get('type')}"
        if said.get("challenge") != b64(self.challenge) or said.get("origin") != self.origin:
            return "client data names another challenge or origin"
        if data[:32] != hashlib.sha256(b"localhost").digest() or data[32] & 5 != 5:
            return f"authenticator data: RP ID hash, or not present and verified (flags {data[32]:#x})"
        if op == "create":
            if data not in unb64(response["attestationObject"]) or not data[32] & 0x40:
                return "attestation object without this authenticator data"
            size = int.from_bytes(data[53:55], "big")
            if b64(data[55:55 + size]) != credential["id"]:
                return "attested credential id"
            cose = data[55 + size:]
            self.credential = (credential["id"], (int.from_bytes(cose[10:42], "big"), int.from_bytes(cose[45:77], "big")))
            return ""
        if not self.credential or credential["id"] != self.credential[0]:
            return "another credential"
        signed = data + hashlib.sha256(client).digest()
        return "" if es256_verifies(self.credential[1], signed, unb64(response["signature"])) else "signature does not verify"


def reader_state(udid):
    """What `axe describe-ui` says now: version, exit code, elements, identifiers, its error. For the log."""
    version = subprocess.run(["axe", "--version"], capture_output=True, text=True, timeout=30).stdout.strip()
    try:
        ran = subprocess.run(["axe", "describe-ui", "--udid", udid], capture_output=True, text=True, timeout=60)
    except subprocess.TimeoutExpired:
        return 0, f"axe {version} ({shutil.which('axe')}): no answer in 60 s"
    idents = re.findall(r'"AXUniqueId"\s*:\s*"([^"]+)"', ran.stdout)
    count = len(re.findall(r'"frame"\s*:', ran.stdout))
    return count, (f"axe {version} ({shutil.which('axe')}): exit {ran.returncode}, {count} elements, identifiers {idents[:40]}, "
                   f"stderr {ran.stderr.strip()[-300:]!r}")


# The run's simulator is in a device set of its own (`simctl --set`). AXe finds one there since 2.3.0
# (AXE_DEVICE_SET_PATH, cameroncooke/AXe#107); the version install-axe-ci.sh pins says there is no such simulator.
AXE_URL = "https://github.com/cameroncooke/AXe/releases/download/v2.3.0/AXe-macOS-homebrew-v2.3.0.tar.gz"
AXE_SHA256 = "557bdd7b2b97e1f84ec316e45ab5614f00f37b43f20283a23a50173d039d6c8e"


def use_reader(device_set):
    """Puts AXe 2.3.0 first on PATH, reading `device_set`. Why it could not, or ""."""
    script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "install-axe-ci.sh")
    env = {k: v for k, v in os.environ.items() if k not in ("GITHUB_PATH", "RUNNER_TEMP")}
    # A PATH without the host's own axe: the script takes that one when it sees it.
    env.update(PATH="/usr/bin:/bin:/usr/sbin:/sbin", TMPDIR=tempfile.mkdtemp(prefix="passkey-axe."),
               AXE_URL=AXE_URL, AXE_SHA256=AXE_SHA256)
    ran = subprocess.run(["bash", script], env=env, capture_output=True, text=True, timeout=300)
    where = (ran.stdout.strip().splitlines() or [""])[-1]
    if ran.returncode or not os.path.isfile(os.path.join(where, "axe")):
        return f"axe 2.3.0 did not install: {ran.stderr.strip()[-300:]}"
    os.environ["PATH"] = where + os.pathsep + os.environ["PATH"]
    os.environ["AXE_DEVICE_SET_PATH"] = os.path.abspath(device_set)
    return ""


def passkey_leg(*, simctl, udid, bundle_id, phone_env, phone_log, live, rpc, ui_nodes, ui_tap, screens, phone_shot, mac_shot,
                setup_done, note):
    site, results, page = Site(), {}, {"n": 0}

    def sheet():
        return any(n.get("AXUniqueId") == "passkey.approve" for n in ui_nodes(udid))

    def gone():
        """The app's own screen is there with no sheet: not an unread screen, the home screen or a system alert."""
        idents = {str(n.get("AXUniqueId")) for n in ui_nodes(udid)}
        return "conversation.transcript" in idents and not any(i.startswith("passkey.") for i in idents)

    def left():
        if not site.wait(lambda r: r.get("n") == str(page["n"]) and r.get("left"), 20):
            return "the page never left"
        if site.has(ended):
            return "the page had its answer before it left"
        return "" if wait(gone, 20) else "the sheet stayed after the page left"

    def wait(probe, seconds, every=0.5):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            if probe():
                return True
            time.sleep(every)
        return False

    def launch():
        since = time.monotonic()
        subprocess.run(simctl + ["terminate", udid, bundle_id], capture_output=True)
        subprocess.run(simctl + ["launch", udid, bundle_id] + PHONE_ARGS + setup_done, env=phone_env, check=True,
                       capture_output=True)
        return phone_log.wait_at(live, 90, since=since)

    def ended(r):
        """The current page's one answer (each page has its own number `n`)."""
        return r.get("n") == str(page["n"]) and not r.get("ready") and not r.get("left")

    def ask(op):
        """Opens a page for `op` and clicks it until the phone shows the sheet. The Mac hears that the phone listens a
        moment after its link is up, and a click before that ends at once with NotAllowedError: only then is another
        page opened, so a sheet on the phone is always this page's."""
        until = time.monotonic() + 90
        while time.monotonic() < until:
            page["n"] += 1
            opened = rpc("action.run", {"action": "openBrowser", "focus": True,
                                        "args": {"url": f"{site.origin}/?op={op}&n={page['n']}", "engine": "cef"}}, timeout=90)
            if not site.wait(lambda r: r.get("n") == str(page["n"]) and r.get("ready"), 60):
                return f"the page did not load ({json.dumps(opened)[:200]})"
            time.sleep(1)  # the page's first frame, so the click lands on its button
            seen = False
            for _ in range(3):
                clicked = rpc("debug.mouse", {"target": "page"})
                if wait(lambda: site.has(ended) or sheet(), 20):
                    seen = not site.has(ended)
                    break
            early = site.wait(ended, 0)
            if not early:
                if seen:
                    return ""
                print(f"passkey {op}: click {json.dumps(clicked)[:200]}; {reader_state(udid)[1]}", flush=True)
                return "no sheet on the phone and no answer to the page in 60 s"
            print(f"passkey {op}: the page got {json.dumps(early)[:200]} before a sheet", flush=True)
            time.sleep(3)
        return "the phone never showed the sheet"

    def notify(*args):
        """A notification in the simulator: how its simulated Face ID is enrolled and shown a face."""
        ran = subprocess.run(simctl + ["spawn", udid, "notifyutil", *args], capture_output=True, text=True, timeout=30)
        if ran.returncode:
            print(f"passkey: notifyutil {' '.join(args)}: {ran.stderr.strip()[-200:]}", flush=True)

    def owner_answer(op):
        """What the page got once the phone's owner check saw the enrolled face. A match before the system asks
        for one does nothing, so it is given again until the page has its answer."""
        for _ in range(10):
            time.sleep(1.5)
            # The app's first use of Face ID: iOS asks the person for it once.
            allow = next((n for n in ui_nodes(udid) if n.get("AXLabel") in ("Allow", "OK") and n.get("type") == "Button"), None)
            if allow:
                f = allow["frame"]
                subprocess.run(["axe", "tap", "--udid", udid, "-x", f"{f['x'] + f['width'] / 2:.1f}",
                                "-y", f"{f['y'] + f['height'] / 2:.1f}", "--tap-style", "simulator"],
                               capture_output=True, timeout=25)
                continue
            notify("-p", "com.apple.BiometricKit_Sim.pearl.match")
            got = site.wait(ended, 2)
            if got:
                return got
        return {"error": f"nothing from the page; {phone_shot(f'passkey-{op}-owner-check')}"}

    def answer(seconds=30):
        return site.wait(ended, seconds) or {"error": "nothing from the page"}

    def shots(name):
        try:
            mac = mac_shot(os.path.join(screens, f"passkey-{name}-mac.png"))
        except Exception as error:  # noqa: BLE001  a picture, never the verdict
            mac = f"no Mac picture ({str(error)[:100]})"
        return f"{mac}, {phone_shot(f'passkey-{name}-phone')}"

    def step(name, act):
        why = ask(name)
        pictures = shots(name)
        if not why and site.has(ended):
            why = f"the page got {json.dumps(site.wait(ended, 0))[:200]} while the sheet was up"
        if not why:
            why = act()
        results[name] = not why
        note(f"- passkey {name}: {'PASSED' if not why else 'FAIL, ' + why}; {pictures}")

    def approved(name):
        def act():
            if not ui_tap(udid, "passkey.approve"):
                return "no approve button"
            got = owner_answer(name)
            return site.judge(name, got["credential"]) if "credential" in got else f"the page got {got}"
        return act

    def refused(name, end, seconds=30):
        def act():
            why = end()
            if why:
                return why
            got = answer(seconds)
            return "" if got.get("error") == "NotAllowedError" else f"the page got {json.dumps(got)[:200]}"
        return act

    try:
        if not launch():
            note("- passkey: FAIL, the phone has no live data")
            return False
        why = use_reader(simctl[simctl.index("--set") + 1])
        count, said = reader_state(udid)
        print(f"passkey: {why or 'reader ready'}; {said}", flush=True)
        if count < 2:  # only the app itself, or nothing: every step would fail for the reader's reason
            note(f"- passkey: NOT JUDGED, the phone's screen could not be read: {said}")
            return False
        notify("-s", "com.apple.BiometricKit.enrollmentChanged", "1")
        notify("-p", "com.apple.BiometricKit.enrollmentChanged")
        step("create", approved("create"))
        step("sign-in", approved("sign-in"))
        decline = refused("declined", lambda: "" if ui_tap(udid, "passkey.decline") else "no decline button")
        step("declined", lambda: decline() or ("" if wait(gone, 20) else "the app is not on its own screen after Don't Allow"))
        step("navigated", left)
        step("phone-gone", refused("phone-gone", lambda: (subprocess.run(simctl + ["terminate", udid, bundle_id],
                                                                         capture_output=True), "")[1], 60))
    finally:
        site.server.shutdown()
    return all(results.get(s) for s in STEPS)
