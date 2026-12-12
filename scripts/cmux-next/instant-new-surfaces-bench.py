#!/usr/bin/env python3
"""Cmd-N, Cmd-T, Ctrl-`, Cmd-D and Cmd-Shift-D: key to visible, idle and under load (instant-new-surfaces).

Launches the tagged app itself (no activation, scratch config), makes a terminal workspace, then
runs `debug.new_tab {action: bench_create, command}` for each command `--runs` times: the key goes
through the real key path (`debug.key`) and the app reports, per run, the key's main-thread ms,
the display frame at which the result shows (`visible_ms`, `frames_to_visible`), when the
daemon's object replaced the provisional one (`confirmed_ms`) and its BenchSpans marks.

Two phases: `idle`, then `load` (every core busy with `yes`, plus `--storm` workers looping the
tag's CLI against its daemon). With `--budget-frames N` (which times the warm arm alone unless `--arms` says otherwise) the run fails when any command's p95
display frame of visibility (1 = the first frame drawn after the key) is above N or a key's main-thread time is above `--budget-key-ms`.

`--commands` picks the commands (default all; `link_right`, a web link opened to the right as a new split,
`link_home`, the same link from Home's dock alone (a new column beside it), `split_browser`, Split Browser Right,
`newtab_url`, Return on an address typed into a New Tab page opened (Cmd-T) beside a terminal in its pane, which navigates the
page's tab in place (`page_ms`: the address painted), `newtab_url_beside`, the same with Option-Return (a new tab where links go,
the pane on the right), `dock_respawn`, the lone tab docked left with a fresh terminal left in its pane, `header_terminal`, an agent chat's
header Terminal button with nothing on the chat's right (the app opens the chat in the pane first), `browser_workspace`, New Browser
Workspace (`chrome_ms`: its browser in the pane; a terminal shown first makes it later than `visible_ms`), `github_right`, a github.com
pull request link opened to the right in the native GitHub page (`--link-url`, default a cmux pull request; its
pull request is seeded into the app's cache, as a chat's link card has read it, and `page_ms` is the page drawing it),
and the diff viewer's `diff_small` (one file, 20 changed lines), `diff_5k` (5,000 changed lines in 10 files) and
`diff_200` (200 files), each a scratch repository's uncommitted changes opened in a diff tab of the focused pane
(`page_ms`: the frame after the page drew its first hunk, `cmux.diff.shown`; `diff` has the page's timeline), run
only when named; the cold arm times a diff opened as the launch's first action, right after a restart); `--workspaces 10,100` runs every phase again at
each workspace count (the app holds that many terminal workspaces; the bench's is the shown one).

Three arms of each command (`--arms`, default all; bench_arms.py), each reported with p50/p95/p99/max of
visible_ms, confirmed_ms and key_ms:

  warm   the `idle` phase at every workspace count (`idle`, or `idle@<n>ws` with --workspaces; SUMMARY keeps each count
         apart): each press after a shown terminal, its shell prompt
         (1 s), 0.4 s after the press before the undo, and 0.3 s after it, so the Ctrl-` stand-in and the New Tab
         page spare are ready
  quick  two quick presses (`--quick-runs`, default 6, per command; new_browser too: a press that misses the
         spare page, `spare_page_taken` per timed press of new_browser and split_browser): the command's key through `debug.key` (not
         timed), then at once the timed press, with no wait for a stand-in or spare to refill
  cold   cold, no wait (`--cold-launches`, default 2, launches per command): the app quits and launches again, and
         the timed press is the launch's first, as soon as a terminal is focused (no shell prompt wait, no warm-up)

The bench's HEADLINE per command is the WORST arm (a missed run first, else the highest p95, then the highest max),
printed as `HEADLINE instant-new-surfaces/<command> visible_ms = <arm> arm ...`; the warm arm alone never stands for
the bench.

The engine (bench_page_engine.py): each `new_tab` and `new_workspace` row has `page_engine`, the engine of the
page that the key opened, read from the app after the timed press (`cef`, `webkit:<reason>`, `native` with
`--native-new-tab`, `unknown: <why>` when the focused pane shows no page). A row of a command with a page time
(`link_right`, `split_browser`, `browser_workspace`, the diff commands, `github_right` and the others) names the
engine of the focused pane's browser tab itself, and that word is its `page_engine`: `cef`, `webkit`, or `none`
when that pane shows no browser tab (a diff's page and the GitHub page always: they are a viewer's page view, in
Chromium or in WebKit, and the row does not say which; also a browser in a pane with no focus).
`--page-engine cef|webkit` takes a row of another engine as an error of the row: its times and its frames move to
`other_engine` and the row counts as a missed run; a Cmd-T row whose engine was not read and a page row that says
`none` are refused too. The default `any` judges no row: a measure of a diff's page or the GitHub page asks for it
(with cmux-ci: `--arg=--page-engine=any`). Each launch prints the app's own word on Chromium (`CHROMIUM ...`), and the
run's end prints the rows of each engine (`PAGE-ENGINE ...`); the JSON has both (`chromium`, `page_engines`).
The read comes after the row's times. As each `debug.agent_pane` action, it stops WebKit from pausing that page's
web view while another window covers it; a debug build's bench launch has done that for each page already.

Usage: instant-new-surfaces-bench.py --tag TAG --app PATH [--runs 12] [--commands new_terminal]
       [--workspaces 10,100] [--arms warm,quick,cold] [--quick-runs 6] [--cold-launches 2] [--out DIR] [--json FILE]
Fleet: cmux-ci run --class exclusive --measurement --label measure --script scripts/measure/instant-new-surfaces.sh
       --ref SHA --artifact artifacts/instant-new-surfaces.json [--arg=--runs=12]
"""
import argparse, glob, json, os, re, signal, subprocess, sys, tempfile, time

# `--bench=new-pane-start-state` (scripts/measure/instant-new-surfaces.sh passes it through): the fleet entry
# runs scripts/cmux-next/new-pane-start-state-bench.py on the same tagged app instead, with the same arguments.
if "--bench=new-pane-start-state" in sys.argv:
    other = os.path.join(os.path.dirname(os.path.abspath(__file__)), "new-pane-start-state-bench.py")
    os.execv(sys.executable, [sys.executable, other, *[a for a in sys.argv[1:] if a != "--bench=new-pane-start-state"]])
# `--bench=cmd-n-paint`: scripts/cmux-next/cmd-n-paint-e2e.py on the same tagged app (a display worker: `cmux-ci run
# --display`), Cmd-N and Cmd-T judged from the window server's own frames, each opening's blank and intermediate frames
# in its warm, quick and cold arms.
if "--bench=cmd-n-paint" in sys.argv:
    other = os.path.join(os.path.dirname(os.path.abspath(__file__)), "cmd-n-paint-e2e.py")
    os.execv(sys.executable, [sys.executable, other, *[a for a in sys.argv[1:] if a != "--bench=cmd-n-paint"]])
# `--bench=cmdn-typing`: scripts/cmux-next/cmdn-typing-bench.py on the same tagged app (a display worker), the keys typed
# right after Cmd-N and how many the new New Tab field lost, from a terminal and from a page, now, late and cold.
if "--bench=cmdn-typing" in sys.argv:
    other = os.path.join(os.path.dirname(os.path.abspath(__file__)), "cmdn-typing-bench.py")
    os.execv(sys.executable, [sys.executable, other, *[a for a in sys.argv[1:] if a != "--bench=cmdn-typing"]])

# `--bench=new-tab-startup`: scripts/cmux-next/new-tab-startup-bench.py on the same tagged app, Cmd-T to the new tab
# visible and to a key typed into its omnibar echoing, each of --runs rounds a sample (goal startup-every-path).
if "--bench=new-tab-startup" in sys.argv:
    other = os.path.join(os.path.dirname(os.path.abspath(__file__)), "new-tab-startup-bench.py")
    os.execv(sys.executable, [sys.executable, other, *[a for a in sys.argv[1:] if a != "--bench=new-tab-startup"]])

# `--bench=settings-open`: scripts/cmux-next/bench-settings-open.py on the same tagged app: Cmd-, to the painted Settings
# page, the first open of each launch cold and the others warm. It takes the app (`--app`) and `--runs`, `--opens` and
# `--settle`; the instant-create arguments (`--tag`, `--page-engine`) are not its own.
if "--bench=settings-open" in sys.argv:
    other = os.path.join(os.path.dirname(os.path.abspath(__file__)), "bench-settings-open.py")
    kept, args = [], sys.argv[1:]
    compare, out = None, tempfile.mkdtemp(prefix="settings-open-")
    for index, arg in enumerate(args):
        name, _, value = arg.partition("=")
        if name in ("--app", "--runs", "--opens", "--settle", "--json"):
            kept += [arg] if "=" in arg else [arg, args[index + 1]]
        elif name == "--compare-at":
            # A second arm in the same step: built here at that commit (scripts/measure/app-at-commit.sh, bench
            # configuration) and launched interleaved with --app, so both arms share the host and its state.
            compare = value
        elif name == "--out":
            out = value if "=" in arg else args[index + 1]
    if compare:
        if not re.fullmatch(r"[0-9a-f]{40}", compare):
            raise SystemExit(f"--compare-at={compare}: want a 40-hex commit")
        root = subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True, check=True).stdout.strip()
        built = subprocess.run(["bash", "-c", '. scripts/measure/app-at-commit.sh && measure_app_at_commit "$@"', "build",
                                compare, "instantnewb", os.path.join(out, "compare-at"), "--config", "bench"],
                               cwd=root, stdout=subprocess.PIPE, text=True)
        app = built.stdout.strip().splitlines()[-1] if built.stdout.strip() else ""
        if built.returncode or not os.path.isdir(app):
            raise SystemExit(f"--compare-at={compare}: the build printed no app (exit {built.returncode})")
        print(f"settings-open: compare arm {compare}: {app}", flush=True)
        kept += ["--app", app]
    os.execv(sys.executable, [sys.executable, other, *kept])

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from bench_debug_rpc import debug_rpc  # noqa: E402
from bench_launch import BenchApp, bundle_id, close_all_workspaces, wait_for_count  # noqa: E402
from state_wait import wait_stable  # noqa: E402
import bench_arms  # noqa: E402
import bench_page_engine  # noqa: E402

parser = argparse.ArgumentParser()
parser.add_argument("--tag", required=True)
parser.add_argument("--app", required=True)
parser.add_argument("--runs", type=int, default=12)
parser.add_argument("--storm", type=int, default=8)
parser.add_argument("--phases", default="idle,load")
parser.add_argument("--commands", default="split_right,split_down,new_tab,new_terminal,new_workspace")
parser.add_argument("--workspaces", default="", help="comma-separated workspace counts to run every phase at (empty: as launched)")
parser.add_argument("--empty-workspaces", action="store_true",
                    help="seed additional workspaces without terminals (safe for 1000-workspace scaling runs)")
parser.add_argument("--exact-workspaces", action="store_true",
                    help="close restored workspaces before each count so the topology is exactly the requested size")
parser.add_argument("--budget-frames", type=float, default=0, help="fail when a command's p95 display frame of visibility is above this (1: the first frame; 0: report only)")
parser.add_argument("--budget-key-ms", type=float, default=16.7)
parser.add_argument("--hang-stacks", action="store_true",
                    help="as the every-action sweep: hang watchdog at 8 ms, the agent pane mock (Cmd-N opens its New Tab page), "
                         "and each run's longest main-thread stall with its whole stack (64 frames) in the row and the log")
parser.add_argument("--slow-wait", type=float, default=40, help="slow phase: seconds between marking WebKit slow and the first run")
parser.add_argument("--native-new-tab", action="store_true", help="run with tabs.nativeNewTabPage on (Cmd-T opens the native New Tab page)")
parser.add_argument("--page-engine", default="any", choices=bench_page_engine.WANTED,
                    help="the engine that a New Tab page and a browser page must show in (bench_page_engine.py): a row of "
                         "another engine, and a page row that names no engine (a diff's page, the GitHub page), is an "
                         "error of the row, not a number; any (the default) judges no row")
parser.add_argument("--arms", default=None,
                    help="the arms to time (bench_arms.py; default warm,quick,cold, or warm alone with --budget-frames: a "
                         "budget run judges the warm rows only, so its time and its pass or fail do not change)")
parser.add_argument("--quick-runs", type=int, default=6, help="quick arm: pairs of presses per command")
parser.add_argument("--tunable", action="append", default=[], metavar="KEY=JSON",
                    help="a Debug Settings value for this run (repeatable), e.g. browserPage.loadingBackground=false: the arms of an A/B")
parser.add_argument("--cold-launches", type=int, default=2, help="cold arm: launches per command, each timing its first press")
parser.add_argument("--link-url", default="", help="link_right's page (default: a local file page in the scratch folder)")
parser.add_argument("--switch-keys", type=int, default=0,
                    help="runs of the tab-switch key check before the bench: a click on a loaded Chromium tab and three keys in the same turn")
parser.add_argument("--activate", action="store_true", help="launch without CMUX_NEXT_NO_ACTIVATE: the app takes the keyboard, as a person's does")
parser.add_argument("--out", default="/tmp")
parser.add_argument("--launch-pairs", type=int, default=0,
                    help="instead of the arms: this many launches, each timing the session's first Cmd-T after "
                         "--launch-settle seconds, a second Cmd-T one second after the first key, and a warm Cmd-T after a "
                         "ready spare (`ready_ms`: the New Tab page painted and taking keys; `opening.spare`: a spare was adopted)")
parser.add_argument("--launch-settle", type=float, default=5, help="--launch-pairs: seconds from a shown terminal to the first Cmd-T")
parser.add_argument("--json")
opts = parser.parse_args()
TAG, APP = opts.tag, os.path.abspath(opts.app.rstrip("/"))
BUNDLE_ID = bundle_id(APP) or f"com.cmuxterm.app.debug.{TAG}"
SOCKET = f"/tmp/cmux-debug-{TAG}.sock"
CLI = os.path.join(APP, "Contents/Resources/bin/cmux")
BINARY = next((p for p in sorted(glob.glob(os.path.join(APP, "Contents/MacOS/*"))) if not p.endswith(".dylib")), None)
SCRATCH = tempfile.mkdtemp(prefix=f"instant-{TAG}-")
open(os.path.join(SCRATCH, "ghostty"), "w").close()
CONFIG = os.path.join(SCRATCH, "cmux.json")
LINK_PAGE = os.path.join(SCRATCH, "link.html")
open(LINK_PAGE, "w").write("<!doctype html><title>link</title><body style='background:#2a6'><h1>link page</h1></body>\n")
LINK_URL = opts.link_url or "file://" + LINK_PAGE
KEYS_PAGE = os.path.join(SCRATCH, "keys.html")
open(KEYS_PAGE, "w").write("<!doctype html><title>keys</title><input id=i autofocus><script>window.at=[];"
                           "i.addEventListener('input',()=>at.push(performance.timeOrigin+performance.now()));"
                           "addEventListener('focus',()=>i.focus())</script>\n")
GITHUB_URL = opts.link_url if opts.link_url.startswith("https://github.com/") else "https://github.com/manaflow-ai/cmux/pull/34637"
DIFF_COMMANDS = {"diff_small": (1, 20), "diff_5k": (10, 500), "diff_200": (200, 10)}  # files, changed lines per file
READY_COMMANDS = ("new_workspace", "new_tab")  # the app reports ready_ms (the New Tab page painted and taking keys) and shown_ms (its empty state on screen, its pixels or its picture, nothing kept over it) for these
NEWTAB_URL_COMMANDS = ("newtab_url", "newtab_url_beside")  # Return / Option-Return on an address in a New Tab page
PAGE_COMMANDS = ("link_right", "link_home", "split_browser", "github_right", *NEWTAB_URL_COMMANDS, *DIFF_COMMANDS)  # the app reports page_ms (the new pane's page painted) for these
# What a command's row opens, for the engine rule (bench_page_engine.judge_created); a command not here opens no page.
OPENS = {"new_tab": "tab", "new_workspace": "workspace", "browser_workspace": "page", **dict.fromkeys(PAGE_COMMANDS, "page")}
open(CONFIG, "w").write(json.dumps({"tabs": {"nativeNewTabPage": True}} if opts.native_new_tab else {}) + "\n")
CLI_ENV = {"HOME": os.environ["HOME"], "PATH": "/usr/bin:/bin", "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
           "CMUX_SOCKET_PATH": SOCKET, "CMUX_QUIET": "1", "CMUX_TAG": TAG,
           "CMUX_BUNDLE_ID": BUNDLE_ID, "CMUX_BUNDLED_CLI_PATH": CLI}
LAUNCHED, LOAD = [], []
CHROMIUM = []  # the app's own word on Chromium at each launch (bench_page_engine.chromium_word)


def diff_repository(name, files, lines):
    """A scratch repository with `files` files of `lines` changed lines each, uncommitted (the diff tab's default
    scope shows them), on a `main` branch that is also its base."""
    root = os.path.join(SCRATCH, "repos", name)
    os.makedirs(os.path.join(root, "src"), exist_ok=True)
    git = lambda *args: subprocess.run(["git", "-C", root, *args], check=True, capture_output=True,
                                       env={**os.environ, "GIT_AUTHOR_NAME": "bench", "GIT_AUTHOR_EMAIL": "bench@example.com",
                                            "GIT_COMMITTER_NAME": "bench", "GIT_COMMITTER_EMAIL": "bench@example.com"})
    git("init", "-q", "-b", "main")
    paths = [os.path.join(root, "src", f"file_{index:03d}.ts") for index in range(files)]
    for path in paths:
        with open(path, "w") as handle:
            handle.writelines(f"export const value{line} = {line}; // the line before the change\n" for line in range(lines * 2))
    git("add", "-A")
    git("commit", "-q", "-m", "base")
    for path in paths:
        with open(path, "w") as handle:
            handle.writelines((f"export const value{line} = {line * 7}; // changed by the agent's turn\n" if line % 2 == 0
                               else f"export const value{line} = {line}; // the line before the change\n") for line in range(lines * 2))
    return root


DIFF_FOLDERS = {name: diff_repository(name, *size) for name, size in DIFF_COMMANDS.items() if name in opts.commands.split(",")}
COMMANDS = [c for c in opts.commands.split(",") if c]
if opts.arms is None:
    opts.arms = "warm" if opts.budget_frames else "warm,quick,cold"
ARMS = [a for a in opts.arms.split(",") if a]
if set(ARMS) - set(bench_arms.ARMS):
    parser.error(f"--arms: one of {', '.join(bench_arms.ARMS)}")
# The key of each command, for the quick arm's first (untimed) press.
KEYS = {"split_right": ("d", ["command"]), "split_down": ("d", ["command", "shift"]), "new_tab": ("t", ["command"]),
        "new_terminal": ("`", ["control"]), "new_workspace": ("n", ["command"]),
        "new_browser": ("l", ["command", "shift"])}


def run(*args, timeout=30):
    return subprocess.run([CLI, *args], capture_output=True, text=True, timeout=timeout, env=CLI_ENV)


def rpc(method, params=None, timeout=30):
    return debug_rpc(SOCKET, method, params, timeout)


# Commands whose new Chromium page may take the spare page made ahead (CEFSpareWindow): each timed press of one records
# `spare_page_taken`, so a report shows hits and misses apart (a miss pays Chromium's tab_add on the main thread).
SPARE_COMMANDS = ("new_browser", "split_browser")


def spare_pages_taken():
    """`debug.cef` spare_pages_taken: spare pages a new tab took in this process; None without Chromium or a reply.
    Read only outside a timed window (the report runs on the main thread)."""
    reply = rpc("debug.cef")
    value = reply.get("spare_pages_taken") if isinstance(reply, dict) else None
    return value if isinstance(value, int) else None


def wait(check, seconds, step=0.25):
    deadline = time.time() + seconds
    while time.time() < deadline:
        try:
            value = check()
        except Exception:
            value = None
        if value:
            return value
        time.sleep(step)  # test harness polling a live app
    return None


def panes():
    return [p for w in (rpc("debug.surfaces").get("windows") or []) for p in w.get("panes", [])]


def window_key():
    return ((rpc("debug.windows") or {}).get("windows") or [{}])[0].get("id")


def pct(values, q):
    values = sorted(v for v in values if v is not None)
    if not values:
        return None
    return values[min(len(values) - 1, int(round(q * (len(values) - 1))))]


def start_load():
    for _ in range(os.cpu_count() or 8):
        LOAD.append(subprocess.Popen(["yes"], stdout=subprocess.DEVNULL))
    loop = f'while :; do "{CLI}" workspace list >/dev/null 2>&1; "{CLI}" tree >/dev/null 2>&1; done'
    for _ in range(opts.storm):
        LOAD.append(subprocess.Popen(["/bin/sh", "-c", loop], env=CLI_ENV, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
    time.sleep(3)  # sleep-ok: the load's warm-up window; the phase measures under load that has run a while, not just spawned


def stop_load():
    for proc in LOAD:
        try:
            proc.terminate()
        except OSError:
            pass
    LOAD.clear()


def undo(command, window, before_panes):
    """Back to one terminal pane in the bench workspace."""
    if command in ("new_workspace", "browser_workspace", "dock_respawn", *NEWTAB_URL_COMMANDS):  # a dock leaves two panes: the workspace goes, the next run gets a fresh one
        rpc("action.run", {"action": "closeWorkspace"})
        wait(lambda: (focused() or {}).get("kind") == "terminal", 10)
        return
    if command in ("link_home", "header_terminal"):  # the new pane's tab has the focus: its close leaves Home's dock (the chat's pane) alone again
        rpc("debug.key", {"key": "w", "modifiers": ["command"], "window": window})
        wait(lambda: len(panes()) <= before_panes, 10)
        return
    rpc("debug.key", {"key": "w", "modifiers": ["command"], "window": window})
    wait(lambda: len(panes()) <= before_panes and (focused() or {}).get("kind") == "terminal", 10)


def home_dock():
    """Home shown with its dock alone and focused (`link_home`): `home.show` from a script, as the sidebar's Home row."""
    if len(panes()) == 1 and (focused() or {}).get("kind") != "terminal":
        return True
    rpc("action.run", {"action": "home.show", "wait": True})
    return wait(lambda: len(panes()) == 1 and (focused() or {}).get("kind") != "terminal", 10)


def ready(command, settle=True):
    """The pane a timed press starts from: Home's dock for `link_home`, a New Tab page beside a terminal for
    `newtab_url*`, else a shown terminal."""
    if command == "header_terminal" and len(panes()) == 1 and (focused() or {}).get("kind") != "terminal":
        return True  # the chat the app opened for the first press (DebugInstantCreateBench) is shown, alone
    if command in NEWTAB_URL_COMMANDS:
        return new_tab_page(settle)
    return home_dock() if command == "link_home" else ensure_terminal(settle)


def new_tab_page(settle=True):
    """Cmd-T from a shown terminal: the New Tab page in the terminal's pane, focused (as the person types into it)."""
    if not ensure_terminal(settle):
        return False
    rpc("debug.key", {"key": "t", "modifiers": ["command"], "window": window_key()})
    ok = wait(lambda: (focused() or {}).get("kind") not in (None, "terminal"), 10, step=0.05)
    if ok and settle:
        # sleep-ok: the person's pause between Cmd-T and typing the address, which the timed newtab_url press models
        time.sleep(1)
    return ok


def focused():
    return next((p for p in panes() if p.get("focused")), None)


def ensure_terminal(settle=True):
    """A shown terminal workspace: `newTab` from a script makes one terminal; focus: true shows it.
    `settle` False (the cold arm): no wait for the shell prompt."""
    if (focused() or {}).get("kind") == "terminal":
        return True
    reply = rpc("action.run", {"action": "newTab", "args": {"focus": True, "name": "instant-bench"}, "wait": True})
    print("newTab:", json.dumps(reply)[:300], flush=True)
    ok = wait(lambda: (focused() or {}).get("kind") == "terminal", 30, step=0.25 if settle else 0.02)
    if settle:
        shell_prompts("the new terminal's shell prompt")
    return ok


def shell_prompts(what):
    """Every terminal pane's shell drew its prompt: its mirror text (`debug.surfaces` text) is not empty and holds
    still. Best effort, as the fixed wait it replaces: a note when it never does."""
    def texts():
        rows = [(p.get("text") or "").strip() for w in ((rpc("debug.surfaces", {"text": True}) or {}).get("windows") or [])
                for p in w.get("panes", []) if p.get("kind") == "terminal"]
        if not all(rows):
            raise ValueError("a terminal has drawn nothing yet")
        return rows
    if wait_stable(texts, what, timeout=15, interval=0.1, reads=3, raise_on_timeout=False) is None:
        print(f"note: no settled terminal text for {what} in 15 s", flush=True)


def switch_keys(runs):
    """The tab-switch key check (`debug.new_tab switch_and_type`), `runs` times: a loaded Chromium tab that is not shown
    is clicked and "abc" typed in the same main-thread turn, straight through the app's key path (no wait for a key
    hold). Per run: whether the page was ready for keys at the click, whether the window held each key, what the
    page's field got, and the time from the click to the field's first character. Two cases, `runs` each: `plain` (the
    tab was only hidden) and `driven` (a script ran in the hidden tab, as an agent's does: the app shows such a tab
    in its agent render window until the click)."""
    rows = []
    if not ensure_terminal():
        return [{"error": "no focused terminal"}]
    terminal = [t["id"] for t in (rpc("debug.new_tab", {"action": "switch_and_type"}) or {}).get("tabs") or []]
    opened = rpc("debug.new_tab", {"action": "bench_create", "command": "new_browser", "run": "openBrowser", "url": "file://" + KEYS_PAGE}, timeout=30) or {}
    tabs = (rpc("debug.new_tab", {"action": "switch_and_type"}) or {}).get("tabs") or []
    page = next((t["id"] for t in tabs if t.get("browser")), None)
    print(f"switch-keys: page tab {page} (page_ms={opened.get('page_ms')} engine={opened.get('engine')}) terminal {terminal}", flush=True)
    if not page or not terminal:
        return [{"error": f"no page tab beside a terminal: {tabs}"}]
    field = lambda: (rpc("browser.page.eval", {"tab": page, "script": "JSON.stringify({v: document.getElementById('i').value, at: window.at, f: document.hasFocus()})"}) or {})
    read = lambda: (lambda value: value if isinstance(value, dict) else json.loads(value or "{}"))(field().get("value"))
    wait(lambda: "v" in read(), 20)
    # The page took its first focus (document.hasFocus) before the first switch away.
    if not wait(lambda: read().get("f"), 10, step=0.05):
        print("switch-keys: note: the page never reported focus in 10 s", flush=True)
    clear = lambda: rpc("browser.page.eval", {"tab": page, "script": "document.getElementById('i').value=''; window.at=[]; 1"})
    for index, case in [(i, c) for c in ("plain", "driven") for i in range(runs)]:
        if case == "plain":
            clear()  # while the page shows: nothing touches the hidden tab
        rpc("debug.new_tab", {"action": "switch_and_type", "tab": terminal[0]})
        time.sleep(1.0)  # test harness: the terminal has the keyboard, the page is hidden
        if case == "driven":
            clear()
        last = ((rpc("debug.journal", {"last": 1}) or {}).get("stats") or {}).get("lastSeq") or 0
        clicked = time.time() * 1000
        sent = rpc("debug.new_tab", {"action": "switch_and_type", "tab": page, "text": "abc"}) or {}
        got = wait(lambda: (lambda state: state if len(state.get("v") or "") >= 3 else None)(read()), 4, step=0.02) or read()
        at = got.get("at") or []
        after = rpc("debug.new_tab", {"action": "switch_and_type", "tab": page, "probe": True}) or {}
        row = {"run": index, "case": case, "page_ready_at_click": sent.get("page_ready"), "held": sent.get("held"), "app_active": sent.get("app_active"),
               "field": got.get("v"), "page_has_focus": got.get("f"), "first_key_ms": round(at[0] - clicked, 1) if at else None,
               "ask_at_click": sent.get("focus_ask"), "ask_after": after.get("focus_ask"), "responder_at_click": sent.get("first_responder"),
               "responder_after": after.get("first_responder"), "error": sent.get("error")}
        if index < 2:  # the switch's journal: what the page and the focus did after the click
            entries = [e for e in (rpc("debug.journal", {"last": 400}) or {}).get("entries") or [] if (e.get("seq") or 0) > last]
            first = entries[0].get("uptimeNanos", 0) if entries else 0
            row["journal"] = [f"{(e.get('uptimeNanos', 0) - first) / 1e6:.1f} {json.dumps(e.get('kind'))[:420]}" for e in entries][:120]
            for line in row["journal"]:
                print("   journal", line, flush=True)
        print("switch-keys", json.dumps({k: v for k, v in row.items() if k != "journal"}), flush=True)
        rows.append(row)
    return rows


def focus_waits():
    """Every Chromium focus ask of this run that waited for its grant (`focus-wait` in the input journal, CEFTab):
    the count beside all focus asks, and how long the waits were. A key typed during a wait is held."""
    journal = rpc("debug.journal", {"last": 4096}) or {}
    events = re.findall(r'"event":\s*"([^"]*)"', json.dumps(journal.get("entries")))
    waits = [(int(m.group(1)), m.group(2) == "true") for m in (re.match(r"focus-wait ms=(-?\d+) loaded=(\w+)", e) for e in events) if m]
    loaded = sorted(ms for ms, is_loaded in waits if is_loaded)
    every = sorted(ms for ms, _ in waits)
    stats = lambda values: {"n": len(values), "p50": pct(values, 0.5), "p95": pct(values, 0.95), "max": values[-1] if values else None,
                            "over_16ms": sum(v > 16 for v in values), "over_100ms": sum(v > 100 for v in values)}
    return {"focus_asks": sum(e.startswith("focus(true)") for e in events), "waited": stats(every), "waited_loaded_page": stats(loaded),
            "journal": journal.get("stats")}


def timed(command, phase, index, arm=None):
    """One timed `bench_create` of `command` (the key goes through the real key path in the app), printed."""
    # `link_home` is the app's `link_right` from Home's dock (LinkOpener reads the source, not the command).
    sent = "link_right" if command == "link_home" else command
    params = {"action": "bench_create", "command": sent}
    if sent == "link_right":
        params["url"] = LINK_URL
    if sent == "github_right":
        params.update({"url": GITHUB_URL, "seed": True})
    if command in DIFF_COMMANDS:
        params.update({"command": "diff_right", "folder": DIFF_FOLDERS[command]})
    if command in NEWTAB_URL_COMMANDS:
        params.update({"command": "newtab_url", "url": LINK_URL, "beside": command == "newtab_url_beside"})
    if command == "browser_workspace":  # New Browser Workspace: visible_ms is the window on the new workspace, chrome_ms its browser in the pane
        params.update({"command": "new_workspace", "run": "newBrowserWorkspace"})
    result = rpc("debug.new_tab", params, timeout=20) or {}
    result.update({"phase": phase, "run": index, "command": command})
    if arm:
        result["arm"] = arm
    # After the row's times: the engine of the page that the key opened. Cmd-T and Cmd-N: the focused pane's shown
    # page, read here (20 s, as the timed call: a slow answer under load is not an engine that was not read). A
    # page command: the row's own `engine`.
    bench_page_engine.judge_created(
        result, opts.page_engine, OPENS.get(command),
        lambda: "native" if opts.native_new_tab else bench_page_engine.page_engine(rpc("debug.agent_pane", {"action": "engine"}, timeout=20)))
    marks = {s["name"]: round(s["at"], 1) for s in result.get("spans") or [] if s.get("ms", 0) == 0}
    print(f"{phase} {command} #{index}: key={result.get('key_ms')} visible={result.get('visible_ms')} "
          f"frame={frame_of(result)} confirmed={result.get('confirmed_ms')} page={result.get('page_ms')} ready={result.get('ready_ms')} shown={result.get('shown_ms')} shown_frame={frame_of(result, 'shown_ms')} "
          f"engine={result.get('page_engine')} marks={marks} "
          f"err={result.get('error')}" + (f" github={result['github']}" if 'github' in result else "")
          + (f" diff={json.dumps(result.get('diff'))}" if command in DIFF_COMMANDS else ""), flush=True)
    return result


def arm_quick(window):
    """Per command, `--quick-runs` pairs: the command's key (debug.key, not timed), then at once the timed press of
    the same command, so it finds the stand-in or spare the first press took. Both results are undone."""
    rows = []
    for command in COMMANDS:
        if command not in KEYS:
            continue  # no key (link_right, split_browser): timed by the warm arm alone
        for index in range(opts.quick_runs):
            if not ensure_terminal():
                rows.append({"phase": "quick", "run": index, "command": command, "arm": "quick", "error": "no focused terminal"})
                continue
            before = len(panes())
            name, modifiers = KEYS[command]
            taken = spare_pages_taken() if command in SPARE_COMMANDS else None
            rpc("debug.key", {"key": name, "modifiers": modifiers, "window": window})
            row = timed(command, "quick", index, arm="quick")
            if command in SPARE_COMMANDS:
                # The untimed first press takes a waiting spare; none is made again within milliseconds (the warmup's
                # idle wait), so the timed press misses: the press a miss costs. The pair's takes are kept (0 or 1).
                after = spare_pages_taken()
                row["spare_page_taken"] = None if taken is None or after is None else False
                row["spare_pages_taken_by_pair"] = None if taken is None or after is None else after - taken
            rows.append(row)
            time.sleep(0.4)  # test harness: let the creations' shells start before closing them
            # The first of the two results, then the second (undo waits for one terminal pane again).
            if command == "new_workspace":
                rpc("action.run", {"action": "closeWorkspace"})
            elif command in ("split_right", "split_down"):
                rpc("debug.key", {"key": "w", "modifiers": ["command"], "window": window})
                wait(lambda: len(panes()) <= before + 1, 10)
            else:
                rpc("debug.key", {"key": "w", "modifiers": ["command"], "window": window})
            time.sleep(0.3)  # test harness: the first close lands
            undo(command, window, before)
            time.sleep(0.3)
    return rows


def arm_cold(relaunch):
    """Per command, `--cold-launches` launches: the app quits and launches again (`relaunch`), and the timed press is
    the launch's first, as soon as a terminal is focused, with no shell prompt wait and no warm-up wait."""
    rows = []
    for index in range(opts.cold_launches):
        for command in COMMANDS:
            try:
                relaunch()
            except SystemExit as error:  # bench_launch.LaunchError and other launch refusals: a missed run
                print(f"cold {command} #{index}: launch failed: {error}", flush=True)
                rows.append({"phase": "cold", "run": index, "command": command, "arm": "cold", "error": f"launch: {error}"})
                continue
            if command not in ("new_workspace", "browser_workspace") and not ready(command, settle=False):
                rows.append({"phase": "cold", "run": index, "command": command, "arm": "cold", "error": "no focused start pane"})
                continue
            rows.append(timed(command, "cold", index, arm="cold"))
    return rows


def arm_samples(rows, command, metric):
    """{arm: samples} of `metric` for `command`: warm is the idle phase at every workspace count, pooled (SUMMARY has each)."""
    out = {}
    if "warm" in ARMS:
        # The idle phase at every workspace count (`idle`, or `idle@<n>ws` with --workspaces): a phase name with a
        # count never matched `== "idle"`, so a --workspaces run reported its warm arm as "no arm ran".
        out["warm"] = [r.get(metric) for r in rows if (r.get("phase") or "").split("@")[0] == "idle" and not r.get("arm")
                       and r.get("command") == command]
    for arm in ("quick", "cold"):
        if arm in ARMS:
            out[arm] = [r.get(metric) for r in rows if r.get("arm") == arm and r.get("command") == command]
    return out


def bench(phase, window):
    rows = []
    if not ensure_terminal():
        sys.exit("no focused terminal: " + json.dumps(panes())[:800])
    for command in COMMANDS:
        # The spare counter before each press is the one after the press before (an undo takes no spare).
        taken = spare_pages_taken() if command in SPARE_COMMANDS else None
        for index in range(opts.runs):
            if command not in ("new_workspace", "browser_workspace") and not ready(command):
                sys.exit("no focused start pane: " + json.dumps(panes())[:800])
            before = len(panes())
            if opts.hang_stacks:
                rpc("debug.hangs", {"clear": True})
            result = timed(command, phase, index)
            if command in SPARE_COMMANDS:
                after = spare_pages_taken()
                result["spare_page_taken"] = None if taken is None or after is None else after > taken
                taken = after
            rows.append(result)
            time.sleep(0.4)  # test harness: let the creation's shell start before closing it
            if opts.hang_stacks:
                result["hangs"] = longest_stall(rpc("debug.hangs", {"limit": 8}) or {})
                stall = result["hangs"].get("stack") or {}
                print(f"  stalls={result['hangs'].get('count')} longest={stall.get('ms')} cpu={stall.get('cpu_ms')}", flush=True)
                for frame in stall.get("frames") or []:
                    print("    " + frame, flush=True)
            undo(command, window, before)
            time.sleep(0.3)
    return rows


def longest_stall(hangs):
    """debug.hangs: the stall count and the longest stall with its whole main-thread stack (bounded), as the
    every-action sweep's `hang_summary`: a window-server wait shows its AppKit and app callers only there."""
    records = [r for r in (hangs.get("records") or []) if r.get("kind", "stall") == "stall"] if isinstance(hangs, dict) else []
    longest = max(records, key=lambda r: r.get("duration_ms") or 0, default=None)
    out = {"count": hangs.get("count") if isinstance(hangs, dict) else None}
    if longest:
        out["stack"] = {"ms": round(longest.get("duration_ms") or 0, 2), "cpu_ms": round(longest.get("cpu_ms") or 0, 2),
                        "frames": (longest.get("frames") or [])[:64]}
    return out


# The workspaces no close path closes (the app's home workspace), found by reset_workspaces: never the bench's own.
KEPT_WORKSPACES = frozenset()


def workspace_ids():
    snap = rpc("snapshot.get") or {}
    topology = (snap.get("topology") or snap) if isinstance(snap, dict) else {}
    return [w.get("id") for w in topology.get("workspaces") or [] if isinstance(w, dict)]


UNREACHED = []  # the --workspaces counts the app could not be grown to


def workspace_count():
    """The workspaces of the measured topology: every listed one but those reset_workspaces could not close."""
    return len([ws for ws in workspace_ids() if ws not in KEPT_WORKSPACES])


def grow_workspaces(count):
    """At least `count` workspaces; optionally seed empty rows to avoid opening 1000 PTYs."""
    have = workspace_count()
    failed = []
    for index in range(have, count):
        if opts.empty_workspaces:
            done = run("workspace", "create", "--empty", "--name", f"bench-{index}", timeout=120)
            if done.returncode != 0:
                failed.append(f"bench-{index}: exit {done.returncode} {done.stderr.strip()[-200:]}")
        else:
            reply = rpc("action.run", {"action": "newTab", "args": {"name": f"bench-{index}"}, "wait": True})
            if isinstance(reply, dict) and reply.get("error"):
                failed.append(f"bench-{index}: {json.dumps(reply['error'])[:200]}")
    # The creates return before the published topology lists them (bench_launch.wait_for_count).
    now = wait_for_count(workspace_count, count)
    print(f"workspaces: {have} -> {now}", flush=True)
    if now < count:
        sys.exit(f"could not reach {count} workspaces (have {now}; {len(failed)} creates failed: {failed[:3]})")
    return now


def reset_workspaces():
    """Drop restored rows in this isolated bench profile before an exact topology run."""
    global KEPT_WORKSPACES
    if workspace_count() == 0:
        return
    done = {}

    def close_all():
        done["run"] = run("workspace", "close-all-in-all-windows", "--confirm", timeout=120)
        return done["run"].returncode

    # The home workspace stays (home_not_closable); the topology counts without what close-all leaves.
    KEPT_WORKSPACES, closed = close_all_workspaces(workspace_ids, close_all)
    print(f"workspaces close-all could not close (not counted): {len(KEPT_WORKSPACES)}", flush=True)
    if not closed:
        sys.exit(f"could not clear restored workspaces: {done['run'].stderr[-400:]}")


def frame_of(row, key="visible_ms"):
    """Which display frame after the key showed it (1 = the first frame the display link drew).
    The app's `frames_to_visible` divides by the refresh period, which counts a late first frame
    (main thread busy, display link start) as several; this walks the frames actually drawn."""
    frames = row.get("frames") or {}
    at, seen = frames.get("first_tick_ms"), row.get(key)
    if at is None or seen is None:
        return None
    index, intervals = 1, frames.get("intervals_ms") or []
    while seen > at + 0.5 and index - 1 < len(intervals):
        at += intervals[index - 1]
        index += 1
    return index


def summary(rows):
    out = {}
    rows = [r for r in rows if not r.get("arm")]  # the quick and cold arms are reported by bench_arms
    for phase in sorted({r["phase"] for r in rows}):
        for command in COMMANDS:
            sel = [r for r in rows if r["phase"] == phase and r.get("command") == command]
            vis = [r.get("visible_ms") for r in sel]
            out[f"{phase}/{command}"] = {
                "n": len(sel), "missed": sum(v is None for v in vis),
                "key_p50": pct([r.get("key_ms") for r in sel], .5), "key_max": pct([r.get("key_ms") for r in sel], 1),
                "visible_p50": pct(vis, .5), "visible_p95": pct(vis, .95), "visible_p99": pct(vis, .99), "visible_max": pct(vis, 1),
                "frames_p50": pct([frame_of(r) for r in sel], .5),
                "frames_p95": pct([frame_of(r) for r in sel], .95),
                "frames_max": pct([frame_of(r) for r in sel], 1),
                "first_frame_ms_p50": pct([(r.get("frames") or {}).get("first_tick_ms") for r in sel], .5),
                "confirmed_p50": pct([r.get("confirmed_ms") for r in sel], .5),
                "confirmed_p95": pct([r.get("confirmed_ms") for r in sel], .95),
                "page_p50": pct([r.get("page_ms") for r in sel], .5),
                "page_p95": pct([r.get("page_ms") for r in sel], .95),
                "page_max": pct([r.get("page_ms") for r in sel], 1),
                # Cmd-N, Cmd-T: the New Tab page painted and taking keys (the app's `ready_ms`).
                "ready_p50": pct([r.get("ready_ms") for r in sel], .5),
                "ready_p95": pct([r.get("ready_ms") for r in sel], .95),
                "ready_max": pct([r.get("ready_ms") for r in sel], 1),
                "ready_missed": sum(r.get("ready_ms") is None for r in sel) if command in READY_COMMANDS else 0,
            }
            hits = [r for r in sel if r.get("spare_page_taken") is True]
            misses = [r for r in sel if r.get("spare_page_taken") is False]
            if hits or misses:
                out[f"{phase}/{command}"].update({
                    "spare_hits": len(hits), "spare_misses": len(misses),
                    "page_hit_p50": pct([r.get("page_ms") for r in hits], .5),
                    "page_miss_p50": pct([r.get("page_ms") for r in misses], .5),
                    "page_miss_p95": pct([r.get("page_ms") for r in misses], .95)})
    return out


app = None


def cleanup():
    stop_load()
    if not LAUNCHED:
        return
    rpc("action.run", {"action": "quitEndSessions"}, timeout=10)
    if app:
        try:
            app.wait(timeout=20)
        except subprocess.TimeoutExpired:
            os.kill(app.pid, signal.SIGKILL)
    subprocess.run([CLI, "server", "stop", "--session", f"cmux-app-{TAG}", "--end-terminals"],
                   env={k: v for k, v in os.environ.items() if not k.startswith("CMUX_")}, capture_output=True, timeout=30)
    ps = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True).stdout
    for line in ps.splitlines():
        parts = line.split(None, 1)
        if len(parts) == 2 and parts[1].startswith(APP + "/") and int(parts[0]) != os.getpid():
            try:
                os.kill(int(parts[0]), signal.SIGTERM)
            except OSError:
                pass
    if os.path.exists(SOCKET):
        os.remove(SOCKET)


def last_opening():
    openings = (rpc("debug.new_tab", {"action": "state"}) or {}).get("openings") or []
    return openings[-1] if openings else None


def spare_ready():
    return any(s.get("ready") for s in (rpc("debug.new_tab", {"action": "state"}) or {}).get("spares") or [])


def launch_pairs(relaunch):
    """`--launch-pairs`: per launch, the session's first Cmd-T after `--launch-settle` s, a second one a second after the
    first key (the person opens two), then a warm one after a ready spare; each row has `ready_ms` and `opening`."""
    rows = []
    for index in range(opts.launch_pairs):
        try:
            relaunch()
        except SystemExit as error:
            rows.append({"run": index, "arm": "first", "error": f"launch: {error}"})
            continue
        if not ensure_terminal():
            rows.append({"run": index, "arm": "first", "error": "no focused terminal"})
            continue
        rpc("debug.new_tab", {"action": "retarget"})  # no-activate windows never become key: as a key change does
        time.sleep(opts.launch_settle)  # test harness: the person's first Cmd-T comes this long after the window shows
        spares_before = (rpc("debug.new_tab", {"action": "state"}) or {}).get("spares") or []
        pressed = time.monotonic()
        for arm in ("first", "second"):
            if arm == "second":
                time.sleep(max(0.0, 1.0 - (time.monotonic() - pressed)))  # test harness: the second key a second after the first
            row = timed("new_tab", "launch", index, arm=arm)
            row["opening"] = last_opening()
            if arm == "first":
                row["spares_before"] = len(spares_before)
            print(f"LAUNCHPAIR {arm} #{index}: ready_ms={row.get('ready_ms')} visible_ms={row.get('visible_ms')} "
                  f"opening={row['opening']}" + (f" spares_before={len(spares_before)}" if arm == "first" else "")
                  + f" page_engine={row.get('page_engine')}", flush=True)
            rows.append(row)
        wait(spare_ready, 20, step=0.25)
        time.sleep(1)  # test harness: input quiet before the warm reference
        row = timed("new_tab", "launch", index, arm="warm_ref")
        row["opening"] = last_opening()
        print(f"LAUNCHPAIR warm_ref #{index}: ready_ms={row.get('ready_ms')} visible_ms={row.get('visible_ms')} opening={row['opening']} "
              f"page_engine={row.get('page_engine')}", flush=True)
        rows.append(row)
    out = {}
    for arm in ("first", "second", "warm_ref"):
        sel = [r for r in rows if r.get("arm") == arm]
        ready_ms = [r.get("ready_ms") for r in sel]
        out[arm] = {"n": len(sel), "ready_p50": pct(ready_ms, .5), "ready_max": pct(ready_ms, 1),
                    "visible_p50": pct([r.get("visible_ms") for r in sel], .5),
                    "ready_missed": sum(r is None for r in ready_ms),
                    "spare_adopted": sum(bool((r.get("opening") or {}).get("spare")) for r in sel)}
    print("LAUNCHPAIR-SUMMARY", json.dumps(out), flush=True)
    print(bench_page_engine.counts_line("instant-new-surfaces", rows, opts.page_engine), flush=True)
    return {"tag": TAG, "host": os.uname().nodename, "cpus": os.cpu_count(), "launch_settle_s": opts.launch_settle,
            "launch_pairs": out, "chromium": CHROMIUM[0] if CHROMIUM else None, "page_engine_asked": opts.page_engine,
            "page_engines": bench_page_engine.counts(rows), "runs": rows}


def main():
    global app, SOCKET
    # No socket check here: BenchApp.launch() refuses a live same-tag app (any bundle path) and unlinks only a
    # socket nothing accepts on.
    env = {"HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_NO_ACTIVATE": "1", "CMUX_NEXT_SOCKET_MODE": "automation",
           "CMUX_NEXT_TEST_WINDOW_SCREEN": "last", "CMUX_NEXT_CONFIG_FILE": CONFIG,
           "CMUX_NEXT_GHOSTTY_CONFIG": os.path.join(SCRATCH, "ghostty"), "CMUX_NEXT_TEST_WINDOW_FRAME": "40,40,1200,900"}
    if opts.activate:
        env["CMUX_NEXT_NO_ACTIVATE"] = None
    if opts.switch_keys:
        env["CMUX_NEXT_INPUT_JOURNAL"] = "1"  # focus_waits reads Chromium's focus waits from it
    if opts.hang_stacks:
        env.update({"CMUX_NEXT_HANG_THRESHOLD_MS": "8", "CMUX_NEXT_AGENT_PANE_MOCK": "1", "ACPMUX_AGENT_LAUNCH": "deny"})
    if opts.tunable:
        # A Debug Settings value per run (as cef-tab-bench.py): the arms of an A/B on one build.
        tunables = os.path.join(SCRATCH, "debug-tunables.json")
        values = {k: json.loads(v) for k, v in (item.split("=", 1) for item in opts.tunable)}
        json.dump({"version": 1, "values": values}, open(tunables, "w"))
        env["CMUX_NEXT_DEBUG_TUNABLES_FILE"] = tunables
        print(f"tunables: {values}", flush=True)
    def launch():
        global app, SOCKET
        # One launch path (bench_launch.py): socket in the state folder, bench env, a clear reason when it does not come up.
        launcher = BenchApp(APP, out=opts.out, log_name=f"app-{TAG}.log", window=None, screen=None, teardown=False, env=env)
        try:
            launcher.launch(timeout=120, on_start=lambda process: LAUNCHED.append(process.pid))
        finally:
            app = launcher.process
        SOCKET = launcher.socket
        CLI_ENV["CMUX_SOCKET_PATH"] = SOCKET
        # The step's log and the report say what this app says of Chromium (a build with no engine shows WebKit pages).
        CHROMIUM.append(bench_page_engine.chromium_word(rpc("debug.cef", timeout=10)))
        print(bench_page_engine.chromium_line("instant-new-surfaces", CHROMIUM[-1]), flush=True)

    def relaunch():
        """The cold arm's launch: the running app quits (cleanup), then a new launch; returns its window."""
        cleanup()
        LAUNCHED.clear()
        launch()
        return window_key()

    if opts.launch_pairs:
        result = launch_pairs(relaunch)
        if opts.json:
            open(opts.json, "w").write(json.dumps(result, indent=1))
        return True
    launch()
    shell_prompts("the launched window's shell prompt")
    window = window_key()
    rows = []
    switched = switch_keys(opts.switch_keys) if opts.switch_keys else []
    counts = [int(c) for c in opts.workspaces.split(",") if c] or [None]
    for index, count in enumerate(counts):
        suffix = ""
        if count is not None:
            # The first count starts from a cleared list; a later, larger one grows the same list (each new_workspace
            # run closes its workspace), so 1,1000,5000 seeds 5,000 rows once instead of 6,001.
            if opts.exact_workspaces and (index == 0 or workspace_count() > count):
                reset_workspaces()
            ensure_terminal()
            try:
                suffix = f"@{grow_workspaces(count)}ws"
            except SystemExit as error:
                if index == 0:
                    raise
                # A later count the app cannot hold: the counts measured so far still go into the report, which
                # names the one it could not reach, and the bench exits 1.
                UNREACHED.append({"workspaces": count, "reason": str(error)})
                print(f"unreached: {error}", flush=True)
                break
            if opts.exact_workspaces and workspace_count() != count:
                sys.exit(f"exact workspace count failed: requested {count}, have {workspace_count()}")
        for phase in opts.phases.split(","):
            if phase == "load":
                start_load()
            if phase == "slow":
                # As on a Mac at load 250, where one New Tab spare took over a second: the pool is emptied and
                # WebKit's setup marked slow (WebKitSetupGate), then the runs start after its recheck wait.
                rpc("debug.new_tab", {"action": "drop_spare", "slow": True})
                time.sleep(opts.slow_wait)  # test harness: the gate's recheck interval (30 s) and a warm
            try:
                rows += bench(phase + suffix, window)
            finally:
                stop_load()
    if "quick" in ARMS:
        rows += arm_quick(window)
    if "cold" in ARMS:
        rows += arm_cold(relaunch)  # last: it relaunches the app
        if not app or app.poll() is not None:
            try:
                launch()  # a failed last relaunch: the report below reads nothing from the app, cleanup needs none
            except SystemExit as error:
                print(f"cold: no app after the cold arm ({error}); the report is written from the rows", flush=True)
    result = {"tag": TAG, "host": os.uname().nodename, "cpus": os.cpu_count(), "summary": summary(rows), "runs": rows,
              "unreached": UNREACHED,
              "chromium": CHROMIUM[0] if CHROMIUM else None, "page_engine_asked": opts.page_engine,
              "page_engines": bench_page_engine.counts(rows)}
    if opts.switch_keys:
        result["switch_keys"] = {"runs": switched}
        for case in ("plain", "driven"):
            sel = [r for r in switched if r.get("case") == case]
            delays = sorted(r["first_key_ms"] for r in sel if r.get("first_key_ms") is not None)
            result["switch_keys"][case] = {"n": len(sel), "reached_page": sum(r.get("field") == "abc" for r in sel),
                                           "not_ready_at_click": sum(r.get("page_ready_at_click") is False for r in sel),
                                           "held_first_key": sum(bool((r.get("held") or [False])[0]) for r in sel),
                                           "first_key_ms_p50": pct(delays, 0.5), "first_key_ms_max": delays[-1] if delays else None}
        result["focus_waits"] = focus_waits()
        print("SWITCH-KEYS", json.dumps({k: v for k, v in result["switch_keys"].items() if k != "runs"}), flush=True)
        print("FOCUS-WAITS", json.dumps(result["focus_waits"]), flush=True)
    print("\nSUMMARY", json.dumps(result["summary"], indent=1), flush=True)
    print(bench_page_engine.counts_line("instant-new-surfaces", rows, opts.page_engine), flush=True)
    print("", flush=True)
    result["arms"] = {command: {metric: bench_arms.report(f"instant-new-surfaces/{command}", metric, "ms",
                                                          arm_samples(rows, command, metric),
                                                          out=lambda line: print(line, flush=True))
                                for metric in ("visible_ms", "confirmed_ms", "key_ms") + (("page_ms",) if command in PAGE_COMMANDS else ())
                                + (("ready_ms", "shown_ms") if command in READY_COMMANDS else ())}
                      for command in COMMANDS}
    result["headline"] = {command: {"metric": "visible_ms", "arm": arms["visible_ms"]["headline"]}
                          for command, arms in result["arms"].items()}
    result["headline_rule"] = bench_arms.RULE
    if opts.json:
        open(opts.json, "w").write(json.dumps(result, indent=1))
    if opts.budget_frames:
        bad = [k for k, v in result["summary"].items()
               if v["missed"] or (v["frames_p95"] or 99) > opts.budget_frames or (v["key_max"] or 0) > opts.budget_key_ms]
        print("BUDGET", "FAIL " + ", ".join(bad) if bad else "PASS", flush=True)
        return not bad and not UNREACHED
    return not UNREACHED


ok = False
try:
    ok = main()
finally:
    cleanup()
sys.exit(0 if ok else 1)
