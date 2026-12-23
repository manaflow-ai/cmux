#!/usr/bin/env python3
"""Sign the driver runner's unsigned products (build.sh) on this Mac for development.

  sign.py --products DIR [--profile UUID] [--device UDID ...]

Signs, innermost first: every framework and dylib, the .xctest bundle, the UI-test runner app
(CmuxPhoneDriverRunner-Runner.app, which carries the .xctest) and the host app (CmuxPhoneDriver.app). Each gets the
development profile and entitlements Xcode would give it: application-identifier TEAM.<bundle id>,
com.apple.developer.team-identifier, get-task-allow. `codesign --verify --deep --strict` must pass.

The profile (unless --profile names one): a profile fits when its app id is the team wildcard (7WLXT3NR37.*), it is a development profile
(get-task-allow), it has not expired, it names every --device, and one of its certificates is a signing identity
in this Mac's keychain. Among those, the one that expires last wins. Exit 1 with the reason when none fits.
"""
import argparse
import datetime
import glob
import hashlib
import os
import plistlib
import re
import subprocess
import sys
import tempfile

TEAM = "7WLXT3NR37"
DIRS = ("~/Library/Developer/Xcode/UserData/Provisioning Profiles", "~/Library/MobileDevice/Provisioning Profiles")


def identities():
    out = subprocess.run(["security", "find-identity", "-v", "-p", "codesigning"], capture_output=True, text=True).stdout
    return set(re.findall(r"\b([0-9A-F]{40})\b", out))


def fits(profile, devices, ids, now):
    ents = profile.get("Entitlements") or {}
    if ents.get("application-identifier") != f"{TEAM}.*" or ents.get("get-task-allow") is not True:
        return False
    expires = profile.get("ExpirationDate")
    if isinstance(expires, datetime.datetime):
        if expires.tzinfo is None:
            expires = expires.replace(tzinfo=datetime.timezone.utc)
        if expires <= now:
            return False
    named = {str(d).upper() for d in profile.get("ProvisionedDevices") or []}
    if any(d.upper() not in named for d in devices):
        return False
    return any(hashlib.sha1(c).hexdigest().upper() in ids for c in profile.get("DeveloperCertificates") or [])


def pick(devices, wanted=None):
    """The decoded profile to sign with, or None."""
    ids, now, best = identities(), datetime.datetime.now(datetime.timezone.utc), None
    devices = devices or []
    for d in DIRS:
        for path in glob.glob(os.path.join(os.path.expanduser(d), "*.mobileprovision")):
            raw = subprocess.run(["security", "cms", "-D", "-i", path], capture_output=True).stdout
            try:
                profile = plistlib.loads(raw)
            except Exception:
                continue
            profile["_path"] = path
            if wanted and profile.get("UUID") != wanted:
                continue
            if fits(profile, devices, ids, now) and (best is None or profile["ExpirationDate"] > best["ExpirationDate"]):
                best = profile
    if best is not None:
        best["_identity"] = next(h for h in (hashlib.sha1(c).hexdigest().upper() for c in best["DeveloperCertificates"]) if h in ids)
    return best


def bundle_id(bundle):
    with open(os.path.join(bundle, "Info.plist"), "rb") as f:
        return plistlib.load(f)["CFBundleIdentifier"]


def codesign(path, identity, entitlements=None):
    cmd = ["codesign", "--force", "--sign", identity, "--timestamp=none", "--generate-entitlement-der"]
    if entitlements:
        cmd += ["--entitlements", entitlements]
    subprocess.run(cmd + [path], check=True, capture_output=True)


def sign_app(app, profile, work):
    """Signs APP (a .app) and everything inside it."""
    identity = profile["_identity"]
    for root, dirs, files in os.walk(app, topdown=False):
        for name in files:
            if name.endswith(".dylib"):
                codesign(os.path.join(root, name), identity)
        for name in dirs:
            if name.endswith(".framework"):
                codesign(os.path.join(root, name), identity)
    for root, dirs, _ in os.walk(app, topdown=False):
        for name in dirs:
            if name.endswith(".xctest"):
                codesign(os.path.join(root, name), identity)
    bid = bundle_id(app)
    ents = {
        "application-identifier": f"{TEAM}.{bid}",
        "com.apple.developer.team-identifier": TEAM,
        "get-task-allow": True,
        "keychain-access-groups": [f"{TEAM}.{bid}"],
    }
    ent_path = os.path.join(work, bid + ".entitlements")
    with open(ent_path, "wb") as f:
        plistlib.dump(ents, f)
    with open(profile["_path"], "rb") as src, open(os.path.join(app, "embedded.mobileprovision"), "wb") as dst:
        dst.write(src.read())
    codesign(app, identity, ent_path)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--products", required=True)
    parser.add_argument("--profile")
    parser.add_argument("--device", action="append", default=[])
    args = parser.parse_args()
    profile = pick(args.device, args.profile)
    if profile is None:
        print("no development profile for the team wildcard names these phones and has a certificate in this keychain", file=sys.stderr)
        return 1
    apps = sorted(glob.glob(os.path.join(args.products, "*-iphoneos", "*.app")))
    if not apps:
        print(f"no apps under {args.products}", file=sys.stderr)
        return 1
    with tempfile.TemporaryDirectory() as work:
        for app in apps:
            sign_app(app, profile, work)
            print(f"signed {os.path.basename(app)} with {profile['Name']}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
