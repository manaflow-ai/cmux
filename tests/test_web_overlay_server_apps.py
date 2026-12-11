#!/usr/bin/env python3
"""web-overlay.sh's `apps` key: which installed apps follow a dev server in the shared web-dev.json.

On a Mac many lanes share (cmux34, 2026-12-10) any lane's `cmux live start` wrote the shared
~/.config/cmux-next/web-dev.json and every installed NIGHTLY loaded that lane's code. The app now
follows a server there only when `apps` names its bundle id (WebDevOverride.serverIsFor); this checks
what the writer names. Runs server_apps alone, sourced from the script: no server, no app.
"""
import json
import os
import pathlib
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/web-overlay.sh"


def server_apps(home: str, env: dict) -> tuple[list, str]:
    text = SCRIPT.read_text()
    start = text.index("target_apps() {")
    body = text[start:text.index("\n}\n", start) + 3]
    start = text.index("server_apps() {")
    body += text[start:text.index("\n}\n", start) + 3]
    program = f'set -euo pipefail\nweb_dev="$HOME/.config/cmux-next/web-dev.json"\n{body}\nserver_apps\n'
    clean = {k: v for k, v in os.environ.items()
             if k not in ("CMUX_WEB_DEV_APPS", "CMUX_AGENT_SESSION", "CMUX_BUNDLE_ID", "CMUX_WEB_OVERLAY_APP")}
    clean.update(HOME=home, CMUX_WEB_OVERLAY_APP=os.path.join(home, "none.app"), **env)
    done = subprocess.run(["bash", "-c", program], capture_output=True, text=True, env=clean, check=True)
    return json.loads(done.stdout), done.stderr


def main() -> int:
    with tempfile.TemporaryDirectory() as home:
        cases = [
            ({"CMUX_AGENT_SESSION": "s", "CMUX_BUNDLE_ID": "com.cmuxterm.app.nightly"}, []),
            ({"CMUX_BUNDLE_ID": "com.cmuxterm.app.nightly"}, ["com.cmuxterm.app.nightly"]),
            ({"CMUX_AGENT_SESSION": "s", "CMUX_WEB_DEV_APPS": "com.cmuxterm.app.nightly,com.cmuxterm.app.next"},
             ["com.cmuxterm.app.nightly", "com.cmuxterm.app.next"]),
            ({"CMUX_BUNDLE_ID": "com.cmuxterm.app.nightly", "CMUX_WEB_DEV_APPS": "none"}, []),
            ({}, []),  # no app at CMUX_WEB_OVERLAY_APP: nothing to name
        ]
        failed = 0
        for env, want in cases:
            got, said = server_apps(home, env)
            ok = got == want
            failed += not ok
            print(f"{'ok' if ok else 'FAIL'}: {env} -> {got} (want {want})")
            if env.get("CMUX_AGENT_SESSION") and not env.get("CMUX_WEB_DEV_APPS") and "no installed app" not in said:
                failed += 1
                print(f"FAIL: an agent session's server is not explained: {said!r}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
