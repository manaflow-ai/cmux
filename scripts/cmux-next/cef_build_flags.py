#!/usr/bin/env python3
"""Checks the GN args a CEF framework was built with (crash-elimination.md).

  cef_build_flags.py <cef folder> [--require]

Reads <cef folder>/archive.json, which the fork's build-cmux-cef.sh writes
(cmux.17 and later record "gn_args"). The framework must be built with
dcheck_always_on = false: Chromium turns DCHECKs on for every non-official
build, and a DCHECK that web content reaches aborts the browser process,
which is the app (cmux NIGHTLY, 2026-10-04). It also refuses explicit
security-boundary disables (v8_enable_sandbox = false, safe_browsing_mode = 0,
enable_bound_session_credentials = false).

Without --require a missing or wrong flag prints a warning and exits 0
(frameworks before cmux.17 have no gn_args). With --require (the manifest's
"require_dcheck_off": true, set with the cmux.17 pin) it exits 1.
"""
import json
import os
import sys


def _is_false_flag(value):
    return value is False or (isinstance(value, str) and value.strip().lower() == "false")


def _is_zero_or_false(value):
    if value is False:
        return True
    if isinstance(value, int) and not isinstance(value, bool) and value == 0:
        return True
    return isinstance(value, str) and value.strip().lower() in ("0", "false")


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


def main(argv):
    if not argv or argv[0].startswith("-"):
        print(__doc__, file=sys.stderr)
        return 2
    folder, require = argv[0], "--require" in argv[1:]
    path = os.path.join(folder, "archive.json")
    try:
        with open(path) as f:
            data = json.load(f)
    except (OSError, ValueError) as error:
        problem = f"cannot read {path}: {error}"
    else:
        if not isinstance(data, dict):
            problem = f"{path} is not a JSON object"
        else:
            problem = check_gn_args(path, data.get("gn_args"))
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
