#!/usr/bin/env python3
"""Give the generated UI-test runner app the host app's home-screen icon and name (build.sh, before sign.py).

  brand_runner.py --products DIR [--name NAME]

Xcode makes CmuxPhoneDriverRunner-Runner.app from its stock XCTRunner template, so on a phone it shows as a
generic test runner. This copies the host app's compiled icon (Assets.car and its AppIcon*.png files) and the
icon keys of its Info.plist (CFBundleIcons, CFBundleIcons~ipad) into every *-Runner.app under DIR/*-iphoneos,
and sets the runner's CFBundleDisplayName. Bundle ids, executables and the .xctestrun stay as they are.
Run it on unsigned products: it changes the bundle, so sign.py has to sign afterwards. Running it twice is fine.
"""
import argparse
import glob
import os
import plistlib
import shutil
import sys

HOST_APP = "CmuxPhoneDriver.app"
RUNNER_NAME = "iPhone Use"
ICON_KEYS = ("CFBundleIcons", "CFBundleIcons~ipad")


def load_plist(path):
    with open(path, "rb") as f:
        return plistlib.load(f)


def brand(host, runner, name):
    """Copies HOST's icon into RUNNER and names it NAME. Returns the files copied."""
    host_info = load_plist(os.path.join(host, "Info.plist"))
    if not any(k in host_info for k in ICON_KEYS):
        raise SystemExit(f"{os.path.basename(host)} has no app icon (CFBundleIcons); was AppIcon.icon compiled?")
    copied = []
    for path in [os.path.join(host, "Assets.car")] + sorted(glob.glob(os.path.join(host, "AppIcon*.png"))):
        if os.path.isfile(path):
            shutil.copy2(path, os.path.join(runner, os.path.basename(path)))
            copied.append(os.path.basename(path))
    info_path = os.path.join(runner, "Info.plist")
    info = load_plist(info_path)
    for key in ICON_KEYS:
        if key in host_info:
            info[key] = host_info[key]
        else:
            info.pop(key, None)
    info["CFBundleDisplayName"] = name
    with open(info_path, "wb") as f:
        plistlib.dump(info, f, fmt=plistlib.FMT_BINARY)
    return copied


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--products", required=True)
    parser.add_argument("--name", default=RUNNER_NAME)
    args = parser.parse_args()
    branded = 0
    for platform_dir in sorted(glob.glob(os.path.join(args.products, "*-iphoneos"))):
        host = os.path.join(platform_dir, HOST_APP)
        runners = sorted(glob.glob(os.path.join(platform_dir, "*-Runner.app")))
        if not os.path.isdir(host) or not runners:
            continue
        for runner in runners:
            copied = brand(host, runner, args.name)
            print(f"branded {os.path.basename(runner)} as {args.name!r} ({', '.join(copied)})", file=sys.stderr)
            branded += 1
    if not branded:
        print(f"no {HOST_APP} with a *-Runner.app under {args.products}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
