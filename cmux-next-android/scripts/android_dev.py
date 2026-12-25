#!/usr/bin/env python3
"""Build, install, and inspect cmux Android debug builds. Requires Python 3.11+.

  android-live doctor
  android-live devices
  android-live review --tag daily-check
  android-live build --tag daily-check --run --with-tests
  android-live run --tag daily-check --scene workspaces --appearance dark
  android-live switch --tag daily-check --serial emulator-5554 get tabs.history
  android-live test --tag daily-check --class BuildIdentityDeviceTest RustMobileApiTest
  android-live test --tag daily-check --layouts --results-dir reports/device-01
  android-live scenes --serial emulator-5554 --tag daily-check --scenes welcome chief
  android-live record --serial emulator-5554 --tag daily-check --scenes setup workspaces

By default review installs on one USB phone without launching. Add --all-usb to install on
every authorized USB phone. Use --run for a dedicated emulator. Use --launch
explicitly for a normal app launch on a USB phone. Review with --sign-in or
--pair launches the tagged build. No permission grants, app removal or data clearing.
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
if sys.version_info < (3, 11):
    sys.exit("Use Python 3.11 or newer for android-live.")

import dev_build as build
import dev_backend
from dev_device import Problem, select, targets
from dev_target import package_for
from dev_layouts import validate_results_dir
from dev_verify import run_layout_tests, run_tests, screenshot, test_classes, validate_junit_path

DELEGATES = {
    "emulator": ("dev_emulator.py", "Start a dedicated headless Android emulator"),
    "ffi": ("dev_ffi.py", "Inspect, seed or restore shared Rust artifacts"),
    "switch": ("switch.py", "Read or change a switch in an open, unlocked debug app"),
    "scenes": ("capture-scenes.py", "Capture emulator demo routes in multiple sizes and themes"),
    "record": ("capture-scenes.py", "Record emulator demo routes and a timeline"),
    "link": ("verify-local-link.py", "Test a local disposable Rust host with an emulator"),
}


class Parser(argparse.ArgumentParser):
    def error(self, message):
        # Never echo an invalid argument, such as a credential pasted by mistake.
        self.exit(2, f"Invalid command or arguments. See {self.prog} --help.\n")


def parse(argv):
    parser = Parser(prog="android-live", description=__doc__, allow_abbrev=False,
                    formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("doctor", help="Check SDK, JDK, native libraries and connected targets")
    commands.add_parser("devices", help="List masked USB device IDs and emulator serials")
    for command, (_, description) in DELEGATES.items():
        commands.add_parser(command, help=description)
    for command, description in (
        ("build", "Build and validate debug APKs. Use --run to install and open on an emulator"),
        ("review", "Build and install on a USB phone. Use --emulator for a simulator"),
        ("swap", "Rebuild and update one emulator or --device without clearing its data"),
        ("install", "Install the most recent signed debug build for this tag"),
        ("session", "Check an open, tagged debug session or opt in to staging sign-in and pairing"),
        ("status", "Identify the installed package and compare it with the last build"),
        ("verify", "Require the installed APK to match the last verified build"),
        ("run", "Open an installed app on the emulator or explicitly use --device"),
        ("shot", "Save a PNG of this app on an emulator"),
        ("test", "Run instrumentation tests on an emulator after checking both installed APKs"),
    ):
        p = commands.add_parser(command, help=description, allow_abbrev=False)
        p.add_argument("--tag", help="Isolated app and dev build space. Omit to use cmux.")
        p.add_argument("--serial", help="Select an identifier from devices")
        p.add_argument("--receipt", type=Path, help="Save a JSON receipt without device serial or logs")
        if command not in ("shot", "test"):
            group = p.add_mutually_exclusive_group()
            group.add_argument("--device", action="store_true", help="Use one connected USB phone")
            group.add_argument("--emulator", action="store_true", help="Use a dedicated emulator")
            if command in ("review", "install"):
                group.add_argument("--all-usb", action="store_true", help="Install on all USB phones")
            if command == "review":
                group.add_argument("--phones", nargs="+", metavar="USB_ID",
                                   help="Review the exact masked USB IDs from devices, in order, with one build")
        if command in ("build", "review", "swap", "install"):
            p.add_argument("--with-tests", action="store_true", help="Include emulator-only test APK")
            p.add_argument("--launch", action="store_true", help="Launch the selected app after installing")
            if command != "install":
                p.add_argument("--skip-unit", action="store_true", help="Skip JVM tests for a quick iteration")
            if command == "build":
                p.add_argument("--run", action="store_true", help="Install and run on the selected emulator")
            if command == "review":
                p.add_argument("--reuse", action="store_true", help="Recheck and use this tag's last local build")
        if command in ("review", "session"):
            login = p.add_mutually_exclusive_group()
            login.add_argument("--sign-in", action="store_true",
                               help="Sign a tagged app in with a fresh staging session. Personal profile on USB, agent on emulator")
            login.add_argument("--no-auth", action="store_true", help="Leave existing login state alone (default)")
            login.add_argument("--clear-auth", action="store_true",
                               help="Sign out of this isolated debug tag and verify a signed-out cold launch")
            login.add_argument("--manual-pairing", action="store_true",
                               help="Sign in and leave Mac pairing to the person using the app")
            pairing = p.add_mutually_exclusive_group()
            pairing.add_argument("--pair", action="store_true", help="Connect through the matching tagged Mac's normal approval flow")
            pairing.add_argument("--approve-first", action="store_true",
                                 help="Pair with a running approval-first Mac. Require a visible request, personal Allow and relaunch")
            p.add_argument("--mac-app", type=Path, help="Running tagged cmux DEV app for --pair")
            p.add_argument("--backend", help="dev, preview-N, a permitted HTTPS origin, tag-stack, tag-stack-public or default. "
                           "Review configures it. Session verifies it without changing it.")
            if command == "review":
                p.add_argument("--start-stack", action="store_true", help="Start the selected tag stack before review")
            p.add_argument("--relaunch", action="store_true", help="Verify the same session after a normal credential-free cold launch")
            p.add_argument("--forbid-tailnet", action="store_true", help="Require an observed LAN or WAN link with --pair")
            p.add_argument("--require-relay", action="store_true", help="Reject a direct link with --pair")
            p.add_argument("--relay-check", action="store_true",
                           help="Test a one-launch relay-only connection and a subsequent normal relaunch with --pair")
            p.add_argument("--restart-mac", action="store_true",
                           help="Restart only the paired tagged Mac app in the background and verify automatic reconnection")
        if command in ("build", "review", "swap", "install", "run"):
            p.add_argument("--scene", help="Registered demo scene on an emulator. Implies launch.")
            p.add_argument("--appearance", choices=("light", "dark"))
        if command in ("build", "review", "swap", "install", "run", "shot"):
            p.add_argument("--shot", type=Path, required=command == "shot", help="New emulator PNG path")
        if command == "test":
            p.add_argument("--junit", type=Path, help="New TEST-*.xml report with per-method Android results, including failures")
            p.add_argument("--layouts", action="store_true",
                           help="Run every ordinary method once on its phone or tablet layout. Reject skips.")
            p.add_argument("--results-dir", type=Path,
                           help="New directory for per-batch TEST-*.xml reports. Required with --layouts.")
            p.add_argument("--class", dest="classes", nargs="+", default=[],
                           help="One or more class names or Class#method. Defaults to the ordinary device suite")
    args = parser.parse_args(argv)
    for key in ("device", "emulator", "all_usb", "with_tests", "launch", "skip_unit", "run",
                "reuse", "scene", "appearance", "shot", "receipt", "serial", "tag", "phones", "clear_auth", "restart_mac",
                "sign_in", "no_auth", "pair", "mac_app", "manual_pairing", "backend",
                "start_stack", "relaunch", "forbid_tailnet", "require_relay", "relay_check", "approve_first"):
        if not hasattr(args, key):
            setattr(args, key, None)
    return args


def configure_adb():
    # A shell with a remote server or forwarding configuration must not direct
    # a local phone review onto a different computer.
    for key in ("ANDROID_SERIAL", "ADB_SERVER_SOCKET", "ANDROID_ADB_SERVER_ADDRESS",
                "ANDROID_ADB_SERVER_PORT", "ADB_SERVER_PORT", "ADB"):
        os.environ.pop(key, None)
    sdk, tools = build.toolchain()
    adb = str(sdk / "platform-tools/adb")
    os.environ["PATH"] = str(sdk / "platform-tools") + os.pathsep + os.environ.get("PATH", os.defpath)
    return sdk, tools, adb


def device_list(adb):
    found = []
    for target in targets(adb):
        device = {"id": target.label, "state": target.state if target.state in ("device", "unauthorized") else "offline"}
        try:
            device.update(target.check())
        except Problem as error:
            device["issue"] = str(error)
        found.append(device)
    return found


def execute(args, adb: str) -> dict:
    app = package_for(args.tag)
    cmd = args.command
    install = cmd in ("swap", "review", "install")
    usb = bool(args.device or args.all_usb or (cmd == "review" and not args.emulator))
    args.pair = bool(args.pair or args.approve_first)
    login = bool(args.sign_in or args.manual_pairing)
    access = login or args.pair
    review = bool(access or args.clear_auth or args.relaunch or args.backend is not None)
    if args.clear_auth and (access or args.no_auth):
        raise Problem("Use --clear-auth by itself, without sign-in or pairing.")
    if args.restart_mac and not args.pair:
        raise Problem("Use --restart-mac with --pair and the matching tagged Mac.")
    if args.phones and (args.serial or len(set(args.phones)) != len(args.phones) or
                        not all(re.fullmatch(r"usb-[0-9a-f]{10}", item) for item in args.phones)):
        raise Problem("Use distinct masked USB IDs from devices with --phones, without --serial.")
    if args.start_stack and args.backend not in ("tag-stack", "tag-stack-public"):
        raise Problem("--start-stack requires --backend tag-stack or tag-stack-public.")
    if (args.forbid_tailnet or args.require_relay or args.relay_check) and not args.pair:
        raise Problem("Checking the link route requires --pair.")
    if args.manual_pairing and args.pair:
        raise Problem("Choose either --manual-pairing or --pair.")
    if args.mac_app and not args.pair or args.pair and not args.mac_app:
        raise Problem("Supply --pair and --mac-app together, using the matching running tagged Mac dev build.")
    if (access and args.no_auth) or (review and (args.all_usb or args.shot or args.scene)):
        raise Problem("Use explicit live targets for review, without --all-usb, demos or screenshots.")
    if (review or cmd == "session") and not args.tag:
        raise Problem("Session commands require an isolated --tag.")
    launch = bool(cmd == "run" or args.run or args.launch or args.scene or (args.shot and cmd != "shot")
                  or (cmd == "review" and review))
    if args.run and usb:
        raise Problem("--run is emulator-only. For a phone, use --device --launch.")
    if args.all_usb and (args.serial or launch):
        raise Problem("Use --all-usb only for installation without launching or selecting a serial.")
    if usb and (args.scene or args.shot or args.with_tests):
        raise Problem("Test APKs, demo scenes and screenshots require a dedicated emulator.")
    if args.appearance and not args.scene:
        raise Problem("Use --appearance with --scene.")
    if args.scene and args.scene not in json.loads((build.ANDROID / "parity/scenes.json").read_text()):
        raise Problem("Choose a registered scene from parity/scenes.json.")
    if args.shot and (args.shot.suffix.lower() != ".png" or args.shot.exists() or args.shot.is_symlink()):
        raise Problem("Choose a new PNG file for --shot.")
    if args.receipt and (args.receipt.suffix.lower() != ".json" or args.receipt.is_symlink() or args.receipt.exists()):
        raise Problem("Choose a new JSON file for --receipt.")
    if cmd == "build":
        install = bool(usb or args.emulator or launch)
        if args.serial and not install:
            raise Problem("Use --run, --emulator or --device with --serial when building.")
    if cmd == "test":
        if args.layouts != (args.results_dir is not None) or (args.layouts and (args.classes or args.junit)):
            raise Problem("Use --layouts and --results-dir together, without --class or --junit.")
        if args.layouts:
            validate_results_dir(args.results_dir)
        test_classes(args.classes)
        validate_junit_path(args.junit)
    if args.phones:
        # Resolve every choice from the same USB snapshot. No late-arriving
        # device can implicitly opt into sign-in or receive a pairing request.
        attached = targets(adb)
        selected = []
        for usb_id in args.phones:
            phone, = select(attached, usb=True, serial=usb_id)
            if phone.label != usb_id or phone.current_user() != "0":
                raise Problem("Every selected USB target must match its masked ID and use its primary owner.")
            selected.append(phone)
    else:
        selected = select(targets(adb), usb=usb, serial=args.serial, all_usb=args.all_usb) if install or cmd != "build" else []
    origin = None
    if review:
        selection = args.backend if args.backend is not None else "default"
        origin = dev_backend.resolve(selection, args.tag, start=False) if not args.start_stack else None
    receipt = {"at": build.utc_now(), "command": cmd, "package": app, "tag": args.tag}
    record = None
    if cmd in ("build", "review", "swap") and not args.reuse:
        record = build.assemble(args.tag, tests=args.with_tests, unit=not args.skip_unit)
    elif cmd in ("review", "install", "test", "verify", "session") or (cmd == "status" and build.latest(args.tag).exists()):
        record = build.previous(args.tag, tests=args.with_tests or cmd == "test")
    if record:
        receipt["build"] = record
    if args.start_stack:
        origin = dev_backend.resolve(args.backend, args.tag, start=True)
    if review:
        mac_origin = (dev_backend.resolve("tag-stack", args.tag)
                      if args.pair and args.backend == "tag-stack-public" else origin or dev_backend.allowed("dev"))
    results = []
    restart_checks = []
    for target in selected:
        if install:
            result = target.install(app, Path(record["app"]["path"]), record["app"]["sha256"])
            if args.with_tests:
                test = record["test"]
                result["testApk"] = target.install(app + ".test", Path(test["path"]), test["sha256"], test=True)
        else:
            result = target.check()
            user = target.current_user()
            installed = target.installed_digest(app, user)
            result.update(installed=bool(installed), sha256=installed)
            if not installed and cmd != "status":
                raise Problem("Install the selected app first.")
            if record:
                result["matchesBuild"] = installed == record["app"]["sha256"]
                if cmd != "status" and not result["matchesBuild"]:
                    raise Problem("Installed APK differs from this tag's last build. Run install first.")
            if cmd == "test":
                if target.installed_digest(app + ".test", user) != record["test"]["sha256"]:
                    raise Problem("Install this tag's matching instrumentation APK with --with-tests.")
                hashes = {"app_sha256": record["app"]["sha256"], "test_sha256": record["test"]["sha256"]}
                if args.layouts:
                    result["instrumentation"] = run_layout_tests(target, app, results_dir=args.results_dir, **hashes)
                else:
                    result["instrumentation"] = run_tests(target, app, args.classes, junit=args.junit, **hashes)
        if cmd == "review" and args.backend is not None:
            dev_backend.configure(target, args.tag, origin)
        if launch:
            target.launch(app, args.scene, args.appearance)
            result["launchConfirmed"] = True
            if args.scene:
                result["fixture"] = args.scene
        if review or cmd == "session":
            from dev_session import session
            result["session"] = session(
                target, app, login=login, pair=bool(args.pair), mac_app=args.mac_app,
                backend=origin, relaunch=bool(args.relaunch or args.manual_pairing), forbid_tailnet=bool(args.forbid_tailnet),
                approve_first=bool(args.approve_first),
                require_relay=bool(args.require_relay), relay_check=bool(args.relay_check),
                expected_apk=record["app"]["sha256"],
                **({"mac_backend": mac_origin} if args.pair else {}),
                **({"clear_auth": True} if args.clear_auth else {}),
                **({"restart_checks": restart_checks} if args.restart_mac else {}),
            )
            if origin is not None:
                result["backendVerified"] = True
        if args.shot:
            result["screenshot"] = screenshot(target, app, args.shot)
        results.append(result)
        print(f"{target.label}  {result['model']}  {app}  " + (
            "installed" if result["installed"] else "absent"), file=sys.stderr, flush=True)
    if args.restart_mac:
        from dev_session import restart_and_verify
        if len(restart_checks) != len(selected):
            raise Problem("Missing a paired target. The Mac was left running.")
        restart_and_verify(app, restart_checks)
    if results:
        receipt["targets"] = results
    if args.receipt:
        build.write_record(args.receipt, receipt)
    return receipt


def main(argv=None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)
    os.umask(0o077)
    try:
        if argv and argv[0] in DELEGATES:
            name = argv.pop(0)
            if name not in ("ffi",) and "--help" not in argv and not (name == "switch" and argv == ["catalog"]):
                configure_adb()
            if name == "record":
                argv.insert(0, "--record")
            os.execv(sys.executable, [sys.executable, "-IB", str(HERE / DELEGATES[name][0]), *argv])
        args = parse(argv)
        sdk, tools, adb = configure_adb()
        if args.command in ("doctor", "devices"):
            if args.command == "doctor":
                build.check_tools(sdk, tools)
                print(f"SDK 35 and JDK ready. Emulator {'available' if (sdk / 'emulator/emulator').is_file() else 'missing'}.")
                ffi = build.native_inputs()
                print("Both Android Rust interfaces and ABIs checked. Source: " + ffi["source"] + ".")
            result = {"devices": device_list(adb)}
        else:
            result = execute(args, adb)
        print(json.dumps(result, indent=2))
        return 0
    except (Problem, ValueError) as error:
        if isinstance(error, json.JSONDecodeError):
            print("Could not read a JSON receipt or scene list. Rebuild or repair the checkout.", file=sys.stderr)
        else:
            print(str(error), file=sys.stderr)
        return 1
    except (OSError, KeyError, TypeError, AttributeError):
        print("Check the local SDK, build receipt and file permissions.", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    sys.exit(main())
