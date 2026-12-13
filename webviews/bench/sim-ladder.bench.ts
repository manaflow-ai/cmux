// l10n-allow-file: benchmark output, not shipped UI.
// The stress ladder of the offline sim: what one more open chat, and one more browser tab, costs at 100 of them
// against at 10. Leo, 2026-11-22: "make sure our offline simulator is properly able to represent my running app and
// also various stress cases, and just... keep it going. the goal is infinity chats, infinity browser tabs, whatever."
// (cmuxterm-hq goals/sim-fidelity-flat-ladder.md.)
//
// The setup is the one cmux#49847's visible-first-load bench found reproduces Leo's NIGHTLY: every agent page in one
// renderer (the app's CEFSwitches.processPerSitePageSchemes; here --process-per-site and each page opened by the
// first), each listing SESSIONS chats, one chat shown and focused. Each axis grows from 1 to the top rung, measured at
// every rung after it settles:
//   chats  one more open chat is one more agent page in the shared renderer, its chat seeded (ROWS rows) and then
//          hidden, as a chat tab not shown is. Awake by default: the app keeps a working hidden chat's page and
//          releases an idle one (HiddenChatPages.swift), so the pages a rung holds are the working ones; --freeze
//          freezes them instead, as browser.freezeHiddenTabs does to a hidden page past 30 s.
//   tabs   one more browser tab is one more page of its own site (tN.test, so its own renderer as the app's tabs
//          have), a stand-in site page (DOM, a timer, an animation, a few MB of heap), hidden the same way.
// At each rung, over WINDOW ms while the focused chat streams nothing and (when the pane has it,
// cmuxAcpmuxDebug.sessionChurn) the list churns at RATE changes per second:
//   cpu_ms_per_s     every renderer's CPU (utime + stime from /proc), ms per second of wall time, the least of the
//                    rung's CPU_WINDOWS windows (other load on a shared runner only adds CPU)
//   cpu_window_ms_per_s  total CPU over total time, so every GC is in it (chats x100 read 1337 ms/s over one window,
//                    ThreadPoolForeg 1137, while the least read flat). Tabs: over CPU_WINDOWS x WINDOW (45 s). Chats:
//                    over whole collection cycles of their shared heap, from the end of one major collection to the end
//                    of the GC_CYCLES-th after it (traced, ladderRatio.ts cycleRate), so no rung holds a collection
//                    more or less by phase
//   heap_mb          the renderers' JS heap after a full collection (the chats share one isolate), MB
//   script_ms_per_s  the awake pages' main-thread script time (CDP Performance.getMetrics ScriptDuration), ms per s,
//                    over the same span as cpu_window_ms_per_s
//   pss_mb           every renderer's proportional set size (/proc/PID/smaps_rollup), MB
//   frame_p95_ms     the focused chat's frame intervals (rAF), p95
// The judged number is the marginal ratio: (cost(top) - cost(mid)) / (top - mid) over (cost(mid) - cost(low)) / (mid -
// low), per axis and metric, with a per-item noise floor (FLOOR) under both: flat is 1.0, a per-item cost that grows
// with the count reads above it. Frame p95 is no sum of items, so its ratio is p95(top) / max(p95(mid), 16.7 ms).
// The CPU metrics carry each rung's standard error (whole cycles: their jackknife; else its windows' spread over
// sqrt(n)), and chats script time its cycles' jackknife; under 3 closed cycles at a rung, none. Their ratio is the same
// formula; beside it the bench prints FLOOR, each marginal +- 2 standard errors and the interval the ratio lies in
// (ladderRatio.ts ratioInterval), and a row sim_ladder.AXIS.METRIC.ratio_ci (p50 its low end, p95 its high end).
// sim_ladder.ratio_max is the worst; cmuxterm-hq's NOW reads it as benches.rows[key=sim_ladder_marginal_ratio_max].
//   bun bench/sim-ladder.bench.ts [--axes chats,tabs,workspaces] [--rungs 10,50,100] [--sessions 3000] [--rows 120]
//     [--window 5000] [--settle 20000] [--rate 20] [--gc-cycles 3] [--cycle-cap 300000] [--freeze] [--json out.json]
// Hidden means Chromium's own hidden state (CEF's WasHidden: no frames, no compositor, visibilityState "hidden"), not a
// script override: each added page is a tab, loaded in front and then put behind the focused chat, of a Chrome this bench
// launches and drives through connectOverCDP with noDefaults, because Playwright's own pages get
// Emulation.setFocusEmulationEnabled, which keeps every page visible and drawing (~2 ms/s each). A page that does not
// read hidden fails the run.
// Linux only (it reads /proc); prints SIM-LADDER lines and PERF_ROW lines (sim_ladder.*).
/// <reference types="bun" />
import { sceneTurns } from "./sceneSize";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import type { Browser, CDPSession, Page } from "playwright";
import { chromium, headlessShell } from "./browsers";
import { servePane } from "./composer-arms";
import { dlopen, FFIType, ptr } from "bun:ffi";
import {
  cycleRate,
  cyclesEarliestEnd,
  cycleEstimate,
  cyclesResolved,
  FLOOR,
  interpolate,
  majorGcEnds,
  steadyStart,
  marginalRatio,
  type Metric,
  type Sample,
  SIGMAS,
  ratioInterval,
  rungSeTarget,
  rungShares,
  leastSe,
  windowsShort,
} from "./ladderRatio";
import { perfRow } from "./perfRow";

const argv = process.argv.slice(2);
const flag = (name: string) => {
  const at = argv.indexOf(name);
  return at >= 0 ? argv[at + 1] : undefined;
};
type Axis = "chats" | "tabs" | "workspaces";
const AXES = (flag("--axes") ?? "chats,tabs").split(",") as Axis[];
// 10/50/100: both spans (40, 50 items) let a shared runner resolve a per-item CPU cost. With 1/10/100 the low span (9
// items) read under the noise and a real 0.6 ms/s per tab read 1.2-1.3.
const parseRungs = (list: string) =>
  list
    .split(",")
    .map(Number)
    .sort((a, b) => a - b);
const RUNGS = parseRungs(flag("--rungs") ?? "10,50,100");
// --tabs-rungs / --chats-rungs: one axis's rungs (default --rungs). Goal sim-fidelity-flat-ladder-500-tabs reads tabs at
// 50/200/500, the scale of Leo's infinite-tabs pursuit; spans (150, 300) clear a shared runner's noise.
const AXIS_RUNGS = {
  chats: parseRungs(flag("--chats-rungs") ?? RUNGS.join(",")),
  tabs: parseRungs(flag("--tabs-rungs") ?? RUNGS.join(",")),
  workspaces: parseRungs(flag("--workspaces-rungs") ?? "10,50,200"),
};
// --axes workspaces: each workspace is one chat and WORKSPACE_TABS browser tabs beside it. Past WORKSPACE_LIVE the least
// recently opened workspace's pages close, as the app tears down a parked workspace past ParkedWorkspaceBudget.standard
// (capacity 32, CmuxNextBridge/ParkedWorkspaceBudget.swift): goal sim-fidelity-flat-ladder-500-tabs asks 200 workspaces
// stay flat, which holds only while that budget does.
const WORKSPACE_TABS = Number(flag("--workspace-tabs") ?? 2);
const WORKSPACE_LIVE = Number(flag("--workspace-live") ?? 32);
// --row-prefix NAME: the PERF_ROW prefix (default sim_ladder). The 500-tab ladder (web-ui-suite.ts sim-ladder-500)
// publishes as sim_ladder_500.*, its own series, so neither ladder's rows rebase the other's.
const ROW = flag("--row-prefix") ?? "sim_ladder";
const PROFILE_FILE = flag("--profile");
/// A profile's value by key, wherever its schema nests it (v0 and v1 group keys under pages, sessions, metrics, ...).
type Json = Record<string, unknown>;
const PROFILE: Json | undefined = PROFILE_FILE ? JSON.parse(fs.readFileSync(PROFILE_FILE, "utf8")) : undefined;
function fromProfile(...keys: string[]): number | null {
  const search = (node: unknown, depth: number): number | null => {
    if (!node || typeof node !== "object" || depth > 3) return null;
    for (const key of keys) {
      const value = (node as Json)[key];
      if (typeof value === "number" && Number.isFinite(value)) return value;
    }
    for (const child of Object.values(node as Json)) {
      const found = search(child, depth + 1);
      if (found !== null) return found;
    }
    return null;
  };
  return search(PROFILE, 0);
}
const SESSIONS = Number(flag("--sessions") ?? fromProfile("listed_sessions", "listed") ?? 3000);
const ROWS = Number(flag("--rows") ?? 120);
// The shown chats' log lengths from a profile (perf_sensor.py `transcript_events`); null when absent.
const TRANSCRIPT_EVENTS: number[] | null = (() => {
  const list = PROFILE?.transcript_events;
  const events = Array.isArray(list) ? list.filter((n): n is number => typeof n === "number" && n > 0) : [];
  return events.length ? events : null;
})();
// --full-seed: seed chats with the mock's full load turns (tool calls, diffs, long replies), not light ones. Fidelity
// mode always does: in the 13:03Z NIGHTLY profile light seeds drew frames at 100 ms p95, full ones 66.6 vs the app's 66.3.
// --seed-turns-max N: most turns one seeded chat gets. The mock daemon keeps a chat's whole log in the page (the app's
// daemon is its own process), so Leo's 1.64M-event chat (11-26 00:37Z, 251,762 turns) crashed the page while seeding
// ("evaluate: Target crashed"). Default 33,334 turns (100k rows) is the largest chat the repo's benches open
// (chat-100k-flat); at the cap renderer RSS read 2028 MB vs the app's 1600. A capped seed is reported as seed_capped
// with the turns the profile asked for.
const SEED_TURNS_MAX = Number(flag("--seed-turns-max") ?? 33_334);
const FULL_SEED = argv.includes("--full-seed") || PROFILE !== undefined;
const WINDOW_MS = Number(flag("--window") ?? 5000);
// The ladder reads CPU over 9 windows of 5 s per rung (45 s); three could not resolve a few ms/s over 40-50 items. The
// chats share one V8 heap whose major collections cost CPU in step with it (x10 at 190 MB 0.8-1.6 s, x50 at 830 MB ~4 s)
// and recur on a growing limit (x10 ~every 25 s, x100 none in 45 s), so whether a window held one was phase. Three runs
// at one head read ratio_max 1.44, 1.01, 1.00 (CI 4.0): two noises divided. Forcing a collection before each window
// read worse (1.96): it sets off a natural one 7-8 s later. So 45 s counts every collection at the rung's own rate, and
// the 9 windows' spread says how far to trust it. Fidelity mode keeps 3 (its streams last the settle plus three windows).
const CPU_WINDOWS = Number(flag("--cpu-windows") ?? (PROFILE ? 3 : 9));
// A fixed-window rung (tabs) whose 9 windows read a standard error over ladderRatio.ts rungSeTarget (7.1 ms/s at x10,
// 4.1 at x50 and x100 at 10/50/100) reads 3 more at a time, up to 36 (180 s): sim_ladder.ratio_max is judged on the
// interval's high end. On cmux-need-quiet-m (8 vCPU, 11-29) one run read tabs cpu_window 1.88 (interval to 2.72)
// while six local runs read 1.0-1.03; on 8 pinned cores beside four bursty hogs, 18 windows at 7.1 still read an
// interval to 1.67 (cmux#67118). Window spread is 15-30 ms/s, so 4.1 takes 13-53 windows. Costs at most 3 x 135 s more
// than 9 windows, under the suite's 2,400 s.
const CPU_WINDOWS_MAX = Number(flag("--cpu-windows-max") ?? (PROFILE ? CPU_WINDOWS : 4 * CPU_WINDOWS));
// The chats axis reads CPU and script time over whole collection cycles of the shared heap (ladderRatio.ts cycleRate):
// nine 5 s windows read chats CPU to +- 13 ms/s, since whether 45 s held a 1.3 s (x10) or 5.9 s (x50) collection was
// phase. Each chats rung runs until GC_CYCLES major collections after its first have ended, and rates cover exactly
// those closed cycles; a cycle the deadline cuts off is never counted. A cycle's length grows with the count (x10 8-30
// s, x100 160-205 s: one focused page allocates while the shared heap grows 11 MB a chat), so the rungs share
// CYCLE_BUDGET_MS in step with their count (ladderRatio.ts rungShares: 240, 480 and 780 s at 10/50/100): a rung may use
// what earlier ones left, never what later ones are owed. The fixed 300 s a rung before it closed 3 / 1 / 0 cycles on
// the perf cron (2026-12-13 06:43Z) and its chats cpu_window ratio, 1.68, was a floored point ratio with no error.
// A rung stops early once even its shortest possible remaining cycles cannot close before its deadline
// (cyclesEarliestEnd), leaving the time to the next. A rung under MIN_CYCLES closed cycles reads its rate from the
// cost per closed cycle plus the open tail, bounded by the open cycle's collection still owed (ladderRatio.ts
// cycleEstimate), its error spanning both bounds: the ratio is scored on that interval and marked LOW-CONFIDENCE. Only
// a rung with no collection end at all leaves the metric UNRESOLVED: no ratio, and ratio_max is not published.
// Bound: CYCLE_BUDGET_MS + 3 x SETTLE_MS of chats tracing, 26 min at defaults; with tabs and loads under the suite's
// 2,640 s (web-ui-suite.ts) and perf-cron.py's 2,700 s run cap. --cycle-cap still caps the fidelity mode's one scene.
const GC_CYCLES = Number(flag("--gc-cycles") ?? 3);
const MIN_CYCLES = 3;
const CYCLE_CAP_MS = Number(flag("--cycle-cap") ?? 300_000);
const CYCLE_BUDGET_MS = Number(flag("--cycle-budget") ?? 1_500_000);
// The awake pages' ScriptDuration is read every 10 s: each reading is a CDP call per page (100 at x100) and costs
// renderer time itself.
const SCRIPT_SAMPLE_MS = 10_000;
const changesPerMin = fromProfile("sessions_changed_per_min");
const RATE = Number(flag("--rate") ?? (changesPerMin !== null ? changesPerMin / 60 : 20));
const FREEZE = argv.includes("--freeze");
// --freeze-tabs: freeze only browser tabs (Page.setWebLifecycleState frozen once hidden); chats stay awake. The NIGHTLY
// freezes a hidden tab after 30 s (HiddenChatPages.swift, HibernationPlanner.swift) and discards it after 30 min
// (BrowserHibernationSetting "moderate"), so at 500 tabs an awake hidden tab is a state the app never holds.
const FREEZE_TABS = FREEZE || argv.includes("--freeze-tabs");
const SETTLE_MS = Number(flag("--settle") ?? 20_000);
// Extra Chrome switches, comma-separated (e.g. --disable-features=IntensiveWakeUpThrottling), for experiments.
const CHROME_ARGS = (flag("--chrome-args") ?? "").split(",").filter(Boolean);
// --timer-census: count every timer callback a page runs by scheduling frame, and print the hidden pages' top sources
// after the last rung (what a hidden chat wakes for).
const TIMER_CENSUS = argv.includes("--timer-census");
// --churn-hidden: churn every chat page's list, not only the focused one's. In the app each agent page has its own
// daemon connection and hears every change; here each mock is its own daemon, so hidden chats otherwise hear none.
// Off by default to keep ladder numbers comparable.
const CHURN_HIDDEN = argv.includes("--churn-hidden");
// --alloc-profile: over each rung's first window, sample allocations of the chats' shared isolate (HeapProfiler.startSampling
// on the focused chat covers its renderer's pages): bytes/s and top sites by self size, as SIM-LADDER   alloc lines.
const ALLOC_PROFILE = argv.includes("--alloc-profile");
const JSON_OUT = flag("--json");
// --profile FILE (read above): fidelity mode. Build one scene from a running app's profile (cmux-app-profile, from
// leo-workspace tools/perf_sensor.py): agent pages, tabs, sessions, change rate, load; compare the sim's frame p95,
// keydown, script ms/s and agent renderer RSS with the app's.
// --hogs N: CPU-bound processes beside the scene (the app's machine load). Default: the profile's load per core over
// this machine's cores, at most one per core.
const HOGS = flag("--hogs");
// --frame-hz N: the display refresh the pages draw at. The app's frame_p95_ms is chatPerfCapture.ts's rAF interval p95
// on Leo's display (11-26 00:21Z: 9.2 ms, 1181 frames in 10 s, 120 Hz); headless Chrome locks 60 Hz, so the sim read 16.7
// vs 9.2, comparing displays. Chrome 157 --headless=new has no other rate: --screen-info takes none,
// HeadlessExperimental.beginFrame "wasn't found" (only chrome-headless-shell has it, and it draws hidden tabs), Xvfb
// RandR has no 120 Hz. So off 60, Chrome runs --disable-frame-rate-limit and each page's requestAnimationFrame is held
// to an N Hz vsync grid (installFrameClock): callbacks run in the first native frame at or after their tick, stamped
// with it; a frame overrunning a tick waits for the next, as a missed vsync does.
// Default: the profile's display_hz in fidelity mode, else 60 (the ladder keeps Chrome's clock; its frame ratio floors
// at 16.7 ms).
const FRAME_HZ = Number(flag("--frame-hz") ?? fromProfile("display_hz") ?? 60);
const DIR = flag("--dir") ?? path.resolve(import.meta.dir, "..");
const PROMPT = ".acpmux-composer-prompt[contenteditable='true'], .acpmux-composer-prompt [contenteditable='true']";
const VERSION = 6;
if (
  [RUNGS, AXIS_RUNGS.chats, AXIS_RUNGS.tabs, AXIS_RUNGS.workspaces].some(
    (rungs) => rungs.length !== 3 || rungs.some((n) => !Number.isInteger(n) || n < 1) || new Set(rungs).size !== 3,
  )
) {
  console.error("usage: --rungs LOW,MID,TOP (three distinct counts, e.g. 1,10,100)");
  process.exit(2);
}
if (process.platform !== "linux") {
  console.error("sim-ladder: Linux only (renderer CPU and memory from /proc)");
  process.exit(2);
}

const ticksPerSecond = 100; // USER_HZ on every Linux the runners have.
function childrenOf(): Map<number, number[]> {
  const children = new Map<number, number[]>();
  for (const entry of fs.readdirSync("/proc")) {
    if (!/^\d+$/.test(entry)) continue;
    try {
      const stat = fs.readFileSync(`/proc/${entry}/stat`, "utf8");
      const parent = Number(stat.slice(stat.lastIndexOf(")") + 2).split(" ")[1]);
      children.set(parent, [...(children.get(parent) ?? []), Number(entry)]);
    } catch {
      // Gone between the listing and the read.
    }
  }
  return children;
}
function renderers(root: number): number[] {
  const children = childrenOf();
  const out: number[] = [];
  const walk = (pid: number) => {
    for (const child of children.get(pid) ?? []) {
      try {
        if (fs.readFileSync(`/proc/${child}/cmdline`, "utf8").includes("--type=renderer")) out.push(child);
      } catch {
        // Gone.
      }
      walk(child);
    }
  };
  walk(root);
  return out;
}
function cpuTicks(pid: number, file = `/proc/${pid}/stat`): number {
  try {
    const stat = fs.readFileSync(file, "utf8");
    const fields = stat.slice(stat.lastIndexOf(")") + 2).split(" ");
    return Number(fields[11]) + Number(fields[12]);
  } catch {
    return 0;
  }
}
/// CPU ticks per thread name (/proc/PID/task/TID/comm) over the renderers: where a rung's CPU goes.
function threadTicks(pids: number[]): Map<string, number> {
  const out = new Map<string, number>();
  for (const pid of pids) {
    let tids: string[] = [];
    try {
      tids = fs.readdirSync(`/proc/${pid}/task`);
    } catch {
      continue;
    }
    for (const tid of tids) {
      try {
        const name = fs.readFileSync(`/proc/${pid}/task/${tid}/comm`, "utf8").trim().replace(/\d+$/, "N");
        const ticks = cpuTicks(Number(tid), `/proc/${pid}/task/${tid}/stat`);
        out.set(name, (out.get(name) ?? 0) + ticks);
      } catch {
        // Gone.
      }
    }
  }
  return out;
}
function pssMB(pid: number): number {
  try {
    const rollup = fs.readFileSync(`/proc/${pid}/smaps_rollup`, "utf8");
    return Number(/^Pss:\s+(\d+) kB/m.exec(rollup)?.[1] ?? 0) / 1024;
  } catch {
    return 0;
  }
}
/// The renderers' PSS split by kind (smaps_rollup), MB, with the median renderer's.
function pssSplit(pids: number[]): string {
  const sum: Record<string, number> = {};
  const each: number[] = [];
  for (const pid of [...pids].sort((a, b) => a - b)) {
    try {
      const rollup = fs.readFileSync(`/proc/${pid}/smaps_rollup`, "utf8");
      for (const key of ["Pss", "Pss_Anon", "Pss_File", "Pss_Shmem", "Private_Dirty", "Swap"]) {
        const kb = Number(new RegExp(`^${key}:\\s+(\\d+) kB`, "m").exec(rollup)?.[1] ?? 0);
        sum[key] = (sum[key] ?? 0) + kb / 1024;
        if (key === "Pss") each.push(kb / 1024);
      }
    } catch {
      // Gone.
    }
  }
  console.log(`SIM-LADDER   pss by renderer in pid order ${each.map((v) => Math.round(v)).join(" ")}`);
  each.sort((a, b) => a - b);
  const fmt = Object.entries(sum).map(([k, v]) => `${k} ${Math.round(v)}`);
  return `${fmt.join(", ")} | renderer pss min/median/max ${each
    .map((v) => Math.round(v * 10) / 10)
    .filter((_, i) => i === 0 || i === Math.floor(each.length / 2) || i === each.length - 1)
    .join("/")}`;
}
const p95 = (xs: number[]) => {
  const s = [...xs].sort((a, b) => a - b);
  return s.length ? s[Math.min(s.length - 1, Math.floor((s.length - 1) * 0.95))]! : 0;
};

/// A browser tab's stand-in site: a few thousand nodes, a ticking clock, an animation and a few MB of heap.
const SITE_HTML = `<!doctype html><meta charset=utf-8><title>site</title>
<style>.spin{width:40px;height:40px;background:#48f;animation:s 1s linear infinite}@keyframes s{to{transform:rotate(1turn)}}</style>
<div class=spin></div><div id=clock></div><div id=feed></div>
<script>
const feed = document.getElementById("feed");
for (let i = 0; i < 1500; i += 1) { const p = document.createElement("p"); p.textContent = "Item " + i + " lorem ipsum dolor"; feed.append(p); }
window.__keep = Array.from({ length: 40000 }, (_, i) => ({ i, s: "row " + i }));
setInterval(() => { document.getElementById("clock").textContent = new Date().toISOString(); }, 250);
</script>`;

/// A Chrome of this bench's own (a descendant, so its renderers are ours to read), DevTools endpoint from stderr: the
/// installed Chrome in new headless mode; the headless shell only where none is installed. The shell
/// (browsers.ts headlessShell, exported by ensure-system-chrome.sh) has no window to put a tab behind, so every page
/// reads "visible" and keeps drawing (chrome-headless-shell 157.0.8103.78: a background tab read visible at 19 frames in
/// 300 ms; Chrome 157 --headless=new read hidden at 0). With the shell first, perf cron runs since 2026-11-25 08:54Z
/// ended "sim-ladder: chats #N reads visible ..., not hidden" (run 45643103662 job 139309163781) and NOW's
/// sim_ladder/sim_fidelity rows stopped at 02:20Z.
async function launchChrome(): Promise<{
  browser: Browser;
  close: () => Promise<void>;
}> {
  const chrome = Bun.which("google-chrome") || Bun.which("google-chrome-stable");
  const shell = chrome ? undefined : headlessShell();
  const exe = chrome || shell;
  if (!exe)
    throw new Error(
      "sim-ladder: no Chrome (install google-chrome or the headless shell: scripts/ci/ensure-system-chrome.sh)",
    );
  const profile = fs.mkdtempSync(path.join(os.tmpdir(), "sim-ladder-"));
  // Chrome dies with this process. An abort (SIGABRT, OOM kill, `timeout -s KILL`) skips close() below; a tabs 50/200/500
  // run aborted at x200 left 348 Chrome processes holding 26 GB and the session's pids cap, so later forks failed.
  // setpriv's death signal reaches the browser process; renderers exit when its IPC closes. Bun.spawn forks from the main
  // thread, which lives as long as the process, so the signal fires only when the bench is gone.
  const setpriv = Bun.which("setpriv");
  const proc = Bun.spawn(
    [
      ...(setpriv ? [setpriv, "--pdeathsig", "KILL"] : []),
      exe,
      ...(shell ? [] : ["--headless=new"]),
      "--remote-debugging-port=0",
      `--user-data-dir=${profile}`,
      "--no-first-run",
      "--no-default-browser-check",
      "--window-size=1100,820",
      "--process-per-site",
      "--host-resolver-rules=MAP *.test 127.0.0.1",
      // A page hidden past 5 min gets timers cut to one wake-up a minute. Rungs load over minutes, so x100's early chats were
      // throttled and x10's not, and the ratio read page age. Off, every rung measures freshly hidden pages: the worst case,
      // a chat Leo just left.
      // SpareRendererForSitePerProcess: Chrome's warm spare renderer is taken by a new tab, so a rung's first tabs added no
      // renderer (x1 to x10: 9 tabs, 7 renderers) and the low PSS slope read 13.9 MB a tab vs 16.4 at the top. Off, each tab
      // starts its own renderer.
      "--disable-features=IntensiveWakeUpThrottling,SpareRendererForSitePerProcess",
      // Ubuntu 24.04 runners restrict unprivileged user namespaces with AppArmor, so Chrome's sandbox cannot start and Chrome
      // exits before printing a DevTools endpoint (web-ui-ladder/fidelity `exit 1` on the perf cron, run 45408142192). The
      // bench loads only its own local pages; other Playwright launches pass the same flag. (#54319 added it; a conflict
      // resolution in #52348/#54537 dropped it.)
      "--no-sandbox",
      // A refresh other than 60 Hz: uncapped begin frames, which installFrameClock holds to FRAME_HZ.
      ...(FRAME_HZ !== 60 ? ["--disable-frame-rate-limit"] : []),
      ...CHROME_ARGS,
      "about:blank",
    ],
    { stdout: "ignore", stderr: "pipe" },
  );
  const reader = proc.stderr.getReader();
  let text = "";
  const deadline = Date.now() + 30_000;
  let ws: string | undefined;
  while (!ws && Date.now() < deadline) {
    const { value, done } = await reader.read();
    if (done) break;
    text += new TextDecoder().decode(value);
    ws = /DevTools listening on (ws:\/\/\S+)/.exec(text)?.[1];
  }
  if (!ws) {
    proc.kill();
    throw new Error(`sim-ladder: Chrome printed no DevTools endpoint: ${text.slice(-400)}`);
  }
  // Keep draining stderr so Chrome never blocks on a full pipe.
  void (async () => {
    while (!(await reader.read()).done);
  })().catch(() => undefined);
  const browser = await chromium.connectOverCDP(ws, { noDefaults: true });
  return {
    browser,
    close: async () => {
      await browser.close().catch(() => undefined);
      proc.kill();
      await proc.exited;
      fs.rmSync(profile, { recursive: true, force: true });
    },
  };
}

/// An `hz` display's frame clock for a page of a Chrome run with --disable-frame-rate-limit (FRAME_HZ above), on a grid
/// of vsync ticks every 1000/hz ms of page time. A requestAnimationFrame made while idle takes the next tick; one made
/// inside a frame takes the first tick after that frame's callbacks end, so an overrunning frame waits for the next
/// tick, as a missed vsync does. A frame's callbacks run together in the first native frame at or after their tick and
/// get the last tick at or before the run time as timestamp (so a native frame a period late still shows). Between
/// ticks it sleeps on a timer to ~1 ms before the tick, then takes native frames until one lands on it, so the uncapped
/// compositor draws about hz times a second, not thousands. A hidden page gets no native frame and draws nothing, as
/// with Chrome's own clock.
function installFrameClock(hz: number) {
  const period = 1000 / hz;
  // First tick at or after `at`; the 1 us leeway keeps a time that is a tick up to float error on it.
  const tickAtOrAfter = (at: number) => Math.ceil(at / period - 1e-3) * period;
  const nativeFrame = window.requestAnimationFrame.bind(window);
  const setTimer = window.setTimeout.bind(window);
  let callbacks = new Map<number, FrameRequestCallback>();
  let lastId = 0;
  let target = -1; // the tick the waiting callbacks take; -1: none waiting
  let running = false;
  // Uncapped Chrome draws back to back only while frames have damage; an undamaged frame drops it to a ~17 ms timer (rAF
  // with no change: 17.4 ms apart under --disable-frame-rate-limit, with a change 0.1 ms). A display's vsync ticks
  // regardless, so each native frame changes one pixel's colour (fixed 1x1 box, alpha 1-2%, under every click), putting
  // the page's frames on the clock's ticks.
  let pixel: HTMLElement | undefined;
  let shade = false;
  const damage = () => {
    if (!pixel) {
      pixel = document.createElement("div");
      pixel.setAttribute("aria-hidden", "true");
      pixel.style.cssText = "position:fixed;left:0;top:0;width:1px;height:1px;pointer-events:none;z-index:2147483647";
      document.documentElement.append(pixel);
    }
    shade = !shade;
    pixel.style.backgroundColor = shade ? "rgba(0,0,0,0.02)" : "rgba(0,0,0,0.01)";
  };
  // The clock reads performance.now() when a native frame runs, not its timestamp: after a sleep the timestamp is the
  // begin frame's, possibly from before it (run at 24.1 ms, stamped 18.0). Native delivery latency never moves the
  // target: letting a late native frame skip its tick never caught up once delivery ran 2 ms late, freezing the frames.
  const wait = () => {
    const ahead = target - performance.now() - 1;
    if (ahead > 1) setTimer(() => nativeFrame(frame), ahead);
    else nativeFrame(frame);
  };
  const frame = () => {
    damage();
    const at = performance.now();
    if (at < target) {
      wait();
      return;
    }
    const stamp = Math.max(target, Math.floor(at / period + 1e-3) * period);
    target = -1;
    const due = callbacks;
    callbacks = new Map();
    running = true;
    for (const callback of due.values()) {
      try {
        callback(stamp);
      } catch (error) {
        reportError(error);
      }
    }
    running = false;
    // Callbacks this frame asked for take the first tick after its work.
    if (callbacks.size > 0) {
      target = tickAtOrAfter(performance.now() + 1e-3);
      wait();
    }
  };
  window.requestAnimationFrame = (callback) => {
    lastId += 1;
    callbacks.set(lastId, callback);
    if (target < 0 && !running) {
      target = tickAtOrAfter(performance.now());
      wait();
    }
    return lastId;
  };
  window.cancelAnimationFrame = (id: number) => {
    callbacks.delete(id);
  };
}

/// Chromium's own page visibility: a hidden page reads "hidden" and draws no frame.
const visibility = (page: Page) =>
  page.evaluate(
    () =>
      new Promise<[string, number]>((resolve) => {
        let frames = 0;
        requestAnimationFrame(() => (frames += 1));
        setTimeout(() => resolve([document.visibilityState, frames]), 300);
      }),
  );

type Item = { page: Page; cdp: CDPSession; awake: boolean };

/// Waits for renderers to settle after a rung loads (compile, GC and decode bursts last seconds; chats x10 read 208
/// ms/s mid-burst vs 86 at x100): until two 1 s readings agree within 25% (or 5 ms/s), at most SETTLE_MS. Returns whether
/// they did.
async function settle(rootPid: number, focused: Page): Promise<boolean> {
  const deadline = Date.now() + SETTLE_MS;
  let last = -1;
  while (Date.now() < deadline) {
    const pids = renderers(rootPid);
    const t0 = pids.reduce((sum, pid) => sum + cpuTicks(pid), 0);
    await focused.waitForTimeout(1000);
    const now = ((pids.reduce((sum, pid) => sum + cpuTicks(pid), 0) - t0) / ticksPerSecond) * 1000;
    if (last >= 0 && Math.abs(now - last) <= Math.max(5, 0.25 * Math.max(now, last))) return true;
    last = now;
  }
  return false;
}

type AllocNode = {
  callFrame: { functionName: string; url: string; lineNumber: number };
  selfSize: number;
  children: AllocNode[];
};
/// A sampled allocation profile as bytes per second and top sites, each keyed by its frame plus the two above it, so a
/// shared site (JSON.parse) is told apart by caller.
function printAllocations(profile: { head: AllocNode }, secs: number): void {
  const sites = new Map<string, number>();
  let total = 0;
  const name = (node: AllocNode) =>
    `${node.callFrame.functionName || "(anon)"}@${node.callFrame.url.split("/").pop()?.split("?")[0] ?? ""}:${node.callFrame.lineNumber + 1}`;
  const walk = (node: AllocNode, stack: string[]) => {
    const here = [...stack, name(node)];
    if (node.selfSize > 0) {
      total += node.selfSize;
      const key = here.slice(-3).reverse().join(" < ");
      sites.set(key, (sites.get(key) ?? 0) + node.selfSize);
    }
    for (const child of node.children) walk(child, here);
  };
  walk(profile.head, []);
  console.log(`SIM-LADDER   alloc ${Math.round(total / 1024 / secs)} KB/s sampled over ${secs.toFixed(1)} s`);
  for (const [key, bytes] of [...sites].sort((a, b) => b[1] - a[1]).slice(0, 25))
    console.log(`SIM-LADDER   alloc ${Math.round(bytes / 1024 / secs)} KB/s ${key}`);
}

/// The last rung's load collection (renderer CPU ms), for the final summary.
let lastLoadMs = 0;
/// The last measure()'s standard errors, ms/s, by metric: cycles' jackknife, or fixed windows' spread over sqrt(n).
let lastSe: Partial<Record<Metric, number>> = {};
/// The last measure()'s whole collection cycles (null: fixed-window rung).
let lastCycles: number | null = null;
/// Whether the last measure()'s cycle rates came from cycleEstimate (under MIN_CYCLES closed cycles).
let lastEstimated = false;
/// How long the last measure() traced collections, ms (0: fixed-window rung).
let lastTraceMs = 0;

const libc = dlopen("libc.so.6", {
  clock_gettime: { args: [FFIType.i32, FFIType.ptr], returns: FFIType.i32 },
});
const clockBuf = new BigInt64Array(2);
/// CLOCK_MONOTONIC in microseconds, the clock of Chrome's Linux trace timestamps.
function monoUs(): number {
  libc.symbols.clock_gettime(1, ptr(clockBuf));
  return Number(clockBuf[0]) * 1e6 + Number(clockBuf[1]) / 1e3;
}

/// Traces V8 (category "v8": MajorGC has the pause's start, length, heap) in 15 s segments until the largest heap's
/// renderer has ended GC_CYCLES + 1 major collections, or the deadline (performance.now()). Chrome returns trace events
/// only when a trace ends, hence segments; a collection in the gap between two is missed, which moves no rate (taken
/// over whole cycles between the first and last end seen).
async function traceMajorGcs(
  browserCdp: CDPSession,
  deadline: number,
  enough: (steadyEnds: number[]) => boolean = () => true,
) {
  const startUs = monoUs();
  const events: { pid: number; ts: number; dur: number; heapBefore: number }[] = [];
  const onData = (e: { value: Record<string, any>[] }) => {
    for (const ev of e.value)
      if (ev.name === "MajorGC" && ev.ph === "X")
        events.push({ pid: ev.pid, ts: ev.ts, dur: ev.dur ?? 0, heapBefore: ev.args?.usedHeapSizeBefore ?? 0 });
  };
  browserCdp.on("Tracing.dataCollected", onData as any);
  try {
    for (;;) {
      await browserCdp.send("Tracing.start", {
        traceConfig: { includedCategories: ["v8"], recordMode: "recordAsMuchAsPossible" },
        transferMode: "ReportEvents",
      });
      await new Promise((resolve) => setTimeout(resolve, Math.max(0, Math.min(15_000, deadline - performance.now()))));
      const complete = new Promise((resolve) => browserCdp.once("Tracing.tracingComplete", resolve));
      await browserCdp.send("Tracing.end");
      await complete;
      const found = majorGcEnds(events);
      // GC_CYCLES steady cycles: early ones after the forced collection don't count (ladderRatio.ts steadyStart).
      // Past them, more whole cycles while the rate's error is over the rung's target (enough), up to the deadline.
      const steady = found.ends.slice(steadyStart(found.ends));
      if ((steady.length >= GC_CYCLES + 1 && enough(steady)) || performance.now() >= deadline) return found;
      // Even the shortest cycles still to come (as long as the longest seen) end past the deadline: the rung cannot
      // resolve, so it stops and leaves its time to the next rung.
      const nowUs = monoUs();
      const earliest = cyclesEarliestEnd(steady, startUs, nowUs, GC_CYCLES);
      if (steady.length < GC_CYCLES + 1 && earliest > nowUs + (deadline - performance.now()) * 1000) {
        console.log(
          `SIM-LADDER   ${steady.length ? steady.length - 1 : 0} whole gc cycle(s) in ${((nowUs - startUs) / 1e6).toFixed(0)} s: ${GC_CYCLES} cannot close before ${((nowUs - startUs) / 1e6 + (deadline - performance.now()) / 1000).toFixed(0)} s (earliest ${((earliest - startUs) / 1e6).toFixed(0)} s); stopping`,
        );
        return found;
      }
    }
  } finally {
    browserCdp.off("Tracing.dataCollected", onData as any);
  }
}
const loadMs: Record<string, number> = {};

async function measure(
  rootPid: number,
  items: Item[],
  focused: Page,
  browserCdp: CDPSession,
  cycles = false,
  capMs = CYCLE_CAP_MS,
  rung = RUNGS[RUNGS.length - 1]!,
  rungs = RUNGS,
): Promise<Sample> {
  // Loading leaves garbage (seeded chats' parse/render temporaries: x50 held 1.8-2.2 GB live vs 855 MB after a collection)
  // that V8 collects on its own schedule: a 4-6 s major collection of ThreadPoolForeground CPU hit x50's window in every
  // run (610, 658, 326, 794 ms/s), a load cost read as steady state. Collect first, once per isolate as the heap reading
  // below does, and log its cost.
  const gcPids = renderers(rootPid);
  const gcTicks0 = gcPids.reduce((sum, pid) => sum + cpuTicks(pid), 0);
  await Promise.all(
    items
      .filter((item, index) => index === 0 || item.page.url() !== items[0]!.page.url())
      .map((item) =>
        Promise.race([
          item.cdp.send("HeapProfiler.collectGarbage").catch(() => undefined),
          new Promise((resolve) => setTimeout(resolve, 20_000)),
        ]),
      ),
  );
  lastLoadMs = Math.round(((gcPids.reduce((sum, pid) => sum + cpuTicks(pid), 0) - gcTicks0) / ticksPerSecond) * 1000);
  console.log(`SIM-LADDER   load collection ${lastLoadMs} ms of renderer CPU`);
  const settled = await settle(rootPid, focused);
  if (!settled) console.log(`SIM-LADDER   not settled in ${SETTLE_MS} ms`);
  const pids = renderers(rootPid);
  // No renderer found is a broken walk (foreign Chrome, unreadable /proc), never a free rung.
  if (pids.length < 1) throw new Error("sim-ladder: the renderer walk found no renderer under this process");
  const awake = items.filter((item) => item.awake);
  const script = async () => {
    const all = await Promise.all(
      awake.map((item) =>
        Promise.race([
          item.cdp.send("Performance.getMetrics"),
          new Promise<null>((resolve) => setTimeout(() => resolve(null), 3000)),
        ]),
      ),
    );
    return all.reduce((sum, m) => sum + (m?.metrics.find((x) => x.name === "ScriptDuration")?.value ?? 0), 0);
  };
  const cpuNow = () => (pids.reduce((sum, pid) => sum + cpuTicks(pid), 0) / ticksPerSecond) * 1000;
  // Cumulative readings on CLOCK_MONOTONIC (us), Chrome's trace clock: renderer CPU ms every 100 ms, awake pages'
  // ScriptDuration (ms) every SCRIPT_SAMPLE_MS. Rates are read between any two moments: fixed windows or whole-cycle ends.
  const cpuT: number[] = [];
  const cpuV: number[] = [];
  const scriptT: number[] = [];
  const scriptV: number[] = [];
  const sampleCpu = () => {
    cpuT.push(monoUs());
    cpuV.push(cpuNow());
  };
  const sampleScript = async () => {
    const from = monoUs();
    const value = await script();
    scriptT.push((from + monoUs()) / 2);
    scriptV.push(value * 1000);
  };
  const threads0 = threadTicks(pids);
  await sampleScript();
  sampleCpu();
  const t0 = performance.now();
  const start = cpuT[0]!;
  const cpuTimer = setInterval(sampleCpu, 100);
  let scriptOn = true;
  const scriptLoop = (async () => {
    while (scriptOn) {
      await new Promise((resolve) => setTimeout(resolve, SCRIPT_SAMPLE_MS));
      if (scriptOn) await sampleScript();
    }
  })();
  await focused.evaluate(() => {
    const w = window as any;
    w.__slFrames = [];
    w.__slOn = true;
    let last = performance.now();
    const tick = (now: number) => {
      if (!w.__slOn) return;
      w.__slFrames.push(now - last);
      last = now;
      requestAnimationFrame(tick);
    };
    requestAnimationFrame((now) => {
      last = now;
      requestAnimationFrame(tick);
    });
  });
  // Once-a-second trace: renderer CPU ms, its ThreadPoolForeground share (V8's parallel GC workers), and the focused
  // isolate's JS heap in MB. A burst with a heap drop is a major collection.
  const trace: string[] = [];
  let tracing = true;
  const sampler = (async () => {
    let lastTicks = cpuNow();
    let lastPool = threadTicks(pids).get("ThreadPoolForeg") ?? 0;
    while (tracing) {
      await new Promise((resolve) => setTimeout(resolve, 1000));
      const nowMs = cpuNow();
      const pool = threadTicks(pids).get("ThreadPoolForeg") ?? 0;
      const heapNow = await Promise.race([
        items[0]!.cdp
          .send("Performance.getMetrics")
          .then((m) => Math.round((m.metrics.find((x) => x.name === "JSHeapUsedSize")?.value ?? 0) / 1048576))
          .catch(() => -1),
        new Promise<number>((resolve) => setTimeout(() => resolve(-1), 500)),
      ]);
      trace.push(
        `${Math.round(nowMs - lastTicks)}/${Math.round(((pool - lastPool) / ticksPerSecond) * 1000)}/${heapNow}`,
      );
      lastTicks = nowMs;
      lastPool = pool;
    }
  })();
  if (ALLOC_PROFILE) await items[0]!.cdp.send("HeapProfiler.enable");
  if (ALLOC_PROFILE) await items[0]!.cdp.send("HeapProfiler.startSampling", { samplingInterval: 16384 });
  // The focused chat's frames over the first window.
  await focused.waitForTimeout(WINDOW_MS);
  const frames = (await focused.evaluate(() => {
    const w = window as any;
    w.__slOn = false;
    return w.__slFrames as number[];
  })) as number[];
  const frameSecs = (performance.now() - t0) / 1000;
  const sorted = [...frames].sort((a, b) => a - b);
  console.log(
    `SIM-LADDER   frames ${frames.length} at ${FRAME_HZ} Hz in ${frameSecs.toFixed(1)} s | interval p50 ${sorted[Math.floor((sorted.length - 1) / 2)]?.toFixed(1)} p95 ${p95(frames).toFixed(1)} max ${sorted.at(-1)?.toFixed(1)} ms`,
  );
  if (ALLOC_PROFILE)
    printAllocations((await items[0]!.cdp.send("HeapProfiler.stopSampling")).profile, (performance.now() - t0) / 1000);
  // The chats axis runs until GC_CYCLES whole cycles of the shared heap end (at most CYCLE_CAP_MS); the rest run
  // CPU_WINDOWS windows.
  let gc: { pid: number | null; ends: number[]; heaps: number[] } = { pid: null, ends: [], heaps: [] };
  if (cycles) {
    // Past GC_CYCLES, more whole cycles while the CPU rate's error is over rungSeTarget, as the tabs axis adds windows:
    // three cycles read chats cpu_window to an interval of -0.44 .. 1.24 on the perf cron (cmux-need-quiet-m,
    // 2026-11-30 02:17Z, both marginals 0.03 and 0.20 ms/s per chat under the 0.5 floor), the judged number of
    // goal sim-fidelity-flat-ladder-500-tabs (<= 1.1). Bounded by the rung's capMs, as before.
    const seTarget = rungSeTarget("cpu_window_ms_per_s", rungs, rung);
    let logged = 0;
    gc = await traceMajorGcs(browserCdp, t0 + capMs, (steady) => {
      const cpu = cycleRate(steady, cpuT, cpuV);
      const se = cpu?.se == null ? null : cpu.se * 1e6;
      if (se === null || se <= seTarget) return true;
      if (cpu!.cycles !== logged)
        console.log(
          `SIM-LADDER   cpu se ${se.toFixed(1)} ms/s over ${cpu!.cycles} whole gc cycles, over its ${seTarget.toFixed(1)}: one more`,
        );
      logged = cpu!.cycles;
      return false;
    });
    lastTraceMs = performance.now() - t0;
    const from = steadyStart(gc.ends);
    if (from > 0)
      console.log(
        `SIM-LADDER   left out ${from} early cycle(s) after the forced collection (major gc ends at ${gc.ends
          .slice(0, from + 1)
          .map((t) => ((t - start) / 1e6).toFixed(1))
          .join(", ")} s; heaps ${gc.heaps
          .slice(0, from + 1)
          .map((h) => Math.round(h / 1048576))
          .join(", ")} MB)`,
      );
    gc = { pid: gc.pid, ends: gc.ends.slice(from), heaps: gc.heaps.slice(from) };
  } else {
    await focused.waitForTimeout(Math.max(0, CPU_WINDOWS * WINDOW_MS - (performance.now() - t0)));
    // Past CPU_WINDOWS, add three windows at a time while their mean's or least's standard error exceeds the rung's
    // target (FLOOR is the same for cpu_ms_per_s and cpu_window_ms_per_s, so is the target), up to
    // CPU_WINDOWS_MAX: a noisier runner reads longer instead of reading noise as a ratio.
    const target = rungSeTarget("cpu_window_ms_per_s", rungs, rung);
    for (let n = CPU_WINDOWS; n < CPU_WINDOWS_MAX; n += 3) {
      const t = cpuT.slice();
      const v = cpuV.slice();
      const w = Array.from(
        { length: n },
        (_, i) =>
          ((interpolate(t, v, start + (i + 1) * WINDOW_MS * 1000) - interpolate(t, v, start + i * WINDOW_MS * 1000)) *
            1e6) /
          (WINDOW_MS * 1000),
      );
      const se = windowsShort(w, target);
      if (!se.short) break;
      console.log(
        `SIM-LADDER   cpu se ${se.mean.toFixed(1)} (mean) / ${se.least?.toFixed(1) ?? "?"} (least) ms/s over ${n} windows, over its ${target.toFixed(1)}: 3 more`,
      );
      await focused.waitForTimeout(Math.max(0, (n + 3) * WINDOW_MS - (performance.now() - t0)));
    }
  }
  scriptOn = false;
  clearInterval(cpuTimer);
  await scriptLoop;
  sampleCpu();
  await sampleScript();
  tracing = false;
  await sampler;
  const end = cpuT[cpuT.length - 1]!;
  const secs = (end - start) / 1e6;
  console.log(`SIM-LADDER   per-second cpu ms / pool ms / js heap MB: ${trace.join(" ")}`);
  const threads = [...threadTicks(pids)]
    .map(([name, t]) => [name, Math.round((((t - (threads0.get(name) ?? 0)) / ticksPerSecond) * 1000) / secs)] as const)
    .filter(([, ms]) => ms > 0)
    .sort((a, b) => b[1] - a[1])
    .slice(0, 6);
  // One renderer's pages share one V8 isolate, so the focused page's heap is the shared heap.
  const heap = (await items[0]!.cdp.send("Performance.getMetrics")).metrics;
  const heapMB = (name: string) => Math.round((heap.find((m) => m.name === name)?.value ?? 0) / 1048576);
  console.log(
    `SIM-LADDER   threads ms/s ${threads.map(([n, ms]) => `${n} ${ms}`).join(", ")} | js heap ${heapMB("JSHeapUsedSize")}/${heapMB("JSHeapTotalSize")} MB`,
  );
  // Fixed windows off the CPU timeline: the run cut into WINDOW_MS windows (profile mode: first window in thirds). The
  // least is cpu_ms_per_s (other runner load only adds CPU); spread over sqrt(n) is the fixed-window mean's standard error.
  const windowsOf = (from: number, to: number, lengthUs: number) => {
    const out: number[] = [];
    for (let a = from; a + lengthUs <= to + 1; a += lengthUs)
      out.push(((interpolate(cpuT, cpuV, a + lengthUs) - interpolate(cpuT, cpuV, a)) * 1e6) / lengthUs);
    return out;
  };
  const windows = windowsOf(start, end, WINDOW_MS * 1000);
  const thirds = windowsOf(start, start + WINDOW_MS * 1000, (WINDOW_MS * 1000) / 3);
  const avg = windows.reduce((sum, w) => sum + w, 0) / Math.max(1, windows.length);
  const sd = Math.sqrt(windows.reduce((sum, w) => sum + (w - avg) ** 2, 0) / Math.max(1, windows.length - 1));
  const windowSe = sd / Math.sqrt(Math.max(1, windows.length));
  // cpu_ms_per_s is the least window (profile mode: least third), so its error is the least's, not the mean's.
  const leastOf = CPU_WINDOWS > 3 || cycles ? windows : thirds;
  const leastErr = leastSe(leastOf);
  const least = leastErr === null ? {} : { cpu_ms_per_s: leastErr };
  const meanAll = ((cpuV[cpuV.length - 1]! - cpuV[0]!) * 1e6) / (end - start);
  const scriptAll = ((scriptV[scriptV.length - 1]! - scriptV[0]!) * 1e6) / (scriptT[scriptT.length - 1]! - scriptT[0]!);
  console.log(
    `SIM-LADDER   cpu windows ms/s ${windows.map(Math.round).join(", ")} | mean ${Math.round(meanAll)} +- ${windowSe.toFixed(1)} (se), least ${Math.round(Math.min(...leastOf))} +- ${leastErr === null ? "?" : leastErr.toFixed(1)} over ${secs.toFixed(0)} s`,
  );
  let cpuRate =
    CPU_WINDOWS > 3 || cycles ? meanAll : [...windows].sort((a, b) => a - b)[Math.floor(windows.length / 2)]!;
  let scriptRate = scriptAll;
  lastSe = { cpu_window_ms_per_s: windowSe, ...least };
  lastCycles = null;
  lastEstimated = false;
  if (cycles) {
    // Whole cycles: first major collection's end to the last, each collection counted once. Under one whole cycle in the
    // cap, the whole run's mean stands, with its windows' error.
    const cpu = cycleRate(gc.ends, cpuT, cpuV);
    const scr = cycleRate(gc.ends, scriptT, scriptV);
    lastCycles = cpu?.cycles ?? 0;
    if (cpu && scr) {
      cpuRate = cpu.rate * 1e6;
      scriptRate = scr.rate * 1e6;
      // Under MIN_CYCLES closed cycles the rate has no meaningful error: report none, not the windows'.
      const enough = cpu.cycles >= MIN_CYCLES;
      lastSe = {
        ...least,
        ...(enough && cpu.se !== null ? { cpu_window_ms_per_s: cpu.se * 1e6 } : {}),
        ...(enough && scr.se !== null ? { script_ms_per_s: scr.se * 1e6 } : {}),
      };
      // Under MIN_CYCLES: the cost per closed cycle plus the open tail, its interval over the collection still owed
      // (ladderRatio.ts cycleEstimate). Low confidence, but a bounded reading, never a floored ratio.
      const cpuEst = enough ? null : cycleEstimate(gc.ends, cpuT, cpuV, end);
      const scrEst = enough ? null : cycleEstimate(gc.ends, scriptT, scriptV, scriptT[scriptT.length - 1]!);
      if (cpuEst && scrEst) {
        lastEstimated = true;
        console.log(
          `SIM-LADDER   cost per cycle (low confidence, ${cpu.cycles} closed): cpu ${(cpuEst.low * 1e6).toFixed(1)} .. ${(cpuEst.high * 1e6).toFixed(1)} ms/s over ${(cpuEst.span / 1e6).toFixed(0)} s (closed ${cpuRate.toFixed(1)}, collection ${Math.round(cpuEst.collection)} ms owed), script ${(scrEst.low * 1e6).toFixed(1)} .. ${(scrEst.high * 1e6).toFixed(1)}`,
        );
        cpuRate = cpuEst.rate * 1e6;
        scriptRate = scrEst.rate * 1e6;
        lastSe = { ...least, cpu_window_ms_per_s: cpuEst.se * 1e6, script_ms_per_s: scrEst.se * 1e6 };
      }
      console.log(
        `SIM-LADDER   whole gc cycles ${cpu.cycles} over ${(cpu.span / 1e6).toFixed(1)} s (renderer ${gc.pid}, major gc ends at ${gc.ends.map((t) => ((t - start) / 1e6).toFixed(1)).join(", ")} s): cpu ${cpuRate.toFixed(1)} +- ${lastSe.cpu_window_ms_per_s === undefined ? "?" : lastSe.cpu_window_ms_per_s.toFixed(1)} ms/s (per cycle ${cpu.perCycle.map((r) => Math.round(r * 1e6)).join(", ")}), script ${scriptRate.toFixed(1)} +- ${lastSe.script_ms_per_s === undefined ? "?" : lastSe.script_ms_per_s.toFixed(1)} ms/s, cap ${(capMs / 1000).toFixed(0)} s`,
      );
      // Each closed cycle's CPU against the heap its closing collection started from: cost per cycle growing faster than the
      // heap is the collector's superlinearity, not the measure's.
      console.log(
        `SIM-LADDER   cycle cpu ms vs heap MB: ${cpu.perCycle
          .map((r, i) => `${Math.round(r * (gc.ends[i + 1]! - gc.ends[i]!))}/${Math.round(gc.heaps[i + 1]! / 1048576)}`)
          .join(" ")}`,
      );
    } else {
      console.log(
        `SIM-LADDER   whole gc cycles 0: ${gc.ends.length} major gc end(s) in ${secs.toFixed(0)} s (cap ${capMs / 1000} s); the run's mean stands`,
      );
      // One collection end and none after it: its own collection is the cost the open cycle still owes.
      const cpuEst = cycleEstimate(gc.ends, cpuT, cpuV, end);
      const scrEst = cycleEstimate(gc.ends, scriptT, scriptV, scriptT[scriptT.length - 1]!);
      if (cpuEst && scrEst) {
        lastEstimated = true;
        console.log(
          `SIM-LADDER   cost per cycle (low confidence, 0 closed): cpu ${(cpuEst.low * 1e6).toFixed(1)} .. ${(cpuEst.high * 1e6).toFixed(1)} ms/s over ${(cpuEst.span / 1e6).toFixed(0)} s (collection ${Math.round(cpuEst.collection)} ms owed), script ${(scrEst.low * 1e6).toFixed(1)} .. ${(scrEst.high * 1e6).toFixed(1)}`,
        );
        cpuRate = cpuEst.rate * 1e6;
        scriptRate = scrEst.rate * 1e6;
        lastSe = { ...least, cpu_window_ms_per_s: cpuEst.se * 1e6, script_ms_per_s: scrEst.se * 1e6 };
      }
    }
  }
  // Memory after a full collection: what pages keep, not growth since the last GC (chats x100 read 4583 MB in one run, 5331
  // in the next, same pages).
  await Promise.all(
    // One collection per renderer: chats share one isolate (the focused chat's), each tab has its own.
    items
      .filter((item, index) => index === 0 || item.page.url() !== items[0]!.page.url())
      .map((item) =>
        Promise.race([
          item.cdp.send("HeapProfiler.collectGarbage").catch(() => undefined),
          new Promise((resolve) => setTimeout(resolve, 10_000)),
        ]),
      ),
  );
  // Heap after collection, one reading per renderer (isolate), summed. A failed or timed-out read is NaN, not 0: chats
  // x200 under load1 74 read 0 MB of a 2.3 GB heap and published a -1.03 heap ratio.
  const heaps = await Promise.all(
    items
      .filter((item, index) => index === 0 || item.page.url() !== items[0]!.page.url())
      .map((item) =>
        Promise.race([
          item.cdp
            .send("Performance.getMetrics")
            .then((m) => m.metrics.find((x) => x.name === "JSHeapUsedSize")?.value ?? Number.NaN)
            .catch(() => Number.NaN),
          new Promise<number>((resolve) => setTimeout(() => resolve(Number.NaN), 3000)),
        ]),
      ),
  );
  if (heaps.some((bytes) => !Number.isFinite(bytes)))
    console.log(
      `SIM-LADDER   heap unread: ${heaps.filter((bytes) => !Number.isFinite(bytes)).length} of ${heaps.length} renderer(s) did not answer`,
    );
  console.log(`SIM-LADDER   pss split MB ${pssSplit(pids)}`);
  return {
    cpu_ms_per_s: Math.round(Math.min(...leastOf)),
    cpu_window_ms_per_s: Math.round(cpuRate),
    heap_mb: Math.round(heaps.reduce((sum, bytes) => sum + bytes, 0) / 1048576),
    script_ms_per_s: Math.round(scriptRate),
    pss_mb: Math.round(pids.reduce((sum, pid) => sum + pssMB(pid), 0)),
    frame_p95_ms: Math.round(p95(frames) * 10) / 10,
  };
}

const releases: (() => unknown)[] = [];
const port = await servePane(DIR, { unminified: argv.includes("--unminified") }, releases);
const site = Bun.serve({
  port: 0,
  hostname: "127.0.0.1",
  fetch: () => new Response(SITE_HTML, { headers: { "content-type": "text/html" } }),
});
releases.push(() => site.stop(true));
const report: Record<string, unknown> = {
  version: VERSION,
  rungs: RUNGS,
  axis_rungs: AXIS_RUNGS,
  sessions: SESSIONS,
  rows: ROWS,
  window_ms: WINDOW_MS,
  cpu_windows: CPU_WINDOWS,
  rate: RATE,
  freeze: FREEZE,
  freeze_tabs: FREEZE_TABS,
  cores: os.cpus().length,
  load1: os.loadavg()[0],
};
const ratios: Record<string, number> = {};
// The judged ratio: a metric's interval high end (ratioInterval, +-SIGMAS se) where it has one, else its point ratio.
// One run's point estimate is two noises divided (CPU_WINDOWS note: one head read 1.44, 1.01, 1.00, CI 4.0), so a lucky
// 1.0 must not read met; perf labs judge on an interval over repeats (Chromium Pinpoint, LLVM LNT). A metric no rung
// could read leaves the judged row unpublished (UNMEASURED).
const judged: Record<string, number> = {};
const unread: string[] = [];
// Cycle-read metrics (chats and workspaces cpu_window_ms_per_s, script_ms_per_s) under MIN_CYCLES closed cycles at a
// rung: no error, so no ratio is scored (ladderRatio.ts cyclesResolved).
const unresolved: string[] = [];
// Cycle-read metrics scored with a rung read by cost per cycle (cycleEstimate, under MIN_CYCLES closed cycles).
const lowConfidence: string[] = [];
// sim_ladder.ratio_max's version, one ahead of the rest: its p95 became the interval high end (point ratio is now p50),
// so the cron rebases it rather than flag a regression; later VERSION bumps keep it ahead.
const RATIO_MAX_VERSION = VERSION + 1;

/// The resident set of one process, MB.
function rssMB(pid: number): number {
  try {
    return Number(/^VmRSS:\s+(\d+) kB/m.exec(fs.readFileSync(`/proc/${pid}/status`, "utf8"))?.[1] ?? 0) / 1024;
  } catch {
    return 0;
  }
}

/// A profile's scene: pages, sessions, load. With `mix` set, runAxis builds and measures this one scene. `visible`
/// chats are shown (a window each) and stream a reply delta every `streamMs`.
type Mix = { chats: number; visible: number; tabs: number; hogs: number; streamMs: number | null };
// mainBusyPct: focused chat's renderer main thread task time over window wall time (CDP TaskDuration), %: the reading
// replay-under-load.bench.ts publishes as renderer_main_busy_pct (NOW's renderer-main-busy goal).
type Scene = { sample: Sample; agentRssMB: number; mainBusyPct: number | null; churn: boolean };

async function runAxis(axis: Axis, mix?: Mix): Promise<Scene | undefined> {
  // This axis's rungs (--tabs-rungs, --chats-rungs); the fidelity mode's mix ignores them.
  const RUNGS = AXIS_RUNGS[axis];
  const chrome = await launchChrome();
  const browser = chrome.browser;
  // The launched Chrome is our descendant and one axis runs at a time, so its renderers are ours.
  const rootPid = process.pid;
  const samples: Record<number, Sample> = {};
  const ses: Record<number, Partial<Record<Metric, number>>> = {};
  const cycleCounts: Record<number, number | null> = {};
  const estimated: Record<number, boolean> = {};
  let churn: Promise<unknown> | null = null;
  try {
    const browserCdp = await browser.newBrowserCDPSession();
    // The default context: with noDefaults, the one Playwright adds no focus emulation to.
    const context = browser.contexts()[0]!;
    // The fidelity mode lists sessions as a fleet Mac's rows (long titles, previews, peers, PRs; mockFixture.ts
    // `fleetListedSession`), like the profiled app's 3,761-row list; the ladder keeps light rows. Each page holds the first
    // page (sessionPages.ts SESSION_PAGE) and reads the rest on request, as against acpmux (`cmuxAcpmuxMockPaged`): a mock
    // answering the whole list held SESSIONS rows in every chat.
    await context.addInitScript(
      ([size, shape]) => {
        (globalThis as any).cmuxAcpmuxMockListSize = size;
        (globalThis as any).cmuxAcpmuxMockPaged = true;
        if (shape) (globalThis as any).cmuxAcpmuxMockListShape = shape;
      },
      [SESSIONS, PROFILE !== undefined ? "fleet" : null] as const,
    );
    if (FRAME_HZ !== 60) await context.addInitScript(installFrameClock, FRAME_HZ);
    if (TIMER_CENSUS)
      await context.addInitScript(() => {
        const counts: Record<string, number> = ((globalThis as any).__slTimers = {});
        const site = () => {
          const lines = (new Error().stack ?? "").split("\n").slice(3, 6);
          return lines
            .map((l) =>
              l
                .trim()
                .replace(/^at /, "")
                .replace(/\?[^:)]*/, ""),
            )
            .join(" < ");
        };
        const wrap = (name: "setTimeout" | "setInterval") => {
          const original = (globalThis as any)[name].bind(globalThis);
          (globalThis as any)[name] = (fn: unknown, ...rest: unknown[]) => {
            if (typeof fn !== "function") return original(fn, ...rest);
            const key = `${name} ${String(rest[0] ?? 0)}ms ${site()}`;
            return original(
              (...args: unknown[]) => {
                counts[key] = (counts[key] ?? 0) + 1;
                return (fn as (...a: unknown[]) => unknown)(...args);
              },
              ...rest,
            );
          };
        };
        wrap("setTimeout");
        wrap("setInterval");
      });
    const url = `http://127.0.0.1:${port}/?mock`;
    const focused = context.pages()[0] ?? (await context.newPage());
    // The first load waits on Vite's cold compile (App.tsx is over 500 KB), which on a loaded host outlasts the
    // 30 s default goto timeout; later pages hit Vite's cache.
    await focused.goto(url, { timeout: 180_000 });
    await focused.waitForFunction(() => "cmuxAcpmuxDebug" in window, null, {
      timeout: 60_000,
    });
    // `slot`: the chat's place among shown chats (0 the focused one), whose log lengths a profile lists as
    // transcript_events; a hidden chat takes the last (the sensor reads only shown chats). Without it every chat keeps
    // ROWS / 2 turns.
    const seed = async (page: Page, slot = Number.MAX_SAFE_INTEGER) => {
      const wanted = sceneTurns(TRANSCRIPT_EVENTS, slot, Math.max(1, Math.round(ROWS / 2)));
      const turns = Math.min(wanted, SEED_TURNS_MAX);
      if (turns < wanted) report.seed_capped = { wanted, seeded: turns };
      const seeded = (await page.evaluate(
        ([count, light]) => (window as any).cmuxAcpmuxDebug.loadSeed(count, { light }),
        [turns, !FULL_SEED] as const,
      )) as Record<string, any>;
      report.seed_turns = [...((report.seed_turns as number[] | undefined) ?? []), turns];
      if (seeded.error) throw new Error(`loadSeed: ${seeded.error}`);
      await page.locator(PROMPT).first().waitFor({ timeout: 60_000 });
    };
    await seed(focused, 0);
    await focused.bringToFront();
    const items: Item[] = [{ page: focused, cdp: await context.newCDPSession(focused), awake: true }];
    await items[0]!.cdp.send("Performance.enable");
    // A tab beside the focused chat, opened in front so it loads like an opening chat; refocusing the chat then hides it
    // as the app's WasHidden does.
    const tabPage = async () =>
      (
        await Promise.all([
          context.waitForEvent("page"),
          browserCdp.send("Target.createTarget", { url: "about:blank" }),
        ])
      )[0];
    const hasChurn = await focused.evaluate(() => typeof (window as any).cmuxAcpmuxDebug.sessionChurn === "function");
    report.churn = hasChurn;
    // The open workspaces, oldest first: each one's items (its chat, then its tabs).
    const workspaces: Item[][] = [];
    const add = async (index: number, kind: Axis = axis): Promise<void> => {
      if (kind === "workspaces") {
        const first = items.length;
        await add(index, "chats");
        // Tab sites past any the tabs axis uses: each workspace's tabs are their own sites, so their own renderers.
        for (let t = 0; t < WORKSPACE_TABS; t += 1) await add(100_000 + index * WORKSPACE_TABS + t, "tabs");
        workspaces.push(items.slice(first));
        while (workspaces.length > WORKSPACE_LIVE) {
          const gone = workspaces.shift()!;
          for (const item of gone) {
            items.splice(items.indexOf(item), 1);
            await item.cdp.detach().catch(() => undefined);
            await item.page.close();
          }
        }
        return;
      }
      let page: Page;
      if (kind === "chats") {
        // Same site, so --process-per-site keeps it in the focused chat's renderer.
        page = await tabPage();
        await page.goto(url);
        await page.waitForFunction(() => "cmuxAcpmuxDebug" in window, null, {
          timeout: 60_000,
        });
        await seed(page);
      } else {
        page = await tabPage();
        await page.goto(`http://t${index}.test:${site.port}/`);
      }
      const cdp = await context.newCDPSession(page);
      await cdp.send("Performance.enable");
      await focused.bringToFront();
      const [state, frames] = await visibility(page);
      if (state !== "hidden" || frames > 0)
        throw new Error(`sim-ladder: ${kind} #${index} reads ${state} at ${frames} frames, not hidden`);
      const freeze = kind === "tabs" ? FREEZE_TABS : FREEZE;
      if (freeze) await cdp.send("Page.setWebLifecycleState", { state: "frozen" }).catch(() => undefined);
      items.push({ page, cdp, awake: !freeze });
      if (CHURN_HIDDEN && kind === "chats" && hasChurn)
        void page
          .evaluate((o) => (window as any).cmuxAcpmuxDebug.sessionChurn(o), { seconds: 3600, changes_per_second: RATE })
          .catch(() => undefined);
    };
    const startChurn = (rate: number) => {
      if (hasChurn && !churn)
        churn = focused
          .evaluate((o) => (window as any).cmuxAcpmuxDebug.sessionChurn(o), {
            seconds: 3600,
            changes_per_second: rate,
            start_every: 10,
          })
          .catch(() => undefined);
    };
    if (mix) {
      for (let index = 1; index < mix.chats - (mix.visible - 1); index += 1) await add(index, "chats");
      // Tabs before other windows: a new target opens in the newest window, which focusing the chat would not hide.
      for (let index = 0; index < mix.tabs; index += 1) await add(index, "tabs");
      // Other shown chats: a window each, like the app's side-by-side chats; same site, same renderer.
      const shown: Page[] = [focused];
      for (let index = 1; index < mix.visible; index += 1) {
        const [page] = await Promise.all([
          context.waitForEvent("page"),
          browserCdp.send("Target.createTarget", { url: "about:blank", newWindow: true }),
        ]);
        await page.goto(url);
        await page.waitForFunction(() => "cmuxAcpmuxDebug" in window, null, { timeout: 60_000 });
        await seed(page, index);
        const cdp = await context.newCDPSession(page);
        await cdp.send("Performance.enable");
        items.push({ page, cdp, awake: true });
        shown.push(page);
      }
      // All chats share one renderer (--process-per-site): the app's agent renderer, the largest (a tab's holds one page).
      const agentPid = renderers(rootPid).sort((a, b) => rssMB(b) - rssMB(a))[0]!;
      await focused.bringToFront();
      startChurn(RATE);
      const states = await Promise.all(shown.map((page) => visibility(page)));
      console.log(`SIM-FIDELITY shown chats ${states.map(([state, frames]) => `${state} ${frames}`).join(", ")}`);
      const hogs = Array.from({ length: mix.hogs }, () => Bun.spawn(["yes"], { stdout: "ignore" }));
      // Each shown chat streams a reply (text deltas, a tool call every 60) through settle and the window.
      const streams =
        mix.streamMs === null
          ? []
          : shown.map((page) =>
              page
                .evaluate((o) => (window as any).cmuxAcpmuxDebug.loadRun(o), {
                  seconds: Math.ceil((SETTLE_MS + WINDOW_MS) / 1000) + 15,
                  chunk_ms: mix.streamMs,
                  scroll_speed: 0,
                })
                .catch((error: unknown) => ({ error: String(error) })),
            );
      try {
        const taskSeconds = async () => {
          const { metrics } = (await items[0]!.cdp.send("Performance.getMetrics")) as {
            metrics: { name: string; value: number }[];
          };
          return metrics.find((m) => m.name === "TaskDuration")?.value ?? null;
        };
        const taskBefore = await taskSeconds();
        const wallBefore = performance.now();
        const sample = await measure(rootPid, items, focused, browserCdp);
        const taskAfter = await taskSeconds();
        const wallMs = performance.now() - wallBefore;
        const mainBusyPct =
          taskBefore !== null && taskAfter !== null && wallMs > 0
            ? Math.round(((taskAfter - taskBefore) * 1000 * 1000) / wallMs) / 10
            : null;
        return {
          sample,
          agentRssMB: Math.round(rssMB(agentPid)),
          mainBusyPct,
          churn: hasChurn,
        };
      } finally {
        await Promise.all(streams);
        for (const hog of hogs) hog.kill();
        await Promise.all(hogs.map((hog) => hog.exited));
      }
    }
    // The chats axis counts the focused chat as first; the tabs axis counts tabs beside it.
    let count = axis === "chats" ? 1 : 0;
    // Cycle-read rungs share CYCLE_BUDGET_MS in step with their count (rungShares).
    const shares = rungShares(RUNGS, CYCLE_BUDGET_MS);
    let cycleBudgetMs = CYCLE_BUDGET_MS;
    for (const [i, rung] of RUNGS.entries()) {
      while (count < rung) {
        const startedMs = Date.now();
        try {
          await add(count);
        } catch (error) {
          // Where a ladder breaks is a result: name the item and what the browser held.
          const pids = renderers(rootPid);
          const pss = pids.map((pid) => Math.round(rssMB(pid)));
          console.log(
            `SIM-LADDER broke ${axis} #${count} on the way to x${rung} after ${Date.now() - startedMs} ms | renderers ${pids.length}, largest ${Math.max(...pss)} MB`,
          );
          throw error;
        }
        if (count % 10 === 0) console.log(`SIM-LADDER   added ${axis} #${count} in ${Date.now() - startedMs} ms`);
        count += 1;
      }
      await focused.bringToFront();
      startChurn(RATE);
      const capMs = cycleBudgetMs - shares.slice(i + 1).reduce((a, b) => a + b, 0);
      lastTraceMs = 0;
      samples[rung] = await measure(rootPid, items, focused, browserCdp, axis !== "tabs", capMs, rung, RUNGS);
      cycleBudgetMs -= Math.min(lastTraceMs, capMs);
      loadMs[`${axis}.${rung}`] = lastLoadMs;
      ses[rung] = lastSe;
      cycleCounts[rung] = lastCycles;
      estimated[rung] = lastEstimated;
      console.log(
        `SIM-LADDER ${axis} x${rung} ${JSON.stringify(samples[rung])} renderers ${renderers(rootPid).length}`,
      );
    }
    if (TIMER_CENSUS) {
      const total: Record<string, number> = {};
      for (const item of items.slice(1)) {
        const counts = (await item.page.evaluate(() => (globalThis as any).__slTimers ?? {})) as Record<string, number>;
        for (const [key, n] of Object.entries(counts)) total[key] = (total[key] ?? 0) + n;
      }
      for (const [key, n] of Object.entries(total)
        .sort((a, b) => b[1] - a[1])
        .slice(0, 15))
        console.log(`SIM-LADDER   timers ${n} ${key}`);
    }
    const [focusedState, focusedFrames] = await visibility(focused);
    report[`${axis}_focused`] = `${focusedState} ${focusedFrames}`;
  } finally {
    await chrome.close();
  }
  report[axis] = samples;
  report[`${axis}_se`] = Object.fromEntries(
    RUNGS.map((rung) => [
      rung,
      Object.fromEntries(Object.entries(ses[rung] ?? {}).map(([k, v]) => [k, Math.round(v * 10) / 10])),
    ]),
  );
  report[`${axis}_gc_cycles`] = Object.fromEntries(RUNGS.map((rung) => [rung, cycleCounts[rung] ?? null]));
  for (const metric of [...Object.keys(FLOOR), "frame_p95_ms"] as Metric[]) {
    const values = RUNGS.map((rung) => samples[rung]![metric]);
    // A rung that could not read the metric gives no ratio: "?", never a row that looks measured.
    if (values.some((value) => !Number.isFinite(value))) {
      console.log(
        `SIM-LADDER ${axis} ${metric} ${values.map((v) => (Number.isFinite(v) ? v : "?")).join(" / ")} | ratio ? (unread at a rung)`,
      );
      unread.push(`${axis}.${metric}`);
      continue;
    }
    const cycleMetric = axis !== "tabs" && (metric === "cpu_window_ms_per_s" || metric === "script_ms_per_s");
    const lowConf =
      cycleMetric &&
      !cyclesResolved(
        RUNGS.map((rung) => cycleCounts[rung]),
        MIN_CYCLES,
      );
    if (lowConf && !RUNGS.every((rung) => estimated[rung] || (cycleCounts[rung] ?? 0) >= MIN_CYCLES)) {
      console.log(
        `SIM-LADDER ${axis} ${metric} ${values.join(" / ")} | ratio UNRESOLVED (whole gc cycles ${RUNGS.map((rung) => cycleCounts[rung] ?? 0).join(" / ")}, a rung with no collection end; point ratio ${Math.round(marginalRatio(metric, RUNGS, values) * 100) / 100}, not scored)`,
      );
      unresolved.push(`${axis}.${metric}`);
      continue;
    }
    // CPU and script readings carry their standard error (cycles or windows) where every rung had one; the rest are one
    // post-collection reading.
    const se = RUNGS.every((rung) => ses[rung]?.[metric] !== undefined)
      ? RUNGS.map((rung) => ses[rung]![metric]!)
      : undefined;
    const ratio = Math.round(marginalRatio(metric, RUNGS, values) * 100) / 100;
    ratios[`${axis}.${metric}`] = ratio;
    const low = (values[1]! - values[0]!) / (RUNGS[1]! - RUNGS[0]!);
    const high = (values[2]! - values[1]!) / (RUNGS[2]! - RUNGS[1]!);
    const ci = se && metric !== "frame_p95_ms" ? ratioInterval(metric, RUNGS, values, se) : undefined;
    const r2 = (n: number) => Math.round(n * 100) / 100;
    judged[`${axis}.${metric}`] = ci ? Math.max(ratio, r2(ci.hi)) : ratio;
    if (lowConf) lowConfidence.push(`${axis}.${metric}`);
    console.log(
      `SIM-LADDER ${axis} ${metric} ${values.join(" / ")} | per item ${low.toFixed(2)} then ${high.toFixed(2)} | ratio ${ratio}` +
        (ci
          ? ` | per item +-${SIGMAS} se ${ci.low.toFixed(2)} +- ${(SIGMAS * ci.lowSe).toFixed(2)} then ${ci.high.toFixed(2)} +- ${(SIGMAS * ci.highSe).toFixed(2)}, floor ${ci.floor}, ratio in ${r2(ci.lo)} .. ${r2(ci.hi)}`
          : cycleMetric
            ? ` | ratio in ? (whole gc cycles ${RUNGS.map((rung) => cycleCounts[rung] ?? 0).join(" / ")}, under ${MIN_CYCLES} at a rung)`
            : ""),
    );
    if (ci)
      perfRow({
        name: `${ROW}.${axis}.${metric}.ratio_ci`,
        p50: r2(ci.lo),
        p95: r2(ci.hi),
        unit: "x",
        version: VERSION,
      });
    perfRow({
      name: `${ROW}.${axis}.${metric}.ratio`,
      p95: ratio,
      unit: "x",
      target: 1.2,
      floor: 0.1,
      version: VERSION,
    });
  }
}

/// The fidelity mode: one scene at the profile, each metric's divergence max(sim/app, app/sim); an unmeasurable pair
/// reads null with its reason.
async function runProfile() {
  const chats = Math.max(1, fromProfile("agent_total", "agent_pages") ?? 1);
  const visible = Math.min(chats, Math.max(1, fromProfile("agent_visible") ?? 1));
  // A shown chat streams at the rate the app's measured chat took records in (perf_sensor.py `shown_chat_events_per_s`,
  // records.all.count over the window): a delta every 1/rate s, none if idle. Without it, the app's events spread over
  // running chats: a delta every running/events s.
  const shownRate = fromProfile("shown_chat_events_per_s");
  const events = fromProfile("events_per_s");
  const running = fromProfile("running_sessions", "running");
  const streamMs =
    shownRate !== null
      ? shownRate > 0
        ? Math.min(1000, Math.max(4, Math.round(1000 / shownRate)))
        : null
      : events !== null && events > 0
        ? Math.min(1000, Math.max(4, Math.round((1000 * Math.max(1, running ?? 1)) / events)))
        : null;
  const tabs = fromProfile("browser_tabs") ?? 0;
  const load = fromProfile("load_1m", "load1");
  const appCores = fromProfile("cores", "ncpu");
  const cores = os.cpus().length;
  const hogs =
    HOGS !== undefined
      ? Number(HOGS)
      : load !== null && appCores
        ? Math.min(cores, Math.round(Math.max(0, load / appCores - 1) * cores))
        : 0;
  report.profile = {
    file: PROFILE_FILE,
    chats,
    visible,
    tabs,
    stream_ms: streamMs,
    sessions: SESSIONS,
    transcript_events: TRANSCRIPT_EVENTS,
    rate: RATE,
    hogs,
    frame_hz: FRAME_HZ,
  };
  console.log(`SIM-FIDELITY scene ${JSON.stringify(report.profile)}`);
  const scene = (await runAxis("chats", { chats, visible, tabs, hogs, streamMs }))!;
  console.log(`SIM-FIDELITY sim ${JSON.stringify(scene)}`);
  const longTasks = fromProfile("long_tasks_ms_per_10s");
  const appCpu = fromProfile("renderer_cpu_pct");
  // `extra` pairs are reported beside the goal's four, outside the max.
  const pairs: Record<string, { sim: number | null; app: number | null; why?: string; extra?: boolean }> = {
    frame_p95_ms: {
      sim: scene.sample.frame_p95_ms,
      app: fromProfile("frame_p95_ms"),
    },
    keydown_p95_ms: {
      sim: null,
      app: fromProfile("keydown_p95_ms", "keydown_to_frame_p95_ms"),
      why: "UNMEASURED: the app has no passive keydown-to-frame read, and the sim types nothing without one to match",
    },
    script_ms_per_s: {
      sim: scene.sample.script_ms_per_s,
      app: fromProfile("script_ms_per_s"),
      why:
        longTasks !== null
          ? `UNMEASURED: the app's profile gives long frames (${longTasks} ms per 10 s), not script time`
          : "UNMEASURED: the app's profile gives no script time",
    },
    renderer_rss_mb: {
      sim: scene.agentRssMB,
      app: fromProfile("renderer_rss_mb", "agent_renderer_rss_mb"),
    },
    renderer_cpu_ms_per_s: {
      sim: scene.sample.cpu_ms_per_s,
      app: appCpu === null ? null : Math.round(appCpu * 10),
      extra: true,
    },
    // NOW's renderer-main-busy goal reads this off replay-under-load (perf_sensor.vm_replay) and, for the app,
    // perf_sensor.leo_nightly.renderer_main_busy_pct; a profile without it leaves the pair sim-only.
    renderer_main_busy_pct: {
      sim: scene.mainBusyPct,
      app: fromProfile("renderer_main_busy_pct"),
      why: "UNMEASURED: the app's profile gives no renderer main-thread busy %",
      extra: true,
    },
  };
  const divergences: Record<string, number | null> = {};
  for (const [metric, pair] of Object.entries(pairs)) {
    const measured = pair.sim !== null && pair.app !== null && pair.sim > 0 && pair.app > 0;
    const value = measured ? Math.round(Math.max(pair.sim! / pair.app!, pair.app! / pair.sim!) * 100) / 100 : null;
    divergences[metric] = value;
    console.log(
      `SIM-FIDELITY ${metric} sim ${pair.sim} app ${pair.app} divergence ${value ?? pair.why ?? "UNMEASURED"}`,
    );
    if (value !== null && !pair.extra)
      perfRow({
        name: `sim_fidelity.${metric}.divergence`,
        p95: value,
        unit: "x",
        target: 1.5,
        floor: 0.1,
        version: VERSION,
      });
  }
  report.pairs = pairs;
  report.divergences = divergences;
  report.churn = scene.churn;
  const worst = Object.entries(divergences)
    .filter(([metric]) => !pairs[metric]!.extra)
    .filter((entry): entry is [string, number] => entry[1] !== null)
    .sort((a, b) => b[1] - a[1])[0];
  report.divergence_max = worst?.[1] ?? null;
  report.worst = worst?.[0] ?? null;
  console.log(`SIM-FIDELITY divergence_max ${worst?.[1]} (${worst?.[0]})`);
  if (worst)
    perfRow({
      name: "sim_fidelity.divergence_max",
      p95: worst[1],
      unit: "x",
      target: 1.5,
      floor: 0.1,
      version: VERSION,
    });
}

try {
  if (PROFILE) await runProfile();
  else for (const axis of AXES) await runAxis(axis);
  const worst = PROFILE ? undefined : Object.entries(ratios).sort((a, b) => b[1] - a[1])[0];
  if (!PROFILE) report.ratios = ratios;
  if (!PROFILE) {
    report.ratio_max = worst?.[1] ?? null;
    report.worst = worst?.[0] ?? null;
  }
  // CI keeps only the last log lines, so per-rung numbers are reprinted last: every rung of every axis with its load
  // collection.
  if (!PROFILE) {
    report.load_collection_ms = loadMs;
    for (const axis of AXES)
      for (const rung of AXIS_RUNGS[axis]) {
        const x = (report[axis] as Record<number, Sample> | undefined)?.[rung];
        if (x)
          console.log(
            `SIM-LADDER-SUMMARY ${axis} x${rung} cpu_window ${x.cpu_window_ms_per_s} cpu ${x.cpu_ms_per_s} pss ${x.pss_mb} heap ${x.heap_mb} load_collection ${loadMs[`${axis}.${rung}`]} ms`,
          );
      }
  }
  const worstJudged = PROFILE ? undefined : Object.entries(judged).sort((a, b) => b[1] - a[1])[0];
  if (!PROFILE) {
    report.ratio_max_judged = worstJudged?.[1] ?? null;
    report.worst_judged = worstJudged?.[0] ?? null;
    report.unread = unread;
    report.unresolved = unresolved;
    report.low_confidence = lowConfidence;
  }
  if (!PROFILE)
    console.log(
      `SIM-LADDER ratio_max ${worst?.[1]} (${worst?.[0]}) | judged (interval high end) ${worstJudged?.[1]} (${worstJudged?.[0]})` +
        (unread.length ? ` | UNMEASURED, unread: ${unread.join(", ")}` : "") +
        (unresolved.length ? ` | UNRESOLVED (not published): ${unresolved.join(", ")}` : "") +
        (lowConfidence.length
          ? ` | LOW-CONFIDENCE (cost per cycle, under ${MIN_CYCLES} cycles): ${lowConfidence.join(", ")}`
          : ""),
    );
  if (worst && worstJudged && !unread.length && !unresolved.length)
    perfRow({
      name: `${ROW}.ratio_max`,
      p50: worst[1],
      p95: worstJudged[1],
      unit: "x",
      target: 1.2,
      floor: 0.1,
      version: RATIO_MAX_VERSION,
    });
  console.log(`SIM-LADDER-JSON ${JSON.stringify(report)}`);
  if (JSON_OUT) fs.writeFileSync(JSON_OUT, JSON.stringify(report, null, 2));
} finally {
  for (const release of releases) await release();
}
