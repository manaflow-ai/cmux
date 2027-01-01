#!/usr/bin/env python3
"""Prove that cookies and saved sign-ins made by the previous pinned CEF survive the next one, with both real engines.

Leo, 2026-12-10: "i remember cookies kept breaking with updates to chromium. we want to make sure all that has good
lifecycles and states and stuff". The Dec 7 CEF 159 roll (#75865) signed everyone out: Chromium 159's
KeychainKeyProviderUserDataDirProtection picked another Safe Storage key ("v11") for a root that was not
Application Support/<CrProductDirName>, and dropped every "v10" cookie. The static checks (CEFSafeStorageKeyTagTests,
safe_storage_keys.py) read source; this runs the two engines against one profile laid out exactly like the app's.

For each side (--previous-ref, --new-ref: a commit of this repository) it takes that commit's
scripts/cmux-next/cef-manifest.json and Resources/Info.plist, fetches the engine by the manifest's sha256
(ensure-cef.sh with CMUX_CEF_MANIFEST), builds cookie-probe against it (build_probe.sh) and wraps it in an app bundle
whose CFBundleIdentifier is a throwaway test id and whose CrProductDirName is the side's (with
$(PRODUCT_BUNDLE_IDENTIFIER) filled in). Every run gets its own HOME (and CFFIXED_USER_HOME) with a disposable login
keychain holding cmux's own "cmux Safe Storage" item for the test id, so the root is
<HOME>/Library/Application Support/<test id>/Chromium and the profile <root>/Profile-<uuid>, as CEFProfileStorage
lays them out. Pages come from a local HTTPS server (a.test, b.test mapped to 127.0.0.1).

Variants (a failed gating check fails the gate; "recorded" ones are reported only):
  upgrade     PREVIOUS sets persistent, HttpOnly, SameSite Lax/Strict/None, plain, partitioned (CHIPS, in a b.test
              frame under a.test) and 20 bulk cookies, a session cookie and a saved sign-in, flushes, quits; NEW
              opens the same root: every persistent cookie reaches the server with its value, the sign-in reveals
              the same password, the Cookies and Login Data row counts are unchanged; the session cookie is gone.
  crash       as upgrade, but PREVIOUS is SIGKILLed after its flush and one more (late) cookie: what was set before
              the flush must survive in NEW; the late cookie is recorded.
  downgrade   NEW sets, quits; PREVIOUS opens it (recorded: what PREVIOUS can read); NEW opens it again: nothing
              may be lost (gating).
  channel     two test ids side by side in one HOME (two roots, two keychain accounts): each keeps its own values
              and sees none of the other's (gating).
  concurrent  two NEW instances on one root at once; the first's cookies must still be there afterwards (recorded:
              whether the second started, what it saw, whether its cookie landed).

Usage:
  harness.py --previous-ref SHA --new-ref SHA [--repo DIR] [--work DIR] [--variants a,b] [--summary FILE]
             [--json FILE] [--keep]
Exit 0 every gating check passed; 1 one failed (each printed); 2 usage; 69 an engine or tool was unavailable (not
judged).
"""

from __future__ import annotations

import argparse
import http.server
import json
import os
import plistlib
import secrets
import shutil
import signal
import socketserver
import sqlite3
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from pathlib import Path
from urllib.parse import urlparse

HERE = Path(__file__).resolve().parent
TOOLS = HERE.parents[2]  # this checkout's root: ensure-cef.sh comes from it
MANIFEST = "scripts/cmux-next/cef-manifest.json"
INFO_PLIST = "Resources/Info.plist"
KEYCHAIN_SERVICE = "cmux Safe Storage"
ALL_VARIANTS = ("upgrade", "crash", "downgrade", "channel", "concurrent")
PERSISTENT = ("g_persist", "g_http", "g_lax", "g_strict", "g_none", "g_plain") + tuple(f"g_bulk{i:02d}" for i in range(20))
AGE = "Max-Age=31536000; Path=/"


class CannotRun(Exception):
    """An engine, a commit or a tool is unavailable: the gate cannot judge (exit 69)."""


class KeychainUnusable(Exception):
    """A disposable keychain cannot stand in for a login keychain in this session (a CI runner's daemon session)."""


# What Chromium logs when its Safe Storage key never came from the keychain.
KEYCHAIN_FAILED = ("Keychain add failed", "Keychain lookup failed", "Encryption is not available")


def log(message: str) -> None:
    print(f"cookie-survival: {message}", file=sys.stderr, flush=True)


# ---------------------------------------------------------------------------------------------------------------
# The local HTTPS site


class Site:
    """a.test and b.test on one 127.0.0.1 port. /set/<tag> sets a tag's cookies, /check/<tag> records what came back.

    Cookie values are the tag's (random per run), so a cookie read back can only be the one this run set."""

    def __init__(self, work: Path):
        self.values: dict[str, dict[str, str]] = {}
        self.seen: dict[tuple[str, str], dict[str, str]] = {}
        self.lock = threading.Lock()
        cert, key = work / "site.pem", work / "site.key"
        made = subprocess.run(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", str(key), "-out", str(cert),
             "-days", "2", "-subj", "/CN=a.test"], capture_output=True, text=True, timeout=60)
        if made.returncode != 0:
            raise CannotRun(f"openssl could not make the test certificate: {made.stderr.strip()[:200]}")
        site = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):  # quiet
                pass

            def do_GET(self):
                site.serve(self)

        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(str(cert), str(key))

        class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
            daemon_threads = True

            def get_request(self):
                # TLS per connection, its handshake in the connection's own thread: Chromium opens preconnects that
                # never say hello, and a handshake in accept() would stop every other request behind one.
                sock, address = self.socket.accept()
                sock.settimeout(30)
                return context.wrap_socket(sock, server_side=True, do_handshake_on_connect=False), address

        self.server = Server(("127.0.0.1", 0), Handler)
        self.requests = work / "site-requests.log"
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def url(self, host: str, path: str) -> str:
        return f"https://{host}:{self.port}{path}"

    def tag(self, name: str) -> str:
        """A new tag with fresh values for every cookie it sets."""
        names = PERSISTENT + ("g_session", "g_chips", "g_late", "g_second")
        self.values[name] = {cookie: secrets.token_hex(8) for cookie in names}
        return name

    def serve(self, handler) -> None:
        parts = urlparse(handler.path).path.strip("/").split("/")
        host = (handler.headers.get("Host") or "").split(":")[0]
        kind, tag = (parts + ["", ""])[:2]
        with self.lock, open(self.requests, "a") as record:
            record.write(f"{time.strftime('%H:%M:%S')} {host} {handler.path}\n")
        values = self.values.get(tag, {})
        cookies: list[str] = []
        body = "ok"
        if kind == "set" and host == "a.test":
            for name in PERSISTENT:
                extra = {"g_http": "; Secure; HttpOnly", "g_lax": "; Secure; SameSite=Lax",
                         "g_strict": "; Secure; SameSite=Strict", "g_none": "; Secure; SameSite=None",
                         "g_plain": ""}.get(name, "; Secure")
                cookies.append(f"{name}={values[name]}; {AGE}{extra}")
            cookies.append(f"g_session={values['g_session']}; Path=/; Secure")
            body = f'<iframe src="{self.url("b.test", "/chips/" + tag)}"></iframe>'
        elif kind == "chips" and host == "b.test":
            cookies.append(f"g_chips={values['g_chips']}; {AGE}; Secure; SameSite=None; Partitioned")
        elif kind == "late" and host == "a.test":
            cookies.append(f"g_late={values['g_late']}; {AGE}; Secure")
        elif kind == "second" and host == "a.test":
            cookies.append(f"g_second={values['g_second']}; {AGE}; Secure")
        elif kind in ("check", "checkchips"):
            got = {}
            for item in (handler.headers.get("Cookie") or "").split(";"):
                if "=" in item:
                    name, value = item.strip().split("=", 1)
                    got[name] = value
            with self.lock:
                self.seen[(tag, "top" if kind == "check" else "chips")] = got
            if kind == "check":
                body = f'<iframe src="{self.url("b.test", "/checkchips/" + tag)}"></iframe>'
        payload = f"<!doctype html><title>{kind}</title>{body}".encode()
        handler.send_response(200)
        handler.send_header("Content-Type", "text/html")
        handler.send_header("Cache-Control", "no-store")
        for cookie in cookies:
            handler.send_header("Set-Cookie", cookie)
        handler.send_header("Content-Length", str(len(payload)))
        handler.end_headers()
        handler.wfile.write(payload)

    def take(self, tag: str) -> dict[str, dict[str, str] | None]:
        with self.lock:
            return {"top": self.seen.pop((tag, "top"), None), "chips": self.seen.pop((tag, "chips"), None)}


# ---------------------------------------------------------------------------------------------------------------
# Engines and app bundles


def git(repo: Path, *args: str) -> str:
    done = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True, timeout=120)
    if done.returncode != 0:
        raise CannotRun(f"git {' '.join(args)}: {done.stderr.strip()[:200]}")
    return done.stdout


class Side:
    """One commit's engine and Info.plist: the app as it shipped at that commit, as far as storage goes."""

    def __init__(self, label: str, ref: str, repo: Path, work: Path, cache: Path):
        self.label, self.ref = label, ref
        manifest = work / f"manifest-{label}.json"
        manifest.write_text(git(repo, "show", f"{ref}:{MANIFEST}"))
        self.manifest = json.loads(manifest.read_text())
        plist = plistlib.loads(git(repo, "show", f"{ref}:{INFO_PLIST}").encode())
        self.product_dir_name = plist.get("CrProductDirName")
        env = dict(os.environ, CMUX_CEF_MANIFEST=str(manifest))
        fetched = subprocess.run([str(TOOLS / "scripts/cmux-next/ensure-cef.sh")], env=env, capture_output=True,
                                 text=True, timeout=1800)
        self.engine = Path(fetched.stdout.strip()) if fetched.returncode == 0 and fetched.stdout.strip() else None
        if not self.engine or not (self.engine / "Chromium Embedded Framework.framework").is_dir():
            raise CannotRun(f"{label} engine {self.manifest.get('version')} unavailable: {fetched.stderr.strip()[-300:]}")
        built = subprocess.run([str(HERE / "build_probe.sh"), str(self.engine), str(cache)], capture_output=True,
                               text=True, timeout=1800)
        if built.returncode != 0:
            raise CannotRun(f"{label} probe did not build: {built.stderr.strip()[-600:]}")
        self.probe = Path(built.stdout.strip().splitlines()[-1]) / "cookie-probe"
        signed = subprocess.run(["codesign", "-dvvv", str(self.probe)], capture_output=True, text=True, timeout=60)
        self.cdhash = next((line.split("=", 1)[1] for line in signed.stderr.splitlines() if line.startswith("CDHash=")), "")
        if not self.cdhash:
            raise CannotRun(f"{label} probe has no code signature (the linker signs arm64 ad hoc): {signed.stderr[-200:]}")
        log(f"{label}: {ref[:12]} {self.manifest.get('version')} (Chromium {self.manifest.get('chromium')}, fork API "
            f"{self.manifest.get('cmux_cef_api_version')}), CrProductDirName {self.product_dir_name!r}")

    def describe(self) -> dict:
        return {"ref": self.ref, "cef": self.manifest.get("version"), "chromium": self.manifest.get("chromium"),
                "sha256": self.manifest.get("sha256"), "CrProductDirName": self.product_dir_name}

    def app(self, apps: Path, bundle: str) -> Path:
        """cookie-probe.app for `bundle`: the side's CrProductDirName, the engine's framework, a helper app."""
        app = apps / f"{self.label}-{bundle}" / "cookie-probe.app"
        if app.exists():
            return app
        contents = app / "Contents"
        (contents / "MacOS").mkdir(parents=True)
        frameworks = contents / "Frameworks"
        shutil.copy2(self.probe, contents / "MacOS" / "cookie-probe")
        # The helper apps as embed-cef.sh lays them out: Chromium derives each kind's name from the base helper's.
        for kind, suffix in (("", ""), (" (GPU)", ".gpu"), (" (Renderer)", ".renderer"), (" (Plugin)", ".plugin"),
                             (" (Alerts)", ".alerts")):
            name = f"cookie-probe Helper{kind}"
            helper = frameworks / f"{name}.app" / "Contents"
            (helper / "MacOS").mkdir(parents=True)
            shutil.copy2(self.probe, helper / "MacOS" / name)
            (helper / "Info.plist").write_bytes(plistlib.dumps(
                {"CFBundleIdentifier": f"{bundle}.helper{suffix}", "CFBundleExecutable": name, "CFBundleName": name,
                 "CFBundlePackageType": "APPL", "LSUIElement": True}))
        (frameworks / "Chromium Embedded Framework.framework").symlink_to(
            self.engine / "Chromium Embedded Framework.framework")
        info = {"CFBundleIdentifier": bundle, "CFBundleExecutable": "cookie-probe", "CFBundleName": "cookie-probe",
                "CFBundlePackageType": "APPL", "LSUIElement": True}
        if self.product_dir_name:
            info["CrProductDirName"] = self.product_dir_name.replace("$(PRODUCT_BUNDLE_IDENTIFIER)", bundle)
        (contents / "Info.plist").write_bytes(plistlib.dumps(info))
        return app


# ---------------------------------------------------------------------------------------------------------------
# A HOME like a person's: Application Support and a login keychain, both throwaway


def user_keychain_settings(env: dict) -> tuple[str, str]:
    """This account's keychain search list and default keychain as `security` reads them with `env`."""
    read = [subprocess.run(["security", command, "-d", "user"], env=env, capture_output=True, text=True,
                           timeout=30).stdout.strip() for command in ("list-keychains", "default-keychain")]
    return read[0], read[1]


class Home:
    """A throwaway HOME. With `keychain`, a disposable keychain is its default and its whole search list, written to
    its own Library/Preferences only: the job account's own settings are read before and after and must not move."""

    def __init__(self, path: Path, keychain: bool = True):
        self.path = path
        self.has_keychain = keychain
        # Not named login.keychain: securityd unlocks a keychain of that name as the account's own login keychain, so
        # `unlock-keychain` with its password answers "The user name or passphrase you entered is not correct" and
        # Chromium's lookup gets errSecInteractionNotAllowed (seen 2026-12-10). It is this HOME's default keychain
        # and its whole search list, which is all Chromium reads. Named without "-db": create-keychain appends it.
        self.keychain = path / "Library" / "Keychains" / "cookie-gate.keychain"  # the file gets "-db"
        self.keychain.parent.mkdir(parents=True, exist_ok=True)
        self.password = password = secrets.token_hex(8)
        (path / "Library" / "Application Support").mkdir(parents=True, exist_ok=True)
        # The search list and the default keychain are written to Library/Preferences/com.apple.security.plist:
        # without the folder `security` exits 0 and keeps neither, and Chromium's first SecItemAdd then waits on a
        # "Keychain Not Found" panel nobody answers (seen 2026-12-10: sampled in makeLoginAuthUI).
        (path / "Library" / "Preferences").mkdir(parents=True, exist_ok=True)
        self.env = {"HOME": str(path), "CFFIXED_USER_HOME": str(path), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                    "USER": os.environ.get("USER", ""), "TMPDIR": str(path / "tmp")}
        (path / "tmp").mkdir(exist_ok=True)
        if not keychain:
            return
        own_env = dict(os.environ)
        before = user_keychain_settings(own_env)
        # Unlocked in this process's security session, the one every probe this run starts is in (a keychain
        # unlocked in another session is locked in the app's: docs/handbook/keychain-unlocked-in-another-session.md).
        for args in (["create-keychain", "-p", password, str(self.keychain)],
                     ["unlock-keychain", "-p", password, str(self.keychain)],
                     ["list-keychains", "-d", "user", "-s", str(self.keychain)],
                     ["default-keychain", "-d", "user", "-s", str(self.keychain)],
                     ["set-keychain-settings", str(self.keychain)]):
            self.security(*args)
        after = user_keychain_settings(own_env)
        if after != before:
            # This session's `security` wrote the account's own settings, not the HOME's: put them back, use none.
            paths = [p.strip().strip('"') for p in before[0].splitlines() if p.strip()]
            if paths:
                subprocess.run(["security", "list-keychains", "-d", "user", "-s", *paths], env=own_env, timeout=30)
            if before[1]:
                subprocess.run(["security", "default-keychain", "-d", "user", "-s", before[1].strip().strip('"')],
                               env=own_env, timeout=30)
            raise KeychainUnusable("this session's keychain settings are the account's, not the test HOME's")
        listed = subprocess.run(["security", "default-keychain", "-d", "user"], env=self.env, capture_output=True,
                                text=True, timeout=30).stdout
        if "cookie-gate.keychain" not in listed:
            raise KeychainUnusable(f"the test home's default keychain did not stick: {listed.strip() or 'none'}")

    def security(self, *args: str) -> None:
        done = subprocess.run(["security", *args], env=self.env, capture_output=True, text=True, timeout=30,
                              start_new_session=True)
        if done.returncode != 0:
            raise CannotRun(f"security {args[0]} in the test home failed: {done.stderr.strip()[:300]}")

    def add_item(self, bundle: str, cdhashes: list[str]) -> None:
        if not self.has_keychain:
            return
        """cmux's own Safe Storage item for `bundle`, as an install that ran before has, readable without a prompt by
        both probes, as each Developer ID update of cmux reads its channel's item (same team partition). The probes
        are ad hoc signed, so the item's partition list names each one's cdhash; without that, Chromium's lookup
        answers errSecInteractionNotAllowed and it runs with no key at all."""
        self.security("add-generic-password", "-s", KEYCHAIN_SERVICE, "-a", bundle, "-w", secrets.token_urlsafe(16),
                      "-A", str(self.keychain))
        self.security("set-generic-password-partition-list", "-s", KEYCHAIN_SERVICE, "-a", bundle,
                      "-S", ",".join(["apple-tool:", "apple:"] + [f"cdhash:{h}" for h in cdhashes]),
                      "-k", self.password, str(self.keychain))

    def root(self, bundle: str) -> Path:
        return self.path / "Library" / "Application Support" / bundle / "Chromium"


class Probe:
    """One cookie-probe process (and its helpers, its own process group)."""

    def __init__(self, app: Path, home: Home, root: Path, profile: Path, bundle: str, site: Site, args: list[str],
                 name: str, logs: Path):
        self.name = name
        self.lines: list[str] = []
        command = [str(app / "Contents" / "MacOS" / "cookie-probe"), f"--root={root}", f"--profile={profile}",
                   f"--keychain-account={bundle}", f"--log={logs / (name + '.chromium.log')}",
                   "--switch=ignore-certificate-errors",
                   f"--switch=host-resolver-rules=MAP a.test 127.0.0.1, MAP b.test 127.0.0.1",
                   "--switch=disable-gpu", "--switch=no-first-run",
                   *([] if home.has_keychain else ["--mock-keychain"]), *args]
        self.stderr = open(logs / (name + ".stderr.log"), "w")
        self.process = subprocess.Popen(command, env=home.env, stdout=subprocess.PIPE, stderr=self.stderr, text=True,
                                        start_new_session=True)
        self.reader = threading.Thread(target=self._read, daemon=True)
        self.reader.start()

    def _read(self) -> None:
        for line in self.process.stdout:
            self.lines.append(line.rstrip("\n"))

    def wait_for(self, marker: str, timeout: float) -> bool:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if any(line.startswith(marker) for line in self.lines):
                return True
            if self.process.poll() is not None:
                self.reader.join(2)
                return any(line.startswith(marker) for line in self.lines)
            time.sleep(0.1)
        return False

    def finish(self, timeout: float = 150) -> int:
        try:
            code = self.process.wait(timeout)
        except subprocess.TimeoutExpired:
            self.kill()
            code = -9
        self.reap()
        return code

    def kill(self) -> None:
        """SIGKILL the browser process only, as a crash: its helpers notice and end (reap() makes sure)."""
        try:
            self.process.send_signal(signal.SIGKILL)
        except ProcessLookupError:
            pass
        self.process.wait(30)

    def reap(self) -> None:
        """Wait for the probe's helpers to end, then kill any left in its group (only processes this run started)."""
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            try:
                os.killpg(self.process.pid, 0)
            except (ProcessLookupError, PermissionError):
                break
            time.sleep(0.2)
        else:
            try:
                os.killpg(self.process.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
        self.reader.join(2)
        self.stderr.close()


# ---------------------------------------------------------------------------------------------------------------
# Reading a profile back


def rows(profile: Path) -> dict:
    """The profile's persistent cookie rows and saved sign-in rows, and the Safe Storage key tags their values carry,
    read from copies of the databases. Session cookies are written too and dropped at the next start
    (persist_session_cookies off), so they are counted apart."""
    counts: dict = {}
    for name, table, query, tags in (
            ("Cookies", "cookies", "SELECT COUNT(*) FROM cookies WHERE is_persistent = 1",
             "SELECT DISTINCT substr(encrypted_value, 1, 3) FROM cookies WHERE length(encrypted_value) > 0"),
            ("Login Data", "logins", "SELECT COUNT(*) FROM logins",
             "SELECT DISTINCT substr(password_value, 1, 3) FROM logins WHERE length(password_value) > 0")):
        source = profile / name
        if not source.exists():
            counts[name] = None
            continue
        with tempfile.TemporaryDirectory() as scratch:
            for suffix in ("", "-journal", "-wal"):
                if Path(str(source) + suffix).exists():
                    shutil.copy2(str(source) + suffix, Path(scratch) / (name + suffix))
            try:
                # The copy, read-write: a killed Chromium leaves a hot journal that SQLite must roll back to read.
                db = sqlite3.connect(Path(scratch) / name)
                counts[name] = db.execute(query).fetchone()[0]
                counts[name + " key tags"] = sorted(bytes(t[0]).decode("latin-1") for t in db.execute(tags).fetchall())
                if table == "cookies":
                    counts["Cookies (session)"] = db.execute(
                        "SELECT COUNT(*) FROM cookies WHERE is_persistent = 0").fetchone()[0]
                db.close()
            except sqlite3.Error as error:
                counts[name] = None
                log(f"{profile.name}/{name}: {error}")
    return counts


class Run:
    def __init__(self, previous: Side, new: Side, site: Site, work: Path, keychain: str = "auto"):
        self.sides = {"previous": previous, "new": new}
        self.site, self.work = site, work
        self.apps = work / "apps"
        self.logs = work / "logs"
        self.logs.mkdir(parents=True, exist_ok=True)
        self.failures: list[str] = []
        self.results: dict[str, dict] = {}
        self.cdhashes = sorted({previous.cdhash, new.cdhash})
        self.mode = keychain
        self.keychain_note = f"{keychain} keychain (asked)"

    def home(self, name: str) -> Home:
        return Home(self.work / "homes" / name, keychain=self.keychain_mode() == "real")

    def keychain_mode(self) -> str:
        """real: a disposable login keychain with cmux's own item per test bundle, Chromium's key from it, as on a
        person's Mac. mock: Chromium's mock keychain (a fixed password), where this session cannot use a disposable
        keychain (a CI runner in a daemon session: "Keychain add failed ... wrPermErr", run 48729924079). The key
        CHOICE (v10, v11, which one is unavailable) is Chromium's either way, and that is what dropped every cookie on
        Dec 7; only where the password comes from differs. auto (the default): real when a preflight probe on a
        scratch root got its key from the disposable keychain, else mock, said in the summary."""
        if self.mode in ("real", "mock"):
            return self.mode
        reason = ""
        try:
            home = Home(self.work / "homes" / "preflight", keychain=True)
            bundle = "com.cmuxterm.cookiegate.preflight"
            home.add_item(bundle, self.cdhashes)
            root, profile = home.root(bundle), home.root(bundle) / "Profile-PREFLIGHT"
            root.mkdir(parents=True, exist_ok=True)
            probe = self.probe("new", home, bundle, root, profile, ["--timeout=90"], "preflight")
            probe.finish(120)
            text = (self.logs / "preflight.chromium.log").read_text(errors="replace") if (self.logs / "preflight.chromium.log").exists() else ""
            failed = [m for m in KEYCHAIN_FAILED if m in text]
            if probe.process.returncode != 0 or failed or "KEYCHAIN_ITEM own" not in probe.lines:
                reason = f"preflight: exit {probe.process.returncode}, {', '.join(failed) or 'no own item'}"
        except KeychainUnusable as error:
            reason = str(error)
        self.mode = "mock" if reason else "real"
        self.keychain_note = (f"mock keychain ({reason})" if reason else
                              "disposable login keychain, cmux's own item per bundle")
        log(f"keychain: {self.keychain_note}")
        return self.mode

    def profile(self, home: Home, bundle: str) -> tuple[Path, Path]:
        root = home.root(bundle)
        root.mkdir(parents=True, exist_ok=True)
        return root, root / f"Profile-{str(uuid.uuid4()).upper()}"

    def probe(self, side: str, home: Home, bundle: str, root: Path, profile: Path, args: list[str], name: str) -> Probe:
        app = self.sides[side].app(self.apps, bundle)
        return Probe(app, home, root, profile, bundle, self.site, args, name, self.logs)

    def set_args(self, tag: str) -> list[str]:
        return [f"--load={self.site.url('a.test', '/set/' + tag)}",
                f"--password={self.site.url('a.test', '/login')}|gate-user-{tag}|{self.site.values[tag]['g_persist']}pw"]

    def check_layout(self, side: str, root: Path, lines: list[str]) -> None:
        """The root is where this side's Chromium looks for its default data dir exactly when the app's is: with
        CrProductDirName, Application Support/<CrProductDirName> as the probe's own process reads them."""
        support = next((l.split(" ", 1)[1] for l in lines if l.startswith("APP_SUPPORT ")), None)
        product = next((l.split(" ", 1)[1] if " " in l else "" for l in lines if l.startswith("PRODUCT_DIR")), None)
        if support is None:
            return  # the probe did not get that far; its own failure says why
        default = f"{support}/{product}" if product else None
        if self.sides[side].product_dir_name and default != str(root):
            raise CannotRun(f"{side}: the test root {root} is not Chromium's default data dir {default} although the "
                            "app's would be: the harness layout is wrong, not the engine")

    def setter(self, side: str, home: Home, bundle: str, root: Path, profile: Path, tag: str, name: str,
               extra: list[str] | None = None) -> dict:
        probe = self.probe(side, home, bundle, root, profile, self.set_args(tag) + (extra or []), name)
        code = probe.finish()
        self.check_layout(side, root, probe.lines)
        self.environment(name)
        return {"exit": code, "lines": probe.lines}

    def check(self, side: str, home: Home, bundle: str, root: Path, profile: Path, tag: str, name: str,
              extra: list[str] | None = None) -> dict:
        """Opens the profile with `side`, loads /check/<tag>, and reads what came back."""
        report = self.logs / f"{name}.report.json"
        probe = self.probe(side, home, bundle, root, profile,
                           [f"--load={self.site.url('a.test', '/check/' + tag)}", f"--report={report}", *(extra or [])],
                           name)
        code = probe.finish()
        self.environment(name)
        data = {}
        if report.exists():
            try:
                data = json.loads(report.read_text())
            except json.JSONDecodeError as error:
                data = {"unreadable": str(error)}
        return {"exit": code, "lines": probe.lines, "server": self.site.take(tag), "report": data}

    def keychain_failed(self, name: str) -> list[str]:
        """In real mode, what a probe's Chromium logged when it got no key from the disposable keychain."""
        log_file = self.logs / f"{name}.chromium.log"
        if self.mode != "real" or not log_file.exists():
            return []
        text = log_file.read_text(errors="replace")
        return [m for m in KEYCHAIN_FAILED[:2] if m in text]

    def environment(self, name: str) -> None:
        failed = self.keychain_failed(name)
        if failed:
            raise CannotRun(f"{name}: Chromium got no key from the disposable keychain after the preflight did "
                            f"({', '.join(failed)}): the session, not the engine")

    def verdict(self, tag: str, seen: dict, *, label: str, expect_late: bool | None = None) -> dict:
        """Which of the tag's cookies and its sign-in came back with their values."""
        values = self.site.values[tag]
        top = seen["server"]["top"] or {}
        chips = seen["server"]["chips"] or {}
        listed = {c["name"]: c["value"] for c in (seen["report"].get("cookies") or []) if c.get("domain", "").endswith("a.test")}
        lost = [name for name in PERSISTENT if top.get(name) != values[name]]
        changed = [name for name in PERSISTENT if name in top and top[name] != values[name]]
        result = {
            "server_saw": len([n for n in PERSISTENT if top.get(n) == values[n]]), "expected": len(PERSISTENT),
            "lost": lost, "changed": changed,
            "chips": chips.get("g_chips") == values["g_chips"],
            "session_gone": "g_session" not in top,
            "listed_equal": len([n for n in PERSISTENT if listed.get(n) == values[n]]),
            "late": top.get("g_late") == values["g_late"],
        }
        revealed = [r.get("password") for r in seen["report"].get("revealed") or []]
        result["login"] = f"{values['g_persist']}pw" in revealed
        result["probe_exit"] = seen["exit"]
        problems = []
        if seen["exit"] != 0:
            problems.append(f"probe exit {seen['exit']} ({'; '.join(seen['lines'][-3:])})")
        if lost:
            problems.append(f"{len(lost)} of {len(PERSISTENT)} persistent cookies not read back: {', '.join(lost[:6])}")
        if not result["chips"]:
            problems.append("the partitioned (CHIPS) cookie was not read back")
        if not result["login"]:
            problems.append("the saved sign-in's password was not read back")
        if not result["session_gone"]:
            problems.append("the session cookie survived a restart (persist_session_cookies is off)")
        result["problems"] = problems
        log(f"{label}: {'ok' if not problems else 'FAIL: ' + '; '.join(problems)}")
        return result

    def gate(self, variant: str, problems: list[str]) -> None:
        self.failures += [f"{variant}: {p}" for p in problems]

    # -- variants --------------------------------------------------------------------------------------------------

    def upgrade(self) -> dict:
        bundle, home = "com.cmuxterm.cookiegate.upgrade", self.home("upgrade")
        home.add_item(bundle, self.cdhashes)
        root, profile = self.profile(home, bundle)
        tag = self.site.tag("upgrade")
        made = self.setter("previous", home, bundle, root, profile, tag, "upgrade-1-previous-set")
        before = rows(profile)
        seen = self.check("new", home, bundle, root, profile, tag, "upgrade-2-new-check")
        after = rows(profile)
        result = self.verdict(tag, seen, label="upgrade (PREVIOUS sets, NEW reads)")
        result.update(set_exit=made["exit"], set_lines=made["lines"], rows_before=before, rows_after=after)
        problems = list(result["problems"])
        if made["exit"] != 0 or "FLUSHED" not in made["lines"]:
            problems.insert(0, f"PREVIOUS did not set and flush (exit {made['exit']}: {'; '.join(made['lines'][-3:])})")
        if not before.get("Cookies"):
            problems.append("PREVIOUS wrote no persistent cookie rows")
        if before["Cookies"] is not None and after["Cookies"] != before["Cookies"]:
            problems.append(f"Cookies rows {before['Cookies']} -> {after['Cookies']}")
        if before["Login Data"] is not None and after["Login Data"] != before["Login Data"]:
            problems.append(f"Login Data rows {before['Login Data']} -> {after['Login Data']}")
        self.gate("upgrade", problems)
        return result

    def crash(self) -> dict:
        bundle, home = "com.cmuxterm.cookiegate.crash", self.home("crash")
        home.add_item(bundle, self.cdhashes)
        root, profile = self.profile(home, bundle)
        tag = self.site.tag("crash")
        probe = self.probe("previous", home, bundle, root, profile,
                           self.set_args(tag) + [f"--late={self.site.url('a.test', '/late/' + tag)}", "--hang"],
                           "crash-1-previous-set-killed")
        reached = probe.wait_for("LATE_SET", 150)
        probe.kill()
        probe.reap()
        before = rows(profile)
        seen = self.check("new", home, bundle, root, profile, tag, "crash-2-new-check")
        result = self.verdict(tag, seen, label="crash (PREVIOUS killed after its flush, NEW reads)")
        result.update(killed_after=[l for l in probe.lines if l in ("FLUSHED", "LATE_SET")], rows_before_kill_read=before,
                      rows_after=rows(profile))
        problems = list(result["problems"])
        if not reached:
            problems.insert(0, f"PREVIOUS never reached its flush ({'; '.join(probe.lines[-3:])})")
        self.gate("crash", problems)
        return result

    def downgrade(self) -> dict:
        bundle, home = "com.cmuxterm.cookiegate.downgrade", self.home("downgrade")
        home.add_item(bundle, self.cdhashes)
        root, profile = self.profile(home, bundle)
        tag = self.site.tag("downgrade")
        made = self.setter("new", home, bundle, root, profile, tag, "downgrade-1-new-set")
        before = rows(profile)
        old = self.check("previous", home, bundle, root, profile, tag, "downgrade-2-previous-check")
        middle = rows(profile)
        previous_read = self.verdict(tag, old, label="downgrade (NEW sets, PREVIOUS reads) [recorded]")
        again = self.check("new", home, bundle, root, profile, tag, "downgrade-3-new-again")
        back = self.verdict(tag, again, label="downgrade (then NEW again) [gating]")
        problems = list(back["problems"])
        if made["exit"] != 0:
            problems.insert(0, f"NEW did not set (exit {made['exit']})")
        self.gate("downgrade", problems)
        return {"previous_read": previous_read, "new_again": back, "rows_after_new": before,
                "rows_after_previous": middle, "rows_after_new_again": rows(profile)}

    def channel(self) -> dict:
        home = self.home("channel")
        bundles = ("com.cmuxterm.cookiegate.nightly", "com.cmuxterm.cookiegate.rc")
        result, problems = {}, []
        places = {}
        for bundle in bundles:
            home.add_item(bundle, self.cdhashes)
            places[bundle] = self.profile(home, bundle)
            tag = self.site.tag("channel-" + bundle.rsplit(".", 1)[1])
            made = self.setter("previous", home, bundle, *places[bundle], tag, f"channel-1-previous-set-{tag}")
            if made["exit"] != 0:
                problems.append(f"{bundle}: PREVIOUS did not set (exit {made['exit']})")
        for bundle in bundles:
            tag = "channel-" + bundle.rsplit(".", 1)[1]
            other = "channel-" + [b for b in bundles if b != bundle][0].rsplit(".", 1)[1]
            seen = self.check("new", home, bundle, *places[bundle], tag, f"channel-2-new-check-{tag}")
            verdict = self.verdict(tag, seen, label=f"channel {bundle}")
            listed = {c["name"]: c["value"] for c in seen["report"].get("cookies") or []}
            leaked = [n for n in PERSISTENT if listed.get(n) == self.site.values[other][n]]
            verdict["other_channel_values_seen"] = len(leaked)
            problems += [f"{bundle}: {p}" for p in verdict["problems"]]
            if leaked:
                problems.append(f"{bundle} sees {len(leaked)} of the other channel's cookies")
            result[bundle] = verdict
        self.gate("channel", problems)
        return result

    def concurrent(self) -> dict:
        bundle, home = "com.cmuxterm.cookiegate.concurrent", self.home("concurrent")
        home.add_item(bundle, self.cdhashes)
        root, profile = self.profile(home, bundle)
        tag = self.site.tag("concurrent")
        first = self.probe("new", home, bundle, root, profile, self.set_args(tag) + ["--hold=25"],
                           "concurrent-1-new-first-holding")
        first_up = first.wait_for("HOLDING", 150)
        second = self.probe("new", home, bundle, root, profile,
                            [f"--load={self.site.url('a.test', '/second/' + tag)}", "--timeout=60"],
                            "concurrent-2-new-second")
        second_code = second.finish(90)
        first_code = first.finish(120)
        seen = self.check("new", home, bundle, root, profile, tag, "concurrent-3-new-check")
        verdict = self.verdict(tag, seen, label="concurrent (two NEW on one root; first's cookies after) [recorded]")
        top = seen["server"]["top"] or {}
        forwarded = (self.logs / "concurrent-2-new-second.stderr.log").read_text(errors="replace")
        forwarded_to_first = ("Opening in existing browser session" in forwarded
                              or any("Opening in existing" in l for l in second.lines))
        landed = top.get("g_second") == self.site.values[tag]["g_second"]
        observed = (f"second instance {'was forwarded to the first (process singleton) and ' if forwarded_to_first else ''}"
                    f"exited {second_code}; its cookie {'landed' if landed else 'did not land'}; the first exited "
                    f"{first_code} ({'clean' if first_code == 0 else 'not clean: 4 is its own deadline, -9 killed at the bound'}); "
                    f"{verdict['server_saw']} of {len(PERSISTENT)} of the first's persistent cookies read back after")
        log(f"concurrent today: {observed}")
        return {"observed": observed, "first_reached_hold": first_up, "first_exit": first_code,
                "second_exit": second_code, "second_forwarded_to_first": forwarded_to_first,
                "second_lines": second.lines[-8:], "second_cookie_landed": landed,
                "after": verdict}


def summary(run: Run, previous: Side, new: Side, variants: list[str]) -> str:
    out = ["## CEF cookie survival", "",
           f"PREVIOUS `{previous.ref[:12]}` {previous.manifest.get('version')} (Chromium {previous.manifest.get('chromium')}),"
           f" CrProductDirName `{previous.product_dir_name}`", "",
           f"NEW `{new.ref[:12]}` {new.manifest.get('version')} (Chromium {new.manifest.get('chromium')}),"
           f" CrProductDirName `{new.product_dir_name}`", ""]
    out.append(f"Keychain: {run.keychain_note}")
    out.append("")
    out.append("**PASS**: every cookie and sign-in survived." if not run.failures else "**FAIL**:")
    out += [f"- {f}" for f in run.failures]
    recorded = []
    if "downgrade" in run.results:
        read = run.results["downgrade"]["previous_read"]
        recorded.append(f"- downgrade: PREVIOUS read {read['server_saw']} of {read['expected']} of NEW's persistent cookies, "
                        f"sign-in {'kept' if read['login'] else 'lost'} (rows after it: {run.results['downgrade']['rows_after_previous']})")
    if "concurrent" in run.results:
        recorded.append(f"- concurrent: {run.results['concurrent']['observed']}")
    if recorded:
        out += ["", "Recorded (not gating):"] + recorded
    out += ["", "| variant | result |", "|---|---|"]
    for name in variants:
        out.append(f"| {name} | `{json.dumps(run.results.get(name), default=str)[:600]}` |")
    return "\n".join(out) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--previous-ref", required=True)
    parser.add_argument("--new-ref", required=True)
    parser.add_argument("--repo", default=str(TOOLS))
    parser.add_argument("--work")
    parser.add_argument("--variants", default=",".join(ALL_VARIANTS))
    parser.add_argument("--summary")
    parser.add_argument("--json")
    parser.add_argument("--keychain", choices=("auto", "real", "mock"), default="auto")
    parser.add_argument("--keep", action="store_true", help="keep the work folder (homes, profiles, logs)")
    args = parser.parse_args()
    variants = [v for v in args.variants.split(",") if v]
    if sys.platform != "darwin" or any(v not in ALL_VARIANTS for v in variants):
        print(f"harness.py: macOS only; variants are {', '.join(ALL_VARIANTS)}", file=sys.stderr)
        return 2
    repo = Path(args.repo)
    cache = Path(os.environ.get("CMUX_COOKIE_SURVIVAL_CACHE") or Path.home() / "Library/Caches/com.cmuxterm.cookie-survival")
    # Not under /tmp or /var: macOS reports a home there as /tmp/... (NSSearchPathForDirectoriesInDomains), the
    # resolved root is /private/tmp/..., and Chromium compares the two as written, so it would take every root for
    # a custom one and pick "v11" whatever the Info.plist says. Run.check_layout refuses such a layout.
    (cache / "runs").mkdir(parents=True, exist_ok=True)
    work = Path(args.work) if args.work else Path(tempfile.mkdtemp(prefix="run-", dir=cache / "runs"))
    work.mkdir(parents=True, exist_ok=True)
    work = work.resolve()
    try:
        previous_ref = git(repo, "rev-parse", "--verify", args.previous_ref + "^{commit}").strip()
        new_ref = git(repo, "rev-parse", "--verify", args.new_ref + "^{commit}").strip()
        previous = Side("previous", previous_ref, repo, work, cache)
        new = Side("new", new_ref, repo, work, cache)
        site = Site(work)
        run = Run(previous, new, site, work, args.keychain)
        for name in variants:
            log(f"== {name}")
            run.results[name] = getattr(run, name)()
    except CannotRun as error:
        print(f"cookie-survival: not judged: {error}", file=sys.stderr)
        return 69
    text = summary(run, previous, new, variants)
    print(text)
    if args.summary:
        with open(args.summary, "a") as handle:
            handle.write(text)
    if args.json:
        Path(args.json).write_text(json.dumps({"previous": previous.describe(), "new": new.describe(),
                                               "keychain": run.keychain_note, "failures": run.failures,
                                               "results": run.results}, indent=1, default=str))
    if not args.keep and not args.work:
        shutil.rmtree(work, ignore_errors=True)
    return 1 if run.failures else 0


if __name__ == "__main__":
    sys.exit(main())
