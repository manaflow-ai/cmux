#!/usr/bin/env python3
"""Upgrade over an older build's user data, inside a macOS VM, from the VM host.

A person who updates keeps the state the older build wrote (workspaces, terminals, browser tabs, the
session store, preferences). basics.py checks a fresh home; this suite checks the update: the older
build runs first, makes state and quits as a person quits, then the new build replaces it at the
same path (as the updater does) and must launch, restore that state and stay alive.

Steps (each one ok/FAIL in result.json, with a VNC screenshot shot-<step>.png):
  old_launch      the older build starts and answers a ping
  old_state       it makes a workspace, a terminal tab that ran a command, a browser tab and a split
  old_quit        Quit (the CLI's app quit, Cmd+Q's action) ends it with exit status 0
  swap            the new build replaces the older one at the same path
  new_launch      the new build starts on the older build's data and answers a ping
  new_restore     the older build's workspaces, terminal and browser tabs are there by name
  new_terminal    the restored session takes a new terminal tab that runs a command
  alive           the new build answers a ping within 10 s
  quit            Quit and End Everything ends the new build within 30 s with exit status 0
A crash report of a cmux process fails the run, and so does a missing step.

Usage (vm.sh --suite upgrade --from OLD BUILD does this):
  upgrade.py --ssh admin@IP --vnc HOST:PORT:PW --app APP --new-app NEW_APP --vmeye BIN --out DIR
"""

from __future__ import annotations

import argparse
import json
import os
import shlex
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from basics import ECHO_COMMAND, ECHO_OUTPUT, PAGE_PORT, PERL_HTTP, TITLE, Basics  # noqa: E402
from fuzz import Guest  # noqa: E402

REQUIRED_STEPS = ("old_launch", "old_state", "old_quit", "swap", "new_launch", "new_restore", "new_terminal",
                  "alive", "quit")
NAMES = ("upgrade-term", "upgrade-page")


class Upgrade(Basics):
    def __init__(self, g: Guest, vnc_arg: str, vmeye: str, out: str, new_app: str):
        super().__init__(g, vnc_arg, vmeye, out)
        self.new_app = new_app
        self.result["suite"] = "upgrade"

    def version(self, app: str) -> str:
        plist = shlex.quote(app + "/Contents/Info.plist")
        return self.g.sh(f"/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' {plist}").stdout.strip()

    def wait_exit(self, seconds: float) -> int | None:
        end = time.time() + seconds
        while self.exit_status() is None and time.time() < end:
            time.sleep(0.5)
        return self.exit_status()

    def named(self) -> dict:
        tabs = self.all_tabs()
        return {n: next((t.get("id") for t in tabs if isinstance(t, dict) and t.get("name") == n), None) for n in NAMES}

    def run(self) -> None:
        g = self.g
        self.result["os"] = g.sh("sw_vers -productVersion").stdout.strip()
        self.result["os_build"] = g.sh("sw_vers -buildVersion").stdout.strip()
        self.result["old_version"] = self.version(g.app)
        self.result["app_version"] = self.version(self.new_app)
        g.sh(": >/tmp/cmux-fuzz-app.log")

        # 1. The older build makes state the way a person does.
        launched = self.launch()
        if not self.step("old_launch", launched, {"version": self.result["old_version"]}):
            return
        self.front()
        if self.sees(r"Make cmux Yours", 20):
            self.key("esc")
        ws = self.cli("workspace", "create", "--name", "upgrade-ws")
        made = self.cli("tab", "create", "terminal", "--name", NAMES[0])
        term = self.find_id(made, "term_")
        sent = self.cli("terminal", term, "send", "--text", ECHO_COMMAND, "--wait", "prompt", "--timeout", "60s",
                        timeout=90) if term else {"error": "no terminal id"}
        g.sh(f"mkdir -p /tmp/cmux-matrix-www && printf '<!doctype html><title>{TITLE}</title><h1>{TITLE}</h1>' "
             "> /tmp/cmux-matrix-www/index.html && cd /tmp/cmux-matrix-www && "
             f"( trap '' HUP; exec /usr/bin/perl -MIO::Socket::INET -e '{PERL_HTTP}' {PAGE_PORT} "
             ">/tmp/cmux-matrix-www.log 2>&1 </dev/null ) & echo $! >/tmp/cmux-matrix-www.pid; disown; true")
        opened = self.cli("browser", "open", f"http://127.0.0.1:{PAGE_PORT}/", "--name", NAMES[1], timeout=120)
        pane = self.window().get("focused_pane")
        split = self.cli("pane", pane, "split", "--right") if pane else {"error": "no focused pane"}
        before = self.wait(lambda: (lambda n: n if all(n.values()) else None)(self.named()), 60) or self.named()
        layout = self.layout()
        self.result["old_layout"] = layout
        self.step("old_state", all(before.values()) and "error" not in sent,
                  {"workspace": ws, "terminal": made, "send": sent, "browser": opened, "split": split, "named": before})

        # 2. Quit as a person quits (Cmd+Q's action), so the session store is written as on a real update.
        self.cli("app", "quit", timeout=20)
        status = self.wait_exit(45)
        if status is None:
            self.key("cmd+q")  # the quit confirmation's second Cmd+Q
            status = self.wait_exit(20)
        if not self.step("old_quit", status == 0, {"exit_status": status}):
            pid = g.pid()
            if pid is not None:
                g.sh(f"kill -9 {pid}")
            return

        # 3. The new build takes the older one's place, as the updater replaces the bundle.
        app = shlex.quote(g.app)
        swapped = g.sh(f"rm -rf {app} && ditto {shlex.quote(self.new_app)} {app} && "
                       f"/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' {app}/Contents/Info.plist", timeout=180)
        if not self.step("swap", swapped.returncode == 0 and swapped.stdout.strip() == self.result["app_version"],
                         {"version": swapped.stdout.strip(), "stderr": swapped.stderr.strip()[-300:]}):
            return

        # 4. The new build on the older build's data.
        self.exit_file = "/tmp/cmux-matrix-app-exit-2"
        started = time.time()
        launched = self.launch()
        if not self.step("new_launch", launched, {"seconds_vm": round(time.time() - started, 1),
                                                  **({} if launched else self.launch_diagnosis())}):
            return
        self.front()
        after = self.wait(lambda: (lambda n: n if all(n.values()) else None)(self.named()), 60) or self.named()
        now = self.layout()
        missing = {k: sorted(set(layout[k]) - set(now.get(k, []))) for k in layout}
        self.step("new_restore", all(after.values()) and not missing["workspaces"],
                  {"named": after, "missing": missing, "before": layout, "after": now})
        made = self.cli("tab", "create", "terminal", "--name", "upgrade-after")
        term = self.find_id(made, "term_")
        if term:
            self.cli("terminal", term, "send", "--text", ECHO_COMMAND, "--wait", "prompt", "--timeout", "60s", timeout=90)
        read = self.wait(lambda: (lambda s: s if ECHO_OUTPUT in json.dumps(s) else None)(
            self.cli("terminal", term, "screen", "read")), 30) if term else None
        self.step("new_terminal", bool(read), {"create": made})
        ms = g.ping_ms(10)
        self.step("alive", ms is not None and ms < 10000, {"pid": g.pid()})

    def launch_diagnosis(self) -> dict:
        """Why the new build did not answer: its exit status, its processes, the kernel's and the code
        signing services' log lines for it, and the bundle's signature, so a FAIL names its cause."""
        g, app = self.g, shlex.quote(self.g.app)
        bits = {"exit_status": self.exit_status(), "pid": g.pid()}
        cmds = {
            # /tmp emptied and no process left (15.2, 15.3.2, 2026-12-04): did the guest restart or log out?
            "boot": "sysctl -n kern.boottime; date; who -b; who; last -10 | head -12",
            "panics": "ls -lt /Library/Logs/DiagnosticReports ~/Library/Logs/DiagnosticReports 2>&1 | head -20",
            "shutdown_log": "log show --last 10m --style compact --predicate '(process == \"loginwindow\" OR "
                            "process == \"launchd\" OR process == \"kernel\") AND (eventMessage CONTAINS[c] \"logout\" "
                            "OR eventMessage CONTAINS[c] \"shutdown\" OR eventMessage CONTAINS[c] \"restart\" OR "
                            "eventMessage CONTAINS[c] \"panic\")' 2>/dev/null | tail -40",
            "processes": "ps -axo pid,stat,etime,command | grep -i '[c]mux' | cut -c1-220 | head -20",
            "sockets": "ls -la /tmp/cmux-*.sock 2>&1 | head",
            "app_log_tail": "tail -c 3000 /tmp/cmux-fuzz-app.log",
            "codesign": f"codesign --verify --deep --strict {app} 2>&1 | tail -5; echo status=$?",
            "spctl": f"spctl --assess --type execute -vv {app} 2>&1 | tail -5",
            "xattr": f"xattr {app} 2>&1 | head",
            # A launch that exits 0 at once handed off to a copy it thinks runs (SingleInstanceHandoff): who holds
            # the single-instance lock, what the owner record says, and the app's own launch log lines.
            "instance_lock": "for f in ~/Library/'Application Support'/com.cmuxterm.app.nightly/instance.*; do "
                             "echo \"== $f\"; cat \"$f\" 2>/dev/null; echo; lsof \"$f\" 2>&1 | head; done",
            # A launch that exits 0 after a minute may be the updater: the build under test is older than the
            # channel's newest, so the app can download that one and restart into it (15.3.2, 14.5, 2026-12-04).
            # Which build sits at the path now, and what the updater and the app wrote in their own logs.
            "bundle_version": f"/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' {app}/Contents/Info.plist 2>&1; "
                              f"ls -ld {app} ~/Library/Caches/com.cmuxterm.app.nightly/org.sparkle-project.Sparkle 2>&1",
            "updater_log": "ls -lt ~/Library/Logs/cmux-next 2>&1 | head; tail -n 60 ~/Library/Logs/cmux-next/*updater*.log "
                           "2>&1 | cut -c1-300",
            "launch_log": "log show --last 5m --style compact --predicate 'subsystem == \"com.cmuxterm.app.next\" "
                          "AND category == \"launch\"' 2>/dev/null | tail -40",
            "unified_log": "log show --last 4m --style compact --predicate "
                           "'(process == \"kernel\" OR process == \"amfid\" OR process == \"syspolicyd\" OR "
                           "process == \"launchd\" OR process == \"taskgated\" OR eventMessage CONTAINS[c] \"cmux\") "
                           "AND (messageType == error OR messageType == fault OR eventMessage CONTAINS[c] \"deny\" "
                           "OR eventMessage CONTAINS[c] \"kill\" OR eventMessage CONTAINS[c] \"signature\")' "
                           "2>/dev/null | tail -60",
        }
        for name, cmd in cmds.items():
            r = g.sh(cmd, timeout=120)
            bits[name] = (r.stdout + r.stderr)[-4000:]
        return bits

    def expected_build(self) -> str | None:
        # Before the swap the path holds the older build; after it, the build under test.
        return self.result.get("app_version") if self.result["steps"].get("swap", {}).get("ok") else None

    def finish(self) -> None:
        super().finish()
        # Basics.finish judges basics' steps; judge this suite's own list.
        missing = [n for n in REQUIRED_STEPS if n not in self.result["steps"]]
        failed = [n for n, s in self.result["steps"].items() if not s["ok"]]
        crashes = [r for r in self.result.get("reports", []) if r["kind"] == "crash"]
        self.result.update(failed_steps=failed + [f"{n} (not run)" for n in missing],
                           ok=not failed and not missing and not crashes,
                           no_verdict=bool(self.result.get("harness_error")) and not failed and not crashes)
        json.dump(self.result, open(os.path.join(self.out, "result.json"), "w"), indent=1)
        print("UPGRADE %s os=%s from=%s to=%s failed=%s crashes=%d" % (
            "PASS" if self.result["ok"] else "NO-VERDICT" if self.result["no_verdict"] else "FAIL",
            self.result.get("os"), self.result.get("old_version"), self.result.get("app_version"),
            ",".join(self.result["failed_steps"]) or "-", len(crashes)), flush=True)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--ssh", required=True, help="guest user@ip")
    ap.add_argument("--vnc", required=True, help="host:port[:password]")
    ap.add_argument("--app", required=True, help="the older build's app in the guest (the new one replaces it)")
    ap.add_argument("--new-app", required=True, help="the new build's app in the guest")
    ap.add_argument("--vmeye", required=True, help="vmeye binary on the host (OCR)")
    ap.add_argument("--out", required=True)
    ap.add_argument("--ssh-opt", action="append", default=[], help="extra ssh option (repeatable)")
    o = ap.parse_args()
    os.makedirs(o.out, exist_ok=True)
    g = Guest(o.ssh, o.app, o.ssh_opt)
    for app in (o.app, o.new_app):
        if g.sh(f"test -d {shlex.quote(app)}").returncode != 0:
            sys.exit(f"no app at {app!r} in the guest")
    run = Upgrade(g, o.vnc, o.vmeye, o.out, o.new_app)
    try:
        run.run()
    except Exception as error:  # the harness's own fault: recorded, never a check's FAIL
        import traceback
        traceback.print_exc()
        run.result["harness_error"] = f"{type(error).__name__}: {error}"[:600]
    finally:
        run.finish()
    return 0


if __name__ == "__main__":
    sys.exit(main())
