#!/usr/bin/env python3
"""helper-fresh-grant.sh's driver (cmux#49813): a grant made while cmux runs is used with no restart.

helper-fresh-grant.py --app APP --out DIR --work DIR --account-home DIR [--viewer CMUX_RD] [--marker BIN]
                      [--disclaim BIN] [--share 0|1]

Only on a SIP-off CI fixture (helper-fresh-grant.sh checks): it removes and writes the TCC rows of APP's Screen
Sharing helper. Parts, each with its verdict in DIR/report.json and an HFG line:

  a  rows removed; the app started (its daemon with it); `cmux computer-use status` reads screen_capture missing
     and a screenshot fails; the rows written; status must read granted and a screenshot succeed within
     GRANT_DEADLINE seconds, while the app and its daemon stay the same processes. The worker's pid before and
     after says whether the worker restarted (it should: macOS keeps a running process's old denial).
  b  list_apps, then TextEdit: list_windows, screenshot, click, type_text, and the UI tree reads the typed text.
  c  the helper's own share host (`cmux-screen-sharing host`, its own responsible process) streams to a
     `cmux-rd bench` viewer on this Mac, which must decode frames (loopback-bench.sh's shape, with the marker).
  d  the iPhone viewer's WebRTC host: the helper's `__webrtc-host` starts the app's own executable in
     `--screen-stream-host` mode as the helper's child (MacScreenStreamProcess). With the helper's rows removed its
     `ready` line must read screen recording false; with them written (the app's own rows never are), a new child
     must read true, and a setup then `stop` must end it with a `done` line: the child uses the helper's grants.

Exit 0 when every part run passed, 1 when one failed, 3 when it could not run.
"""
from __future__ import annotations

import argparse
import json
import os
import plistlib
import re
import secrets
import queue
import signal
import socket
import struct
import subprocess
import threading
import sys
import time
from pathlib import Path

SERVICES = ("kTCCServiceAccessibility", "kTCCServicePostEvent", "kTCCServiceScreenCapture")
SYSTEM_TCC = "/Library/Application Support/com.apple.TCC/TCC.db"
GRANT_DEADLINE = 20.0
TEXTEDIT = "com.apple.TextEdit"
TYPED = "typed by cmux computer use"


def wait_for(test, seconds: float, step: float = 0.2):
    """test()'s first truthy value within `seconds` s (an error counts as not yet), else None."""
    deadline = time.monotonic() + seconds
    while True:
        try:
            value = test()
            if value:
                return value
        except Exception:  # noqa: BLE001 - not there yet
            pass
        if time.monotonic() >= deadline:
            return None
        time.sleep(step)


def now() -> float:
    return time.monotonic()


def line(text: str) -> None:
    print(f"HFG {time.strftime('%H:%M:%S', time.gmtime())} {text}", flush=True)


def sh(args: list[str], *, timeout: float = 60, input_text: str | None = None, env: dict | None = None):
    try:
        p = subprocess.run(args, capture_output=True, text=True, timeout=timeout, input=input_text, env=env)
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired as e:
        return 124, (e.stdout or b"").decode() if isinstance(e.stdout, bytes) else (e.stdout or ""), "timeout"
    except OSError as e:
        return 127, "", str(e)


class Run:
    def __init__(self, a: argparse.Namespace):
        self.app = Path(a.app)
        self.out = Path(a.out)
        self.work = Path(a.work)
        self.account_home = Path(a.account_home)
        self.viewer = a.viewer
        self.marker = a.marker
        self.disclaim = a.disclaim
        self.share = a.share == "1"
        self.report: dict = {"schema": "cmux.helper-fresh-grant/1", "app": str(self.app), "parts": {}}
        self.started: list[subprocess.Popen] = []
        self.started_pids: list[int] = []
        self.home = self.work / "home"
        for sub in ("Library/Preferences", "Library/Application Support", "Library/Caches", "Library/Logs"):
            (self.home / sub).mkdir(parents=True, exist_ok=True)
        (self.work / "t").mkdir(exist_ok=True)
        self.env = {
            "HOME": str(self.home),
            "CFFIXED_USER_HOME": str(self.home),
            "TMPDIR": str(self.work / "t") + "/",
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "USER": os.environ.get("USER") or os.environ.get("LOGNAME") or "",
            "LANG": "en_US.UTF-8",
        }
        # `<app> Helper.app` first, then `<app> Screen Sharing.app`, the name older builds carried
        # (cmux_signed_bundle::HELPER_BUNDLE_SUFFIXES).
        helpers = [h for suffix in (" Helper.app", " Screen Sharing.app")
                   for h in sorted((self.app / "Contents/Library").glob(f"*{suffix}"))]
        if not helpers:
            raise SystemExit(self.cannot(f"{self.app.name} carries no Screen Sharing helper in Contents/Library"))
        self.helper = helpers[0]
        info = plistlib.loads((self.helper / "Contents/Info.plist").read_bytes())
        self.helper_id = info["CFBundleIdentifier"]
        self.helper_exe_name = info.get("CFBundleExecutable") or "cmux-screen-sharing"
        app_info = plistlib.loads((self.app / "Contents/Info.plist").read_bytes())
        self.app_exe = self.app / "Contents/MacOS" / app_info["CFBundleExecutable"]
        self.cli = next((p for p in (self.app / "Contents/Resources/bin/cmux", self.app / "Contents/Resources/bin/cmux-tui")
                         if p.is_file()), None)
        if self.cli is None:
            raise SystemExit(self.cannot("the app has no Contents/Resources/bin/cmux"))
        self.session = ""
        self.report.update(helper=str(self.helper), helper_id=self.helper_id, cli=str(self.cli))
        line(f"helper {self.helper.name} id {self.helper_id}")
        code, o, e = sh(["codesign", "-dv", str(self.helper)])
        sig = re.findall(r"^(Authority|TeamIdentifier|Signature)=?(.*)$", o + e, re.M)
        self.report["helper_signature"] = [f"{k}{(' ' + v) if v else ''}" for k, v in sig]
        line("helper signature: " + "; ".join(self.report["helper_signature"]))

    def cannot(self, why: str) -> int:
        line(f"cannot run: {why}")
        self.report["cannot_run"] = why
        self.save()
        return 3

    def save(self) -> None:
        (self.out / "report.json").write_text(json.dumps(self.report, indent=2) + "\n")

    # ---- TCC -------------------------------------------------------------------------------------------------
    def user_db(self) -> str:
        return str(self.account_home / "Library/Application Support/com.apple.TCC/TCC.db")

    def revoke(self) -> dict:
        res = {}
        for svc in ("Accessibility", "PostEvent", "ScreenCapture"):
            res[f"tccutil {svc}"] = sh(["tccutil", "reset", svc, self.helper_id])[0]
        sql = f"DELETE FROM access WHERE client='{self.helper_id}';"
        res["user db"] = sh(["sqlite3", self.user_db(), sql])[0]
        res["system db"] = sh(["sudo", "-n", "sqlite3", SYSTEM_TCC, sql])[0]
        return res

    def rows(self) -> dict:
        q = f"SELECT service, auth_value FROM access WHERE client='{self.helper_id}';"
        return {"user": sh(["sqlite3", self.user_db(), q])[1].split(), "system": sh(["sudo", "-n", "sqlite3", SYSTEM_TCC, q])[1].split()}

    def grant(self) -> dict:
        code, o, e = sh(["codesign", "-d", "-r-", str(self.helper)])
        m = re.search(r"designated => (.+)", o + e)
        if not m:
            raise RuntimeError(f"no designated requirement: {(o + e).strip()[-200:]}")
        blob = self.work / "helper.csreq"
        code, _, err = sh(["csreq", "-r-", "-b", str(blob)], input_text=m.group(1).strip())
        if code != 0 or not blob.exists():
            raise RuntimeError(f"csreq exit {code}: {err.strip()[-200:]}")
        hexed = blob.read_bytes().hex()
        rows = ",".join(f"('{svc}','{self.helper_id}',0,2,4,1,X'{hexed}',NULL,0,'UNUSED',NULL,0,"
                        "CAST(strftime('%s','now') AS INTEGER))" for svc in SERVICES)
        sql = ("INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, "
               "csreq, policy_id, indirect_object_identifier_type, indirect_object_identifier, "
               f"indirect_object_code_identity, flags, last_modified) VALUES {rows};")
        return {"designated": m.group(1).strip(), "user db": sh(["sqlite3", self.user_db(), sql])[0],
                "system db": sh(["sudo", "-n", "sqlite3", SYSTEM_TCC, sql])[0]}

    # ---- processes -------------------------------------------------------------------------------------------
    def procs(self) -> list[tuple[int, str]]:
        code, o, _ = sh(["ps", "-axww", "-o", "pid=,args="], timeout=20)
        out = []
        for raw in o.splitlines():
            raw = raw.strip()
            pid, _, args = raw.partition(" ")
            if pid.isdigit():
                out.append((int(pid), args.strip()))
        return out

    def daemon(self) -> tuple[int, str] | None:
        for pid, args in self.procs():
            m = re.search(r" --session (cmux-app\S*)", args)
            if m and " --headless" in args and args.startswith(f"{self.app}/"):
                return pid, m.group(1)
        return None

    def worker_pid(self) -> int | None:
        for pid, args in self.procs():
            if "cmux-screen-sharing __computer-use-worker" in args and str(self.home) in args:
                return pid
        for pid, args in self.procs():
            if "cmux-screen-sharing __computer-use-worker" in args and self.helper_id in args:
                return pid
        return None

    def alive(self, pid: int | None) -> bool:
        if not pid:
            return False
        try:
            os.kill(pid, 0)
            return True
        except OSError:
            return False

    # ---- the CLI ---------------------------------------------------------------------------------------------
    def cu(self, *words: str, timeout: float = 60) -> tuple[int, dict | str]:
        args = [str(self.cli)] + (["--session", self.session] if self.session else []) + ["--json", "computer-use", *words]
        code, o, e = sh(args, timeout=timeout, env=self.env)
        text = o.strip() or e.strip()
        try:
            return code, json.loads(text.splitlines()[-1]) if text else {}
        except (ValueError, IndexError):
            return code, text[-600:]

    @staticmethod
    def find(value, key: str):
        if isinstance(value, dict):
            if key in value:
                return value[key]
            for v in value.values():
                got = Run.find(v, key)
                if got is not None:
                    return got
        elif isinstance(value, list):
            for v in value:
                got = Run.find(v, key)
                if got is not None:
                    return got
        return None

    def perms(self, body) -> dict:
        p = self.find(body, "permissions") if isinstance(body, dict) else None
        return p if isinstance(p, dict) else {}

    @staticmethod
    def granted(v) -> bool:
        return v is True or (isinstance(v, str) and v.lower() in ("granted", "yes", "true", "ok"))

    def shot(self, name: str, window: str | None = None) -> tuple[int, dict | str]:
        f = self.out / f"{name}.png"
        words = ["screenshot", "--out", str(f)] + (["--window", window] if window else [])
        return self.cu(*words)

    # ---- parts -----------------------------------------------------------------------------------------------
    def part_a(self) -> dict:
        r: dict = {"pass": False}
        r["revoke"] = self.revoke()
        r["rows_after_revoke"] = self.rows()
        line(f"a: revoked {r['revoke']} rows now {r['rows_after_revoke']}")
        log = open(self.out / "app.log", "w")
        p = subprocess.Popen([str(self.app_exe)], env=self.env, stdout=log, stderr=subprocess.STDOUT,
                             stdin=subprocess.DEVNULL, start_new_session=True)
        self.started.append(p)
        t_launch = now()
        d = None
        while now() - t_launch < 180 and d is None:
            if p.poll() is not None:
                r["error"] = f"the app exited {p.returncode} at launch"
                return r
            d = self.daemon()
            if d is None:
                time.sleep(0.5)
        if d is None:
            r["error"] = "no daemon of this app came up in 180 s"
            return r
        daemon_pid, self.session = d
        r.update(app_pid=p.pid, daemon_pid=daemon_pid, session=self.session,
                 daemon_up_s=round(now() - t_launch, 2))
        line(f"a: app pid {p.pid}, daemon pid {daemon_pid} session {self.session} after {r['daemon_up_s']} s")
        # Before the grant: the worker starts on the first request and must read missing.
        t = now()
        before = None
        while now() - t < 90:
            code, body = self.cu("status")
            before = body
            if code == 0 and self.perms(body):
                break
            time.sleep(1)
        r["status_before"] = before
        pb = self.perms(before)
        r["permissions_before"] = pb
        line(f"a: status before the grant: {json.dumps(pb)} mode {self.find(before, 'mode') if isinstance(before, dict) else before}")
        if not pb:
            r["error"] = "computer-use status gave no permissions before the grant"
            return r
        if self.granted(pb.get("screen_capture")):
            r["error"] = "Screen Recording read granted before the grant: this Mac's TCC was not reset for the helper"
            return r
        code, body = self.shot("a-before")
        r["screenshot_before"] = {"exit": code, "body": body}
        line(f"a: screenshot before the grant: exit {code} {json.dumps(body)[:300]}")
        w_before = self.worker_pid()
        r["worker_pid_before"] = w_before
        # The grant, while the app, its daemon and the worker run.
        t_grant = now()
        r["grant"] = self.grant()
        r["rows_after_grant"] = self.rows()
        line(f"a: granted {r['grant']['user db']}/{r['grant']['system db']} rows {r['rows_after_grant']}")
        polls = []
        t_status = None
        while now() - t_grant < GRANT_DEADLINE:
            code, body = self.cu("status", timeout=15)
            pm = self.perms(body)
            polls.append({"t": round(now() - t_grant, 2), "exit": code, "permissions": pm or str(body)[:200]})
            if self.granted(pm.get("screen_capture")) and self.granted(pm.get("accessibility")):
                t_status = now() - t_grant
                break
            time.sleep(0.25)
        r["status_polls"] = polls
        r["status_granted_s"] = round(t_status, 2) if t_status is not None else None
        line(f"a: status granted after {r['status_granted_s']} s ({len(polls)} reads)")
        shots = []
        t_shot = None
        n = 0
        while now() - t_grant < GRANT_DEADLINE * 2:
            n += 1
            code, body = self.shot(f"a-after-{n}")
            ok = code == 0 and isinstance(body, dict) and (body.get("bytes") or 0) > 0
            shots.append({"t": round(now() - t_grant, 2), "exit": code, "body": body if not ok else {"bytes": body.get("bytes")}})
            if ok:
                t_shot = now() - t_grant
                break
            time.sleep(0.5)
        r["screenshot_polls"] = shots
        r["screenshot_ok_s"] = round(t_shot, 2) if t_shot is not None else None
        line(f"a: screenshot ok after {r['screenshot_ok_s']} s ({len(shots)} tries)")
        w_after = self.worker_pid()
        d_after = self.daemon()
        r.update(worker_pid_after=w_after, daemon_pid_after=d_after[0] if d_after else None,
                 app_alive=p.poll() is None)
        r["same_app_and_daemon"] = bool(p.poll() is None and d_after and d_after[0] == daemon_pid)
        code, after = self.cu("status")
        r["permissions_after"] = self.perms(after)
        r["pass"] = bool(t_status is not None and t_shot is not None and r["same_app_and_daemon"]
                         and t_status <= GRANT_DEADLINE and t_shot <= GRANT_DEADLINE)
        line(f"a: {'PASS' if r['pass'] else 'FAIL'}: worker {w_before} -> {w_after}, app/daemon unchanged "
             f"{r['same_app_and_daemon']}, status {r['status_granted_s']} s, screenshot {r['screenshot_ok_s']} s")
        return r

    def part_b(self) -> dict:
        r: dict = {"pass": False, "steps": {}}
        doc = self.work / "hfg.txt"
        doc.write_text("cmux helper fresh grant\n")
        before = {pid for pid, args in self.procs() if "/TextEdit.app/Contents/MacOS/TextEdit" in args}
        sh(["open", "-n", "-a", "TextEdit", str(doc)])
        te = None
        t = now()
        while now() - t < 20 and te is None:
            fresh = [pid for pid, args in self.procs() if "/TextEdit.app/Contents/MacOS/TextEdit" in args and pid not in before]
            te = fresh[0] if fresh else None
            time.sleep(0.5)
        if te:
            self.started_pids.append(te)
        r["textedit_pid"] = te

        def document_listed() -> bool:
            _, wins = self.cu("call", "list_windows", "--args", json.dumps({"app_id": TEXTEDIT}))
            listed = (self.find(wins, "windows") or []) if isinstance(wins, dict) else []
            return any("hfg" in str(w.get("title", "")) for w in listed)
        # TextEdit is up when Computer Use lists its document window (the list below reads the same call).
        if not wait_for(document_listed, 20, step=0.25):
            line("b: TextEdit's hfg window was not listed in 20 s; going on with what is listed")
        code, apps = self.cu("call", "list_apps")
        names = json.dumps(apps)
        r["steps"]["list_apps"] = {"exit": code, "has_textedit": TEXTEDIT in names, "count": len(self.find(apps, "apps") or [])
                                   if isinstance(apps, dict) else None}
        code, wins = self.cu("call", "list_windows", "--args", json.dumps({"app_id": TEXTEDIT}))
        windows = (self.find(wins, "windows") or []) if isinstance(wins, dict) else []
        win = next((w for w in windows if "hfg" in str(w.get("title", ""))), windows[0] if windows else None)
        r["steps"]["list_windows"] = {"exit": code, "windows": [{k: w.get(k) for k in ("window_id", "title")} for w in windows]}
        if not win:
            r["error"] = f"no TextEdit window: {str(wins)[:300]}"
            return r
        wid = str(win.get("window_id"))
        code, body = self.shot("b-textedit", wid)
        png = self.out / "b-textedit.png"
        size = None
        if png.exists():
            head = png.read_bytes()[:24]
            if head[:8] == b"\x89PNG\r\n\x1a\n":
                size = struct.unpack(">II", head[16:24])
        r["steps"]["screenshot"] = {"exit": code, "size": size}
        if not size:
            r["error"] = f"no TextEdit screenshot: {str(body)[:300]}"
            return r
        # The text area: the window's middle, below the toolbar.
        x, y = size[0] // 2, int(size[1] * 0.6)
        code, body = self.cu("call", "click", "--args", json.dumps({"window_id": wid, "x": x, "y": y}))
        r["steps"]["click"] = {"exit": code, "at": [x, y], "body": str(body)[:300]}
        code, body = self.cu("call", "press_key", "--args", json.dumps({"window_id": wid, "keys": "cmd+down"}))
        r["steps"]["press_key"] = {"exit": code, "body": str(body)[:200]}
        code, body = self.cu("call", "type_text", "--args", json.dumps({"window_id": wid, "text": " " + TYPED}))
        r["steps"]["type_text"] = {"exit": code, "body": str(body)[:300]}
        # The typed text is in the window's UI tree (the check itself), read until it is or 10 s pass.
        read = lambda: self.cu("call", "get_ui_tree", "--args", json.dumps({"window_id": wid}))
        code, tree = wait_for(lambda: (lambda got: got if TYPED in json.dumps(got[1]) else None)(read()), 10, step=0.25) or read()
        r["steps"]["get_ui_tree"] = {"exit": code, "has_typed_text": TYPED in json.dumps(tree)}
        self.shot("b-textedit-after", wid)
        r["pass"] = bool(r["steps"]["list_apps"]["has_textedit"] and r["steps"]["click"]["exit"] == 0
                         and r["steps"]["type_text"]["exit"] == 0 and r["steps"]["get_ui_tree"]["has_typed_text"])
        line(f"b: {'PASS' if r['pass'] else 'FAIL'}: " + json.dumps({k: v.get("exit") for k, v in r["steps"].items()})
             + f" typed text read back {r['steps']['get_ui_tree']['has_typed_text']}")
        return r

    def staged_helper(self, legacy_sub: str) -> Path | None:
        """The helper's staged copy: `cmux-next/helper/<helper id>/<name>.app`, the one fixed path
        every build stages to (SignedHelperStaging.screenSharing, cmux_signed_bundle::helper_folder),
        else the per-build `cmux-next/screen-sharing/<helper id>/<legacy_sub>` layout of older builds."""
        support = self.home / "Library/Application Support/cmux-next"
        for pattern in (f"helper/{self.helper_id}/*.app/Contents/MacOS/{self.helper_exe_name}",
                        f"screen-sharing/{self.helper_id}/{legacy_sub}Contents/MacOS/{self.helper_exe_name}"):
            staged = sorted(support.glob(pattern))
            if staged:
                return staged[-1]
        return None

    def part_c(self) -> dict:
        r: dict = {"pass": False}
        if not (self.viewer and Path(self.viewer).is_file() and Path(self.disclaim).is_file()):
            r["error"] = "the viewer or the disclaim launcher did not build"
            return r
        exe = self.staged_helper("computer-use/**/")
        r["helper_executable"] = str(exe) if exe else None
        if not exe:
            r["error"] = "no staged helper copy (the daemon stages one when Computer Use starts)"
            return r
        if Path(self.marker).is_file():
            m = subprocess.Popen([self.marker, "--verbose"], stdout=open(self.out / "marker.log", "w"),
                                 stderr=subprocess.STDOUT, start_new_session=True)
            self.started.append(m)
            # The marker is up when it logs its geometry (screen-stream-eval.sh waits on the same line).
            if not wait_for(lambda: m.poll() is not None or "marker-origin" in (self.out / "marker.log").read_text(errors="replace"),
                            10, step=0.1) or m.poll() is not None:
                line(f"c: the marker logged no marker-origin in 10 s (exit {m.poll()})")
        token = secrets.token_hex(32)
        rfd, wfd = os.pipe()
        os.write(wfd, token.encode())
        os.close(wfd)
        hostlog = open(self.out / "host.log", "w")
        # The token on fd 3 (the host's --token-fd), from a pipe on stdin.
        code = subprocess.run(["/bin/bash", "-c", 'exec "$@" 3<&0', "fd3", self.disclaim, str(exe), "host", "--owner",
                               "owner", "--bind", "127.0.0.1", "--port", "4103", "--profile", "baseline", "--token-fd", "3"],
                              stdin=rfd, stdout=subprocess.PIPE, stderr=hostlog, text=True, timeout=30)
        os.close(rfd)
        host_pid = int(code.stdout.strip()) if code.stdout.strip().isdigit() else None
        r["host_pid"] = host_pid
        if host_pid:
            self.started_pids.append(host_pid)

        def listening() -> bool:
            with socket.create_connection(("127.0.0.1", 4103), timeout=1):
                return True
        # The host is up when it listens on its port (or it died: alive below says so).
        if host_pid and not wait_for(lambda: not self.alive(host_pid) or listening(), 20, step=0.1):
            line("c: the host did not listen on 127.0.0.1:4103 in 20 s")
        r["host_alive"] = self.alive(host_pid)
        t = now()
        rfd, wfd = os.pipe()
        os.write(wfd, token.encode())
        os.close(wfd)
        try:
            b = subprocess.run(["/bin/bash", "-c", 'exec "$@" 3<&0', "fd3", self.viewer, "bench", "--addr", "127.0.0.1:4103",
                                "--samples", "20", "--user", "owner", "--token-fd", "3"], stdin=rfd, capture_output=True,
                               text=True, timeout=120)
            bench_code, bench_out = b.returncode, (b.stdout + b.stderr)
        except subprocess.TimeoutExpired as e:
            bench_code, bench_out = 124, str(e.stdout or "")
        os.close(rfd)
        (self.out / "bench.log").write_text(bench_out)
        r["bench_exit"] = bench_code
        r["bench_s"] = round(now() - t, 2)
        r["bench_tail"] = bench_out.strip().splitlines()[-8:]
        frames = re.findall(r'"(?:frames|decoded|samples_ok|ok)"\s*:\s*(\d+)', bench_out)
        r["frames_fields"] = frames[:10]
        r["pass"] = bool(bench_code == 0 and r["host_alive"])
        line(f"c: {'PASS' if r['pass'] else 'FAIL'}: host pid {host_pid} alive {r['host_alive']}, bench exit {bench_code} in {r['bench_s']} s")
        for l in r["bench_tail"]:
            line(f"c: bench: {l[:300]}")
        if host_pid and self.alive(host_pid):
            os.kill(host_pid, signal.SIGTERM)
        return r

    def stream_child(self, exe: Path, name: str, session: bool) -> dict:
        """One `__webrtc-host` child: its `ready` line, and (session) a setup, `stop` and its `done` line."""
        r: dict = {}
        errlog = open(self.out / f"{name}.log", "w")
        p = subprocess.Popen([self.disclaim, str(exe), "__webrtc-host", str(self.app_exe), "--screen-stream-host"],
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errlog, text=True, bufsize=1,
                             env=self.env, start_new_session=True)
        self.started.append(p)
        lines: list[str] = []
        deadline = now() + 30
        # One reader thread per child: select() on a buffered text pipe misses lines already in its buffer.
        got_lines: queue.Queue = queue.Queue()
        def pump() -> None:
            for raw in p.stdout:
                got_lines.put(raw)
            got_lines.put("")
        threading.Thread(target=pump, daemon=True).start()
        def read_until(pred) -> dict | None:
            while now() < deadline:
                try:
                    raw = got_lines.get(timeout=max(0.0, deadline - now()))
                except queue.Empty:
                    break
                if not raw:
                    break
                lines.append(raw.rstrip())
                try:
                    obj = json.loads(raw)
                except ValueError:
                    if raw.strip().isdigit():
                        r["helper_pid"] = int(raw.strip())
                        self.started_pids.append(int(raw.strip()))
                    continue
                if isinstance(obj, dict) and pred(obj):
                    return obj
            return None
        got = read_until(lambda o: "ready" in o)
        r["ready"] = got.get("ready") if got else None
        if session and got:
            p.stdin.write(json.dumps({"setup": {"name": "fresh-grant", "view_only": True, "ends_session_on_close": True},
                                      "exclude_windows": []}) + "\n")
            p.stdin.write(json.dumps({"stop": True}) + "\n")
            p.stdin.flush()
            done = read_until(lambda o: "done" in o)
            r["done"] = done.get("done") if done else None
        try:
            p.stdin.close()
        except OSError:
            pass
        r["lines"] = lines[-10:]
        r["stderr_tail"] = (self.out / f"{name}.log").read_text(errors="ignore")[-600:]
        return r

    def part_d(self) -> dict:
        r: dict = {"pass": False}
        if not Path(self.disclaim).is_file():
            r["error"] = "the disclaim launcher did not build"
            return r
        exe = self.staged_helper("**/")
        r["helper_executable"] = str(exe) if exe else None
        if not exe:
            r["error"] = "no staged helper copy"
            return r
        if b"__webrtc-host" not in exe.read_bytes():
            # A build from before cmux#51431 has no WebRTC host child: nothing to prove, not a failure.
            r["skipped"] = "this build's helper has no __webrtc-host (before cmux#51431)"
            line(f"d: SKIP: {r['skipped']}")
            return r
        app_id = plistlib.loads((self.app / "Contents/Info.plist").read_bytes())["CFBundleIdentifier"]
        q = f"SELECT service, auth_value FROM access WHERE client='{app_id}';"
        r["app_rows"] = {"user": sh(["sqlite3", self.user_db(), q])[1].split(),
                         "system": sh(["sudo", "-n", "sqlite3", SYSTEM_TCC, q])[1].split()}
        r["revoke"] = self.revoke()
        r["denied"] = self.stream_child(exe, "webrtc-denied", session=False)
        r["grant"] = self.grant()
        r["granted"] = self.stream_child(exe, "webrtc-granted", session=True)
        denied = (r["denied"].get("ready") or {}).get("screen_recording")
        granted = (r["granted"].get("ready") or {})
        done = r["granted"].get("done")
        r["pass"] = bool(denied is False and granted.get("screen_recording") is True and granted.get("accessibility") is True
                         and isinstance(done, dict) and not r["app_rows"]["user"] and not r["app_rows"]["system"])
        line(f"d: {'PASS' if r['pass'] else 'FAIL'}: revoked ready {r['denied'].get('ready')}, granted ready {granted or None}, "
             f"done {done}, the app's own rows {r['app_rows']}")
        return r

    def teardown(self) -> None:
        for pid in self.started_pids:
            if self.alive(pid):
                try:
                    os.kill(pid, signal.SIGTERM)
                except OSError:
                    pass
        for p in self.started:
            # Each one's own group, whatever its leader's state: a child of an exited leader goes too.
            try:
                os.killpg(p.pid, signal.SIGTERM)
            except OSError:
                pass
        # Each one ends on its SIGTERM; what is left after 5 s gets SIGKILL below.
        wait_for(lambda: all(p.poll() is not None for p in self.started), 5, step=0.1)
        for p in self.started:
            try:
                os.killpg(p.pid, signal.SIGKILL)
            except OSError:
                pass
        self.report["revoke_at_end"] = self.revoke()

    def main(self) -> int:
        verdicts = []
        try:
            for name, fn in (("a", self.part_a), ("b", self.part_b), ("c", self.part_c), ("d", self.part_d)):
                if name in ("c", "d") and not self.share:
                    continue
                if name != "a" and not self.session:
                    break
                try:
                    res = fn()
                except Exception as e:  # noqa: BLE001 - a part's crash is its verdict
                    res = {"pass": False, "error": f"{type(e).__name__}: {e}"}
                self.report["parts"][name] = res
                if res.get("skipped"):
                    continue
                verdicts.append(res.get("pass") is True)
                if res.get("error"):
                    line(f"{name}: error: {res['error']}")
                self.save()
        finally:
            self.teardown()
            self.save()
        line("verdict " + " ".join(f"{k}={'SKIP' if v.get('skipped') else 'PASS' if v.get('pass') else 'FAIL'}"
                                   for k, v in self.report["parts"].items()))
        return 0 if verdicts and all(verdicts) else 1


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--app", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("--account-home", required=True)
    ap.add_argument("--viewer", default="")
    ap.add_argument("--marker", default="")
    ap.add_argument("--disclaim", default="")
    ap.add_argument("--share", default="1")
    return Run(ap.parse_args()).main()


if __name__ == "__main__":
    sys.exit(main())
