#!/usr/bin/env python3
"""Set up a developer Mac to sign and install the cmux-next iPhone app's dev builds (try.sh, review.sh).

  setup-device-signing.sh [check] [--tag TAG]... [--device-id UDID] [--json]
  setup-device-signing.sh --fix [--yes] [--owner NAME] [--udid UDID[=NAME]]... [--cert-sha1 SHA1]...
                          [--out FILE] [--asc-profile NAME] [--json]
  setup-device-signing.sh install FILE

A phone build arrives unsigned (made on the Linux build pool, or a fleet Mac); this Mac signs it with its own
Apple Development identity and a development profile that names the phone (sign_device_app.py), then installs
it. Nothing here builds anything.

`check` (the default) reads and changes nothing:
  - Xcode at /Applications/Xcode.app, with devicectl (always run with DEVELOPER_DIR pointing at it);
  - an Apple Development identity of team 7WLXT3NR37, with its private key, in the keychain;
  - each connected iPhone of this Mac's person (scripts/lib/iphone-review-targets.sh's rule: a phone this Mac
    lists in ~/.config/cmux/iphone-device-ids, the default, the --device-id, or one plugged in by USB; another
    phone reached only over Wi-Fi is skipped), paired with this Mac, with Developer Mode on;
  - for each phone, a profile for each bundle (dev.cmux.mobile.<tag> and its .notification-content and
    .notification-service; --tag, default dev, the cmux Dev app try.sh installs), chosen by
    sign_device_app.fit_bundle: the same choice the signer makes, so ok here means the signer will sign.
It prints one line per item (ok, missing or skipped) and, for each missing one, the exact fix. --json prints one
object instead (schema cmux.ios-device-signing.v1). Exit 0 when a device install would sign on every phone, else 1.

`--fix` makes what is missing through the App Store Connect API (the `asc` CLI with the team's API key):
  1. registers each phone App Store Connect does not list (and enables one that is disabled);
  2. with no Apple Development identity: makes a private key and a CSR here (/usr/bin/openssl), has App Store
     Connect issue a DEVELOPMENT certificate for it, imports the key and the certificate into the login keychain
     and deletes the key file; no key material is ever printed;
  3. makes, or replaces when it lacks something, one development profile per person, "cmux dev <owner> wildcard",
     for the team's wildcard App ID (*), listing that person's development certificates and phones; the
     certificates and phones an earlier one listed that are still valid stay in it, so a person's second Mac
     keeps the first one's;
  4. installs that profile in ~/Library/Developer/Xcode/UserData/Provisioning Profiles.
Every step reads first, so a second run changes nothing. Each App Store Connect write is asked first; --yes
answers yes, and is only for when the person said so. With no terminal to ask and no --yes it changes nothing:
it prints each change it would make, and exits 1.
For someone else's phone (an admin with the key): --udid UDID[=NAME] --owner LOGIN --cert-sha1 SHA1 (the SHA-1
their `check` prints for their identity) --out FILE writes their profile to FILE and touches nothing of this Mac's;
they install it with `install FILE`. Without an App Store Connect key it changes nothing and prints those ways.

`install FILE` puts a development profile someone sent into place (local only), then checks.

Its tests: python3 ios/tests/test_cnx_review.py (SetupDeviceSigningTests)
"""
import argparse
import base64
import datetime
import getpass
import hashlib
import importlib.util
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile

TEAM = "7WLXT3NR37"
XCODE = "/Applications/Xcode.app"
PROFILE_INSTALL_DIR = "~/Library/Developer/Xcode/UserData/Provisioning Profiles"
SCHEMA = "cmux.ios-device-signing.v1"
TOOL = "cmux-next-ios/scripts/setup-device-signing.sh"
# A kept profile must outlive this; one closer to its end is made again.
RENEW_DAYS = 30
IDENTITY_PREFIXES = ("Apple Development:", "iPhone Developer:")

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))


def _load_signer():
    # By path: run with `python3 -I`, this script's folder is not on sys.path.
    spec = importlib.util.spec_from_file_location("sign_device_app", os.path.join(HERE, "sign_device_app.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


signer = _load_signer()

FIX_XCODE = ("install Xcode in /Applications/Xcode.app (the App Store, or developer.apple.com) and open it once so it "
             "installs its device support; nothing builds on this Mac, devicectl and the signing tools come with it")
FIX_IDENTITY = (f"{TOOL} --fix (makes one through App Store Connect), or in Xcode: Settings > Accounts > your team > "
                "Manage Certificates > + > Apple Development")
FIX_WWDR = ("macOS does not trust the certificate's chain: install Apple's \"Worldwide Developer Relations - G3\" "
            "intermediate from https://www.apple.com/certificateauthority/ (opening Xcode once installs it too)")
FIX_DEVMODE = "on the iPhone: Settings > Privacy & Security > Developer Mode > On, restart it and confirm"
FIX_TRUST = "unlock the iPhone and tap Trust when it asks about this Mac (unplug it and plug it in again if it does not ask)"
FIX_CONNECT = "connect your iPhone to this Mac by USB, unlock it and tap Trust, then rerun"


class FixError(Exception):
    pass


class Declined(Exception):
    pass


def quiet(text):
    """The last useful line of a tool's error output; never a line that could carry key material."""
    lines = [line.strip() for line in (text or "").splitlines()
             if line.strip() and "PRIVATE KEY" not in line and "BEGIN " not in line]
    return (lines[-1] if lines else "no error output")[-300:]


def norm_udid(udid):
    return str(udid or "").replace("-", "").upper()


def norm_sha1(sha1):
    return re.sub(r"[^0-9A-Fa-f]", "", str(sha1 or "")).upper()


def default_owner():
    try:
        raw = os.environ.get("USER") or getpass.getuser()
    except (KeyError, OSError):  # no login name at all (a bare container)
        raw = ""
    return re.sub(r"[^A-Za-z0-9._-]", "", raw or "") or "me"


def parse_devices(data):
    """devicectl `list devices` JSON to the physical iPhones (and iPads) it can reach or sees by USB, as dicts.
    Reachable is scripts/lib/iphone-review-targets.sh's rule (booted, or a Wi-Fi tunnel that is up)."""
    phones = []
    for d in ((data or {}).get("result") or {}).get("devices") or []:
        hw = d.get("hardwareProperties") or {}
        conn = d.get("connectionProperties") or {}
        props = d.get("deviceProperties") or {}
        if hw.get("platform") != "iOS" or hw.get("reality") != "physical":
            continue
        udid = hw.get("udid") or d.get("identifier")
        if not udid:
            continue
        transport = conn.get("transportType") or ""
        reachable = str(props.get("bootState") or "").lower() == "booted" or (
            transport == "localNetwork" and conn.get("tunnelState") != "unavailable" and bool(props.get("developerModeStatus")))
        if not reachable and transport != "wired":
            continue
        phones.append({"udid": str(udid), "name": str(props.get("name") or udid),
                       "model": str(hw.get("marketingName") or hw.get("productType") or ""), "transport": transport,
                       "paired": conn.get("pairingState") == "paired",
                       "developer_mode": str(props.get("developerModeStatus") or "")})
    return phones


def phone_owner(phone, known, default, ignored, requested):
    """Whether a connected phone is this person's (iphone-review-targets.sh review_phone_owner): yes, ignored
    or wifi-unknown."""
    udid = phone["udid"].lower()
    if requested and udid == requested.lower():
        return "yes"
    if udid in ignored:
        return "ignored"
    if udid in known or (default and udid == default.lower()):
        return "yes"
    return "yes" if phone["transport"] == "wired" else "wifi-unknown"


def read_udid_list(path):
    """First column of each line of an iphone-device-ids style file, lowercased (`#` lines skipped)."""
    try:
        lines = open(path, encoding="utf-8").read().splitlines()
    except OSError:
        return set()
    out = set()
    for line in lines:
        if line.strip().startswith("#") or not line.strip():
            continue
        out.add(line.split("\t")[0].strip().lower())
    return out


class System:
    """What check and fix read or change on this Mac. The tests replace it."""

    def __init__(self, xcode=XCODE, config_dir=None):
        self.xcode = xcode
        self.config_dir = config_dir or os.environ.get("CMUX_CONFIG_DIR") or os.path.expanduser("~/.config/cmux")

    def developer_env(self):
        return dict(os.environ, DEVELOPER_DIR=os.path.join(self.xcode, "Contents/Developer"))

    def run(self, args, env=None):
        return subprocess.run(args, capture_output=True, text=True, env=env)

    def must(self, args, what):
        result = self.run(args)
        if result.returncode != 0:
            raise FixError(f"could not {what}: {quiet(result.stderr or result.stdout)}")
        return result

    def now(self):
        return datetime.datetime.now(datetime.timezone.utc)

    def xcode_info(self):
        info = {"path": self.xcode, "present": os.path.isdir(os.path.join(self.xcode, "Contents/Developer")),
                "version": "", "devicectl": ""}
        if not info["present"]:
            return info
        try:
            with open(os.path.join(self.xcode, "Contents/version.plist"), "rb") as f:
                v = plistlib.load(f)
            info["version"] = f"{v.get('CFBundleShortVersionString', '')} ({v.get('ProductBuildVersion', '')})"
        except (OSError, ValueError):
            pass
        found = self.run(["xcrun", "--find", "devicectl"], env=self.developer_env())
        if found.returncode == 0:
            info["devicectl"] = found.stdout.strip()
        return info

    def identities(self):
        """Apple Development identities in the keychain: [{sha1, name, team, expires, problem}] ("" problem = valid)."""
        valid = {sha1 for sha1, _name, _problem in signer.identity_list()}
        pems = {}
        for prefix in IDENTITY_PREFIXES:
            out = self.run(["security", "find-certificate", "-a", "-Z", "-p", "-c", prefix.rstrip(":")]).stdout
            for m in re.finditer(r"SHA-1 hash:\s*([0-9A-Fa-f]{40})\s*(-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----)",
                                 out, re.S):
                pems[m.group(1).upper()] = m.group(2)
        found = []
        for sha1, name, problem in signer.identity_list(valid_only=False):
            if not name.startswith(IDENTITY_PREFIXES):
                continue
            team, expires = "", ""
            if sha1 in pems:
                text = subprocess.run(["openssl", "x509", "-noout", "-subject", "-enddate"], input=pems[sha1],
                                      capture_output=True, text=True).stdout
                m = re.search(r"OU\s*=\s*([A-Z0-9]{10})\b", text)
                team = m.group(1) if m else ""
                m = re.search(r"notAfter=(.+)", text)
                if m:
                    try:
                        expires = datetime.datetime.strptime(" ".join(m.group(1).split()), "%b %d %H:%M:%S %Y %Z").date().isoformat()
                    except ValueError:
                        expires = m.group(1).strip()
            found.append({"sha1": sha1, "name": name, "team": team, "expires": expires,
                          "problem": "" if sha1 in valid else (problem or "not valid")})
        return found

    def phones(self):
        """The iPhones devicectl lists (parse_devices), or None when it could not list them."""
        with tempfile.TemporaryDirectory(prefix="cmux-signing-devices.") as tmp:
            out = os.path.join(tmp, "devices.json")
            result = self.run(["xcrun", "devicectl", "list", "devices", "--json-output", out], env=self.developer_env())
            if result.returncode != 0 or not os.path.exists(out):
                return None
            try:
                with open(out, encoding="utf-8") as f:
                    return parse_devices(json.load(f))
            except ValueError:
                return None

    def known_phones(self):
        """(known UDIDs, the default UDID, ignored UDIDs), lowercased, from ~/.config/cmux."""
        default = ""
        try:
            default = open(os.path.join(self.config_dir, "iphone-device-id"), encoding="utf-8").readline().strip().lower()
        except OSError:
            pass
        return (read_udid_list(os.path.join(self.config_dir, "iphone-device-ids")), default,
                read_udid_list(os.path.join(self.config_dir, "iphone-device-ids-ignored")))

    def profiles(self):
        return signer.load_profiles(signer.PROFILE_DIRS)

    def decode_profile(self, path):
        result = self.run(["security", "cms", "-D", "-i", path])
        if result.returncode != 0:
            raise FixError(f"{path} is not a provisioning profile ({quiet(result.stderr)})")
        return plistlib.loads(result.stdout.encode())

    def login_keychain(self):
        out = self.run(["security", "login-keychain"]).stdout.strip().strip('"')
        return out or os.path.expanduser("~/Library/Keychains/login.keychain-db")


class Asc:
    """The `asc` CLI. Reads carry --read-only, so only the writes fix asks about can change the account."""

    def __init__(self, profile=None, binary=None):
        self.profile = profile
        self.binary = binary or shutil.which("asc") or ""

    def command(self, args, write=False):
        base = [self.binary] + (["--profile", self.profile] if self.profile else [])
        return base + ([] if write else ["--read-only"]) + list(args)

    def execute(self, cmd):
        result = subprocess.run(cmd, capture_output=True, text=True)
        return result.returncode, result.stdout, result.stderr

    def call(self, args, write=False):
        rc, out, err = self.execute(self.command(args, write))
        if rc != 0:
            raise FixError(f"asc {' '.join(args[:2])} failed: {quiet(err or out)}")
        try:
            return json.loads(out) if out.strip() else {}
        except ValueError:
            raise FixError(f"asc {' '.join(args[:2])} did not print JSON") from None

    def unavailable(self):
        """Why asc cannot reach App Store Connect, or "" when a key is set up (no network call)."""
        if not self.binary:
            return "the asc CLI is not installed (brew install asc)"
        rc, out, err = self.execute([self.binary] + (["--profile", self.profile] if self.profile else [])
                                    + ["auth", "status", "--output", "json"])
        if rc != 0:
            return f"asc auth status failed ({quiet(err or out)})"
        try:
            status = json.loads(out)
        except ValueError:
            return "asc auth status did not print JSON"
        names = [c.get("name") for c in status.get("credentials") or [] if isinstance(c, dict)]
        if self.profile:
            return "" if self.profile in names else f"asc has no App Store Connect API key named {self.profile!r}"
        return "" if names or status.get("environmentCredentialsComplete") else "asc has no App Store Connect API key"


def data(obj):
    value = (obj or {}).get("data")
    return value if isinstance(value, list) else ([value] if isinstance(value, dict) else [])


def attrs(item):
    return (item or {}).get("attributes") or {}


def parse_date(text):
    try:
        value = datetime.datetime.fromisoformat(str(text).replace("Z", "+00:00"))
    except ValueError:
        return None
    return value if value.tzinfo else value.replace(tzinfo=datetime.timezone.utc)


def cert_sha1(cert):
    content = attrs(cert).get("certificateContent") or ""
    try:
        return hashlib.sha1(base64.b64decode(content)).hexdigest().upper() if content else ""
    except ValueError:
        return ""


# --- check ----------------------------------------------------------------------------------------------------

class State:
    """One check's answer: items, readiness, and what fix needs from it."""

    def __init__(self):
        self.items = []
        self.targets = []       # this person's connected phones (dicts from parse_devices)
        self.known = set()      # this Mac's known phone UDIDs, lowercased
        self.identities = []    # valid Apple Development identities of the team

    def add(self, key, status, what, detail="", fix=""):
        self.items.append({"item": key, "status": status, "what": what, "detail": detail, "fix": fix})

    @property
    def ready(self):
        return bool(self.targets) and all(i["status"] in ("ok", "skipped") for i in self.items)


def profile_fix(phone, identities, owner):
    sha1 = identities[0]["sha1"] if identities else ""
    admin = (f"{TOOL} --fix --udid {phone['udid']} --owner {owner}" + (f" --cert-sha1 {sha1}" if sha1 else "")
             + f" --out {owner}.mobileprovision")
    return (f"{TOOL} --fix (registers the phone and makes your profile \"cmux dev {owner} wildcard\"); without an "
            f"App Store Connect key, an admin runs: {admin}, and you run: {TOOL} install {owner}.mobileprovision")


def check(system, tags, requested="", owner=None):
    state = State()
    owner = owner or default_owner()
    x = system.xcode_info()
    xcode_ok = bool(x["present"] and x["devicectl"])
    detail = " ".join(part for part in (x["path"], x["version"]) if part)
    if x["present"] and not x["devicectl"]:
        detail += ", but xcrun finds no devicectl in it"
    elif not x["present"]:
        detail += " is not installed"
    else:
        detail += ", devicectl found"
    state.add("xcode", "ok" if xcode_ok else "missing", "Xcode", detail, "" if xcode_ok else FIX_XCODE)

    team_ids = [i for i in system.identities() if i["team"] == TEAM]
    state.identities = [i for i in team_ids if not i["problem"]]
    if state.identities:
        state.add("identity", "ok", "Apple Development identity", "; ".join(
            f"{i['name']} (SHA-1 {i['sha1']}, expires {i['expires'] or 'unknown'})" for i in state.identities))
    else:
        broken = [i for i in team_ids if i["problem"]]
        if broken:
            fix = (FIX_WWDR + "; or " + FIX_IDENTITY) if any("NOT_TRUSTED" in i["problem"] for i in broken) else FIX_IDENTITY
            state.add("identity", "missing", "Apple Development identity", "; ".join(
                f"{i['name']} (SHA-1 {i['sha1']}) cannot sign: {i['problem']}" for i in broken), fix)
        else:
            state.add("identity", "missing", "Apple Development identity",
                      f"none of team {TEAM} with its private key in this keychain", FIX_IDENTITY)
    signing = {i["sha1"] for i in state.identities}

    phones = system.phones() if xcode_ok else None
    if phones is None:
        state.add("iphones", "missing", "iPhones", "not listed: devicectl " + ("did not answer" if xcode_ok else "needs Xcode"),
                  "fix Xcode first, then rerun" if not xcode_ok else "rerun; if it still fails, open Xcode once and accept its prompts")
    else:
        known, default, ignored = system.known_phones()
        state.known = known | ({default} if default else set())
        for p in phones:
            label = f"{p['name']} ({p['model']}, {p['udid']})" if p["model"] else f"{p['name']} ({p['udid']})"
            key, what = f"iphone:{p['udid']}", f"iPhone {label}"
            owned = phone_owner(p, known, default, ignored, requested)
            if owned == "ignored":
                state.add(key, "skipped", what, "listed in iphone-device-ids-ignored (pass --device-id to check it)")
                continue
            if owned != "yes":
                state.add(key, "skipped", what, "not registered on this Mac and reached only over Wi-Fi (someone else's "
                          f"phone nearby?); if it is yours, plug it in by USB once or pass --device-id {p['udid']}")
                continue
            state.targets.append(p)
            how = "connected by USB" if p["transport"] == "wired" else "connected over the network"
            if not p["paired"]:
                state.add(key, "missing", what, f"{how}, not paired with this Mac", FIX_TRUST)
            elif p["developer_mode"] != "enabled":
                state.add(key, "missing", what, f"{how}, paired, Developer Mode {p['developer_mode'] or 'unknown'}", FIX_DEVMODE)
            else:
                state.add(key, "ok", what, f"{how}, paired, Developer Mode on")
        if requested and not any(p["udid"].lower() == requested.lower() for p in phones):
            state.add(f"iphone:{requested}", "missing", f"iPhone {requested}", "asked for with --device-id, not connected",
                      FIX_CONNECT)
        if not state.targets:
            state.add("iphones", "missing", "iPhone", "no connected iPhone of yours", FIX_CONNECT)

    profiles = system.profiles()
    now = system.now()
    for p in state.targets:
        for tag in tags:
            app_id = f"dev.cmux.mobile.{tag}"
            for name, suffix in signer.BUNDLE_SUFFIX.items():
                bundle_id = app_id + suffix
                key, what = f"profile:{p['udid']}:{bundle_id}", f"profile for {bundle_id} on {p['name']}"
                try:
                    _path, profile, _ents = signer.fit_bundle(name, bundle_id, app_id, REPO, TEAM, [p["udid"]],
                                                              profiles, signing, now)
                except signer.SignError as error:
                    state.add(key, "missing", what, str(error), profile_fix(p, state.identities, owner))
                    continue
                exact = (profile.get("Entitlements") or {}).get("application-identifier") == f"{TEAM}.{bundle_id}"
                expires = profile.get("ExpirationDate")
                expires = expires.date().isoformat() if isinstance(expires, datetime.datetime) else "unknown"
                state.add(key, "ok", what, f"\"{profile.get('Name')}\" ({'exact' if exact else 'team wildcard'}), "
                          f"expires {expires}")
    return state


def render(state, out):
    for i in state.items:
        out(f"{i['status']:<8} {i['what']}: {i['detail']}")
        if i["fix"]:
            out(f"{'':8} fix: {i['fix']}")
    if state.ready:
        names = ", ".join(p["name"] for p in state.targets)
        out(f"ready: a phone build signs and installs on {len(state.targets)} iPhone(s) ({names})")
    else:
        missing = sum(1 for i in state.items if i["status"] == "missing")
        out(f"not ready: {missing} item(s) missing; fix them, then rerun {TOOL}")


def as_json(state, tags, extra=None):
    body = {"schema": SCHEMA, "team": TEAM, "tags": tags, "ready": state.ready, "items": state.items,
            "iphones": [p["udid"] for p in state.targets]}
    body.update(extra or {})
    return json.dumps(body, indent=2)


# --- fix ------------------------------------------------------------------------------------------------------

class Writer:
    """Every App Store Connect write goes through here: asked first (--yes answers), or only listed when nothing
    can ask (no terminal, no --yes)."""

    def __init__(self, yes, ask, out):
        self.yes, self.ask, self.out = yes, ask, out
        self.dry = not yes and ask is None
        self.done, self.would = [], []

    def write(self, desc, fn):
        if self.dry:
            self.would.append(desc)
            self.out(f"would: {desc}")
            return None
        if self.yes:
            self.out(f"==> {desc} (--yes)")
        elif not self.ask(desc):
            raise Declined(desc)
        result = fn()
        self.done.append(desc)
        return result


def tty_ask(desc):
    try:
        answer = input(f"{desc}? [y/N] ")
    except EOFError:
        return False
    return answer.strip().lower() in ("y", "yes")


def create_identity(system, asc, owner):
    """A new DEVELOPMENT certificate for a key made here, both imported into the login keychain; returns its SHA-1.
    The key exists only in a private temporary folder until the import, and is never printed."""
    with tempfile.TemporaryDirectory(prefix="cmux-dev-signing.") as tmp:
        os.chmod(tmp, 0o700)
        key, csr, cer = (os.path.join(tmp, n) for n in ("key.pem", "request.csr", "certificate.cer"))
        system.must(["/usr/bin/openssl", "genrsa", "-out", key, "2048"], "make the private key")
        os.chmod(key, 0o600)
        system.must(["/usr/bin/openssl", "req", "-new", "-key", key, "-out", csr, "-subj", f"/CN=cmux dev {owner}"],
                    "make the certificate signing request")
        created = asc.call(["certificates", "create", "--certificate-type", "DEVELOPMENT", "--csr", csr,
                            "--output", "json"], write=True)
        content = next((attrs(c).get("certificateContent") for c in data(created) if attrs(c).get("certificateContent")), "")
        if not content:
            raise FixError("App Store Connect issued the certificate but returned no content; rerun --fix")
        der = base64.b64decode(content)
        with open(cer, "wb") as f:
            f.write(der)
        keychain = system.login_keychain()
        system.must(["security", "import", key, "-k", keychain, "-t", "priv", "-f", "openssl",
                     "-T", "/usr/bin/codesign", "-T", "/usr/bin/security"], "import the private key into the login keychain")
        system.must(["security", "import", cer, "-k", keychain, "-t", "cert"], "import the certificate into the login keychain")
    sha1 = hashlib.sha1(der).hexdigest().upper()
    if not any(i["sha1"] == sha1 and i["team"] == TEAM and not i["problem"] for i in system.identities()):
        raise FixError(f"the new certificate (SHA-1 {sha1}) is in the keychain, but macOS does not list it as a valid "
                       f"signing identity: {FIX_WWDR}")
    return sha1


def wildcard_bundle(asc):
    """The team's wildcard App ID (identifier *), or None. The filtered read first, then every App ID."""
    for args in (["bundle-ids", "list", "--identifier", "*", "--limit", "200", "--output", "json"],
                 ["bundle-ids", "list", "--limit", "200", "--paginate", "--output", "json"]):
        for b in data(asc.call(args)):
            if attrs(b).get("identifier") == "*" and attrs(b).get("platform") in ("IOS", "UNIVERSAL", None):
                return b
    return None


def links(asc, what, profile_id):
    return {str(x.get("id")) for x in data(asc.call(["profiles", "links", what, "--id", profile_id, "--limit", "200",
                                                    "--paginate", "--output", "json"]))}


def fix(system, asc, opts, ask, out):
    owner = opts.owner or default_owner()
    admin = bool(opts.cert_sha1)
    extra = []
    for spec in opts.udid:
        udid, _, name = spec.partition("=")
        if not re.fullmatch(r"[0-9A-Fa-f-]{20,40}", udid):
            raise FixError(f"--udid {spec}: not a device UDID")
        extra.append({"udid": udid, "name": name or f"iPhone of {owner}"})
    if admin and not extra:
        raise FixError("--cert-sha1 (a profile for someone else) needs their phone: --udid UDID")
    state = check(system, opts.tags, opts.device_id, owner)
    result = {"state": state, "done": [], "would": [], "blocked": []}
    if state.ready and not extra and not opts.out:
        return result
    why = asc.unavailable()
    if why:
        target = state.targets[0]["udid"] if state.targets else "<your iPhone's UDID>"
        sha1 = state.identities[0]["sha1"] if state.identities else "<your identity's SHA-1, from check>"
        result["blocked"] = [
            f"App Store Connect: {why}. Nothing was changed. The other ways:",
            "  - set up the team's App Store Connect API key (it is in 1Password): `asc auth login`, or ASC_KEY_ID, "
            f"ASC_ISSUER_ID and ASC_PRIVATE_KEY_PATH; then rerun {TOOL} --fix",
            f"  - or ask an admin to run: {TOOL} --fix --udid {target} --owner {owner} --cert-sha1 {sha1} "
            f"--out {owner}.mobileprovision; then install what they send: {TOOL} install {owner}.mobileprovision"]
        if not state.identities:
            result["blocked"].append("  - an admin's profile needs your identity first: Xcode > Settings > Accounts > "
                                     "your team > Manage Certificates > + > Apple Development")
        return result

    writer = Writer(opts.yes, ask, out)
    devices = data(asc.call(["devices", "list", "--platform", "IOS", "--limit", "200", "--paginate", "--output", "json"]))
    by_udid = {norm_udid(attrs(d).get("udid")): d for d in devices}

    # 1. The phones: registered (or enabled) in the team.
    if admin:
        phones = list(extra)  # someone else's: never this Mac's own phones
    else:
        phones = [{"udid": p["udid"], "name": f"{p['name']} ({owner})"[:50]} for p in state.targets] + extra
    want_devices, new_names = set(), []
    for p in phones:
        known = by_udid.get(norm_udid(p["udid"]))
        if known and attrs(known).get("status") == "DISABLED":
            writer.write(f"enable iPhone {attrs(known).get('name')} ({p['udid']}) in App Store Connect (it is disabled)",
                         lambda d=known: asc.call(["devices", "update", "--id", str(d["id"]), "--status", "ENABLED",
                                                   "--output", "json"], write=True))
            if not writer.dry:
                known.setdefault("attributes", {})["status"] = "ENABLED"
        elif not known:
            made = writer.write(f"register iPhone {p['name']} ({p['udid']}) in App Store Connect",
                                lambda p=p: asc.call(["devices", "register", "--name", p["name"], "--udid", p["udid"],
                                                      "--platform", "IOS", "--output", "json"], write=True))
            known = (data(made) or [None])[0]
            if known is None:
                new_names.append(p["name"])
                continue
            devices.append(known)
            by_udid[norm_udid(p["udid"])] = known
        want_devices.add(str(known["id"]))
    if not admin:
        # This Mac's other phones that the team already lists (not connected now) stay in the person's profile.
        for udid in state.known:
            d = by_udid.get(norm_udid(udid))
            if d and attrs(d).get("status") != "DISABLED":
                want_devices.add(str(d["id"]))

    # 2. The identity: the person's own, made here when the keychain has none.
    mine = {norm_sha1(s) for s in opts.cert_sha1} if admin else {i["sha1"] for i in state.identities}
    new_cert = False
    if not admin and not state.identities:
        sha1 = writer.write(f"create an Apple Development certificate for {owner} in App Store Connect (its key is made "
                            "here and imported into the login keychain; the key file is deleted)",
                            lambda: create_identity(system, asc, owner))
        if sha1:
            mine.add(sha1)
        else:
            new_cert = True
    certs = data(asc.call(["certificates", "list", "--certificate-type", "DEVELOPMENT,IOS_DEVELOPMENT", "--limit", "200",
                           "--paginate", "--output", "json"]))
    live = {str(c["id"]): c for c in certs}
    want_certs = {str(c["id"]) for c in certs if cert_sha1(c) in mine}
    if not want_certs and not new_cert:
        raise FixError("none of " + ("the --cert-sha1 certificates" if admin else "this Mac's Apple Development identities")
                       + " is a development certificate of the team in App Store Connect"
                       + ("" if admin else f" (made by another team or revoked); fix the identity first: {FIX_IDENTITY}"))

    # 3. The person's profile for the team's wildcard App ID.
    wild = wildcard_bundle(asc)
    if wild is None:
        wild = (data(writer.write("register the team's wildcard App ID (*) in App Store Connect",
                                  lambda: asc.call(["bundle-ids", "create", "--identifier", "*", "--name", "cmux dev wildcard",
                                                    "--platform", "IOS", "--output", "json"], write=True))) or [None])[0]
        if wild is None and not writer.dry:
            raise FixError("App Store Connect registered no wildcard App ID; rerun --fix")
    name = f"cmux dev {owner} wildcard"
    existing = [p for p in data(asc.call(["profiles", "list", "--name", name, "--profile-type", "IOS_APP_DEVELOPMENT",
                                          "--limit", "200", "--output", "json"])) if attrs(p).get("name") == name]
    renew_by = system.now() + datetime.timedelta(days=RENEW_DAYS)
    keep, stale = None, []
    for p in existing:
        has_devices, has_certs = links(asc, "devices", str(p["id"])), links(asc, "certificates", str(p["id"]))
        # What it listed that is still valid stays: a person's other Mac's certificate and phones.
        enabled = {str(x["id"]) for x in devices if attrs(x).get("status") != "DISABLED"}
        want_certs |= {c for c in has_certs
                       if c in live and (parse_date(attrs(live[c]).get("expirationDate")) or renew_by) > system.now()}
        want_devices |= has_devices & enabled
        bundle = data(asc.call(["profiles", "links", "bundle-id", "--id", str(p["id"]), "--output", "json"]))
        expires = parse_date(attrs(p).get("expirationDate"))
        p["_fits"] = bool(attrs(p).get("profileState") == "ACTIVE" and wild is not None and bundle
                          and str(bundle[0].get("id")) == str(wild["id"]) and expires is not None and expires > renew_by)
        p["_devices"], p["_certs"] = has_devices, has_certs
    for p in existing:
        complete = want_devices <= p["_devices"] and want_certs <= p["_certs"] and not new_names and not new_cert
        if keep is None and p["_fits"] and complete:
            keep = p
        else:
            stale.append(p)
    if not want_devices and not new_names:
        raise FixError("no phone for the profile: connect your iPhone, or pass --udid UDID")
    for p in stale:
        writer.write(f"delete the profile \"{name}\" ({attrs(p).get('profileState')}, id {p['id']}) in App Store Connect: "
                     "a new one replaces it", lambda p=p: asc.call(["profiles", "delete", "--id", str(p["id"]), "--confirm",
                                                                     "--output", "json"], write=True))
    profile_id = str(keep["id"]) if keep else ""
    if not keep:
        phone_words = ", ".join(sorted(attrs(d).get("name") or str(d["id"]) for d in devices if str(d["id"]) in want_devices)
                                + new_names)
        created = writer.write(f"create the development profile \"{name}\" in App Store Connect (team wildcard App ID; "
                               f"{len(want_certs) + int(new_cert)} certificate(s); phones: {phone_words})",
                               lambda: asc.call(["profiles", "create", "--name", name, "--profile-type", "IOS_APP_DEVELOPMENT",
                                                 "--bundle", str(wild["id"]), "--certificate", ",".join(sorted(want_certs)),
                                                 "--device", ",".join(sorted(want_devices)), "--output", "json"], write=True))
        created = (data(created) or [None])[0]
        profile_id = str(created["id"]) if created else ""

    # 4. The profile on this Mac (and in --out). Local writes and App Store Connect reads: not asked.
    if profile_id:
        uuid = attrs(keep if keep else created).get("uuid")
        local = {str(p.get("UUID")) for _path, p in system.profiles()}
        if not admin and (not uuid or uuid not in local):
            out(f"==> installing \"{name}\" in {PROFILE_INSTALL_DIR}")
            asc.call(["profiles", "local", "install", "--id", profile_id, "--install-dir",
                      os.path.expanduser(PROFILE_INSTALL_DIR), "--force", "--output", "json"])
        if opts.out:
            asc.call(["profiles", "download", "--id", profile_id, "--output", opts.out])
            out(f"==> wrote \"{name}\" to {opts.out}; its owner installs it with: {TOOL} install {os.path.basename(opts.out)}")
    elif admin and opts.out and not writer.dry:
        raise FixError("no profile was made, so nothing was written to --out")
    result.update(state=check(system, opts.tags, opts.device_id, owner), done=writer.done, would=writer.would)
    return result


def install(system, path, tags, requested, out):
    profile = system.decode_profile(path)
    ents = profile.get("Entitlements") or {}
    if not str(ents.get("application-identifier", "")).startswith(TEAM + "."):
        raise FixError(f"{path} is not a profile of team {TEAM} ({ents.get('application-identifier') or 'no app id'})")
    if ents.get("get-task-allow") is not True:
        raise FixError(f"{path} is not a development profile")
    expires = profile.get("ExpirationDate")
    if isinstance(expires, datetime.datetime):
        if expires.tzinfo is None:
            expires = expires.replace(tzinfo=datetime.timezone.utc)
        if expires <= system.now():
            raise FixError(f"{path} expired on {expires.date().isoformat()}")
    uuid = str(profile.get("UUID") or "")
    if not re.fullmatch(r"[0-9A-Fa-f-]{36}", uuid):
        raise FixError(f"{path} has no UUID")
    folder = os.path.expanduser(PROFILE_INSTALL_DIR)
    os.makedirs(folder, exist_ok=True)
    shutil.copyfile(path, os.path.join(folder, uuid + ".mobileprovision"))
    out(f"==> installed \"{profile.get('Name')}\" ({uuid}) in {PROFILE_INSTALL_DIR}")
    return check(system, tags, requested)


def main(argv=None, system=None, asc=None, ask="tty", out=print):
    p = argparse.ArgumentParser(prog="setup-device-signing.sh", description=__doc__,
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("command", nargs="?", default="check", choices=["check", "install"])
    p.add_argument("file", nargs="?", help="install: the .mobileprovision to put in place")
    p.add_argument("--fix", action="store_true", help="make what is missing through App Store Connect (asks first)")
    p.add_argument("--yes", action="store_true", help="answer yes to each App Store Connect write (only when the person said so)")
    p.add_argument("--json", action="store_true", help="one JSON object instead of lines")
    p.add_argument("--tag", action="append", help="the dev tags whose bundles to check (default: dev, the cmux Dev app)")
    p.add_argument("--device-id", default="", help="count this phone as yours (as review.sh --device-id)")
    p.add_argument("--owner", help="the profile's owner (default: your login name)")
    p.add_argument("--udid", action="append", default=[], help="--fix: also register this phone, UDID or UDID=NAME")
    p.add_argument("--cert-sha1", action="append", default=[], help="--fix: a profile for someone else, with their certificate")
    p.add_argument("--out", help="--fix: also write the profile to this file")
    p.add_argument("--asc-profile", help="the asc authentication profile to use (asc --profile)")
    a = p.parse_args(argv)
    a.tags = a.tag or ["dev"]
    for tag in a.tags:
        if not re.fullmatch(r"[a-z0-9][a-z0-9-]*", tag):
            p.error(f"--tag {tag}: lowercase letters, digits and dashes")
    if a.command == "install" and (a.fix or not a.file):
        p.error("install takes one FILE and no --fix")
    if a.command == "check" and a.file:
        p.error(f"unexpected argument {a.file}")
    if (a.udid or a.cert_sha1 or a.out or a.yes) and not a.fix:
        p.error("--udid, --cert-sha1, --out and --yes go with --fix")
    system = system or System()
    if ask == "tty":
        ask = tty_ask if sys.stdin.isatty() else None
    say = (lambda line: print(line, file=sys.stderr)) if a.json else out
    done, would, blocked = [], [], []
    try:
        if a.command == "install":
            state = install(system, a.file, a.tags, a.device_id, say)
        elif a.fix:
            result = fix(system, asc or Asc(a.asc_profile), a, ask, say)
            state, done, would, blocked = result["state"], result["done"], result["would"], result["blocked"]
            if not done and not would and not blocked:
                say("==> nothing to change in App Store Connect")
        else:
            state = check(system, a.tags, a.device_id, a.owner)
    except Declined as error:
        say(f"stopped: you said no to: {error}. Nothing after it was done; rerun {TOOL} --fix to continue")
        return 1
    except FixError as error:
        say(f"setup-device-signing: {error}")
        return 1
    if a.json:
        out(as_json(state, a.tags, {"changes": done, "would": would, "blocked": blocked} if a.fix else None))
    else:
        render(state, out)
        for line in blocked:
            out(line)
        if would:
            out(f"would make {len(would)} App Store Connect change(s), listed above; nothing was changed. Run it in a "
                f"terminal to answer each, or rerun with --yes once the person agreed")
    if would or blocked:
        return 1
    if a.fix and a.cert_sha1:
        return 0  # a profile for someone else: this Mac's own readiness is not the question
    return 0 if state.ready else 1


if __name__ == "__main__":
    sys.exit(main())
