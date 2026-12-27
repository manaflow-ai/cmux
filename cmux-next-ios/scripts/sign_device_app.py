#!/usr/bin/env python3
"""Sign the fleet's unsigned cmux-next iPhone app on this Mac, for the phones it installs on.

  sign_device_app.py --app CmuxMobileApp.app --checkout DIR --team 7WLXT3NR37 --device UDID [--device UDID ...]

The fleet (scripts/ci/cmux-next-ios-sim.sh handoff) builds the device app with
CODE_SIGNING_ALLOWED=NO, so it carries no signature and no entitlements. This signs it in place
with this Mac's Apple Development identity. Each bundle (the app and each extension) gets its own
development provisioning profile already on this Mac (Xcode's or a hand-installed one): one that
names that bundle's id exactly, else the team wildcard, names every target phone, and has a
certificate in the keychain. The app's exact-id profile is never put in an extension, whose id it
does not cover. Nothing is fetched or registered: a phone
no profile names is reported, never added to the team.

Each bundle's entitlements are its target's own file from the checkout (the exact commit the app
was built from: project.yml's device choice, no App Group), with Xcode's build variables put in,
plus `group.<app bundle id>` for the app and its Share extension when their profiles grant it,
plus the development keys Xcode adds (application-identifier, team-identifier, get-task-allow).
Every keychain group must be one the profile allows. Frameworks are signed first, then the
extensions, then the app; `codesign --verify --deep --strict` must pass.

Prints one JSON line: {"bundle_id": "...", "devices": [...], "bundles": [{"bundle": ..., "bundle_id": ...,
"profile": "<name>", "uuid": ..., "identity": "<sha1>"}, ...]}.
Exit 1 with the reason on stderr when no profile or identity fits.
Its tests: python3 ios/tests/test_cnx_review.py (SignerTests)
"""
import argparse
import datetime
import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile

# Each bundle in the app (by its directory name) and the entitlements file its target signs with on a
# device (project.yml: CMUX_MOBILE_APP_GROUP is NO for device builds, so the Keychain variant).
ENTITLEMENTS = {
    "CmuxMobileApp.app": "cmux-next-ios/App/CmuxMobileApp-Keychain.entitlements",
    "CmuxMobileNotificationContent.appex": "cmux-next-ios/NotificationContent/NotificationContent.entitlements",
    "CmuxMobileNotificationService.appex": "cmux-next-ios/NotificationService/NotificationService.entitlements",
    "CmuxMobileShareExtension.appex": "cmux-next-ios/ShareExtension/ShareExtension.entitlements",
}
# The bundles that share `group.<app bundle id>` when their profile grants it (the Share extension's
# handoff, verify/share-extension.md): an exact-id development profile made with the App Group. The
# team wildcard profile grants none, and then neither bundle carries the group.
SHARE_GROUP_BUNDLES = ("CmuxMobileApp.app", "CmuxMobileShareExtension.appex")
PROFILE_DIRS = ("~/Library/Developer/Xcode/UserData/Provisioning Profiles", "~/Library/MobileDevice/Provisioning Profiles")


class SignError(Exception):
    pass


def read_plist(path):
    with open(path, "rb") as f:
        return plistlib.load(f)


def read_text(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def profile_fits(profile, team, bundle_id, devices, identities, now):
    """Why PROFILE (a decoded provisioning profile dict) cannot sign BUNDLE_ID for DEVICES, or None when it can.
    IDENTITIES: the SHA-1s (upper hex) of this keychain's signing identities."""
    ents = profile.get("Entitlements") or {}
    app_id = ents.get("application-identifier", "")
    if app_id not in (f"{team}.{bundle_id}", f"{team}.*"):
        return f"names {app_id or 'no app'}"
    if ents.get("get-task-allow") is not True:
        return "is not a development profile"
    expires = profile.get("ExpirationDate")
    if isinstance(expires, datetime.datetime):
        if expires.tzinfo is None:
            expires = expires.replace(tzinfo=datetime.timezone.utc)
        if expires <= now:
            return "expired"
    provisioned = {str(d).upper() for d in profile.get("ProvisionedDevices") or []}
    missing = [d for d in devices if d.upper() not in provisioned]
    if missing:
        return "does not name " + ", ".join(missing)
    if not certificate(profile, identities):
        return "has no certificate in this keychain"
    return None


def certificate(profile, identities):
    """The SHA-1 of the first profile certificate this keychain can sign with, else None."""
    for cert in profile.get("DeveloperCertificates") or []:
        digest = hashlib.sha1(bytes(cert)).hexdigest().upper()
        if digest in identities:
            return digest
    return None


def choose_profile(profiles, team, bundle_id, devices, identities, now):
    """The best fitting (path, profile): an exact app id beats the team wildcard, then the latest expiry.
    Raises SignError naming why each one did not fit."""
    fits, why = [], []
    for path, profile in profiles:
        reason = profile_fits(profile, team, bundle_id, devices, identities, now)
        if reason is None:
            fits.append((path, profile))
        else:
            why.append(f"{profile.get('Name') or os.path.basename(path)}: {reason}")
    if not fits:
        raise SignError("no development profile on this Mac fits " + bundle_id + " for " + ", ".join(devices)
                        + (" (" + "; ".join(why[:8]) + ")" if why else " (no profiles found)")
                        + ". Install one that names the phone (Xcode > Settings > Accounts, or the team's"
                          " development profile), then rerun")

    def rank(item):
        ents = item[1].get("Entitlements") or {}
        exact = ents.get("application-identifier") == f"{team}.{bundle_id}"
        expires = item[1].get("ExpirationDate") or datetime.datetime.min
        if isinstance(expires, datetime.datetime) and expires.tzinfo is not None:
            expires = expires.replace(tzinfo=None)
        return (exact, expires)
    return max(fits, key=rank)


def entitlements(source_text, team, bundle_id, app_bundle_id):
    """A bundle's signing entitlements from its target's .entitlements text (Xcode's variables put in)."""
    text = (source_text.replace("$(AppIdentifierPrefix)", team + ".")
            .replace("$(DEVELOPMENT_TEAM)", team)
            .replace("$(PRODUCT_BUNDLE_IDENTIFIER)", bundle_id)
            .replace("$(CMUX_MOBILE_APP_BUNDLE_ID)", app_bundle_id))
    if "$(" in text:
        raise SignError("an entitlement has a build variable this signer does not know: "
                        + _VAR_RE.search(text).group(0))
    ents = plistlib.loads(text.encode())
    ents.pop("com.apple.security.application-groups", None)  # device builds carry no App Group
    ents["application-identifier"] = f"{team}.{bundle_id}"
    ents["com.apple.developer.team-identifier"] = team
    ents["get-task-allow"] = True
    return ents


def with_share_group(ents, name, profile, app_bundle_id):
    """ENTS plus `group.<app bundle id>` for a bundle of SHARE_GROUP_BUNDLES whose PROFILE grants it."""
    group = f"group.{app_bundle_id}"
    granted = (profile.get("Entitlements") or {}).get("com.apple.security.application-groups") or []
    if name in SHARE_GROUP_BUNDLES and group in granted:
        ents = dict(ents)
        ents["com.apple.security.application-groups"] = [group]
    return ents


def allowed(ents, profile):
    """Why the profile does not allow ENTS, or None."""
    granted = (profile.get("Entitlements") or {}).get("keychain-access-groups") or []
    for group in ents.get("keychain-access-groups") or []:
        if not any(group == g or (g.endswith(".*") and group.startswith(g[:-1])) for g in granted):
            return f"keychain group {group} is not in the profile"
    granted_groups = (profile.get("Entitlements") or {}).get("com.apple.security.application-groups") or []
    for group in ents.get("com.apple.security.application-groups") or []:
        if group not in granted_groups:
            return f"app group {group} is not in the profile"
    for key in ents:
        if key not in ("application-identifier", "com.apple.developer.team-identifier", "get-task-allow",
                       "keychain-access-groups", "com.apple.security.application-groups"):
            if key not in (profile.get("Entitlements") or {}):
                return f"entitlement {key} is not in the profile"
    return None


def bundles(app):
    """(path, directory name) of every bundle to sign, innermost first: extensions, then the app."""
    plugins = os.path.join(app, "PlugIns")
    out = []
    if os.path.isdir(plugins):
        for name in sorted(os.listdir(plugins)):
            if name.endswith(".appex"):
                out.append((os.path.join(plugins, name), name))
    out.append((app, os.path.basename(app)))
    return out


_ORIG_SUBPROCESS_RUN = subprocess.run
_HEX40_RE = re.compile(r"\b([0-9A-Fa-f]{40})\b")
_VAR_RE = re.compile(r"\$\([^)]*\)")
_BUNDLE_ID_RE = re.compile(r"dev\.cmux\.mobile\.[a-z0-9][a-z0-9-]*")


def _can_fast_decode_profile():
    if subprocess.run is not _ORIG_SUBPROCESS_RUN:
        return False
    sec = shutil.which("security")
    return sec is None or sec == "/usr/bin/security"


def _decode_cms_plist_fast(path):
    """Extract the embedded XML plist from a DER CMS .mobileprovision without forking `security cms`."""
    try:
        with open(path, "rb") as f:
            raw = f.read()
    except OSError:
        return None
    if not raw.startswith(b"\x30"):
        return None
    start = raw.find(b"<?xml")
    if start < 0:
        return None
    end = raw.rfind(b"</plist>", start)
    if end < 0:
        return None
    try:
        parsed = plistlib.loads(raw[start:end + 8])
    except Exception:  # noqa: BLE001 - fall back to security cms on non-contiguous/BER payloads
        return None
    return parsed if isinstance(parsed, dict) else None


def load_profiles(dirs):
    out = []
    fast_ok = _can_fast_decode_profile()
    for d in dirs:
        d = os.path.expanduser(d)
        try:
            with os.scandir(d) as it:
                names = sorted(e.name for e in it if e.name.endswith(".mobileprovision"))
        except OSError:
            continue
        for name in names:
            path = os.path.join(d, name)
            if fast_ok:
                parsed = _decode_cms_plist_fast(path)
                if parsed is not None:
                    out.append((path, parsed))
                    continue
            try:
                decoded = subprocess.run(["security", "cms", "-D", "-i", path], capture_output=True)
            except OSError:
                continue
            if decoded.returncode == 0:
                try:
                    out.append((path, plistlib.loads(decoded.stdout)))
                except Exception:  # noqa: BLE001 - an unreadable profile is skipped, never fatal
                    continue
    return out


def identities():
    out = subprocess.run(["security", "find-identity", "-v", "-p", "codesigning"], capture_output=True, text=True).stdout
    return {m.group(1).upper() for m in _HEX40_RE.finditer(out)}


def codesign(identity, path, ents=None, workdir=None):
    args = ["codesign", "--force", "--sign", identity, "--timestamp=none", "--generate-entitlement-der"]
    if ents is not None:
        file = os.path.join(workdir, hashlib.sha1(path.encode()).hexdigest() + ".entitlements")
        with open(file, "wb") as f:
            plistlib.dump(ents, f)
        args += ["--entitlements", file]
    result = subprocess.run(args + [path], capture_output=True, text=True)
    if result.returncode != 0:
        raise SignError(f"codesign {os.path.basename(path)} failed: {result.stderr.strip()[-400:]}")


def sign(a):
    info = read_plist(os.path.join(a.app, "Info.plist"))
    app_bundle_id = info.get("CFBundleIdentifier", "")
    if not _BUNDLE_ID_RE.fullmatch(app_bundle_id):
        raise SignError(f"{app_bundle_id or 'no bundle id'} is not a cmux-next dev build (dev.cmux.mobile.<tag>)")
    if info.get("CmuxMobileKeychainGroup") != f"{a.team}.{app_bundle_id}.push":
        raise SignError(f"Info.plist CmuxMobileKeychainGroup is {info.get('CmuxMobileKeychainGroup')!r}, "
                        f"not {a.team}.{app_bundle_id}.push (built without DEVELOPMENT_TEAM={a.team})")
    found = identities()
    if not found:
        raise SignError("no code signing identity in this keychain (an Apple Development certificate of team " + a.team + ")")
    profiles = load_profiles(PROFILE_DIRS)
    plan = plan_bundles(a.app, app_bundle_id, a.checkout, a.team, a.device, profiles, found,
                        datetime.datetime.now(datetime.timezone.utc))
    with tempfile.TemporaryDirectory() as work:
        for step in plan:
            frameworks = os.path.join(step["path"], "Frameworks")
            if os.path.isdir(frameworks):
                for name in sorted(os.listdir(frameworks)):
                    if name.endswith((".framework", ".dylib")):
                        codesign(step["identity"], os.path.join(frameworks, name))
            with open(step["profile_path"], "rb") as src, open(os.path.join(step["path"], "embedded.mobileprovision"), "wb") as dst:
                dst.write(src.read())
            codesign(step["identity"], step["path"], step["entitlements"], work)
    check = subprocess.run(["codesign", "--verify", "--deep", "--strict", a.app], capture_output=True, text=True)
    if check.returncode != 0:
        raise SignError("the signed app does not verify: " + check.stderr.strip()[-400:])
    print(json.dumps({"bundle_id": app_bundle_id, "devices": a.device, "bundles": [
        {"bundle": os.path.basename(step["path"]), "bundle_id": step["bundle_id"], "profile": step["profile"].get("Name"),
         "uuid": step["profile"].get("UUID"), "identity": step["identity"]} for step in plan]}))


def plan_bundles(app, app_bundle_id, checkout, team, devices, profiles, identities_found, now):
    """What signs each bundle (extensions first, then the app): its own profile, identity and entitlements.
    Raises SignError naming the bundle that has no fitting profile or whose entitlements the profile refuses."""
    plan = []
    for bundle, name in bundles(app):
        if name not in ENTITLEMENTS:
            raise SignError(f"{name} has no entitlements mapping in sign_device_app.py; add its target's file")
        bundle_id = read_plist(os.path.join(bundle, "Info.plist")).get("CFBundleIdentifier", "")
        if bundle != app and not bundle_id.startswith(app_bundle_id + "."):
            raise SignError(f"{name} is {bundle_id}, not under {app_bundle_id}")
        try:
            path, profile = choose_profile(profiles, team, bundle_id, devices, identities_found, now)
        except SignError as error:
            raise SignError(f"{name}: {error}") from None
        source = read_text(os.path.join(checkout, ENTITLEMENTS[name]))
        ents = with_share_group(entitlements(source, team, bundle_id, app_bundle_id), name, profile, app_bundle_id)
        reason = allowed(ents, profile)
        if reason:
            raise SignError(f"{name}: {reason} ({profile.get('Name')})")
        plan.append({"path": bundle, "bundle_id": bundle_id, "profile_path": path, "profile": profile,
                     "identity": certificate(profile, identities_found), "entitlements": ents})
    return plan


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--app", required=True)
    p.add_argument("--checkout", required=True)
    p.add_argument("--team", default="7WLXT3NR37")
    p.add_argument("--device", action="append", required=True)
    a = p.parse_args(argv)
    try:
        sign(a)
    except (SignError, OSError) as error:
        print(f"sign_device_app: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
