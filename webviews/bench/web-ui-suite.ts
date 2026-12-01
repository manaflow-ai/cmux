// l10n-allow-file: benchmark output, not shipped UI.
// The shared web UI perf harness: runs the web UI benches with short, CI-sized arguments, collects
// their PERF_ROW lines (bench/perfRow.ts), prints them slowest first relative to their target, and
// prints one JSON report as its last line: {"rows": [...], "benches": {...}, "failed": [...]}.
// The perf cron (scripts/cmux-next/perf-cron.py, part "web-ui") runs it on a Linux runner and judges
// the rows; it is advisory, on the cron only, never on a push or pull request path.
// A bench that exits non-zero, times out or prints no row is listed in `failed` (never a silent pass);
// the suite exits 1 only when no bench printed a row.
// A busy runner can't make a timing row regress by accident: the suite probes the host's CPU contention right
// before and after each bench (bench/hostLoad.ts) and divides that bench's ms rows by it (1 on a host with a free
// core, so most runs keep their rows as measured). Each bench's factor is in the report's `benches`.
//   bun bench/web-ui-suite.ts [--only chat-open,chat-switch] [--out report.json]
// The browser benches need Playwright's webkit (playwright install --with-deps webkit) and Chrome
// (scripts/ci/ensure-system-chrome.sh; bench/browsers.ts launches it) and build the pane themselves.
/// <reference types="bun" />
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { contentionFactor, normalizeRows, probe } from "./hostLoad";
import { PERF_ROW_MARK, type PerfRow } from "./perfRow";
import { SHARED_BUILD_ENV, sharedBuildDir, sharedPageKey } from "./support/sharedBuilds";

/// A build the suite makes once per run for the benches that name it (bench/support/sharedBuilds.ts): the agent
/// pane, the gallery, or one serveBenchPage page (`page:/test/browser/x.html`, the tree's vite.config.ts).
export type SharedBuild = "pane" | "gallery" | `page:${string}`;

/// `ownPart`: run only when `--only` names it (perf-cron.py gives it a part of its own, outside the 30-minute cap).
/// `builds`: the builds it takes from the suite instead of building them inside its own timeout.
type Bench = {
  name: string;
  file: string;
  args: string[];
  env?: Record<string, string>;
  timeoutMs: number;
  ownPart?: boolean;
  builds?: readonly SharedBuild[];
};

/// Short arguments; the timeouts of the benches without `ownPart`, with SHARED_BUILDS_CAP_MS for the builds the suite
/// makes once before them, sum to at most SUITE_CAP_MS (49.5 minutes), under perf-cron.py's 50-minute cap on the suite
/// (test/web-ui-suite-order.test.ts holds them to it; nothing checks it at runtime). A bench's timeout covers its measuring, not a cold build. Each timeout is about 1.5x
/// or more of what its bench takes on the perf cron's runner (blacksmith-4vcpu), which runs these benches about 1.7x as
/// long as a fast-checks runner does (the base's ui-stability failed its Chromium launch after 57-59 s there, 30-34 s on
/// fast-checks runs 43373098960 and 43374947921).
/// Not here: thread-minimap-frame-cost (an A/B check of the VS Code Minimap against its own 1 ms budget,
/// which exits non-zero by design when over it; its rail frame cost is covered by thread-rail-jump),
/// diff-stream (the diff-viewer part already runs it) and thread-rail-drag (an adapter, not a bench).
export const BENCHES: readonly Bench[] = [
  // These two take 0 to 2 s on the perf runner (2026-11-12).
  {
    name: "agent-activity-groups",
    file: "agent-activity-groups.bench.ts",
    args: ["5", "50"],
    timeoutMs: 30_000,
  },
  {
    name: "transcript-view-rows",
    file: "transcript-view-rows.bench.ts",
    args: ["500", "500", "3"],
    timeoutMs: 30_000,
  },
  // ui-stability takes 130 to 134 s on a fast-checks runner (about 225 s on the perf runner) once its Chromium launches.
  { name: "ui-stability", file: "ui-stability.bench.ts", args: ["2"], timeoutMs: 360_000, builds: ["gallery"] },
  // Scrolling up a long chat page by page at 1k, 10k and 100k rows: each older page's ask to its drawn frame (target
  // 50 ms p95), loading and blank frames, the anchor's shift, and the 100k / 1k ratio (target 1.2x). perf-cron.py's
  // web-ui-scroll-up part runs it.
  {
    name: "transcript-scroll-up-scale",
    file: "transcript-scroll-up-scale.bench.ts",
    args: [],
    // Three sizes, each bounded at 420 s (the bench's SIZE_TIMEOUT_MS).
    timeoutMs: 1_500_000,
    ownPart: true,
  },
  // The sidebar chats page flung at 300 and 1,500 px a frame and jumped along its track at 200 to 10,000 Earlier
  // rows, with every row mounted (the app's host today), a same-frame slice host and a one-frame-late one: work per
  // frame and blank frames (the same ask). The web-ui-scroll part runs it too (`--only sidebar-chats-fling`).
  {
    name: "sidebar-chats-fling",
    file: "sidebar-chats-fling.bench.ts",
    args: ["200", "500", "1000", "10000"],
    timeoutMs: 600_000,
    ownPart: true,
  },
  // The power-user input stress harness's long seed (Leo, 2026-11-22: "we need to test like power users more often"):
  // test/power-user-bursts.browser.test.ts with a random seed and 150 waves of overlapping scroll flicks, resizes,
  // pointer sweeps, 15-60 key/s typing, large pastes and chat switches mid-stream, in Chromium and WebKit; its numbers
  // per input class as webui.power_user.* rows and each breach with its replay seed. perf-cron.py's web-ui-power-user
  // part runs it.
  {
    name: "power-user-bursts",
    file: "power-user-bursts.bench.ts",
    args: ["--waves", "150", "--seed", "random", "--engines", "chromium,webkit"],
    timeoutMs: 1_500_000,
    ownPart: true,
  },
  // The markdown page at 10 KB to 50 MB, deep nesting, a 5 MB line and a file appended to 50 times: first-screen
  // ms per case, and exits 1 when a case's first screen passes 3x the 10 KB one's. Run with
  // `--only markdown-viewer-stress`.
  {
    name: "markdown-viewer-stress",
    file: "markdown-viewer-stress.bench.ts",
    args: ["2"],
    timeoutMs: 900_000,
    ownPart: true,
  },
  // The god chat's length curve (goal god-chat-ratios): the god session opened at 1k, 10k and 100k turns, each at its
  // last checkpoint as a pane opens a long chat (TAIL=1: the newest page, older pages on scroll), then one turn
  // streamed live; per-token and per-thought main-thread ms and heap at each, and the 100k / 1k ratio
  // (god_length_curve.ratio_max, target 1.2). perf-cron.py's web-ui-god-curve part runs it.
  {
    name: "god-length-curve",
    file: "god-length-curve.bench.ts",
    args: [],
    env: { CLOCK: "cpu" },
    timeoutMs: 2_400_000,
    ownPart: true,
  },
];

/// What the shared builds of one run may take together, before the first bench. On the small Linux pool runner of
/// perf cron run 45457645242 (2026-11-24) one pane build took 81 s; a 16-core lane VM builds the pane in 12 s, the
/// fling page in 35 s and the gallery in 66 s, so that runner's three are about 13 minutes.
export const SHARED_BUILDS_CAP_MS = 1_200_000;

/// What the benches without `ownPart` and the shared builds may take together at their timeouts: perf-cron.py's
/// 50-minute cap on the web-ui part (its run_seconds), less 30 s. A budget the timeouts are sized to, not a
/// bound the suite keeps at runtime: test/web-ui-suite-order.test.ts holds the timeouts' sum to it, and perf-cron.py's
/// cap is what kills a run past it.
export const SUITE_CAP_MS = 2_970_000;

export type Failure = { bench: string; why: string; tail: string[] };

/// What a failed bench's `tail` carries (pure): its malformed PERF_ROW lines, the last lines of its own output (a bench
/// that says why it failed on stdout, as state-growth's FAIL lines do, would otherwise leave the tail empty) and the
/// last lines of its stderr, each bounded, in that order.
export function failureTail(stdout: string, stderr: string, bad: readonly string[]): string[] {
  const said = stdout.split("\n").filter((line) => line.trim() && !line.startsWith(PERF_ROW_MARK));
  const errors = stderr.split("\n").filter((line) => line.trim());
  return [...bad.slice(-4), ...said.slice(-8), ...errors.slice(-12)];
}

/// The rows in a bench's stdout (pure). A malformed PERF_ROW line is a failure of that bench, not a row.
export function parseRows(stdout: string): { rows: PerfRow[]; bad: string[] } {
  const rows: PerfRow[] = [];
  const bad: string[] = [];
  for (const line of stdout.split("\n")) {
    if (!line.startsWith(PERF_ROW_MARK)) continue;
    try {
      const row = JSON.parse(line.slice(PERF_ROW_MARK.length)) as PerfRow;
      if (typeof row.name === "string" && Number.isFinite(row.p95)) rows.push(row);
      else bad.push(line);
    } catch {
      bad.push(line);
    }
  }
  return { rows, bad };
}

/// How far over its target a row is (pure): p95 / target; a row with a target of 0 (a count or a shift that should
/// be none) is infinitely over when above it and at 0 when on it; -1 for a row without a target.
export function overTarget(row: PerfRow): number {
  if (row.target === undefined) return -1;
  if (row.target === 0) return row.p95 > 0 ? Number.POSITIVE_INFINITY : 0;
  return row.p95 / row.target;
}

/// Slowest first (pure): rows with a target by p95 / target, highest first, then rows without one by p95.
export function slowestFirst(rows: readonly PerfRow[]): PerfRow[] {
  return [...rows].sort((a, b) => {
    const [ra, rb] = [overTarget(a), overTarget(b)];
    return (ra === rb ? 0 : rb > ra ? 1 : -1) || b.p95 - a.p95;
  });
}

async function run(bench: Bench, timeoutMs = bench.timeoutMs, shared: Record<string, string> = {}) {
  return runArgv(["bun", path.join("bench", bench.file), ...bench.args], { ...shared, ...bench.env }, timeoutMs);
}

async function runArgv(argv: string[], env: Record<string, string>, timeoutMs: number) {
  const webviews = path.resolve(import.meta.dir, "..");
  const started = performance.now();
  const proc = Bun.spawn(argv, {
    cwd: webviews,
    env: { ...process.env, ...env },
    stdout: "pipe",
    stderr: "pipe",
    stdin: "ignore",
  });
  let timedOut = false;
  const timer = setTimeout(() => {
    timedOut = true;
    proc.kill("SIGKILL");
  }, timeoutMs);
  const [stdout, stderr, exit] = await Promise.all([
    new Response(proc.stdout).text(),
    new Response(proc.stderr).text(),
    proc.exited,
  ]);
  clearTimeout(timer);
  return {
    stdout,
    stderr,
    exit,
    timedOut,
    seconds: Math.round((performance.now() - started) / 1000),
  };
}

type SharedBuilds = {
  /// Each build's directory, by SharedBuild, once it finished.
  dirs: Map<SharedBuild, string>;
  /// The pages directory the page builds went to.
  pagesDir?: string;
  /// Each build's exit and seconds, for the report.
  builds: Record<string, { exit: number | null; seconds: number }>;
  release: () => void;
};

/// The builds the selected benches name, each made once (bench/support/prebuild.ts) within SHARED_BUILDS_CAP_MS,
/// so a bench's timeout covers its measuring and not a cold build. Only for a run of two or more benches: a bench run
/// alone (the nightly's `--only NAME --timeout-s N`) builds inside its own timeout as before. A build that fails or
/// runs out of time is left to its benches, which build their own.
async function sharedBuilds(selected: readonly Bench[]): Promise<SharedBuilds> {
  const wanted = selected.length > 1 ? [...new Set(selected.flatMap((bench) => bench.builds ?? []))] : [];
  const made: string[] = [];
  const out: SharedBuilds = {
    dirs: new Map(),
    builds: {},
    release: () => {
      for (const dir of made) fs.rmSync(dir, { recursive: true, force: true });
    },
  };
  if (!wanted.length) return out;
  const tmp = process.env.TMPDIR ?? os.tmpdir();
  const deadline = performance.now() + SHARED_BUILDS_CAP_MS;
  for (const build of wanted) {
    const left = Math.round(deadline - performance.now());
    const page = build.startsWith("page:") ? build.slice("page:".length) : undefined;
    let dir: string;
    if (page) {
      if (!out.pagesDir) made.push((out.pagesDir = fs.mkdtempSync(path.join(tmp, "web-ui-suite-pages-"))));
      dir = path.join(out.pagesDir, sharedPageKey("vite.config.ts", page));
    } else {
      made.push((dir = fs.mkdtempSync(path.join(tmp, `web-ui-suite-${build}-`))));
    }
    if (left <= 0) {
      console.log(
        `web-ui-suite: shared ${build} build not made: the ${SHARED_BUILDS_CAP_MS / 1000} s for builds is spent`,
      );
      continue;
    }
    const kind = page ? "page" : build;
    const argv = ["bun", "bench/support/prebuild.ts", kind, page ? out.pagesDir! : dir, ...(page ? [page] : [])];
    const result = await runArgv(argv, {}, left);
    out.builds[build] = { exit: result.exit, seconds: result.seconds };
    const done = page
      ? sharedBuildDir("pages", { [SHARED_BUILD_ENV.pages]: dir })
      : sharedBuildDir(build as "pane" | "gallery", { [SHARED_BUILD_ENV[build as "pane" | "gallery"]]: dir });
    if (result.exit === 0 && done) {
      out.dirs.set(build, dir);
      console.log(`web-ui-suite: shared ${build} build in ${result.seconds} s`);
    } else {
      const why = result.timedOut ? `timed out after ${Math.round(left / 1000)} s` : `exit ${result.exit}`;
      console.log(`web-ui-suite: shared ${build} build failed (${why}); its benches build their own`);
      for (const line of failureTail(result.stdout, result.stderr, [])) console.log(`  prebuild ${build}! ${line}`);
    }
  }
  return out;
}

/// The variables that hand BENCH the shared builds it names (pure).
export function sharedEnv(bench: Bench, shared: Pick<SharedBuilds, "dirs" | "pagesDir">): Record<string, string> {
  const env: Record<string, string> = {};
  for (const build of bench.builds ?? []) {
    if (!shared.dirs.has(build)) continue;
    if (build.startsWith("page:")) env[SHARED_BUILD_ENV.pages] = shared.pagesDir!;
    else env[SHARED_BUILD_ENV[build as "pane" | "gallery"]] = shared.dirs.get(build)!;
  }
  return env;
}

async function main() {
  const argv = process.argv.slice(2);
  const flag = (name: string) => {
    const at = argv.indexOf(name);
    return at >= 0 ? argv[at + 1] : undefined;
  };
  const only = flag("--only")?.split(",");
  const unknown = only?.filter((name) => !BENCHES.some((bench) => bench.name === name)) ?? [];
  if (unknown.length) {
    console.error(`web-ui-suite: unknown bench ${unknown.join(", ")}`);
    process.exit(2);
  }
  // `--timeout-s N` replaces the timeout of each bench `--only` names: the nightly interaction-latency job runs one
  // bench at a time on a runner two to three times slower than the perf runner, so it brings its own (TIMEOUT_S in
  // scripts/ci/nightly_interaction_latency.py), and the defaults stay sized to SUITE_CAP_MS for the perf cron.
  const timeoutS = flag("--timeout-s") === undefined ? undefined : Number(flag("--timeout-s"));
  if (timeoutS !== undefined && !(only && Number.isFinite(timeoutS) && timeoutS > 0)) {
    console.error("web-ui-suite: --timeout-s takes a positive number of seconds, with --only");
    process.exit(2);
  }
  const rows: PerfRow[] = [];
  const failed: Failure[] = [];
  const benches: Record<string, { exit: number | null; seconds: number; rows: number; load: number }> = {};
  const selected = BENCHES.filter((each) => (only ? only.includes(each.name) : !each.ownPart));
  const shared = await sharedBuilds(selected);
  for (const bench of selected) {
    console.log(`web-ui-suite: ${bench.name} ${bench.args.join(" ")}`);
    const before = probe();
    const timeoutMs = timeoutS === undefined ? bench.timeoutMs : timeoutS * 1000;
    const result = await run(bench, timeoutMs, sharedEnv(bench, shared));
    const load = contentionFactor([...before, ...probe()]);
    const { rows: measured, bad } = parseRows(result.stdout);
    const got = normalizeRows(measured, load);
    if (load > 1) console.log(`web-ui-suite: ${bench.name} ran on a busy host: its ms rows are divided by ${load}`);
    // The bench's own human output stays readable in the log.
    for (const line of result.stdout.split("\n"))
      if (line && !line.startsWith(PERF_ROW_MARK)) console.log(`  ${bench.name}| ${line}`);
    benches[bench.name] = { exit: result.exit, seconds: result.seconds, rows: got.length, load };
    const why = result.timedOut
      ? `timed out after ${timeoutMs / 1000} s`
      : result.exit !== 0
        ? `exit ${result.exit}`
        : got.length === 0
          ? "printed no PERF_ROW"
          : bad.length
            ? `${bad.length} malformed PERF_ROW line(s)`
            : null;
    if (why) {
      const tail = failureTail(result.stdout, result.stderr, bad);
      failed.push({ bench: bench.name, why, tail });
      console.log(`web-ui-suite: ${bench.name} FAILED (${why})`);
      for (const line of tail) console.log(`  ${bench.name}! ${line}`);
    }
    // A failed bench's rows still count: a timeout after the first arm keeps that arm's numbers.
    rows.push(...got);
  }
  const sorted = slowestFirst(rows);
  console.log("web-ui-suite: slowest first (p95 / target)");
  for (const row of sorted)
    console.log(
      `  ${row.target === undefined ? "     -" : overTarget(row) === Number.POSITIVE_INFINITY ? "  over" : `${(overTarget(row) * 100).toFixed(0).padStart(4)} %`}  ${row.name}  ` +
        `p95 ${row.p95} ${row.unit ?? "ms"}${row.target === undefined ? "" : ` (target ${row.target})`}`,
    );
  const report = { rows: sorted, benches, failed, builds: shared.builds };
  shared.release();
  const out = flag("--out");
  if (out) fs.writeFileSync(out, JSON.stringify(report, null, 1));
  console.log(JSON.stringify(report));
  process.exit(rows.length ? 0 : 1);
}

if (import.meta.main) await main();
