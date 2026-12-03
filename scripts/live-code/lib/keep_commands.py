#!/usr/bin/env python3
"""keep_commands.py PREV NEW: NEW gets PREV's compile commands for the modules NEW did not compile.

scripts/live-code/patch.py compiles a patch with the frontend command its module was last built with,
read from the build's xcodebuild log. An incremental build (a warm `ios-live up` at a newer tip) logs
only the modules it recompiled, so a module untouched since the build before had no command left and
every live edit to it failed ("no frontend compile of CmuxMobileOnboarding", cmux28, 2026-12-02).
PREV's driver and frontend lines for those modules go ahead of NEW's, so NEW's own lines still win.
"""
import os
import re
import sys

MODULE = re.compile(r"-module-name (\S+) ")


def command_lines(path):
    """(module, line) for each driver and frontend compile line, as patch.py reads them."""
    try:
        with open(path, errors="replace") as lines:
            for raw in lines:
                text = raw.strip()
                if not (text.startswith("builtin-SwiftDriver ")
                        or ("/swift-frontend" in text and " -frontend" in text and " -c" in text)):
                    continue
                m = MODULE.search(text)
                if m:
                    yield m.group(1), raw if raw.endswith("\n") else raw + "\n"
    except FileNotFoundError:
        return


def main(prev, new):
    compiled = {module for module, _ in command_lines(new)}
    kept = [line for module, line in command_lines(prev) if module not in compiled]
    if not kept:
        return
    with open(new, errors="replace") as f:
        body = f.read()
    with open(new + ".tmp", "w") as f:
        f.write("# live code: compile commands kept from the build before, for modules this build did not compile\n")
        f.writelines(kept)
        f.write(body)
    os.replace(new + ".tmp", new)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit("usage: keep_commands.py PREV NEW")
    main(sys.argv[1], sys.argv[2])
