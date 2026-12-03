#!/usr/bin/env python3
"""Sign an unsigned cmux iPhone app on this Mac and install it on the connected iPhones.

  sign_and_install.py APP [--device UDID ...] [--team TEAMID] [--no-install] [--launch]

scripts/build.sh --device builds with code signing off. This signs the app in place with this
Mac's Apple Development identity and a development provisioning profile already on this Mac: one
that covers the app's bundle id (its exact id, else the team wildcard), names the phone, is not
expired and has its certificate in the keychain. Nothing is fetched or registered: a phone no
profile names is reported and skipped. Then it installs the app with devicectl on each phone
(every connected, paired iPhone when no --device is given).

Prints one line per phone. Exit 1 when a phone could not be signed for or installed on.
"""
import argparse
import datetime
import hashlib
import json
import os
import plistlib
import subprocess
import sys
import tempfile

PROFILE_DIRS = ("~/Library/Developer/Xcode/UserData/Provisioning Profiles", "~/Library/MobileDevice/Provisioning Profiles")
DEVELOPER_DIR = "/Applications/Xcode.app/Contents/Developer"


def run(args, **kwargs):
    env = dict(os.environ, DEVELOPER_DIR=DEVELOPER_DIR)
    return subprocess.run(args, capture_output=True, text=True, env=env, **kwargs)


def load_profiles():
    profiles = []
    for folder in PROFILE_DIRS:
        folder = os.path.expanduser(folder)
        if not os.path.isdir(folder):
            continue
        for name in sorted(os.listdir(folder)):
            if not name.endswith(".mobileprovision"):
                continue
            path = os.path.join(folder, name)
            decoded = subprocess.run(["security", "cms", "-D", "-i", path], capture_output=True)
            if decoded.returncode == 0:
                profiles.append((path, plistlib.loads(decoded.stdout)))
    return profiles


def keychain_identities():
    out = run(["security", "find-identity", "-v", "-p", "codesigning"]).stdout
    return {line.split()[1] for line in out.splitlines() if ") " in line and len(line.split()) > 2}


def choose_profile(profiles, team, bundle_id, device, identities, now):
    """The best profile for one phone: an exact app id beats the wildcard; the latest expiry wins a tie."""
    best = None
    for path, profile in profiles:
        app_id = profile.get("Entitlements", {}).get("application-identifier", "")
        if app_id not in (f"{team}.{bundle_id}", f"{team}.*"):
            continue
        if not profile.get("Entitlements", {}).get("get-task-allow"):
            continue
        if device not in profile.get("ProvisionedDevices", []):
            continue
        expires = profile["ExpirationDate"].replace(tzinfo=datetime.timezone.utc)
        if expires <= now:
            continue
        identity = next(
            (sha for sha in (hashlib.sha1(cert).hexdigest().upper() for cert in profile.get("DeveloperCertificates", [])) if sha in identities),
            None,
        )
        if identity is None:
            continue
        rank = (not app_id.endswith(".*"), expires)
        if best is None or rank > best[0]:
            best = (rank, path, profile, identity)
    return best and best[1:]


def entitlements(profile, team, bundle_id):
    """The development entitlements Xcode would write, kept inside what the profile allows."""
    return {
        "application-identifier": f"{team}.{bundle_id}",
        "com.apple.developer.team-identifier": team,
        "get-task-allow": True,
        "keychain-access-groups": [f"{team}.{bundle_id}"],
    }


def codesign(identity, path, ents_path=None):
    args = ["codesign", "--force", "--sign", identity, "--timestamp=none", "--generate-entitlement-der"]
    if ents_path:
        args += ["--entitlements", ents_path]
    result = run(args + [path])
    if result.returncode != 0:
        raise RuntimeError(f"codesign {os.path.basename(path)} failed: {result.stderr.strip()[-400:]}")


def sign(app, profile_path, profile, identity, team, bundle_id):
    nested = []
    for root, dirs, files in os.walk(app):
        for name in list(dirs):
            if name.endswith(".framework"):
                nested.append(os.path.join(root, name))
                dirs.remove(name)
        nested += [os.path.join(root, name) for name in files if name.endswith(".dylib")]
    for path in sorted(nested, key=len, reverse=True):
        codesign(identity, path)
    with open(profile_path, "rb") as src, open(os.path.join(app, "embedded.mobileprovision"), "wb") as dst:
        dst.write(src.read())
    with tempfile.NamedTemporaryFile(suffix=".plist") as ents:
        plistlib.dump(entitlements(profile, team, bundle_id), ents)
        ents.flush()
        codesign(identity, app, ents.name)
    check = run(["codesign", "--verify", "--deep", "--strict", app])
    if check.returncode != 0:
        raise RuntimeError(f"signature does not verify: {check.stderr.strip()[-400:]}")


def connected_iphones():
    with tempfile.NamedTemporaryFile(suffix=".json") as out:
        result = run(["xcrun", "devicectl", "list", "devices", "--json-output", out.name])
        if result.returncode != 0:
            raise RuntimeError(f"devicectl list failed: {result.stderr.strip()[-300:]}")
        devices = json.load(open(out.name))["result"]["devices"]
    phones = []
    for device in devices:
        hardware, connection = device.get("hardwareProperties", {}), device.get("connectionProperties", {})
        if hardware.get("deviceType") != "iPhone" or hardware.get("reality") != "physical":
            continue
        if connection.get("pairingState") != "paired" or connection.get("tunnelState") == "unavailable":
            continue
        phones.append((hardware.get("udid"), device.get("deviceProperties", {}).get("name", "iPhone"), hardware.get("marketingName", "")))
    return phones


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("app")
    parser.add_argument("--device", action="append")
    parser.add_argument("--team", default="7WLXT3NR37")
    parser.add_argument("--no-install", action="store_true")
    parser.add_argument("--launch", action="store_true")
    args = parser.parse_args(argv)

    app = os.path.abspath(args.app)
    with open(os.path.join(app, "Info.plist"), "rb") as f:
        bundle_id = plistlib.load(f)["CFBundleIdentifier"]
    phones = connected_iphones()
    if args.device:
        named = dict((udid, (udid, name, model)) for udid, name, model in phones)
        phones = [named.get(udid, (udid, "iPhone", "")) for udid in args.device]
    if not phones:
        print("sign_and_install: no connected, paired iPhone", file=sys.stderr)
        return 1

    profiles, identities, now = load_profiles(), keychain_identities(), datetime.datetime.now(datetime.timezone.utc)
    failed = False
    for udid, name, model in phones:
        label = f"{name} ({model}, {udid})"
        choice = choose_profile(profiles, args.team, bundle_id, udid, identities, now)
        if choice is None:
            print(f"{label}: BLOCKED: no development profile on this Mac covers {bundle_id} and names this phone")
            failed = True
            continue
        profile_path, profile, identity = choice
        try:
            sign(app, profile_path, profile, identity, args.team, bundle_id)
        except RuntimeError as error:
            print(f"{label}: BLOCKED: {error}")
            failed = True
            continue
        if args.no_install:
            print(f"{label}: signed {bundle_id} with “{profile['Name']}”")
            continue
        install = run(["xcrun", "devicectl", "device", "install", "app", "--device", udid, app])
        if install.returncode != 0:
            reason = (install.stderr or install.stdout).strip().splitlines()[-1:] or ["unknown"]
            print(f"{label}: BLOCKED: install failed ({reason[0]}); is the phone unlocked with Developer Mode on?")
            failed = True
            continue
        line = f"{label}: installed {bundle_id}, signed with “{profile['Name']}”"
        if args.launch:
            launch = run(["xcrun", "devicectl", "device", "process", "launch", "--terminate-existing", "--device", udid, bundle_id])
            line += "; launched" if launch.returncode == 0 else "; not launched (unlock the phone and open it)"
        print(line)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
