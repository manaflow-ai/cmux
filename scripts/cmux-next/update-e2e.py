#!/usr/bin/env python3
"""Real auto-update proof for cmux NIGHTLY (R114), socket-driven, no display.

Installs an older published nightly-next build into a scratch folder, starts
terminals, asks Sparkle to check (the palette action), waits until the update
is staged (downloaded and verified, delta when the feed has one), then:

  1. quit -> Sparkle installs on quit; the bundle becomes the newer build;
     relaunch -> same version as the feed's newest, the terminal still has
     its output and still answers (the daemon kept it across the update);
     an agent turn started before the quit is still running after the
     relaunch (its agent host kept the agent) and finishes in the same
     session. The agent is the acpmux test agent (no account, no network);
     it streams "before-gate", waits on a FIFO the script writes after the
     relaunch, then streams "after-gate"; two prompts queued behind that turn
     run after it in order, each prompt reaches the agent exactly once, and
     the chat's unsent draft is kept;
  2. (--click) an older build, preferably distinct from the first leg's source, installs
     with the one-click action and Sparkle relaunches it by itself.
  3. (--idle) an older build with the nightly-next idle-install policy stages
     and replaces itself without a click, while its daemon terminal survives.

Rollback refusal is reported PENDING until `cmux update rollback` exists.

Host rules (coordinator 2026-10-04): an Aqua GUI session for this user, no
cmux NIGHTLY (com.cmuxterm.app.nightly) installed or running, no
/tmp/cmux-nightly.sock and no acpmux daemon answering at ~/.acpmux: the run
refuses at the start otherwise (preflight), so it never touches a person's Nightly.
Everything this run creates (scratch folder, Sparkle cache, defaults domain,
state dirs) is removed at the end; anything that existed before is kept.

Channels (--channel): `nightly` (default) is cmux NIGHTLY on the Nightly feed; `stable` is cmux NEXT Stable
(com.cmuxterm.app.nightly.cmux-next-stable, scripts/ci/stable-next-identity.sh) on the Stable feed, the build
people on the stable release run. The stable run installs the second-newest Stable build, has it find the newest
on the live Stable appcast and relaunch into it. Both only READ their feed (GET appcast, GET DMG); nothing is
published or written to either feed.

After every relaunch the installed bundle and running app must agree. By default a newer build listed on the live
feed can also pass. For an exact-build receipt, use `--exact-to BUILD`: the feed must offer BUILD when the run
starts, and every relaunch must report BUILD. The line "[PASS] <leg>: relaunched build N is the new build" carries N.
Source identity is a separate receipt from
system.identify's exact running bundle and its CMUXCommit, compared with the initially pinned feed sourceCommit.
Missing or abbreviated evidence is UNVERIFIED (exit 2), a mismatch FAIL (exit 1). CLI version is observed separately;
it cannot prove the native app's source. A build published mid-run can pass the build check without proving the pin.

  scripts/cmux-next/update-e2e.py [--channel nightly|stable] [--feed URL] [--from BUILD] [--to BUILD | --exact-to BUILD] [--click] [--idle] [--keep]
"""
import argparse, http.client, json, os, plistlib, re, shutil, socket, subprocess, sys, tempfile, time, urllib.error, urllib.request
from collections import deque
from xml.parsers.expat import ExpatError

# nightly-next ships as cmux NIGHTLY (.github/workflows/nightly.yml, track nightly-next: bundleId
# com.cmuxterm.app.nightly, appName cmux NIGHTLY). Its control socket keeps the channel's /tmp name
# (ControlSocketPath: /tmp/cmux-nightly.sock, a link to the state folder's socket) and its acpmux home is
# ~/.acpmux (BuildIdentity.acpmuxHome: NIGHTLY keeps the shared roots). The installed bundle is checked
# against these (check_identity), so the next identity change fails here by name instead of as a socket wait.
BUNDLE_ID = "com.cmuxterm.app.nightly"
APP_NAME = "cmux NIGHTLY.app"
SOCKET = "/tmp/cmux-nightly.sock"
HOME = os.path.expanduser("~")
# NIGHTLY's acpmux: its home, socket and config.
ACPMUX_HOME = os.path.join(HOME, ".acpmux")
ACPMUX_CONFIG = os.path.join(ACPMUX_HOME, "config.json")

# cmux NEXT Stable (scripts/ci/stable-next-identity.sh) is a nightly-kind bundle with an id of its own, so
# BuildIdentity gives it names of its key (Packages/macOS/CmuxNext/Sources/CmuxNextCompat/BuildIdentity*.swift):
# control socket /tmp/cmux-nightly--<fnv1a32(key)>.sock, acpmux home ~/.acpmux/builds/<key>, key = the bundle id.
STABLE_BUNDLE_ID = "com.cmuxterm.app.nightly.cmux-next-stable"
STABLE_APP_NAME = "cmux NEXT Stable.app"
NIGHTLY_FEED = "https://files-next.cmux.com/nightly-next/appcast-arm64.xml"
STABLE_FEED = "https://files-next.cmux.com/nightly-next/stable/appcast-arm64.xml"


def fnv1a32(text):
    h = 0x811c9dc5
    for b in text.encode():
        h = ((h ^ b) * 0x01000193) & 0xFFFFFFFF
    return f"{h:08x}"


def use_channel(channel):
    """Points the identity globals (bundle, app name, control socket, acpmux home) at `channel`."""
    global BUNDLE_ID, APP_NAME, SOCKET, ACPMUX_HOME, ACPMUX_CONFIG
    if channel == "stable":
        BUNDLE_ID, APP_NAME = STABLE_BUNDLE_ID, STABLE_APP_NAME
        SOCKET = f"/tmp/cmux-nightly--{fnv1a32(STABLE_BUNDLE_ID)}.sock"
        ACPMUX_HOME = os.path.join(HOME, ".acpmux", "builds", STABLE_BUNDLE_ID)
        ACPMUX_CONFIG = os.path.join(ACPMUX_HOME, "config.json")

FAKE_AGENT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../cmux-tui/crates/acpmux/tests/fake_agent.py")
FAKE_HARNESS = "update-e2e-agent"

parser = argparse.ArgumentParser()
parser.add_argument("--channel", choices=("nightly", "stable"), default="nightly",
                    help="nightly: cmux NIGHTLY on the Nightly feed; stable: cmux NEXT Stable on the Stable feed")
# The one Nightly feed (#36287), the one nightly-next-launch-smoke.yml reads; the /next/ appcast froze on 2026-11-05.
parser.add_argument("--feed", default=None, help="appcast to read (default: the channel's live feed)")
parser.add_argument("--from", dest="from_build", help="installed build (default: the second newest build Nightly apps are offered)")
target = parser.add_mutually_exclusive_group()
target.add_argument("--to", dest="to_build", help="expected build after the update (default: the newest build Nightly apps are offered)")
target.add_argument("--exact-to", dest="exact_to_build", metavar="BUILD", help="require this build on disk and running after every relaunch")
parser.add_argument("--click", action="store_true", help="also prove the one-click install with an older build")
parser.add_argument("--idle", action="store_true", help="also prove automatic install after a quiet idle window")
parser.add_argument("--keep", action="store_true", help="keep the scratch folder (debugging)")
opts = parser.parse_args()
if opts.exact_to_build is not None and not re.fullmatch(r"[0-9]+", opts.exact_to_build):
    parser.error("--exact-to requires a numeric build")
if opts.exact_to_build and opts.from_build and (
        not re.fullmatch(r"[0-9]+", opts.from_build) or int(opts.from_build) >= int(opts.exact_to_build)):
    parser.error("--from must be a numeric build older than --exact-to")
opts.feed = opts.feed or (STABLE_FEED if opts.channel == "stable" else NIGHTLY_FEED)
use_channel(opts.channel)
CHANNEL_LABEL = "cmux NEXT Stable" if opts.channel == "stable" else "cmux NIGHTLY"

results = []  # (check, PASS|FAIL|PENDING|UNVERIFIED|OBSERVED, detail)
source_receipts = []


def record(check, ok, detail=""):
    state = ok if isinstance(ok, str) else ("PASS" if ok else "FAIL")
    results.append((check, state, detail))
    print(f"[{state}] {check}" + (f": {detail}" if detail else ""), flush=True)


def run(*args, timeout=60, **kw):
    return subprocess.run(list(args), capture_output=True, text=True, timeout=timeout, **kw)


def wait(predicate, seconds, step=0.5):
    deadline = time.time() + seconds
    while time.time() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(step)
    return None


# ---- preflight -------------------------------------------------------------

def preflight():
    if run("launchctl", "print", f"gui/{os.getuid()}").returncode != 0:
        sys.exit("refused: no Aqua GUI session for this user (launchctl print gui/<uid> failed)")
    running = run("pgrep", "-fl", f"{APP_NAME}/Contents/MacOS").stdout.strip()
    if running:
        sys.exit(f"refused: a {CHANNEL_LABEL} runs here:\n{running}")
    installed = [p for p in run("mdfind", f"kMDItemCFBundleIdentifier == '{BUNDLE_ID}'").stdout.splitlines() if p.endswith(".app")]
    if installed:
        sys.exit("refused: an app with bundle id %s is installed: %s" % (BUNDLE_ID, ", ".join(installed)))
    if os.path.exists(SOCKET):
        sys.exit(f"refused: {SOCKET} exists (another {CHANNEL_LABEL}'s socket)")
    if os.path.exists(acpmux_socket()) and Acpmux().answers():
        sys.exit(f"refused: an acpmux daemon answers at {acpmux_socket()} (another {CHANNEL_LABEL}'s)")


# What may be created: compared before/after; only new entries are removed.
STATE_ROOTS = [f"{HOME}/Library/Application Support", f"{HOME}/Library/Caches", f"{HOME}/Library/Preferences",
               f"{HOME}/Library/HTTPStorages", f"{HOME}/Library/Saved Application State", f"{HOME}/Library/WebKit",
               f"{HOME}/.cmuxterm", f"{HOME}/.local/state/cmux", f"{HOME}/.config/cmux", "/tmp"]


def snapshot(depth=3):
    """Every path under the state roots, `depth` levels deep: the nightly's
    daemon writes inside shared folders (cmux-tui/sessions, cmux-next)."""
    found = set()
    for root in STATE_ROOTS:
        if not os.path.exists(root):
            continue
        found.add(root)
        stack = [(root, 0)]
        while stack:
            current, level = stack.pop()
            descend = level < depth and os.path.basename(current) != "cmux-cli-shims"
            try:
                with os.scandir(current) as it:
                    for entry in it:
                        found.add(entry.path)
                        if descend:
                            try:
                                if entry.is_dir(follow_symlinks=False):
                                    stack.append((entry.path, level + 1))
                            except OSError:
                                pass
            except OSError:
                pass
    return found


_DEFAULT_SUBPROCESS_RUN = subprocess.run
_DEFAULT_RUN = run


def _linux_pgrep_f(needle: str, proc: str = "/proc") -> list[int]:
    pids: list[int] = []
    try:
        with os.scandir(proc) as it:
            for entry in it:
                name = entry.name
                if not name.isdigit():
                    continue
                try:
                    with open(f"{proc}/{name}/cmdline", "rb") as fh:
                        raw = fh.read()
                except OSError:
                    continue
                if raw and needle in raw.rstrip(b"\x00").replace(b"\x00", b" ").decode("utf-8", "replace"):
                    pids.append(int(name))
    except OSError:
        return []
    return pids


def _linux_proc_env_list(pid: int, proc: str = "/proc") -> list[str]:
    try:
        with open(f"{proc}/{pid}/environ", "rb") as fh:
            raw = fh.read()
    except OSError:
        return []
    return [item.decode("utf-8", "replace") for item in raw.split(b"\x00") if item]


def _scandir_filenames(root: str) -> list[str]:
    names: list[str] = []
    stack = [root]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                        else:
                            names.append(entry.name)
                    except OSError:
                        pass
        except OSError:
            pass
    return names


SESSION_HINTS = [""]


def note_sessions(work):
    """Remembers the daemon session names of the app this run started."""
    SESSION_HINTS[0] += " " + run("pgrep", "-fl", work).stdout


def cleanup(before, work):
    # The app and its daemon end only through the app's own quit (end
    # everything). A process still running from the scratch folder is reported,
    # never signalled: it can be the daemon or a terminal host, and a match by
    # path is not a PID this script started.
    leftovers = [line.split(None, 1) for line in run("pgrep", "-fl", work).stdout.splitlines()]
    # The nightly's daemon session names (cmux-app-<hash>, terminal-hosts-<hash>).
    hashes = set(re.findall(r"(?:cmux-app|terminal-hosts)-([0-9a-f]{12,})", " ".join(c for _, c in leftovers) + SESSION_HINTS[0]))
    for pid, command in leftovers:
        print(f"NOT ended (still running after quit, check by hand): pid {pid}: {command[:120]}")
    run("defaults", "delete", BUNDLE_ID) if f"{HOME}/Library/Preferences/{BUNDLE_ID}.plist" not in before else None
    created = snapshot() - before
    # Only the topmost created path of each tree is removed.
    tops = [p for p in created if os.path.dirname(p) not in created]
    for path in sorted(tops, key=len, reverse=True):
        if not os.path.lexists(path):
            continue
        name = path.lower()
        # Only this run's paths.
        if path.startswith(work) or "cmux-next" in name or "cmux next" in name or any(h in name for h in hashes) \
                or os.path.basename(SOCKET) in name:
            print(f"removing created {path}")
            shutil.rmtree(path, ignore_errors=True) if os.path.isdir(path) and not os.path.islink(path) else os.unlink(path)
    for path in sorted(tops):
        if os.path.lexists(path) and re.search(r"(cmux-app|terminal-hosts)-[0-9a-f]+", path):
            print(f"NOT removed (unknown owner, check by hand): {path}")
    if not opts.keep:
        shutil.rmtree(work, ignore_errors=True)


# ---- feed and install -------------------------------------------------------

USER_AGENT = {"User-Agent": "cmux-update-e2e/1 (Sparkle-compatible test)"}


def fetch(url, timeout=600):
    return urllib.request.urlopen(urllib.request.Request(url, headers=USER_AGENT), timeout=timeout)


# A feed or DMG GET that fails in transport (a connect or read timeout, a reset, a refused or dropped connection,
# a failed name lookup) or with a 5xx is tried again: run 48686913014 lost a whole 40-minute stable e2e to one
# 30 s connect timeout to the appcast. A 4xx, or any other error, is the answer and fails at once. FETCH_TRIES
# tries with FETCH_BACKOFF s, then 2 x FETCH_BACKOFF s between them, so the feed read ends within 3 x 30 s + 15 s.
# (scripts/ci/deadline_http.py bounds one call but does not retry, and this step checks out only this file.)
FETCH_TRIES = 3
FETCH_BACKOFF = 5
_TRANSIENT = (TimeoutError, socket.timeout, ConnectionError, socket.gaierror, http.client.IncompleteRead,
              http.client.RemoteDisconnected)


def transient(error):
    if isinstance(error, urllib.error.HTTPError):
        return error.code >= 500
    if isinstance(error, urllib.error.URLError):
        return isinstance(error.reason, _TRANSIENT)
    return isinstance(error, _TRANSIENT)


def with_retry(what, call):
    """call(), tried again (printed) after a transient failure, at most FETCH_TRIES times in all."""
    for attempt in range(1, FETCH_TRIES + 1):
        try:
            return call()
        except Exception as error:
            if attempt == FETCH_TRIES or not transient(error):
                raise
            pause = FETCH_BACKOFF * attempt
            print(f"fetch retry: {what}: {error!r} (try {attempt} of {FETCH_TRIES}); trying again in {pause} s",
                  flush=True)
            time.sleep(pause)


def fetch_bytes(url, timeout):
    def get():
        with fetch(url, timeout=timeout) as response:
            return response.read()
    return with_retry(url, get)


# The channels a Nightly app accepts (scripts/ci/nightly_next_launch_smoke.py NIGHTLY_CHANNELS): no channel,
# cmux-next-stable or cmux-next. A Dev-ring (cmux-next-dev) or Canary-only item is never offered to a Nightly app,
# so it is never the build an update is expected to reach, nor the one installed before it.
NIGHTLY_CHANNELS = (None, "cmux-next-stable", "cmux-next")


def feed_items():
    xml = fetch_bytes(opts.feed, timeout=30).decode()
    items = []
    for item in re.findall(r"<item>.*?</item>", xml, re.S):
        channel = re.search(r"<sparkle:channel>\s*([^<]*?)\s*</sparkle:channel>", item)
        if (channel.group(1) if channel else None) not in NIGHTLY_CHANNELS:
            continue
        build = re.search(r"<sparkle:version>(.*?)<", item)
        build = build.group(1) if build else re.search(r'sparkle:version="([^"]+)"', item).group(1)
        url = re.search(r'<enclosure[^>]*url="([^"]+\.dmg)"', item).group(1)
        deltas = {m.group(2): int(m.group(1)) for m in re.finditer(
            r'<enclosure[^>]*length="(\d+)"[^>]*sparkle:deltaFrom="([^"]+)"', item)}
        deltas.update({m.group(1): int(m.group(2)) for m in re.finditer(
            r'<enclosure[^>]*sparkle:deltaFrom="([^"]+)"[^>]*length="(\d+)"', item)})
        source = re.search(r"<cmux:sourceCommit>\s*([^<]*?)\s*</cmux:sourceCommit>", item)
        items.append({"build": build, "url": url, "deltas": deltas,
                      "source_commit": source.group(1) if source else None})
    return items


def install(item, folder):
    dmg = os.path.join(folder, "build.dmg")
    print(f"downloading {item['url']}")

    def download():
        # "wb": a retry starts the file over.
        with fetch(item["url"]) as response, open(dmg, "wb") as out:
            shutil.copyfileobj(response, out, 1 << 20)
    with_retry(item["url"], download)
    mount = os.path.join(folder, "mnt")
    os.makedirs(mount, exist_ok=True)
    attach = run("hdiutil", "attach", "-nobrowse", "-readonly", "-mountpoint", mount, dmg, timeout=300)
    if attach.returncode != 0:
        sys.exit(f"hdiutil attach failed: {attach.stderr}")
    try:
        app_name = next(n for n in os.listdir(mount) if n.endswith(".app"))
        app = os.path.join(folder, app_name)
        run("ditto", os.path.join(mount, app_name), app, timeout=300)
    finally:
        run("hdiutil", "detach", mount, timeout=120)
    os.unlink(dmg)
    return app


def check_identity(app):
    """The installed bundle is the identity this script drives; exits with the difference when it is not."""
    with open(os.path.join(app, "Contents/Info.plist"), "rb") as f:
        bundle_id = plistlib.load(f).get("CFBundleIdentifier")
    name = os.path.basename(app)
    ok = bundle_id == BUNDLE_ID and name == APP_NAME
    record("feed build is the identity this script drives", ok,
           f"{name} {bundle_id}; expected {APP_NAME} {BUNDLE_ID} (update BUNDLE_ID, APP_NAME, SOCKET and ACPMUX_HOME)")
    if not ok:
        print(json.dumps({"results": results, "ok": False}, indent=1))
        sys.exit(1)


def bundle_build(app):
    with open(os.path.join(app, "Contents/Info.plist"), "rb") as f:
        return plistlib.load(f).get("CFBundleVersion")


_feed_lists = {}


def reached_build(build, expected):
    """`build` is the build the update was expected to reach, or a newer one the feed lists now.

    A Nightly can go live between the feed read that picked `expected` and the relaunch; the app then correctly
    updates to that newer build (run 48442433580). Newer counts only when a fresh feed read lists it, so a bundle
    that is unchanged, older, or not from the feed never passes. `expected` is newer than the installed starting
    build, so a pass always means the update happened."""
    if not build or not expected:
        return False
    if build == expected:
        return True
    try:
        if int(build) <= int(expected):
            return False
    except ValueError:
        return False
    if build not in _feed_lists:
        _feed_lists[build] = any(item["build"] == build for item in feed_items())
        if _feed_lists[build]:
            print(f"build {build} is newer than the expected {expected} and the feed lists it now "
                  "(published during the run)", flush=True)
    return _feed_lists[build]


def check_relaunched_build(app, path, expected, leg, expected_commit=None):
    """Record the installed and running build, requiring an exact match when requested, then the installed
    app's source identity receipt."""
    on_disk = bundle_build(path)
    running = wait(lambda: app.status().get("build"), 60)
    exact = opts.exact_to_build
    ok = on_disk == running and (running == exact if exact else reached_build(running, expected))
    target = f"requested exact build {exact}" if exact else f"feed expects {expected}"
    record(f"{leg}: relaunched build {running} is the new build", ok,
           f"running {running}, bundle {on_disk}, {target}")
    print(f"relaunched build ({leg}): {running}", flush=True)
    receipt = installed_source_receipt(app, path, expected, expected_commit, running)
    source_receipts.append({"leg": leg, **receipt})
    record(f"{leg}: installed app source identity", receipt["status"], json.dumps(receipt, sort_keys=True))
    return ok


def installed_source_receipt(app, path, expected_build, expected_commit, running_build):
    """Read the socket owner's bundle, never the checkout or a component's source stamp.

    Nightlies can carry only a short CMUXCommit. A matching prefix is evidence, but cannot establish the
    full pinned source SHA. A newer build published mid-run retains its build-only pass, not this source pin.
    """
    receipt = {"status": "UNVERIFIED", "expected_build": expected_build, "expected_commit": expected_commit,
               "running_build": running_build, "app_commit": None, "cli": {"status": "UNVERIFIED"}}

    def finish(status, reason):
        return {**receipt, "status": status, "reason": reason}

    identity = app.rpc("system.identify")
    if not isinstance(identity, dict):
        return finish("UNVERIFIED", "system.identify returned no identity")
    keys = ("pid", "app_bundle_path", "app_cli_path", "build", "bundle_id")
    receipt["identity"] = {key: identity.get(key) for key in keys}
    bundle = identity.get("app_bundle_path")
    if not isinstance(bundle, str) or not bundle or not isinstance(identity.get("pid"), int) or identity["pid"] <= 0:
        return finish("UNVERIFIED", "running app did not identify its bundle and PID")
    if os.path.realpath(bundle) != os.path.realpath(path):
        return finish("FAIL", "socket owner is not the disposable installed bundle")
    if identity.get("build") != running_build or identity.get("bundle_id") != BUNDLE_ID:
        return finish("FAIL", "socket identity disagrees with the running build or channel")
    try:
        with open(os.path.join(bundle, "Contents/Info.plist"), "rb") as handle:
            info = plistlib.load(handle)
        if not isinstance(info, dict):
            return finish("UNVERIFIED", "bundle plist is not a dictionary")
    except (OSError, ValueError, plistlib.InvalidFileException, ExpatError) as error:
        return finish("UNVERIFIED", f"cannot read identified bundle plist: {error}")
    receipt["app_commit"] = info.get("CMUXCommit")
    receipt["bundle_build"] = info.get("CFBundleVersion")
    # CLI components may be reused from another source tree. Report their own version separately;
    # never use it as the native app's source or let it turn absent app evidence into a pass.
    cli = identity.get("app_cli_path")
    bundled_cli = os.path.join(bundle, "Contents/Resources/bin/cmux")
    if isinstance(cli, str) and os.path.realpath(cli) == os.path.realpath(bundled_cli) and \
            os.path.commonpath([os.path.realpath(cli), os.path.realpath(bundle)]) == os.path.realpath(bundle):
        try:
            version = app.cli("--version", "--json", timeout=10)
            receipt["cli"] = {"path": cli, "status": "UNVERIFIED", "returncode": version.returncode}
            if version.returncode == 0:
                report = json.loads(version.stdout)
                if isinstance(report, dict):
                    commit = report.get("build_commit")
                    valid = isinstance(commit, str) and re.fullmatch(r"[0-9a-f]{7,40}", commit)
                    pinned = isinstance(expected_commit, str) and re.fullmatch(r"[0-9a-f]{40}", expected_commit)
                    receipt["cli"].update(status="OBSERVED", build_commit=commit, app_commit=report.get("app_commit"),
                                          matches_expected_source=(commit == expected_commit) if valid and pinned and len(commit) == 40 else None,
                                          prefix_matches_expected=expected_commit.startswith(commit) if valid and pinned else None)
        except (OSError, ValueError, subprocess.TimeoutExpired) as error:
            receipt["cli"] = {"path": cli, "status": "UNVERIFIED", "reason": str(error)}
    after = app.rpc("system.identify")
    if not isinstance(after, dict) or any(after.get(key) != identity.get(key) for key in keys):
        return finish("UNVERIFIED", "running identity changed while collecting source evidence")
    if info.get("CFBundleVersion") != running_build or info.get("CFBundleIdentifier") != identity.get("bundle_id"):
        return finish("FAIL", "identified bundle on disk disagrees with the running app")
    if running_build != expected_build:
        return finish("UNVERIFIED", "running build differs from the pinned feed item; build-only result is separate")
    if not isinstance(expected_commit, str) or not re.fullmatch(r"[0-9a-f]{40}", expected_commit):
        return finish("UNVERIFIED", "pinned feed item has no full source SHA")
    commit = receipt["app_commit"]
    if not isinstance(commit, str) or not re.fullmatch(r"[0-9a-f]{7,40}", commit):
        return finish("UNVERIFIED", "identified bundle has no valid CMUXCommit")
    if info.get("CMUXCommitDirty"):
        return finish("FAIL", "identified bundle records modified source")
    receipt["prefix_matches_expected"] = expected_commit.startswith(commit)
    if not receipt["prefix_matches_expected"]:
        return finish("FAIL", "installed app source differs from the pinned feed source")
    if len(commit) != 40:
        return finish("UNVERIFIED", "abbreviated app commit matches the pin; full installed source SHA is unverified")
    return finish("PASS", "identified running bundle records the pinned source SHA")


def result_summary():
    checks_ok = not any(row[1] == "FAIL" for row in results)
    source_verified = bool(source_receipts) and all(r["status"] == "PASS" for r in source_receipts)
    return {"results": results, "source_identity": source_receipts, "checks_ok": checks_ok,
            "source_identity_verified": source_verified, "ok": checks_ok and source_verified}


# ---- app control -------------------------------------------------------------

class App:
    def __init__(self, path, config):
        self.path, self.config = path, config

    @property
    def cli_path(self):
        return os.path.join(self.path, "Contents/Resources/bin/cmux")

    def cli(self, *args, timeout=30):
        env = {"HOME": HOME, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_QUIET": "1"}
        return run(self.cli_path, "--app-socket", SOCKET, *args, timeout=timeout, env=env)

    def cli_json(self, *args):
        r = self.cli("--json", *args)
        try:
            return json.loads(r.stdout)
        except ValueError:
            return {"error": (r.stdout + r.stderr).strip()}

    def rpc(self, method, params=None, timeout=10):
        """One request line on the app control socket (`{"id","method","params"}`)."""
        try:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
                sock.settimeout(timeout)
                sock.connect(SOCKET)
                sock.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
                data = b""
                while not data.endswith(b"\n"):
                    chunk = sock.recv(1 << 16)
                    if not chunk:
                        break
                    data += chunk
            reply = json.loads(data.decode() or "{}")
        except (OSError, ValueError) as error:
            return {"error": str(error)}
        if reply.get("ok") is False:
            return {"error": reply.get("error")}
        return reply.get("result", reply)

    def launch(self, log):
        # LaunchServices starts the app in the user's Aqua session even from
        # SSH; a plain child of an SSH shell has no window server.
        env = {"CMUX_NEXT_NO_ACTIVATE": "1", "CMUX_NEXT_SOCKET_MODE": "automation", "CMUX_NEXT_CONFIG_FILE": self.config}
        args = ["open", "-n", "-g", "--stdout", log.name, "--stderr", log.name]
        for key, value in env.items():
            args += ["--env", f"{key}={value}"]
        opened = run(*args, self.path)
        if opened.returncode != 0:
            print(f"open failed: {opened.stderr}")
            return None
        return self.wait_ready()

    def pids(self):
        needle = os.path.join(self.path, "Contents/MacOS/")
        if sys.platform == "linux" and run is _DEFAULT_RUN and subprocess.run is _DEFAULT_SUBPROCESS_RUN:
            return _linux_pgrep_f(needle)
        return [int(p) for p in run("pgrep", "-f", needle).stdout.split()]

    def wait_ready(self):
        return wait(lambda: os.path.exists(SOCKET) and self.rpc("updates.status").get("build"), 90)

    def status(self):
        return self.rpc("updates.status")

    def quit(self, end_everything=False):
        pids = self.pids()
        # A remembered End Everything keeps the workspaces on a scripted quit;
        # the flag asks for End Everything outright.
        self.rpc("action.run", {"id": "quit", "args": {"endEverything": True}} if end_everything else {"id": "quit"})
        # Only the app's own quit ends it; a quit that hangs is reported, not signalled.
        if not wait(lambda: not any(run("kill", "-0", str(p)).returncode == 0 for p in pids), 90):
            print(f"quit did not end {pids} within 90 s; not signalling them")


def acpmux_socket():
    """acpmux's socket for ACPMUX_HOME (config.rs socket_path): a long home
    falls back to /tmp/acpmux-<uid>/<fnv1a(home)>.sock."""
    preferred = os.path.join(ACPMUX_HOME, "acpmux.sock")
    if len(preferred) < 96:
        return preferred
    h = 0xcbf29ce484222325
    for b in ACPMUX_HOME.encode():
        h = ((h ^ b) * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF
    return f"/tmp/acpmux-{os.getuid()}/{h:016x}.sock"


class Acpmux:
    """JSON-RPC over the nightly's acpmux unix socket, one request per connection."""

    def call(self, method, params=None, timeout=10):
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(timeout)
        try:
            sock.connect(acpmux_socket())
            init = {"jsonrpc": "2.0", "id": 1, "method": "initialize",
                    "params": {"protocolVersion": 1, "clientInfo": {"name": "update-e2e", "version": "1"}}}
            req = {"jsonrpc": "2.0", "id": 2, "method": method, "params": params or {}}
            sock.sendall((json.dumps(init) + "\n" + json.dumps(req) + "\n").encode())
            buf = b""
            while True:
                chunk = sock.recv(65536)
                if not chunk:
                    return None
                buf += chunk
                while b"\n" in buf:
                    line, buf = buf.split(b"\n", 1)
                    msg = json.loads(line or b"{}")
                    if msg.get("id") == 2:
                        if "error" in msg:
                            raise RuntimeError(f"{method}: {msg['error'].get('message')}")
                        return msg.get("result")
        except (OSError, ValueError) as error:
            print(f"acpmux {method}: {error}")
            return None
        finally:
            sock.close()

    def answers(self):
        try:
            return self.call("_acpmux/status", timeout=2) is not None
        except RuntimeError:
            return True

    def prompt(self, session, text):
        """Starts a turn and returns once acpmux accepted it; the connection
        stays open in a thread until the turn ends or the daemon goes away."""
        import threading

        def hold():
            try:
                self.call("session/prompt", {"sessionId": session, "prompt": [{"type": "text", "text": text}]}, timeout=900)
            except RuntimeError as error:
                print(f"prompt: {error}")
        threading.Thread(target=hold, daemon=True).start()

    def text(self, session):
        """The agent's streamed text so far, from the session's event log."""
        try:
            page = self.call("_acpmux/events", {"sessionId": session}) or {}
        except RuntimeError:
            return ""
        out = []
        for event in page.get("events", []):
            update = (event.get("msg") or {}).get("params", {}).get("update") or (event.get("msg") or {}).get("update") or {}
            if update.get("sessionUpdate") == "agent_message_chunk":
                out.append((update.get("content") or {}).get("text", ""))
        return "".join(out)

    def status(self, session):
        try:
            sessions = (self.call("_acpmux/sessions") or {}).get("sessions", [])
        except RuntimeError:
            return None
        return next((s.get("status") for s in sessions if s.get("sessionId") == session), None)


def add_fake_harness(work):
    """Adds the test agent to the nightly acpmux's config.json; returns what
    restore_config needs: the file's previous bytes (None when it had none)
    and the acpmux home's entries before the run (None when it had no home)."""
    agent = os.path.join(work, "fake_agent.py")
    shutil.copy(FAKE_AGENT, agent)
    # The fake agent reads files that sit beside it (guidance_sources.json);
    # copy every one so the copy runs like the original.
    for name in os.listdir(os.path.dirname(FAKE_AGENT)):
        if name.endswith(".json"):
            shutil.copy(os.path.join(os.path.dirname(FAKE_AGENT), name), work)
    entries = set(os.listdir(ACPMUX_HOME)) if os.path.isdir(ACPMUX_HOME) else None
    previous = open(ACPMUX_CONFIG, "rb").read() if os.path.exists(ACPMUX_CONFIG) else None
    config = json.loads(previous or b"{}")
    config.setdefault("harnesses", {})[FAKE_HARNESS] = {"argv": [sys.executable, agent]}
    os.makedirs(ACPMUX_HOME, exist_ok=True)
    with open(ACPMUX_CONFIG, "w") as f:
        json.dump(config, f, indent=1)
    return previous, entries


def restore_config(saved):
    """Puts config.json back and removes what the run's acpmux daemon added
    to its home (daemon.log, run/, sessions/, trust.json)."""
    previous, entries = saved
    if entries is None:
        shutil.rmtree(ACPMUX_HOME, ignore_errors=True)
        return
    for name in set(os.listdir(ACPMUX_HOME)) - entries - {"config.json"}:
        path = os.path.join(ACPMUX_HOME, name)
        print(f"removing created {path}")
        shutil.rmtree(path, ignore_errors=True) if os.path.isdir(path) and not os.path.islink(path) else os.unlink(path)
    if previous is None:
        if os.path.exists(ACPMUX_CONFIG):
            os.remove(ACPMUX_CONFIG)
    else:
        with open(ACPMUX_CONFIG, "wb") as f:
            f.write(previous)


def start_agent_turn(work):
    """A session of the test agent in `work`, its turn parked on a FIFO.
    Returns (session id, FIFO path, agent pid) or Nones."""
    acp = Acpmux()
    if not wait(acp.answers, 30):
        return None, None, None
    acp.call("_acpmux/reload_config")
    acp.call("acp.trust.set", {"cwd": work, "level": "trusted"})
    created = acp.call("session/new", {"cwd": work, "mcpServers": [], "_meta": {"acpmux": {"harness": FAKE_HARNESS}}}) or {}
    session = created.get("sessionId")
    if not session:
        return None, None, None
    fifo = os.path.join(work, "agent-gate")
    os.mkfifo(fifo)
    acp.prompt(session, f"gate: {fifo}")
    # The agent's first start on a fresh CI Mac can pass 30 s (before-gate streamed
    # only after that, so the pid was never looked up); wait longer, and look the
    # pid up either way so a miss logs what was running.
    if not wait(lambda: "before-gate" in acp.text(session), 120):
        print(f"before-gate not streamed in 120 s; session text: {acp.text(session)!r}")
    pid = wait(lambda: agent_pids(work)[:1], 10)
    if not pid:
        print(f"agent pid not found under {work}; fake_agent processes: {agent_candidates()}")
    return session, fifo, (pid or [None])[0]


def agent_pids(work):
    """The test agent's pids. Matched on the scratch folder's own name, not
    its full path: the daemon may start the agent under the resolved path
    (/private/var/folders/... for /var/folders/...), which a full-path
    pgrep missed (agent pid None on the CI Mac)."""
    tail = os.path.join(os.path.basename(os.path.normpath(work)), "fake_agent.py")
    pids = []
    # ps -axww: full command lines, never truncated (pgrep -fl matched nothing on the CI Mac).
    for line in run("ps", "-axww", "-o", "pid=,command=").stdout.splitlines():
        pid, _, command = line.strip().partition(" ")
        if tail in command and pid.isdigit():
            pids.append(pid)
    return pids


def agent_candidates():
    """Every process naming fake_agent.py, for the log when the match misses."""
    return [line.strip() for line in run("ps", "-axww", "-o", "pid=,user=,command=").stdout.splitlines()
            if "fake_agent" in line]


def release_gate(fifo):
    # The agent opens the FIFO for reading; a non-blocking open fails until it does.
    def write():
        try:
            fd = os.open(fifo, os.O_WRONLY | os.O_NONBLOCK)
        except OSError:
            return False
        os.write(fd, b"go\n")
        os.close(fd)
        return True
    return wait(write, 20)


def stage_update(app, label, expected_build=None):
    # Keep distinct recent responses, including RPC errors and lost sockets. The
    # last read alone can be empty after a failure or an automatic relaunch.
    states = deque(maxlen=12)
    def observe():
        state = app.status()
        if not states or state != states[-1]:
            states.append(state)
        return state

    observe()
    check_result = app.rpc("action.run", {"id": "palette.checkForUpdates"})
    def ready():
        state = observe()
        if state.get("phase") == "installing":
            return state
        if expected_build and reached_build(bundle_build(app.path), expected_build):
            return {"phase": "replaced", "build": bundle_build(app.path)}
        return None
    s = wait(ready, 900, 2)
    log = "\n".join(observe().get("log", []))
    print("[DIAGNOSTIC] " + json.dumps({"label": label, "check_result": check_result,
                                      "states": list(states)}), flush=True)
    record(f"{label}: update downloaded, verified and staged", bool(s), f"detected {s.get('detected_version') if s else None}")
    # `badge` describes staged availability. `card` is the separate notice
    # card, not the staged update card; this does not prove rendered placement.
    if label == "idle path" and s is not None and s.get("phase") == "replaced":
        record(f"{label}: update installed before a staged card was observed", True,
               f"bundle build {s.get('build')}")
    elif s is not None and "badge" in s:
        ok = bool(s.get("badge")) and s.get("card") is None
        record(f"{label}: status reports a staged badge and no notice card", ok,
               json.dumps({"badge": s.get("badge"), "card": s.get("card")}))
    elif s is not None:
        record(f"{label}: status reports a staged badge and no notice card", "PENDING", "this build predates the pill")
    return s, log



def print_install_logs(since, app_log):
    """A failed install on quit names its cause: the app's last updater lines, then the
    updater's and Sparkle's unified log from the quit on (c-3683c5e238)."""
    print("=== app updater log before the quit (updates.status)")
    print(app_log or "(empty)")
    for title, predicate in (
        ("updater", 'subsystem == "com.cmuxterm.app.next" AND category == "updater"'),
        ("sparkle", 'subsystem BEGINSWITH "org.sparkle-project" OR process CONTAINS "Autoupdate" OR process CONTAINS "Updater"'),
    ):
        out = run("log", "show", "--start", since, "--style", "compact", "--info", "--debug", "--predicate", predicate).stdout
        print(f"=== {title} unified log since {since} ({len(out.splitlines())} lines, last 150)")
        print("\n".join(out.splitlines()[-150:]))

DRAFT = "DRAFT survives update"


def prompts_sent(acp, session):
    """How many times each prompt text went to the agent (outbound session/prompt)."""
    import collections
    try:
        page = acp.call("_acpmux/events", {"sessionId": session}) or {}
    except RuntimeError:
        return {}
    sent = collections.Counter()
    for event in page.get("events", []):
        if event.get("kind") == "session/prompt" and event.get("dir") == "out":
            prompt = ((event.get("msg") or {}).get("params") or {}).get("prompt") or [{}]
            sent[(prompt[0].get("text") or "")[:40]] += 1
    return dict(sent)


def queued_count(acp, session):
    try:
        page = acp.call("_acpmux/events", {"sessionId": session, "kinds": ["queued"]}) or {}
    except RuntimeError:
        return 0
    return len(page.get("events", []))


def draft(acp, session):
    try:
        return (acp.call("_acpmux/draft_get", {"sessionId": session}) or {}).get("draft")
    except RuntimeError as error:
        return f"error: {error}"


class StableDone(Exception):
    """The stable run is finished (its one leg is the click path); skip the nightly-only legs."""


def stable_click_leg(app, path, to_item):
    """What a person on the stable release gets: the stable app does not download by itself (automatic downloads are
    off there, a default this run leaves alone), so it finds the newest build on the Stable feed, shows it, and one
    click (palette.applyUpdateIfAvailable, the Install button) downloads, installs and relaunches into it."""
    check = app.rpc("action.run", {"id": "palette.checkForUpdates"})
    def found():
        version = str(app.status().get("detected_version") or "")
        build = re.search(r"(\d+)\D*$", version)
        return version if build and reached_build(build.group(1), to_item["build"]) else None
    detected = wait(found, 120, 2)
    record("stable: the older build found the newest build on the Stable feed", bool(detected),
           f"detected {detected}; check {json.dumps((check or {}).get('result'))}")
    app.rpc("action.run", {"id": "palette.applyUpdateIfAvailable"})
    # Sparkle downloads, installs and relaunches by itself (no launch environment).
    relaunched = wait(lambda: bundle_build(path) == app.status().get("build")
                      and reached_build(bundle_build(path), to_item["build"]), 900, 2)
    record("stable: one click installed and Sparkle relaunched", bool(relaunched), f"bundle {bundle_build(path)}")
    check_relaunched_build(app, path, to_item["build"], "stable click path", to_item.get("source_commit"))
    raise StableDone()


def click_start_item(items, from_item, to_item):
    target = int(to_item["build"])
    other = next(
        (item for item in items if item["build"] != from_item["build"] and int(item["build"]) < target),
        None,
    )
    if other is not None:
        return other
    if int(from_item["build"]) < target:
        return from_item
    raise ValueError(f"no older build available for the one-click update to {target}")


def main():
    preflight()
    items = feed_items()
    if opts.exact_to_build:
        offered = items[0]["build"] if items else "no eligible build"
        if offered != opts.exact_to_build:
            raise SystemExit(f"[FAIL] requested exact build {opts.exact_to_build}, but the feed offers {offered}")
        if not opts.from_build and len(items) == 1:
            raise SystemExit(f"[FAIL] the feed only offers {offered}; pass --from with an older published build")
    before = snapshot()
    work = tempfile.mkdtemp(prefix="cmux-update-e2e-")
    config = os.path.join(work, "cmux.json")
    with open(config, "w") as f:
        json.dump({"app": {"quitBehavior": "keep"}, "updates": {"installOnQuit": True}}, f)
    log = open(os.path.join(work, "app.log"), "a")
    acpmux_config = add_fake_harness(work)
    try:
        by_build = {i["build"]: i for i in items}
        to_item = by_build[opts.to_build] if opts.to_build else items[0]
        from_item = by_build.get(opts.from_build) if opts.from_build else items[1]
        if from_item is None:
            # A build that fell off the feed: its DMG stays next to the feed (a regression can live in its updater).
            base = items[0]["url"].rsplit("-", 1)[0]
            from_item = {"build": opts.from_build, "url": f"{base}-{opts.from_build}.dmg", "deltas": {}}
        print(f"feed {opts.feed}: {len(items)} items; {from_item['build']} -> {to_item['build']}")
        apps = os.path.join(work, "apps")
        os.makedirs(apps)
        path = install(from_item, apps)
        check_identity(path)
        record("installed the older build", bundle_build(path) == from_item["build"], bundle_build(path))

        app = App(path, config)
        record("older build launched, control socket answers", bool(app.launch(log)))
        if opts.channel == "stable":
            stable_click_leg(app, path, to_item)
        note_sessions(work)
        app.cli("workspace", "create", "--name", "update-e2e")
        terminal = wait(lambda: next(iter(app.cli_json("terminal", "list") or []), None), 30)
        term = terminal.get("id") if isinstance(terminal, dict) else None
        token = f"before-update-{int(time.time())}"
        app.cli("terminal", term or "-", "write", "--text", f"echo {token}; echo $$ > {work}/shell.pid\n")
        screen = lambda: app.cli("terminal", term or "-", "screen", "read").stdout
        record("terminal ran before the update", bool(term and wait(lambda: token in screen(), 20)), f"terminal {term}")
        shell_pid = wait(lambda: open(f"{work}/shell.pid").read().strip() if os.path.exists(f"{work}/shell.pid") else None, 10)
        agent_session, gate, agent_pid = (None, None, None) if opts.idle else start_agent_turn(work)
        if opts.idle:
            record("idle path has no active agent turn", True, "the gate is intentionally idle")
        else:
            record("agent turn running before the update", bool(agent_session and agent_pid),
                   f"session {agent_session}, agent pid {agent_pid}")
        if agent_session:
            acp = Acpmux()
            acp.prompt(agent_session, "queued one")
            wait(lambda: queued_count(acp, agent_session) >= 1, 15)
            acp.prompt(agent_session, "queued two")
            try:
                acp.call("_acpmux/draft_set", {"sessionId": agent_session, "text": DRAFT})
            except RuntimeError as error:
                print(f"draft_set: {error}")
            record("two prompts queued behind the running turn", bool(wait(lambda: queued_count(acp, agent_session) >= 2, 15)),
                   f"queued events {queued_count(acp, agent_session)}")
            record("draft set before the update", draft(acp, agent_session) == DRAFT, repr(draft(acp, agent_session)))

        s, sparkle_log = stage_update(app, "idle path" if opts.idle else "quit path",
                                      expected_build=to_item["build"] if opts.idle else None)
        if to_item["deltas"].get(from_item["build"]):
            # Sparkle keeps the download in its cache until it installs.
            cache = f"{HOME}/Library/Caches/{BUNDLE_ID}"
            files = _scandir_filenames(cache)
            deltas = [f for f in files if f.endswith(".delta")]
            record("delta update used", bool(deltas), ", ".join(deltas) or f"no .delta in the Sparkle cache ({len(files)} files)")
        if opts.idle:
            replaced = wait(lambda: reached_build(bundle_build(path), to_item["build"]), 300, 2)
            record("idle install replaced the bundle without a click", bool(replaced),
                   f"bundle build {bundle_build(path)}")
            record("idle install relaunched", bool(wait(lambda: reached_build(app.status().get("build"), to_item["build"]), 90)),
                   app.status().get("build"))
        else:
            # The quit leg needs updates.installOnQuit on (off by default, the nightly restart
            # policy). The harness's settings file asks for it; print what the app read from it,
            # then write the file again and read the value back.
            for key in ("updates.installOnQuit", "app.quitBehavior"):
                print(f"settings.get {key} at launch: {json.dumps(app.rpc('settings.get', {'path': key}))} (harness file {app.config})")
            # settings.set refuses these keys (setting_user_only: only a person may change them), so
            # the file is the harness's one route. Show what the file holds now and what the app
            # loaded from it, then write it again: the app's file watcher reloads it.
            with open(app.config) as f:
                print(f"harness file now: {f.read()}")
            root = (app.rpc("settings.get", {}) or {}).get("value")
            print(f"settings root keys: {sorted(root) if isinstance(root, dict) else root!r}; "
                  f"updates={json.dumps((root or {}).get('updates') if isinstance(root, dict) else None)}")
            with open(app.config, "w") as f:
                json.dump({"app": {"quitBehavior": "keep"}, "updates": {"installOnQuit": True}}, f)
            on = wait(lambda: (app.rpc("settings.get", {"path": "updates.installOnQuit"}) or {}).get("value") is True, 20)
            record("install on quit turned on before the quit", bool(on),
                   json.dumps(app.rpc("settings.get", {"path": "updates.installOnQuit"})))
            time.sleep(1)  # the updater follows the settings stream; let it apply the change
            for pid in app.pids():
                if sys.platform == "linux" and run is _DEFAULT_RUN and subprocess.run is _DEFAULT_SUBPROCESS_RUN:
                    env = _linux_proc_env_list(int(pid))
                else:
                    env = run("ps", "eww", "-o", "command=", "-p", str(pid)).stdout.split()
                print(f"app pid {pid} cmux env: {[e for e in env if e.startswith(('CMUX', 'MUX_'))]}")
            quit_started = time.strftime("%Y-%m-%d %H:%M:%S")
            still = app.pids()
            pre_quit_log = "\n".join(app.status().get("log", [])) or sparkle_log
            app.quit()
            left = [p for p in still if run("kill", "-0", str(p)).returncode == 0]
            print(f"quit: pids before {still}, still running after the quit wait {left}")
            installed = bool(wait(lambda: reached_build(bundle_build(path), to_item["build"]), 300, 2))
            record("install on quit replaced the bundle", installed, f"bundle build {bundle_build(path)}")
            if not installed:
                print_install_logs(quit_started, pre_quit_log)
            record("relaunched", bool(app.launch(log)))
        record("running the newest build", reached_build(app.status().get("build"), to_item["build"]),
               app.status().get("build"))
        check_relaunched_build(app, path, to_item["build"], "idle path" if opts.idle else "quit path",
                               to_item.get("source_commit"))
        record("terminal output kept across the update", bool(wait(lambda: token in screen(), 20)))
        alive = shell_pid and run("kill", "-0", shell_pid).returncode == 0
        record("terminal shell process survived (daemon kept it)", bool(alive), f"pid {shell_pid}")
        token2 = f"after-update-{int(time.time())}"
        app.cli("terminal", term or "-", "write", "--text", f"echo {token2}\n")
        record("terminal still answers after the update", bool(wait(lambda: token2 in screen(), 20)))
        if agent_session:
            acp = Acpmux()
            wait(acp.answers, 60)
            alive = agent_pid and run("kill", "-0", agent_pid).returncode == 0
            record("agent process survived the update (its agent host kept it)", bool(alive), f"pid {agent_pid}")
            record("agent turn still running after the relaunch", acp.status(agent_session) == "running",
                   f"status {acp.status(agent_session)}")
            released = gate and release_gate(gate)
            finished = released and wait(lambda: "after-gate" in acp.text(agent_session) and acp.status(agent_session) != "running", 60)
            record("agent turn finished in the same session after the update", bool(finished),
                   f"streamed {acp.text(agent_session)!r}, status {acp.status(agent_session)}")
            drained = wait(lambda: "echo: queued two" in acp.text(agent_session) and acp.status(agent_session) != "running", 60)
            streamed = acp.text(agent_session)
            first, second = streamed.find("echo: queued one"), streamed.find("echo: queued two")
            record("queued prompts ran after the update, in order", bool(drained) and 0 <= first < second, f"streamed {streamed!r}")
            sent = prompts_sent(acp, agent_session)
            expected = {f"gate: {gate}"[:40], "queued one", "queued two"}
            record("each prompt reached the agent exactly once", expected <= set(sent) and all(sent[k] == 1 for k in expected), str(sent))
            record("draft kept across the update", draft(acp, agent_session) == DRAFT, repr(draft(acp, agent_session)))

        old = click_start_item(items, from_item, to_item) if opts.click else None
        if old is not None:
            app.quit()
            shutil.rmtree(path)
            path = install(old, apps)
            app = App(path, config)
            record("click path: older build launched", bool(app.launch(log)))
            stage_update(app, "click path")
            app.rpc("action.run", {"id": "palette.applyUpdateIfAvailable"})
            # Sparkle relaunches the app by itself (no launch environment).
            relaunched = wait(lambda: bundle_build(path) == app.status().get("build")
                              and reached_build(bundle_build(path), to_item["build"]), 300, 2)
            record("click path: one click installed and Sparkle relaunched", bool(relaunched), f"bundle {bundle_build(path)}")
            check_relaunched_build(app, path, to_item["build"], "click path", to_item.get("source_commit"))

        record("rollback refused when the store schema is newer", "PENDING", "cmux update rollback is not built yet")
    except StableDone:
        pass
    finally:
        try:
            Acpmux().call("acp.trust.set", {"cwd": work, "level": "unknown"}, timeout=3)
        except RuntimeError as error:
            print(f"trust reset: {error}")
        try:
            with open(config, "w") as f:
                json.dump({"app": {"quitBehavior": "end-everything"}}, f)
            # The app reloads cmux.json from its file watcher: wait until it reports the new quit behavior.
            # Best effort (the quit below asks for End Everything outright too).
            if not wait(lambda: (app.rpc("settings.get", {"path": "app.quitBehavior"}) or {}).get("value") not in (None, "keep"), 10, 0.1):
                print("final quit: the app never reported the new app.quitBehavior in 10 s; quitting anyway")
            app.quit(end_everything=True)
        except Exception as error:  # noqa: BLE001 - cleanup continues
            print(f"final quit: {error}")
        log.close()
        restore_config(acpmux_config)
        cleanup(before, work)
    summary = result_summary()
    print(json.dumps(summary, indent=1))
    sys.exit(1 if not summary["checks_ok"] else (0 if summary["ok"] else 2))


if __name__ == "__main__":
    main()
