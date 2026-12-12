#!/usr/bin/env python3
"""Checks the GN args and security metadata a CEF framework was built with.

  cef_build_flags.py <cef folder> [--require] [--require-security-flags]

Reads <cef folder>/archive.json, which the fork's build-cmux-cef.sh writes
(cmux.17 and later record "gn_args"; CEF 159+ also records "security_flags"
and "ct_log_list_timestamp"). The framework must be built with
dcheck_always_on = false: Chromium turns DCHECKs on for every non-official
build, and a DCHECK that web content reaches aborts the browser process,
which is the app (cmux NIGHTLY, 2026-10-04). It also refuses explicit
security-boundary disables (v8_enable_sandbox = false, safe_browsing_mode = 0,
enable_bound_session_credentials = false).

Without --require a missing or wrong flag prints a warning and exits 0
(frameworks before cmux.17 have no gn_args). With --require (the manifest's
"require_dcheck_off": true, set with the cmux.17 pin) it exits 1. With
--require-security-flags (the manifest's "require_security_flags": true,
CMUX-2537) it positively requires v8_enable_sandbox = true,
enable_bound_session_credentials = true, safe_browsing_mode = 1 (desktop
FULL_SAFE_BROWSING), a consistent top-level security_flags object (with
hardware_sandboxing), and a valid ISO-8601 UTC ct_log_list_timestamp.
"""
from datetime import datetime, timedelta
import json
import os
import sys

REQUIRED_DESKTOP_SAFE_BROWSING_MODE = 1


def _is_false_flag(value):
    return value is False or (isinstance(value, str) and value.strip().lower() == "false")


def _is_zero_or_false(value):
    if value is False:
        return True
    if isinstance(value, int) and not isinstance(value, bool) and value == 0:
        return True
    return isinstance(value, str) and value.strip().lower() in ("0", "false")


def _parse_desktop_safe_browsing_mode(value):
    if type(value) is not int or value != REQUIRED_DESKTOP_SAFE_BROWSING_MODE:
        return None
    return value


def _is_valid_utc_timestamp(value):
    if not isinstance(value, str) or not value.strip():
        return False
    text = value.strip()
    if "T" not in text:
        return False
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        parsed = datetime.fromisoformat(text)
    except ValueError:
        return False
    return parsed.tzinfo is not None and parsed.utcoffset() == timedelta(0)


def check_gn_args(path, args):
    if not isinstance(args, dict):
        return f"{path} records no gn_args (a framework from before cmux.17)"
    if args.get("dcheck_always_on") is not False:
        return f"{path} gn_args do not set dcheck_always_on = false"
    if _is_false_flag(args.get("v8_enable_sandbox")):
        return f"{path} gn_args sets v8_enable_sandbox = false (disables the V8 sandbox)"
    if _is_zero_or_false(args.get("safe_browsing_mode")):
        return f"{path} gn_args sets safe_browsing_mode = 0 (disables Safe Browsing)"
    if _is_false_flag(args.get("enable_bound_session_credentials")):
        return (
            f"{path} gn_args sets enable_bound_session_credentials = false "
            "(disables Device Bound Session Credentials)"
        )
    return None


def check_security_flags(path, data):
    args = data.get("gn_args")
    if not isinstance(args, dict):
        return f"{path} records no gn_args"
    if args.get("v8_enable_sandbox") is not True:
        return f"{path} gn_args does not positively set v8_enable_sandbox = true"
    if args.get("enable_bound_session_credentials") is not True:
        return (
            f"{path} gn_args does not positively set "
            "enable_bound_session_credentials = true"
        )
    sb_gn = _parse_desktop_safe_browsing_mode(args.get("safe_browsing_mode"))
    if sb_gn is None:
        return f"{path} gn_args does not positively set safe_browsing_mode = 1"

    sec = data.get("security_flags")
    if not isinstance(sec, dict):
        return f"{path} records no security_flags object"
    if sec.get("dcheck_always_on") is not False:
        return f"{path} security_flags.dcheck_always_on is not false"
    if sec.get("v8_enable_sandbox") is not True:
        return f"{path} security_flags.v8_enable_sandbox is not true"
    if sec.get("enable_bound_session_credentials") is not True:
        return f"{path} security_flags.enable_bound_session_credentials is not true"
    sb_sec = _parse_desktop_safe_browsing_mode(sec.get("safe_browsing_mode"))
    if sb_sec is None or sb_sec != sb_gn:
        return f"{path} security_flags.safe_browsing_mode disagrees with gn_args"
    hw = sec.get("hardware_sandboxing")
    if not isinstance(hw, dict):
        return f"{path} security_flags.hardware_sandboxing is missing or not an object"
    for key, val in hw.items():
        if key in args and (type(args[key]) is not type(val) or args[key] != val):
            return f"{path} security_flags.hardware_sandboxing.{key} disagrees with gn_args"

    if not _is_valid_utc_timestamp(data.get("ct_log_list_timestamp")):
        return f"{path} is missing a valid ISO-8601 UTC ct_log_list_timestamp"
    return None


def main(argv):
    if not argv or argv[0].startswith("-"):
        print(__doc__, file=sys.stderr)
        return 2
    folder = argv[0]
    flags = set(argv[1:])
    unknown = flags - {"--require", "--require-security-flags"}
    if unknown:
        print(f"error: unknown flags: {' '.join(sorted(unknown))}", file=sys.stderr)
        return 2
    require_security = "--require-security-flags" in flags
    require = "--require" in flags or require_security

    path = os.path.join(folder, "archive.json")
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError) as error:
        problem = f"cannot read {path}: {error}"
    else:
        if not isinstance(data, dict):
            problem = f"{path} is not a JSON object"
        else:
            problem = check_gn_args(path, data.get("gn_args"))
            if problem is None and require_security:
                problem = check_security_flags(path, data)
            if problem is None:
                return 0
    if require:
        print(
            f"error: {problem}; pin a CEF framework with dcheck_always_on=false and "
            "Chromium security boundaries intact (plans/cmux-next/crash-elimination.md)",
            file=sys.stderr,
        )
        return 1
    print(f"warning: {problem} (plans/cmux-next/crash-elimination.md)", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
