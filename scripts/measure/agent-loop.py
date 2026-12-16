#!/usr/bin/env python3
"""The agent loop on a real cmux NEXT NIGHTLY (hq#7149 L8): a scripted UI change, applied live, probed.

    agent-loop.py --dmg DMG|--app APP --tree DIR --out DIR [--ocr OCR]

What an agent does with `scripts/cmux-next/live-apply.py`, with no full build and no person:

  1. The published app launches from a fresh home (scripts/ci/fresh_home_launch_smoke.py: its own
     HOME, socket and defaults set aside), with its web overlay, settings file and Debug Settings
     (`webDev.override` on) in this run's folder. A base overlay (TREE's bundles, unchanged) is
     installed before the launch, as on a person's app that already follows the overlay: a page
     picks its engine once, WebKit while an override is in force, and the overlay watcher reads
     web-dev.json asynchronously, so an overlay installed after launch can lose the race to the
     first page (PageEnginePolicy, WebDevOverrideWatcher). Then Settings opens (`settings.open`).
  2. Base: the marker is not in the app (the probe must discriminate).
  3. Edit: the "agent" appends a few lines to the Settings page's entry (webviews/src/pages/
     settings/main.tsx in TREE, a checkout at the app's CMUXCommit): a banner with a nonce, and a
     console.warn of the same nonce.
  4. Apply: live-apply.py --repo TREE --base CMUXCommit --probe "this script's probe": it sorts the
     change (web-live), builds TREE's web bundles, swaps them into the overlay (the app reloads the
     page) and asks the probe until it passes.
  5. Rollback: a second edit whose probe asks for a nonce that never appears; live-apply.py must
     roll back, and the first nonce must show again.
  6. The app is the same process throughout (pid and start time), and still answers.

Then the same loop runs again on a second fresh launch (case `settings-first`, OUT/settings-first/):
the base overlay is installed but switched off (web-dev.json `"enabled": false`), so Settings opens
in Chromium on the bundled files, and the apply turns the overlay on under the open page. A
Chromium that cannot serve the live loop must move the page to WebKit at once
(WebDevOverrideWatcher.reloadPages, PageWebView+LiveOverride.swift). The case counts toward the pass
once the app's tree has that file; on an older app it runs and is reported, `required: false`.

The probe reads the real app: `errors.list` (a Release method) collects the page's console output
from the app's own log, so the nonce there means the new bundle's code ran in that page. A
screenshot read with Vision (--ocr, scripts/e2e/ocr.swift) also looks for the banner on screen;
that is evidence only (a runner without the Screen Recording grant reads nothing).

Writes OUT/result.json (`cmux.agent-loop/1`): pass, rung, applied, probe, seconds, rolled_back, the
two live-apply verdicts, pid checks, the app's version and commit. Exit 0 when the loop passed,
1 when it failed, 3 when it could not run.
"""
from __future__ import annotations

import argparse
import json
import os
import random
import shlex
import socket
import string
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import fresh_home_launch_smoke as smoke  # noqa: E402

ENTRY = "webviews/src/pages/settings/main.tsx"
MARK = "cmux-live-apply"
# In an app's tree once open Chromium pages move to WebKit when the live loop turns on.
REPICK = "Packages/macOS/CmuxNext/Sources/CmuxNextPages/PageWebView+LiveOverride.swift"


def rpc(sock_path, method, params=None, timeout=30.0):
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.settimeout(timeout)
            conn.connect(str(sock_path))
            conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
            buf = b""
            while b"\n" not in buf:
                chunk = conn.recv(1 << 22)
                if not chunk:
                    break
                buf += chunk
        reply = json.loads(buf.split(b"\n", 1)[0])
        return reply.get("result") if reply.get("ok") else {"error": reply.get("error")}
    except (OSError, ValueError) as error:
        return {"error": str(error)}


def nonce() -> str:
    # Letters only: the error journal folds digits into its template, and Vision reads words better.
    return "".join(random.choice(string.ascii_lowercase) for _ in range(10))


def logged(sock_path, word: str, since_ms: float | None = None) -> bool | None:
    """Whether a page logged `cmux-live-apply WORD` (console.warn, harvested from the app's log),
    since SINCE_MS (unix ms) when given; None when the app did not answer."""
    params = {"source": "page", "text": f"{MARK} {word}", "level": "warning", "limit": 20}
    params.update({"since_ms": since_ms} if since_ms is not None else {"since": "10m"})
    found = rpc(sock_path, "errors.list", params, timeout=15)
    if not isinstance(found, dict) or "error" in found:
        return None
    return any(f"{MARK} {word}" in str(e.get("sample", "")) for e in found.get("entries") or [])


def capture_refusal(environ=None) -> str | None:
    """Why this run takes no screenshot, or None when it may. `screencapture` run from this job is charged to the
    runner's launcher (bash, or the fleet's devtools-responsible), so on a screen nobody watches macOS asks for
    Screen Recording and leaves the alert up over every later capture on that Mac (cmux23 and cmux39, 2026-12-16,
    this loop under live-apply-agent-loop.yml; docs/handbook/prompt-on-an-unattended-screen.md in cmuxterm-hq). The
    banner read is evidence only, so a CI or fleet run (CI, GITHUB_ACTIONS or CMUX_CI_JOB_ID set) never shoots, with or
    without the MDM bypass key; a person's run sets CMUX_CAPTURE_ATTENDED=1 or has none of them."""
    env = os.environ if environ is None else environ
    if (env.get("CMUX_CAPTURE_ATTENDED") or "").strip() == "1":
        return None
    for name in ("CMUX_CI_JOB_ID", "GITHUB_ACTIONS", "CI"):
        if (env.get(name) or "").strip() not in ("", "0", "false"):
            return f"{name} is set: nobody answers a Screen Recording alert on this Mac"
    return smoke.screenshot_refusal()


def on_screen(ocr: Path | None, shot: Path, word: str, refusal=capture_refusal) -> bool | None:
    """Whether the banner reads on screen; None when there is no reader or no screenshot (never shot when refused)."""
    if ocr is None or not ocr.exists():
        return None
    if refusal():
        return None
    try:
        if subprocess.run(["screencapture", "-x", str(shot)],  # screencapture-ok: gated by capture_refusal, a watched screen only
                           capture_output=True, timeout=20).returncode != 0:
            return None
        text = subprocess.run([str(ocr), str(shot)], capture_output=True, text=True, timeout=60).stdout
    except (OSError, subprocess.SubprocessError):
        return None
    return word.upper() in text.upper().replace(" ", "")


def probe_main(argv: list[str]) -> int:
    """`agent-loop.py probe --socket S --word W`: 0 when the page logged W, 1 when not."""
    parser = argparse.ArgumentParser(prog="agent-loop.py probe")
    parser.add_argument("--socket", required=True)
    parser.add_argument("--word", required=True)
    args = parser.parse_args(argv)
    return 0 if logged(args.socket, args.word) else 1  # None (no answer) asks again too


def snippet(word: str) -> str:
    return (f"\n// {MARK}: hq#7149 L8's scripted change (scripts/measure/agent-loop.py), never committed.\n"
            f'console.warn("{MARK} {word}");\n'
            "{\n"
            '  const banner = document.createElement("div");\n'
            f'  banner.textContent = "LIVEAPPLY {word.upper()}";\n'
            '  banner.style.cssText = "position:fixed;top:12px;left:50%;transform:translateX(-50%);z-index:2147483647;'
            'font:700 36px -apple-system,sans-serif;color:#000;background:#ff0;padding:6px 16px";\n'
            "  document.body.appendChild(banner);\n"
            "}\n")


class Loop:
    def __init__(self, opts, case: str = "overlay-first"):
        self.opts = opts
        self.case = case
        self.tree = Path(opts.tree).resolve()
        self.result = {"schema": "cmux.agent-loop/1", "case": case, "pass": False, "failures": [], "steps": []}
        self.base_overlay = {"exit": None, "seconds": None}
        self.work = None

    # The fresh home: this run's overlay, settings file and Debug Settings with the overlay toggle on.
    def prepare(self, env: dict) -> None:
        smoke.login_keychain(env)  # a person's home has one: no Safe Storage Keychain dialog (cmuxterm-hq#11994)
        home = Path(env["HOME"])
        config = home / ".config" / "cmux" / "cmux-next.json"
        overlay = home / "Library" / "Application Support" / "cmux-next" / "web-overlay"
        tunables = home / "agent-loop" / "debug-tunables.json"
        for path in (config.parent, overlay, tunables.parent):
            path.mkdir(parents=True, exist_ok=True)
        tunables.write_text('{"version": 1, "values": {"webDev.override": true}}\n')
        env.update(CMUX_NEXT_CONFIG_FILE=str(config), CMUX_WEB_OVERLAY_DIR=str(overlay),
                   CMUX_NEXT_DEBUG_TUNABLES_FILE=str(tunables))
        self.overlay_env = {k: env[k] for k in ("CMUX_NEXT_CONFIG_FILE", "CMUX_WEB_OVERLAY_DIR")}
        # Setup, not the loop's time: the base overlay, in force before the first page opens.
        out = Path(self.opts.out)
        t = time.monotonic()
        with (out / "base-overlay.log").open("w") as log:
            built = subprocess.run([str(self.tree / "scripts/cmux-next/web-overlay.sh"), "build"],
                                   env=dict(os.environ, **self.overlay_env), stdout=log, stderr=log, timeout=900)
        self.base_overlay = {"exit": built.returncode, "seconds": round(time.monotonic() - t, 2)}
        if self.case == "settings-first":
            # Installed but off: the first page opens on its bundled files; the apply turns it on.
            (config.parent / "web-dev.json").write_text(json.dumps({"overlay": str(overlay), "enabled": False}) + "\n")
        smoke.log(f"agent-loop base overlay: exit {built.returncode} in {self.base_overlay['seconds']}s")

    def step(self, name: str, ok: bool, **detail) -> bool:
        self.result["steps"].append(dict(step=name, ok=ok, **detail))
        smoke.log(f"agent-loop {name}: {'ok' if ok else 'FAILED'} {json.dumps(detail)[:400]}")
        if not ok:
            self.result["failures"].append(name)
        return ok

    def identity(self) -> tuple:
        ident = rpc(self.sock, "system.identify") or {}
        pid = ident.get("pid")
        started = subprocess.run(["ps", "-o", "lstart=", "-p", str(pid)], capture_output=True, text=True).stdout.strip() \
            if isinstance(pid, int) else None
        return pid, started

    def apply(self, word: str, expect: str, probe_seconds: float) -> dict:
        """Edits the entry with WORD, then live-apply.py with a probe that waits for EXPECT."""
        entry = self.tree / ENTRY
        subprocess.run(["git", "-C", str(self.tree), "checkout", "--", ENTRY], check=True)
        with entry.open("a") as handle:
            handle.write(snippet(word))
        probe = shlex.join([sys.executable, str(Path(__file__).resolve()), "probe", "--socket", str(self.sock),
                            "--word", expect])
        env = dict(os.environ, **self.overlay_env)
        log = self.out / f"live-apply-{word}.log"  # agent-loop.sh clears live-apply-*.log
        try:
            # stderr to the log as it runs, so a hung bundle build still leaves its output.
            with log.open("w") as stderr:
                done = subprocess.run([sys.executable, str(ROOT / "scripts/cmux-next/live-apply.py"), "--repo",
                                       str(self.tree), "--base", self.commit, "--probe", probe,
                                       "--probe-seconds", str(probe_seconds)],
                                      env=env, stdout=subprocess.PIPE, stderr=stderr, text=True, timeout=900)
        except subprocess.TimeoutExpired:
            return {"error": "live-apply.py ran past 900 s", "stderr": log.read_text(errors="replace")[-2000:]}
        done.stderr = log.read_text(errors="replace")
        try:
            return json.loads(done.stdout.strip().splitlines()[-1])
        except (ValueError, IndexError):
            return {"error": f"live-apply.py exited {done.returncode} with no verdict", "stderr": done.stderr[-2000:]}

    def __call__(self, process, socket_path, env, app, out, report):
        """The smoke's AFTER_RENDER: the failures, never an exception (that would read as could-not-run)."""
        try:
            return self.loop(process, socket_path, app, out)
        except Exception as error:  # noqa: BLE001 - any harness error is this run's failure, with its reason
            self.step("harness", False, error=f"{type(error).__name__}: {error}")
            return [f"agent loop: {name}" for name in self.result["failures"]]

    def loop(self, process, socket_path, app, out):
        self.sock, self.out = socket_path, Path(out)
        info = smoke.plistlib.loads((Path(app) / "Contents" / "Info.plist").read_bytes())
        self.commit = info.get("CMUXCommit") or ""
        self.result["app"] = {"bundle_id": info.get("CFBundleIdentifier"), "version": info.get("CFBundleShortVersionString"),
                              "build": info.get("CFBundleVersion"), "commit": self.commit, "pid": process.pid}
        tree_head = subprocess.run(["git", "-C", str(self.tree), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
        # A nightly stamps the commit's first 7 hex; the tree holds the full one, which live-apply.py gets.
        if not self.step("tree", len(self.commit) >= 7 and tree_head.startswith(self.commit), tree=tree_head,
                         app_commit=self.commit):
            return self.result["failures"]
        self.commit = tree_head
        before = self.identity()
        self.result["base_overlay_s"] = self.base_overlay["seconds"]
        if not self.step("base-overlay", self.base_overlay["exit"] == 0, **self.base_overlay):
            return self.result["failures"]
        opened = rpc(self.sock, "settings.open", {}, timeout=30)
        # Until the Settings page has painted (debug.page), at most 30 s. A build that does not answer
        # debug.page is not waited on: the apply's probe below waits on the page's own log line.
        painted, deadline = None, time.monotonic() + 30
        while time.monotonic() < deadline:
            page = rpc(self.sock, "debug.page", {"page": "cmux.settings"}, timeout=10)
            if isinstance(page, dict) and "method" in str(page.get("error") or "").lower():
                break  # no debug.page on this build; a page not made yet is another error, waited out
            page = page if isinstance(page, dict) else {}
            painted = bool(page.get("painted"))
            if painted:
                break
            time.sleep(0.2)
        self.step("settings", isinstance(opened, dict) and "error" not in opened, reply=opened, painted=painted)

        first, never = nonce(), nonce()
        self.step("base", logged(self.sock, first) is False, word=first)
        t0 = time.monotonic()
        applied = self.apply(first, first, self.opts.probe_seconds)
        self.result["apply"] = applied
        ok = applied.get("rung") == "R0" and applied.get("applied") and applied.get("probe") == "pass"
        self.step("apply", bool(ok), seconds=applied.get("seconds"), phases=applied.get("phases"),
                  verdict=applied.get("verdict"), probe=applied.get("probe"))
        self.result["edit_to_probe_s"] = round(time.monotonic() - t0, 2)
        self.result["on_screen"] = on_screen(self.ocr, self.out / "applied.png", first)

        # A second change whose probe waits for a word no page ever logs: live-apply.py must roll back to
        # the first change's generation, so the page loads it again and logs the first word anew.
        second = nonce()
        since = time.time() * 1000
        rolled = self.apply(second, never, 10.0)
        self.result["rollback"] = rolled
        reloaded, deadline = False, time.monotonic() + self.opts.probe_seconds
        while time.monotonic() < deadline and not reloaded:
            reloaded = bool(logged(self.sock, first, since))
            time.sleep(0.5)  # harness: the page reloads onto the restored generation
        self.step("rollback", rolled.get("probe") == "fail" and rolled.get("rolled_back") is True and reloaded,
                  rolled_back=rolled.get("rolled_back"), probe=rolled.get("probe"), first_back=reloaded,
                  seconds=(rolled.get("phases") or {}).get("rollback"))

        after = self.identity()
        self.step("same-process", before[0] == after[0] == process.pid and before[1] == after[1] and process.poll() is None,
                  before=before, after=after)
        subprocess.run(["git", "-C", str(self.tree), "checkout", "--", ENTRY], check=False)
        self.result["pass"] = not self.result["failures"]
        self.result.update(rung=applied.get("rung"), applied=applied.get("applied"), probe=applied.get("probe"),
                           seconds=applied.get("seconds"), rolled_back=rolled.get("rolled_back"))
        return [f"agent loop: {name}" for name in self.result["failures"]]


def main(argv: list[str] | None = None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)
    if argv[:1] == ["probe"]:
        return probe_main(argv[1:])
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--dmg")
    source.add_argument("--app")
    parser.add_argument("--tree", required=True, help="a cmux checkout at the app's CMUXCommit (webviews installed)")
    parser.add_argument("--out", required=True)
    parser.add_argument("--ocr", help="a compiled scripts/e2e/ocr.swift (evidence only)")
    parser.add_argument("--probe-seconds", type=float, default=45.0)
    opts = parser.parse_args(argv)
    out = Path(opts.out)
    out.mkdir(parents=True, exist_ok=True)
    started = time.time()
    result, code = run_case(opts, "overlay-first", out)
    if code == smoke.CANNOT_RUN:
        (out / "result.json").write_text(json.dumps(result, indent=2) + "\n")
        print("AGENT-LOOP " + json.dumps({k: result.get(k) for k in ("pass", "failures")}))
        return 3
    # Settings open before the overlay: required once the app's tree moves open Chromium pages.
    later, later_code = run_case(opts, "settings-first", out / "settings-first")
    later["required"] = (Path(opts.tree) / REPICK).exists()
    result["settings_first"] = {k: later.get(k) for k in ("pass", "required", "seconds", "rolled_back", "failures",
                                                          "smoke_exit")}
    if later["required"] and not later["pass"]:
        result["failures"].append("settings-first: " + ", ".join(later["failures"] or ["failed"]))
        if later_code == smoke.CANNOT_RUN and code == 0:
            code = smoke.CANNOT_RUN  # only when the first case passed: a real failure stays a failure
    result["total_s"] = round(time.time() - started, 2)
    result["pass"] = code == 0 and not result["failures"]
    (out / "result.json").write_text(json.dumps(result, indent=2) + "\n")
    print("AGENT-LOOP " + json.dumps({k: result.get(k) for k in ("pass", "rung", "applied", "probe", "seconds",
                                                                  "rolled_back", "edit_to_probe_s", "on_screen", "failures",
                                                                  "settings_first")}))
    if code == smoke.CANNOT_RUN:
        return 3
    return 0 if result["pass"] else 1


def run_case(opts, case: str, out: Path) -> tuple[dict, int]:
    """One fresh launch running the loop as CASE, its files in OUT: (result, the launch smoke's exit)."""
    out.mkdir(parents=True, exist_ok=True)
    loop = Loop(argparse.Namespace(**{**vars(opts), "out": str(out)}), case)
    loop.ocr = Path(opts.ocr) if opts.ocr else None
    smoke.PREPARE_HOME = loop.prepare
    smoke.AFTER_RENDER = loop
    started = time.time()
    code = smoke.main([f"--{'dmg' if opts.dmg else 'app'}", opts.dmg or opts.app, "--out", str(out),
                       "--seconds", "5", "--startup-timeout", "120"])
    result = loop.result
    result["total_s"] = round(time.time() - started, 2)
    result["smoke_exit"] = code
    if code != 0 and not result["failures"]:
        result["failures"].append(f"launch smoke exit {code}")
    result["pass"] = code == 0 and not result["failures"]
    (out / "result.json").write_text(json.dumps(result, indent=2) + "\n")
    return result, code

if __name__ == "__main__":
    sys.exit(main())
