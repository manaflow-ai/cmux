#!/usr/bin/env python3
"""Basic checks of a shipped cmux-next build (a Release nightly) inside a macOS VM, from the VM host.

smoke.py needs a DEV build (`cmux app call` and debug.* methods). This suite takes the app a person
downloads: it drives it through the public CLI bundled in the app (`cmux tab|pane|terminal|browser`,
over the automation socket, CMUX_NEXT_SOCKET_MODE=automation) and through the person's keys over the
VM's VNC server, and it reads what the screen shows with vmeye's OCR (onboarding/vmeye.swift, compiled
on the host by vm.sh). The guest needs no python3, no Accessibility grant and no AppleScript.

Steps (each one ok/FAIL in result.json, with a VNC screenshot shot-<step>.png):
  launch     the app starts and answers a ping, and shows a window (window list)
  first_run  the first-run sheet ("Make cmux Yours"), when it shows, closes with Esc (its Skip key)
  home       the Home workspace and its Chief chat are there (workspace list, tab list) and the
             screen shows "Chief"
  terminal   a new terminal tab runs `echo cmux-matrix-$((6*7))` in its shell and the screen
             read has the output line cmux-matrix-42
  browser    a browser tab loads a page served in the guest: `browser wait --text` sees its
             heading, and the screen shows it
  omnibar    Cmd+T (VNC keys) opens the New Tab omnibar, typed text shows in it on screen
  split      Split Right (pane split --right) adds a pane to the workspace
  settings   Cmd+, opens Settings: the screen shows its sections
  hook       a session journal hook (/usr/bin/touch of a marker file) runs once for an appended event:
             the daemon starts it in a process scope and ends that scope (the macOS kill path: process
             identity and audit-token signals), the marker appears, the app still answers and its
             terminal still runs a command
  restore    Cmd+Q quits (answering a quit confirmation with Return), the app relaunches, and
             the workspaces, the terminal and the browser tab come back (workspace and tab lists)
  alive      the relaunched app answers a ping within 10 s
  quit       Quit and End Everything ends the process within 30 s with exit status 0
A crash report of a cmux process fails the run, and so does a missing step.

Usage (vm.sh --suite basics does this):
  basics.py --ssh admin@IP --vnc HOST:PORT:PW --app APP --vmeye BIN --out DIR
"""

from __future__ import annotations

import argparse
import json
import os
import shlex
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "onboarding"))
from eyes import Eyes, NotSeen  # noqa: E402
from fuzz import Guest, new_reports, report_kind  # noqa: E402
from rfb import RFB  # noqa: E402

TITLE = "cmux-matrix-page"
PAGE_PORT = 8737
ECHO_COMMAND = "echo cmux-matrix-$((6*7))"
ECHO_OUTPUT = "cmux-matrix-42"
OMNIBAR_TEXT = "cmux omnibar 42"
LAUNCH_DEADLINE = 180  # s: a first launch in a fresh VM verifies and maps the whole bundle
STEP_DEADLINE = 120  # s: a first Chromium start in a VM (cold framework, paravirtual GPU)
QUIT_DEADLINE = 30  # s
REPORT_DEADLINE = 30  # s: ReportCrash writes a report up to ~20 s after a death
REPORT_MINIMUM = 15  # s
REQUIRED_STEPS = ("launch", "first_run", "home", "terminal", "browser", "omnibar", "split", "settings",
                  "hook", "restore", "alive", "quit")
HOOK_KIND = "plugin.matrix.ping"
HOOK_MARK = "/tmp/cmux-matrix-hook-ran"  # the hook's one process (no fork in a macOS hook scope) touches it
# A one-file HTTP server in the guest's system perl (smoke.py's).
PERL_HTTP = (
    "my $s = IO::Socket::INET->new(LocalAddr => q(127.0.0.1), LocalPort => $ARGV[0], Listen => 8, ReuseAddr => 1) or die $!;"
    " while (my $c = $s->accept) { my $line = <$c>; while (my $h = <$c>) { last if $h =~ /^\\r?\\n$/ }"
    " open(my $f, q(<), q(index.html)); local $/; my $b = <$f>; close $f;"
    " print $c qq(HTTP/1.1 200 OK\\r\\nContent-Type: text/html\\r\\nContent-Length: ) . length($b) . qq(\\r\\nConnection: close\\r\\n\\r\\n) . $b;"
    " close $c }"
)


class Basics:
    def __init__(self, g: Guest, vnc_arg: str, vmeye: str, out: str):
        self.g, self.out = g, out
        host, port, *pw = vnc_arg.split(":")
        self.vnc_args = (host, int(port), pw[0] if pw else None)
        self.eyes = Eyes(RFB(*self.vnc_args), vmeye, out)
        self.result: dict = {"steps": {}, "findings": [], "suite": "basics"}
        self.since = time.time() - 5
        self.exit_file = "/tmp/cmux-matrix-app-exit-1"

    # --- plumbing ---------------------------------------------------------------------------
    def cli(self, *args: str, timeout: float = 60):
        """One public CLI call in the guest: its JSON value, or {"error": ...}."""
        r = self.g.cmux(list(args), timeout=timeout)
        text = (r.stdout or "").strip()
        try:
            value = json.loads(text) if text else None
        except ValueError:
            lines = text.splitlines()
            try:
                value = json.loads(lines[-1]) if lines else None
            except ValueError:
                value = None
        if r.returncode != 0:
            return {"error": (r.stderr or r.stdout or f"exit {r.returncode}").strip()[-600:]}
        return value if value is not None else {"text": text[-2000:]}

    def look(self) -> list[dict]:
        try:
            return self.eyes.look()
        except (ConnectionError, OSError, RuntimeError, IndexError):
            self.eyes.vnc = RFB(*self.vnc_args)  # the server drops idle clients: one reconnect
            return self.eyes.look()

    def sees(self, pattern: str, seconds: float = 30, gone: bool = False) -> bool:
        """Whether the screen shows pattern within seconds. A screen that cannot be read (VNC, OCR) is
        recorded as a harness fault: the check it serves fails, and the run says why in its findings."""
        try:
            self.look()
            self.eyes.wait(pattern, seconds, gone=gone)
            return True
        except NotSeen:
            return False
        except (ConnectionError, OSError, RuntimeError, IndexError, subprocess.TimeoutExpired, ValueError) as error:
            self.result["findings"].append({"kind": "screen-unreadable", "pattern": pattern, "error": str(error)[:300]})
            try:
                self.eyes.vnc = RFB(*self.vnc_args)
            except (ConnectionError, OSError, RuntimeError):
                pass
            return False

    def wait(self, probe, seconds: float, every: float = 1.0):
        """Bounded wait for an app state that has no change stream over the CLI."""
        end = time.time() + seconds
        while time.time() < end:
            value = probe()
            if value:
                return value
            if self.g.pid() is None:
                return None
            time.sleep(every)
        return None

    def step(self, name: str, ok: bool, detail=None) -> bool:
        self.result["steps"][name] = {"ok": bool(ok), **({"detail": detail} if detail is not None else {})}
        print("%-9s %s %s" % (name, "ok" if ok else "FAIL", "" if detail is None else json.dumps(detail)[:600]), flush=True)
        error = None
        for _ in range(3):  # the VZ VNC server stalls a frame at times: reconnect and take it again
            try:
                self.eyes.shot(name)
                self.result["steps"][name]["screen_text"] = [l["text"] for l in self.eyes.lines][:80]
                error = None
                break
            except Exception as e:  # a screenshot is evidence, never the verdict
                error = e
                try:
                    self.eyes.vnc = RFB(*self.vnc_args)
                except Exception:
                    time.sleep(2)  # sleep-ok: a bounded pause before the next of 3 reconnects
        if error is not None:
            self.result["findings"].append({"kind": "screenshot-failed", "step": name, "error": str(error)})
        return ok

    def front(self) -> None:
        """Bring the app forward so the person's keys reach it (a launch over SSH stays behind Finder)."""
        self.g.sh(f"open -a {shlex.quote(self.g.app)}")
        self.settle()

    def settle(self) -> None:
        """Wait until the screen stops changing; best effort: the VNC server drops idle clients and
        sometimes stops answering a frame request for a while (seen on macOS 15 after a split)."""
        for _ in range(3):
            try:
                self.eyes.vnc.settle()
                return
            except (ConnectionError, OSError, RuntimeError, IndexError):
                try:
                    self.eyes.vnc = RFB(*self.vnc_args)
                except (ConnectionError, OSError, RuntimeError):
                    time.sleep(2)  # sleep-ok: a bounded pause before the next reconnect, 3 tries
        self.result["findings"].append({"kind": "vnc-unresponsive", "detail": "no settled frame after 3 reconnects"})

    def key(self, chord: str) -> None:
        """The person's keys over VNC, sent once (a resend after a timeout could quit twice), then a
        best-effort wait for the screen to settle."""
        try:
            self.eyes.vnc.chord(chord)
        except (ConnectionError, OSError, RuntimeError, IndexError):
            self.eyes.vnc = RFB(*self.vnc_args)  # the key never left: one reconnect, then send it
            self.eyes.vnc.chord(chord)
        self.eyes.actions += 1
        self.settle()

    def workspaces(self) -> list:
        v = self.cli("workspace", "list")
        return v if isinstance(v, list) else []

    def tabs(self) -> list:
        v = self.cli("tab", "list")
        return v if isinstance(v, list) else []

    def all_tabs(self) -> list:
        out = []
        for w in self.workspaces():
            if not isinstance(w, dict) or not w.get("id"):
                continue
            v = self.cli("tab", "list", "--workspace", w["id"])
            out += v if isinstance(v, list) else []
        return out

    def panes(self, workspace: str | None = None) -> list:
        v = self.cli("pane", "list", *(["--workspace", workspace] if workspace else []))
        return v if isinstance(v, list) else []

    def window(self) -> dict:
        v = self.cli("window", "list")
        return v[0] if isinstance(v, list) and v else {}

    def exit_status(self) -> int | None:
        r = self.g.sh(f"cat {self.exit_file} 2>/dev/null")
        return int(r.stdout.strip()) if r.stdout.strip().lstrip("-").isdigit() else None

    def launch(self) -> bool:
        return self.g.launch(LAUNCH_DEADLINE, exit_file=self.exit_file)

    def expected_build(self) -> str | None:
        """The CFBundleVersion the app's path must hold at the end (None: nothing to check)."""
        return self.result.get("app_version") or None

    # --- the checks -------------------------------------------------------------------------
    def run(self) -> None:
        g = self.g
        self.result["os"] = g.sh("sw_vers -productVersion").stdout.strip()
        self.result["os_build"] = g.sh("sw_vers -buildVersion").stdout.strip()
        # Which releases export the call the 14.0 daemon abort was about (scripts/ci/macos-floor).
        # dlsym through perl (every guest has it; dyld_info needs the Command Line Tools on 15 and later):
        # true, false, or None when the check itself failed.
        has = g.sh("""perl -MDynaLoader -e '$h = DynaLoader::dl_load_file("/usr/lib/libSystem.B.dylib", 0) or exit 2;"""
                   """ print DynaLoader::dl_find_symbol($h, "proc_signal_with_audittoken") ? "yes" : "no"'""")
        self.result["os_exports_proc_signal_with_audittoken"] = {"yes": True, "no": False}.get(has.stdout.strip())
        plist = shlex.quote(g.app + "/Contents/Info.plist")
        self.result["app_version"] = g.sh(f"/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' {plist}").stdout.strip()
        g.sh(": >/tmp/cmux-fuzz-app.log")
        started = time.time()
        launched = self.launch()
        windows = self.wait(lambda: [w for w in (self.cli("window", "list") or []) if isinstance(w, dict)], 60) if launched else None
        if not self.step("launch", launched and bool(windows),
                         {"seconds_vm": round(time.time() - started, 1), "socket": g.socket, "windows": len(windows or [])}):
            return
        self.front()

        shown = self.sees(r"Make cmux Yours", 20)
        closed = True
        if shown:
            self.key("esc")
            closed = self.sees(r"Make cmux Yours", 20, gone=True)
        self.step("first_run", closed, {"sheet_shown": shown, "closed_with_esc": closed if shown else None})

        home_ws = next((w for w in self.workspaces() if (w.get("extra") or {}).get("kind") == "home"), None)
        chat = next((t for t in (self.cli("tab", "list", "--workspace", home_ws["id"]) if home_ws else []) or []
                     if isinstance(t, dict) and t.get("content_kind") == "conversation"), None)
        seen = self.sees(r"\bChief\b", 30)
        if not seen:  # OCR of a frame mid-animation can miss it (27.0, 2026-12-04: the shot shows Chief): one more look
            self.front()
            seen = self.sees(r"\bChief\b", 20)
        self.step("home", bool(home_ws) and bool(chat) and seen,
                  {"home_workspace": (home_ws or {}).get("id"), "chief_tab": (chat or {}).get("id"),
                   "chief_page": ((chat or {}).get("extra") or {}).get("conversation"), "screen_shows_chief": seen})

        made = self.cli("tab", "create", "terminal", "--name", "matrix-term")
        term = self.find_id(made, "term_") or self.wait(
            lambda: next((t.get("content_id") for t in self.tabs() if t.get("name") == "matrix-term"), None), 30)
        tab = self.find_id(made, "tab_")
        if tab:
            self.cli("tab", tab, "show")
        sent = self.cli("terminal", term, "send", "--text", ECHO_COMMAND, "--wait", "prompt", "--timeout", "60s",
                        timeout=90) if term else {"error": "no terminal id"}
        read = self.wait(lambda: (lambda s: s if ECHO_OUTPUT in json.dumps(s) else None)(
            self.cli("terminal", term, "screen", "read")), 30) if term else None
        self.result["terminal_id"], self.result["terminal_tab"] = term, tab
        self.step("terminal", bool(read), {"create": made, "send": sent, "output_line": bool(read)})

        page = (f"mkdir -p /tmp/cmux-matrix-www && printf '<!doctype html><title>{TITLE}</title><h1>{TITLE}</h1>' "
                "> /tmp/cmux-matrix-www/index.html && cd /tmp/cmux-matrix-www && "
                f"( trap '' HUP; exec /usr/bin/perl -MIO::Socket::INET -e '{PERL_HTTP}' {PAGE_PORT} "
                ">/tmp/cmux-matrix-www.log 2>&1 </dev/null ) & echo $! >/tmp/cmux-matrix-www.pid; disown; true")
        g.sh(page)
        url = f"http://127.0.0.1:{PAGE_PORT}/"
        opened = self.cli("browser", "open", url, "--name", "matrix-page", timeout=STEP_DEADLINE)
        btab = self.find_id(opened, "tab_") or self.wait(
            lambda: next((t.get("id") for t in self.tabs() if t.get("name") == "matrix-page"), None), 30)
        waited = self.cli("browser", btab, "wait", "--text", TITLE, "--timeout-ms", str(STEP_DEADLINE * 1000),
                          timeout=STEP_DEADLINE + 30) if btab else {"error": "no browser tab id"}
        state = self.cli("browser", btab, "state") if btab else {}
        if btab:
            self.cli("tab", btab, "show")
        # OCR reads the big serif heading's "cm" as Cyrillic letters at times ("стux-matrix-page"): match the rest.
        on_screen = self.sees("ux-matrix-page", 30)
        self.result["browser_tab"] = btab
        self.step("browser", bool(btab) and "error" not in waited and on_screen,
                  {"open": opened, "wait": waited, "state": state, "screen_shows_page": on_screen})

        self.front()
        before_ids = {t.get("id") for t in self.tabs()}
        tabs_before = len(before_ids)
        self.key("cmd+t")
        try:
            self.eyes.vnc.type_text(OMNIBAR_TEXT)  # typed once: a retype would double the text
        except (ConnectionError, OSError, RuntimeError, IndexError):
            self.eyes.vnc = RFB(*self.vnc_args)
        self.settle()
        typed = self.sees(OMNIBAR_TEXT, 15)
        new_tabs = [t.get("id") for t in self.tabs() if t.get("id") not in before_ids]
        self.step("omnibar", typed, {"tabs_before": tabs_before, "new_tabs": new_tabs, "typed_text_shown": typed})
        for t in new_tabs:  # close the New Tab page by its id (a key could close another tab)
            self.cli("tab", t, "close")

        ws = self.window().get("workspace")
        # The browser's pane: a terminal made from Home joins the Chief chat's dock pane, which takes a new
        # pane only below (dock-column-agent-chat); the browser opens in a column of its own.
        pane = (opened.get("value") or {}).get("pane_id") if isinstance(opened, dict) else None
        pane = pane or self.window().get("focused_pane")
        before = len(self.panes(ws))
        # --focus: as Cmd+D does, the new pane takes focus and the window scrolls it into view.
        split = self.cli("pane", pane, "split", "--right", "--focus") if pane else {"error": "no focused pane"}
        grown = self.wait(lambda: len(self.panes(ws)) > before, 30)
        self.step("split", bool(grown) and "error" not in split,
                  {"split": split, "panes_before": before, "panes_after": len(self.panes(ws))})

        self.front()
        before_ids = {t.get("id") for t in self.tabs()}
        self.key("cmd+,")
        sections = self.sees(r"^(Appearance|General)$", 30)
        new_tabs = [t.get("id") for t in self.tabs() if t.get("id") not in before_ids]
        self.step("settings", sections, {"screen_shows_sections": sections, "settings_tabs": new_tabs})
        for t in new_tabs:  # Settings opens as a tab (Open Settings in: Tab): close it by its id
            self.cli("tab", t, "close")

        self.hook(term)
        self.restore()
        ms = g.ping_ms(10)
        self.step("alive", ms is not None and ms < 10000, {"pid": g.pid(), "ping_answered": ms is not None and ms < 10000})

    def hook(self, term: str | None) -> None:
        """One journal hook delivery: the session daemon runs /usr/bin/touch HOOK_MARK in a UnixProcessScope and drops
        the scope, which stops and signals the scope's root (the code that aborted the daemon on macOS 14.0,
        where libsystem_kernel lacks proc_signal_with_audittoken)."""
        stamp = str(int(time.time() * 1000))
        producer = {"producer_id": "matrix", "namespace": "plugin.matrix", "manifest_version": 1,
                    "max_sensitivity": "metadata", "permissions": ["journal.append.plugin.matrix"],
                    "events": [{"kind": HOOK_KIND, "schema_version": 1, "class": "observation", "replay": "advisory",
                                "sensitivity": "metadata",
                                "payload_schema": {"type": "object", "required": ["n"],
                                                   "properties": {"n": {"type": "string"}},
                                                   "additionalProperties": False}}]}
        manifest = {"hook_id": "matrix_hook", "manifest_version": 1, "filter": {"kinds": [HOOK_KIND]},
                    "exec": {"argv": ["/usr/bin/touch", HOOK_MARK], "timeout_ms": 5000, "max_parallel": 1},
                    "delivery": {"start": "tail", "retry": {"max_attempts": 1, "backoff_ms": 0}},
                    "permissions": ["journal.read"]}
        event = {"producer_id": "matrix", "manifest_version": 1, "kind": HOOK_KIND, "schema_version": 1,
                 "subjects": [], "payload": {"n": stamp}}
        self.g.sh(f"rm -f {HOOK_MARK}")
        put_p = self.cli("session", "current", "journal", "producer", "put", "--idempotency-key", "matrix-producer-v1",
                         "--manifest-json", json.dumps(producer))
        put_h = self.cli("session", "current", "journal", "hook", "put", "--idempotency-key", "matrix-hook-v1",
                         "--manifest-json", json.dumps(manifest))
        appended = self.cli("session", "current", "journal", "append", "--idempotency-key", "matrix-ping-" + stamp,
                            "--event-json", json.dumps(event))

        def delivered():
            if self.g.sh(f"test -e {HOOK_MARK}").returncode != 0:
                return None
            return "ran"
        outcome = self.wait(delivered, 60)
        listed = self.cli("session", "current", "journal", "hook", "list", timeout=30)
        journal = self.cli("session", "current", "journal", "read", "--from", "beginning", "--kinds",
                           "hook.delivery.completed,hook.delivery.failed,hook.delivery.abandoned", timeout=30)
        ms = self.g.ping_ms(10)
        sent = self.cli("terminal", term, "send", "--text", ECHO_COMMAND, "--wait", "prompt", "--timeout", "30s",
                        timeout=60) if term else {"error": "no terminal"}
        self.step("hook", outcome == "ran" and ms is not None and ms < 10000 and "error" not in sent,
                  {"producer": put_p, "hook": put_h, "append": appended, "delivery": outcome,
                   "hook_list": json.dumps(listed)[-1500:], "journal": json.dumps(journal)[-1500:],
                   "app_ping_ms": ms, "terminal_after": sent})

    @staticmethod
    def find_id(value, prefix: str) -> str | None:
        """The first string starting with prefix anywhere in a CLI reply."""
        stack = [value]
        while stack:
            v = stack.pop()
            if isinstance(v, str) and v.startswith(prefix):
                return v
            if isinstance(v, dict):
                stack.extend(v.values())
            elif isinstance(v, list):
                stack.extend(v)
        return None

    def layout(self) -> dict:
        tabs = self.all_tabs()
        return {"workspaces": sorted(w.get("id") for w in self.workspaces() if isinstance(w, dict) and w.get("id")),
                "terminal_tabs": sorted(t.get("id") for t in tabs if isinstance(t, dict) and t.get("content_kind") == "terminal"),
                "browser_tabs": sorted(t.get("id") for t in tabs if isinstance(t, dict) and t.get("content_kind") == "browser"),
                "tab_names": sorted(str(t.get("name")) for t in tabs if t.get("name"))}

    def restore(self) -> None:
        g = self.g
        before = self.layout()
        self.front()
        # Cmd+Q asks "Quit cmux?" (agents and terminals keep running) and a second Cmd+Q confirms, as the
        # dialog says. Each wait is bounded by the clock, never by a screen read (VNC frames can stall).
        self.key("cmd+q")
        quit_by = "cmd+q"
        asked = self.sees(r"Quit cmux", 5)
        end = time.time() + 8
        while self.exit_status() is None and time.time() < end:
            time.sleep(1)
        if self.exit_status() is None:
            self.key("cmd+q")
            quit_by = "cmd+q, cmd+q"
            end = time.time() + 12
            while self.exit_status() is None and time.time() < end:
                time.sleep(1)
        if self.exit_status() is None:
            # The VM's VNC server sometimes drops a key: the same Quit action (Cmd+Q's) over the CLI.
            quit_by += ", then app quit (the keys did not arrive)"
            self.cli("app", "quit", timeout=20)
            end = time.time() + QUIT_DEADLINE
            while self.exit_status() is None and time.time() < end:
                time.sleep(1)
        confirmed = asked
        status = self.exit_status()
        if status is None:
            self.step("restore", False, {"detail": f"still running {QUIT_DEADLINE} s after Cmd+Q", "before": before})
            return
        self.exit_file = "/tmp/cmux-matrix-app-exit-2"
        relaunched = self.launch()
        after = self.wait(lambda: (lambda l: l if l["workspaces"] else None)(self.layout()), 60) if relaunched else None
        after = after or {}
        # Restored: every workspace, terminal and browser tab of the quit session is back (ids are stable
        # across a restore); the named tabs are back by name.
        missing = {k: sorted(set(before[k]) - set(after.get(k, []))) for k in before}
        ok = relaunched and not any(missing.values()) and status == 0
        self.front()
        self.step("restore", ok, {"quit_exit_status": status, "quit_by": quit_by, "quit_dialog_seen": confirmed,
                                  "relaunched": relaunched, "before": before, "after": after, "missing": missing})

    def finish(self) -> None:
        g = self.g
        pid = g.pid()
        if pid is not None:
            reply = self.cli("app", "quit-end-everything", timeout=20)
            end = time.time() + QUIT_DEADLINE
            while self.exit_status() is None and time.time() < end:  # no exit event reaches the host over SSH
                time.sleep(0.5)
            gone = self.exit_status() is not None and g.pid() is None
            if not gone:
                g.sh(f"sample {pid} 3 -file /tmp/cmux-matrix-quit.sample.txt >/dev/null 2>&1; kill -9 {pid}", timeout=30)
                # Keep the hang's evidence: the main thread's stack at the moment Quit did not end the app.
                open(os.path.join(self.out, "quit-hang.sample.txt"), "w").write(
                    g.sh("cat /tmp/cmux-matrix-quit.sample.txt 2>/dev/null", timeout=30).stdout)
                self.result.setdefault("findings", []).append(
                    {"kind": "quit-hang", "detail": f"Quit and End Everything left pid {pid} running {QUIT_DEADLINE} s",
                     "sample": "quit-hang.sample.txt"})
            status = self.exit_status()
            self.step("quit", gone and status == 0, {"run": reply, "exit_status": status})
        elif "launch" in self.result["steps"]:
            self.step("quit", False, {"detail": "the app was gone before the quit", "exit_status": self.exit_status()})
        g.sh("kill $(cat /tmp/cmux-matrix-www.pid 2>/dev/null) 2>/dev/null; true")
        reports: list[dict] = []
        seen: set[str] = set()
        died = not self.result["steps"].get("quit", {}).get("ok", False)
        end = time.time() + (REPORT_DEADLINE if died else REPORT_MINIMUM)
        while True:
            for path in new_reports(g, self.since, seen):
                seen.add(path)
                name = os.path.basename(path)
                open(os.path.join(self.out, name), "w").write(g.sh(f"cat {shlex.quote(path)}", timeout=30).stdout)
                reports.append({"kind": report_kind(name), "report": name})
            if (died and reports) or time.time() >= end:
                break
            time.sleep(2)
        self.result["reports"] = reports
        open(os.path.join(self.out, "app.log"), "w").write(g.sh("cat /tmp/cmux-fuzz-app.log", timeout=30).stdout)
        faults = g.sh(f"log show --style ndjson --start '@{int(self.since)}' --predicate "
                      "'(process CONTAINS \"cmux\") AND (messageType == fault)' 2>/dev/null | tail -500", timeout=120)
        open(os.path.join(self.out, "faults.ndjson"), "w").write(faults.stdout)
        self.result["faults"] = sum(1 for line in faults.stdout.splitlines() if line.startswith("{"))
        # The bundle at the app's path must still be the build under test: an updater that swapped it mid-run
        # (fuzz.py's CMUX_DISABLE_AUTO_UPDATE prevents it) makes every later check judge another build.
        expected = self.expected_build()
        if expected:
            now = g.sh(f"/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "
                       f"{shlex.quote(g.app + '/Contents/Info.plist')}").stdout.strip()
            self.result["steps"]["same_build"] = {"ok": now == expected, "detail": {"expected": expected, "now": now}}
        failed = [name for name, s in self.result["steps"].items() if not s["ok"]]
        missing = [name for name in REQUIRED_STEPS if name not in self.result["steps"]]
        crashes = [r for r in reports if r["kind"] == "crash"]
        # A harness error with no failed check and no crash report gives no verdict (vm.sh: NO-VERDICT): the
        # checks it did not reach are unknown, not failed. A check that failed before it, or a crash, still fails.
        self.result.update(failed_steps=failed + [f"{name} (not run)" for name in missing], crashes=len(crashes),
                           hang_reports=sum(1 for r in reports if r["kind"] == "hang-report"),
                           ok=not failed and not missing and not crashes,
                           no_verdict=bool(self.result.get("harness_error")) and not failed and not crashes)
        json.dump(self.result, open(os.path.join(self.out, "result.json"), "w"), indent=1)
        self.eyes.close()
        print("BASICS %s os=%s app=%s failed=%s crashes=%d" % (
            "PASS" if self.result["ok"] else "NO-VERDICT" if self.result["no_verdict"] else "FAIL", self.result.get("os"), self.result.get("app_version"),
            ",".join(self.result["failed_steps"]) or "-", len(crashes)), flush=True)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--ssh", required=True, help="guest user@ip")
    ap.add_argument("--vnc", required=True, help="host:port[:password]")
    ap.add_argument("--app", required=True)
    ap.add_argument("--vmeye", required=True, help="vmeye binary on the host (OCR)")
    ap.add_argument("--out", required=True)
    ap.add_argument("--ssh-opt", action="append", default=[], help="extra ssh option (repeatable)")
    o = ap.parse_args()
    os.makedirs(o.out, exist_ok=True)
    g = Guest(o.ssh, o.app, o.ssh_opt)
    if g.sh(f"test -d {shlex.quote(o.app)}").returncode != 0:
        sys.exit(f"no app at {o.app!r} in the guest")
    run = Basics(g, o.vnc, o.vmeye, o.out)
    try:
        run.run()
    except Exception as error:  # the harness's own fault (OCR, VNC, a CLI reply): recorded, never a check's FAIL
        import traceback
        traceback.print_exc()
        run.result["harness_error"] = f"{type(error).__name__}: {error}"[:600]
    finally:
        run.finish()
    return 0


if __name__ == "__main__":
    sys.exit(main())
