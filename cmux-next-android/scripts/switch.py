"""Read or change developer switches in the running, unlocked Android debug app.

Usage:
  switch.sh catalog
  switch.sh [--tag TAG] --serial SERIAL list
  switch.sh [--tag TAG] --serial SERIAL get NAME
  switch.sh [--tag TAG] --serial SERIAL set NAME VALUE
  switch.sh [--tag TAG] --serial SERIAL reset [NAME]
  switch.sh [--tag TAG] --device MASKED_USB_ID [--device MASKED_USB_ID ...] list
  switch.sh [--tag TAG] --all-usb list

--sim and --device preserve explicit target selection. --device accepts one or
more masked USB ids from the device list, while --all-usb selects every connected
USB phone. Network transports and emulators are never selected by either form.
Without --tag the target is dev.cmux.android. The selected app's current demo or
live settings are used. Billing is a demo switch. Reset without a name restores
every available catalog switch to its default. No command starts or restarts the app.
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass
import os
from pathlib import Path
import re
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from dev_device import Problem, Target, select, targets
from dev_target import package_for


@dataclass(frozen=True)
class Switch:
    title: str
    default: str
    choices: dict[str, str]


def catalog() -> dict[str, Switch]:
    # Read the actual Android catalog, which SettingsDeveloperTest checks against
    # iOS. Consume every declaration or fail closed if its literal form changes.
    source = HERE.parent / "app/src/main/java/dev/cmux/android/SettingsDeveloper.kt"
    body = source.read_text(encoding="utf-8").partition("val developerVariants = listOf(")[2].partition("\n)")[0]
    token = r'"([a-zA-Z0-9][a-zA-Z0-9_.-]{0,63})"'
    choice = re.compile(token + r'\s+to\s+"([^"]+)",\s*')
    entry = re.compile(r'\s*variant\(' + token + r',\s*"([^"]+)",\s*' + token + r',\s*(.*?)\s*\),', re.S)
    switches = {}
    while body.strip():
        match = entry.match(body)
        if not match:
            raise ValueError("Unexpected Android switch declaration.")
        name, title, default, options = match.groups()
        choices = {}
        while options:
            option = choice.match(options)
            if not option or option[1] in choices:
                raise ValueError("Unexpected Android switch choice.")
            choices[option[1]] = option[2]
            options = options[option.end():]
        if default not in choices or name in switches:
            raise ValueError("Invalid Android switch catalog.")
        switches[name] = Switch(title, default, choices)
        body = body[match.end():]
    if not switches:
        raise ValueError("Missing Android switch catalog.")
    return switches


class Parser(argparse.ArgumentParser):
    def error(self, message):
        # Never echo a rejected argument or any tool output.
        self.exit(2, "switch.sh: invalid arguments. See switch.sh --help.\n")


def arguments(switches, argv=None):
    parser = Parser(prog="switch.sh", description=__doc__, allow_abbrev=False,
                    formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--serial", action="append")
    parser.add_argument("--sim", action="append")
    parser.add_argument("--device", action="append")
    parser.add_argument("--all-usb", action="store_true",
                        help="Apply to every already connected USB phone. Never launches an app.")
    parser.add_argument("--tag", action="append")
    parser.add_argument("--adb", default=os.environ.get("ADB", "adb"))
    parser.add_argument("command", choices=("list", "get", "set", "reset", "catalog"))
    parser.add_argument("name", nargs="?")
    parser.add_argument("value", nargs="?")
    args = parser.parse_intermixed_args(argv)
    if len(args.tag or []) > 1:
        raise ValueError("Select at most one tag.")
    args.package = package_for(args.tag[0] if args.tag else None)
    selectors = [("serial", value) for value in args.serial or []]
    selectors += [("sim", value) for value in args.sim or []]
    selectors += [("device", value) for value in args.device or []]
    args.selectors = selectors
    if args.command == "catalog" and (selectors or args.all_usb):
        raise ValueError("catalog does not select a device.")
    if args.all_usb:
        if selectors:
            raise ValueError("Use --all-usb without --serial, --sim or --device.")
        args.selector, args.serial = None, None
    elif args.command != "catalog" or selectors:
        if not selectors or len({kind for kind, _ in selectors}) != 1:
            raise ValueError("Use one selector kind, with one or more USB ids when needed.")
        kind = selectors[0][0]
        if any(not re.fullmatch(r"[A-Za-z0-9_\[][A-Za-z0-9.\[\]:_-]{0,255}", value)
               for _, value in selectors):
            raise ValueError("Supply an explicit local Android target identifier.")
        if kind == "sim" and len(selectors) != 1:
            raise ValueError("Select one emulator with --sim.")
        if kind == "serial" and len(selectors) > 1 and any(
                not re.fullmatch(r"usb-[0-9a-f]{10}", value) for _, value in selectors):
            raise ValueError("Multiple --serial values must be masked USB ids.")
        args.selector = kind
        args.serial = selectors[0][1] if len(selectors) == 1 else None
    else:
        args.selector, args.serial = None, None
    if args.command != "catalog" and not args.all_usb and args.selector is None:
        raise ValueError("Supply one explicit adb serial with --serial, --sim or --device.")
    if args.selector == "sim" and not re.fullmatch(r"emulator-[0-9]+", args.serial or ""):
        raise ValueError("--sim requires an explicit emulator serial such as emulator-5554.")
    if args.selector == "device" and any(re.fullmatch(r"emulator-[0-9]+", value)
                                          for _, value in selectors):
        raise ValueError("--device requires an existing USB device alias or serial.")
    if args.command in ("list", "catalog") and args.name is not None:
        raise ValueError("List and catalog take no switch name.")
    if args.name is not None and args.name not in switches:
        raise ValueError("Unknown switch. See switch.sh catalog.")
    if args.command in ("get", "set") and not args.name:
        raise ValueError("Supply a switch name.")
    if args.command == "set":
        if args.value not in switches[args.name].choices:
            raise ValueError("Choose one of " + ", ".join(switches[args.name].choices) + ".")
    elif args.value is not None:
        raise ValueError("Only set takes a value.")
    return args


def _target_list(args) -> list[Target]:
    try:
        devices = targets(args.adb)
        if args.all_usb:
            selected = select(devices, usb=True, all_usb=True)
        elif args.selector == "sim":
            selected = select(devices, usb=False, serial=args.serial)
        elif args.selector == "device":
            selected = _explicit_usb_targets(devices, args.selectors)
        else:
            if len(args.selectors) > 1:
                selected = _explicit_usb_targets(devices, args.selectors)
            else:
                # --serial preserves the original ability to name either a local
                # emulator or a USB target, while targets() excludes network ADB.
                selected = [item for item in devices if args.serial in (item.serial, item.label)]
                if len(selected) != 1:
                    raise Problem("Choose one connected local Android target by its explicit serial or masked alias.")
                selected[0].check()
        for target in selected:
            if target.current_user() != "0":
                raise Problem("Switch commands require the primary Android user.")
        return selected
    except Problem:
        raise
    except (OSError, ValueError, TypeError):
        raise Problem("Could not select the requested local Android target.") from None


def _explicit_usb_targets(devices: list[Target], selectors: list[tuple[str, str]]) -> list[Target]:
    """Resolve explicit USB aliases without exposing or accepting network ids."""
    selected = []
    seen = set()
    for _, identifier in selectors:
        matches = [item for item in devices if not item.emulator and identifier in (item.serial, item.label)]
        if len(matches) != 1 or matches[0].serial in seen:
            raise Problem("Choose each connected local USB target by its masked id.")
        matches[0].check()
        selected.append(matches[0])
        seen.add(matches[0].serial)
    if not selected:
        raise Problem("Choose each connected local USB target by its masked id.")
    return selected


def adb(args, *command: str, target: Target | None = None) -> str:
    """Compatibility wrapper using a pinned Target transport, never -s serial."""
    target = target or (_target_list(args)[0] if not args.all_usb else None)
    if target is None:
        raise Problem("Select one target before issuing a switch command.")
    try:
        return target.shell(*command, timeout=15)
    except Problem:
        if command and command[0] == "run-as":
            raise Problem("The target must be an installed, debuggable cmux app on the selected device.") from None
        raise Problem("Could not deliver the switch command to the selected target.") from None
    except Exception:
        # Do not expose transport/library diagnostics, serials, or remote output.
        if command and command[0] == "run-as":
            raise Problem("The target must be an installed, debuggable cmux app on the selected device.") from None
        raise Problem("Could not deliver the switch command to the selected target.") from None


def _request_once(target: Target, args, switches, *, operation: str | None = None) -> tuple[str, dict[str, str]]:
    if target.current_user() != "0":
        raise Problem("Switch commands require the primary Android user.")
    if not re.fullmatch(r"[0-9]+", adb(args, "run-as", args.package, "id", "-u", target=target)):
        raise Problem("Could not verify a debuggable app.")
    mutating = operation is None
    command = operation or ("reset-all" if args.command == "reset" and args.name is None else args.command)
    extra = ["--es", "command", command]
    if args.name:
        extra += ["--es", "name", args.name]
    if mutating and args.value:
        extra += ["--es", "value", args.value]
    output = adb(args, "am", "broadcast", "--user", "current", "--receiver-registered-only",
                 "-a", args.package + ".DEBUG_SWITCH", "-p", args.package, *extra, target=target)
    match = re.search(r'^Broadcast completed: result=-1, data="cmux\.switch\.v1:(live|demo):([^"\r\n]+)"$',
                      output, re.M)
    if not match:
        raise Problem("No switch acknowledgement. Keep the debug app open and unlocked. Billing requires a demo.")
    scope = match[1]
    expected = set(switches) if not args.name else {args.name}
    if scope == "live":
        expected.discard("billing.enabled")
    values = {}
    for pair in match[2].split(","):
        name, _, value = pair.partition("=")
        if name not in expected or name in values or value not in switches[name].choices:
            raise Problem("Invalid switch reply. Check the app and checkout versions.")
        if ((mutating and args.command == "set" and value != args.value) or
                (mutating and args.command == "reset" and value != switches[name].default)):
            raise Problem("The app did not confirm the requested switch value.")
        values[name] = value
    if not expected or values.keys() != expected:
        raise Problem("Incomplete switch reply. Check the app and checkout versions.")
    return scope, values


def request(args, switches, target: Target | None = None) -> dict[str, str]:
    """Run one request and verify mutating commands with a second read."""
    target = target or _target_list(args)[0]
    scope, values = _request_once(target, args, switches)
    if args.command in ("set", "reset"):
        operation = "list" if args.command == "reset" and args.name is None else "get"
        read_scope, read_values = _request_once(target, args, switches, operation=operation)
        if read_scope != scope or read_values != values:
            raise Problem("Switch read-after-write verification failed. Keep the app open and retry.")
    return values


def main():
    switches = catalog()
    args = arguments(switches)
    if args.command == "catalog":
        for name, entry in switches.items():
            print(f"{name}  ({entry.title}, default {entry.default})")
            for value, label in entry.choices.items():
                print(f"    {value:<12} {label}")
        return
    selected = _target_list(args)
    outputs = []
    for target in selected:
        outputs.append((target, request(args, switches, target)))
    for index, (target, values) in enumerate(outputs):
        if len(outputs) > 1:
            print(f"{target.label}:")
        if args.command == "get":
            print(values[args.name])
        elif args.command == "list":
            for name, entry in switches.items():
                if name in values:
                    note = "default" if values[name] == entry.default else "set"
                    print(f"{name:<30} {values[name]:<14} {note}")
        elif args.name:
            print(f"{args.name}={values[args.name]}")
        else:
            print(f"Reset {len(values)} switches.")
        if len(outputs) > 1 and index + 1 < len(outputs):
            print()


if __name__ == "__main__":
    try:
        main()
    except (Problem, ValueError, RuntimeError) as error:
        sys.exit(f"switch.sh: {error}")
    except OSError:
        sys.exit("switch.sh: could not read the switch catalog.")
