#!/usr/bin/env bun
/// <reference types="bun" />
import { existsSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { buildTiaGraph, selectImpactedTests, type TiaGraph, type TiaMode, type TiaResult } from "./tia/graph";
import { expectedMeanTimeToFailureMs, loadDurationManifest, orderTestsSrpt, type SrptOrderMode } from "./tia/srpt";

export interface TiaCliArgs {
  base: string;
  head: string | null;
  staged: boolean;
  files: string[] | null;
  mode: TiaMode;
  order: SrptOrderMode;
  durationsPath: string | null;
  json: boolean;
  list: boolean;
  run: boolean;
  bail: boolean;
  max: number | null;
  useCache: boolean;
  cachePath: string | null;
  verifyHistory: number | null;
  help: boolean;
}

export function parseTiaCliArgs(argv: string[]): TiaCliArgs {
  const args: TiaCliArgs = {
    base: "origin/feat-cmux-next",
    head: null,
    staged: false,
    files: null,
    mode: "focused",
    order: "distance-srpt",
    durationsPath: null,
    json: false,
    list: false,
    run: false,
    bail: true,
    max: null,
    useCache: true,
    cachePath: null,
    verifyHistory: null,
    help: false,
  };

  for (let i = 0; i < argv.length; i++) {
    const token = argv[i]!;
    if (token === "--help" || token === "-h") {
      args.help = true;
    } else if (token === "--base" && argv[i + 1]) {
      args.base = argv[++i]!;
    } else if (token === "--head" && argv[i + 1]) {
      args.head = argv[++i]!;
    } else if (token === "--staged") {
      args.staged = true;
    } else if (token === "--files" && argv[i + 1]) {
      const next = argv[++i]!;
      const parts = next
        .split(",")
        .map((s) => s.trim())
        .filter(Boolean);
      args.files = [...(args.files ?? []), ...parts];
    } else if (token === "--mode" && argv[i + 1]) {
      const val = argv[++i]!;
      if (val !== "focused" && val !== "strict") {
        throw new Error(`Invalid --mode "${val}"; expected "focused" or "strict"`);
      }
      args.mode = val;
    } else if (token === "--order" && argv[i + 1]) {
      const val = argv[++i]!;
      if (val !== "distance-srpt" && val !== "srpt" && val !== "alpha") {
        throw new Error(`Invalid --order "${val}"; expected "distance-srpt", "srpt", or "alpha"`);
      }
      args.order = val;
    } else if (token === "--durations" && argv[i + 1]) {
      args.durationsPath = argv[++i]!;
    } else if (token === "--json") {
      args.json = true;
    } else if (token === "--list") {
      args.list = true;
    } else if (token === "--run") {
      args.run = true;
    } else if (token === "--no-bail") {
      args.bail = false;
    } else if (token === "--bail") {
      args.bail = true;
    } else if (token === "--max" && argv[i + 1]) {
      const n = Number.parseInt(argv[++i]!, 10);
      if (!Number.isFinite(n) || n < 1) throw new Error(`Invalid --max value`);
      args.max = n;
    } else if (token === "--no-cache") {
      args.useCache = false;
    } else if (token === "--cache" && argv[i + 1]) {
      args.cachePath = argv[++i]!;
    } else if (token === "--verify-history" && argv[i + 1]) {
      const n = Number.parseInt(argv[++i]!, 10);
      if (!Number.isFinite(n) || n < 1) throw new Error(`Invalid --verify-history value`);
      args.verifyHistory = n;
    } else {
      throw new Error(`Unknown argument: ${token}`);
    }
  }
  return args;
}

export function getChangedFilesFromGit(
  repoRoot: string,
  options: { base: string; head: string | null; staged: boolean },
): string[] {
  const changed = new Set<string>();

  if (options.staged) {
    const proc = Bun.spawnSync(["git", "-C", repoRoot, "diff", "--cached", "--no-renames", "--name-only"], {
      stdout: "pipe",
      stderr: "pipe",
    });
    if (proc.exitCode !== 0) {
      throw new Error(`git diff --cached failed: ${proc.stderr.toString("utf8").trim()}`);
    }
    for (const line of proc.stdout.toString("utf8").split("\n")) {
      if (line.trim()) changed.add(line.trim());
    }
    return [...changed].sort();
  }

  if (options.head) {
    const proc = Bun.spawnSync(
      ["git", "-C", repoRoot, "diff", "--no-renames", "--name-only", options.base, options.head],
      { stdout: "pipe", stderr: "pipe" },
    );
    if (proc.exitCode !== 0) {
      throw new Error(`git diff ${options.base} ${options.head} failed: ${proc.stderr.toString("utf8").trim()}`);
    }
    for (const line of proc.stdout.toString("utf8").split("\n")) {
      if (line.trim()) changed.add(line.trim());
    }
    return [...changed].sort();
  }

  // Default: committed diff from merge-base(base, HEAD) + working tree + untracked files.
  const mb = Bun.spawnSync(["git", "-C", repoRoot, "merge-base", options.base, "HEAD"], {
    stdout: "pipe",
    stderr: "pipe",
  });
  const diffBase = mb.exitCode === 0 ? mb.stdout.toString("utf8").trim() : options.base;
  const diff = Bun.spawnSync(["git", "-C", repoRoot, "diff", "--no-renames", "--name-only", diffBase], {
    stdout: "pipe",
    stderr: "pipe",
  });
  if (diff.exitCode === 0) {
    for (const line of diff.stdout.toString("utf8").split("\n")) {
      if (line.trim()) changed.add(line.trim());
    }
  }
  const untracked = Bun.spawnSync(
    ["git", "-C", repoRoot, "ls-files", "--others", "--exclude-standard", "--", "webviews"],
    {
      stdout: "pipe",
      stderr: "pipe",
    },
  );
  if (untracked.exitCode === 0) {
    for (const line of untracked.stdout.toString("utf8").split("\n")) {
      if (line.trim()) changed.add(line.trim());
    }
  }
  return [...changed].sort();
}

export interface HistoryVerificationReport {
  commitsAnalyzed: number;
  totalTests: number;
  fullSuiteFallbacks: number;
  falseNegatives: number;
  falseNegativeDetails: Array<{ commit: string; missingTests: string[] }>;
  counts: {
    min: number;
    median: number;
    p90: number;
    max: number;
    mean: number;
  };
  focusedOnlyCounts: {
    commits: number;
    median: number;
    p90: number;
    max: number;
    reductionPct: number;
  };
  queryLatencyMs: {
    median: number;
    p90: number;
    max: number;
  };
  graphBuildMs: number;
  samples: Array<{
    commit: string;
    subject: string;
    changedCount: number;
    impactedCount: number;
    fullSuite: boolean;
    queryMs: number;
  }>;
}

function percentile(sorted: number[], p: number): number {
  if (sorted.length === 0) return 0;
  const idx = Math.min(sorted.length - 1, Math.floor((sorted.length - 1) * p));
  return sorted[idx]!;
}

/**
 * Independent brute-force forward-reachability oracle: for every test in the graph,
 * checks if its transitive forward import closure intersects `changedWebviewsSet`.
 * Used to differentially verify 0% false negatives in the reverse-closure TIA selector.
 */
function oracleForwardReachableTests(graph: TiaGraph, changedWebviewsSet: Set<string>): Set<string> {
  const expected = new Set<string>();
  for (const testPath of graph.tests) {
    if (changedWebviewsSet.has(testPath)) {
      expected.add(testPath);
      continue;
    }
    const visited = new Set<string>([testPath]);
    const stack = [testPath];
    let hit = false;
    while (stack.length > 0) {
      const cur = stack.pop()!;
      const rec = graph.files.get(cur);
      if (!rec) continue;
      for (const edge of rec.edges) {
        if (changedWebviewsSet.has(edge.target)) {
          hit = true;
          break;
        }
        if (!visited.has(edge.target)) {
          visited.add(edge.target);
          stack.push(edge.target);
        }
      }
      if (hit) break;
    }
    if (hit) expected.add(testPath);
  }
  return expected;
}

export async function verifyHistorySoundness(
  webviewsRoot: string,
  repoRoot: string,
  commitCount: number,
  graph: TiaGraph,
): Promise<HistoryVerificationReport> {
  const log = Bun.spawnSync(
    ["git", "-C", repoRoot, "log", `-n`, String(commitCount), "--no-merges", "--format=%H%x09%s", "--", "webviews/"],
    { stdout: "pipe", stderr: "pipe" },
  );
  if (log.exitCode !== 0) {
    throw new Error(`git log failed: ${log.stderr.toString("utf8").trim()}`);
  }

  const lines = log.stdout.toString("utf8").split("\n").filter(Boolean);
  const allCounts: number[] = [];
  const focusedCounts: number[] = [];
  const queryLatencies: number[] = [];
  const samples: HistoryVerificationReport["samples"] = [];
  const falseNegativeDetails: Array<{ commit: string; missingTests: string[] }> = [];
  let fullSuiteFallbacks = 0;

  for (const line of lines) {
    const [sha, subject = ""] = line.split("\t");
    if (!sha) continue;
    const diff = Bun.spawnSync(["git", "-C", repoRoot, "diff", "--no-renames", "--name-only", `${sha}^1`, sha], {
      stdout: "pipe",
      stderr: "pipe",
    });
    if (diff.exitCode !== 0) continue;
    const changed = diff.stdout.toString("utf8").split("\n").filter(Boolean);

    const t0 = performance.now();
    const res = selectImpactedTests(graph, changed, { mode: "focused" });
    const ordered = orderTestsSrpt(res.impacted);
    const queryMs = +(performance.now() - t0).toFixed(2);
    queryLatencies.push(queryMs);

    const selectedSet = new Set(ordered.map((t) => t.testPath));
    const changedWebviewsExisting = new Set(
      changed
        .filter((f) => f.startsWith("webviews/"))
        .map((f) => f.slice("webviews/".length))
        .filter((rel) => graph.files.has(rel) || graph.reverseEdges.has(rel)),
    );
    const oracleExpected = oracleForwardReachableTests(graph, changedWebviewsExisting);
    const missing = [...oracleExpected].filter((t) => !selectedSet.has(t));
    if (missing.length > 0) {
      falseNegativeDetails.push({ commit: sha.slice(0, 12), missingTests: missing });
    }

    allCounts.push(ordered.length);
    if (res.fullSuite) {
      fullSuiteFallbacks++;
    } else {
      focusedCounts.push(ordered.length);
    }

    samples.push({
      commit: sha.slice(0, 12),
      subject: subject.slice(0, 80),
      changedCount: changed.length,
      impactedCount: ordered.length,
      fullSuite: res.fullSuite,
      queryMs,
    });
  }

  const sortedAll = [...allCounts].sort((a, b) => a - b);
  const sortedFocused = [...focusedCounts].sort((a, b) => a - b);
  const sortedLatencies = [...queryLatencies].sort((a, b) => a - b);
  const focusedMedian = percentile(sortedFocused, 0.5);
  const reductionPct = graph.tests.size > 0 ? +((1 - focusedMedian / graph.tests.size) * 100).toFixed(2) : 0;

  return {
    commitsAnalyzed: samples.length,
    totalTests: graph.tests.size,
    fullSuiteFallbacks,
    falseNegatives: falseNegativeDetails.length,
    falseNegativeDetails,
    counts: {
      min: sortedAll[0] ?? 0,
      median: percentile(sortedAll, 0.5),
      p90: percentile(sortedAll, 0.9),
      max: sortedAll[sortedAll.length - 1] ?? 0,
      mean: sortedAll.length > 0 ? +(sortedAll.reduce((a, b) => a + b, 0) / sortedAll.length).toFixed(1) : 0,
    },
    focusedOnlyCounts: {
      commits: focusedCounts.length,
      median: focusedMedian,
      p90: percentile(sortedFocused, 0.9),
      max: sortedFocused[sortedFocused.length - 1] ?? 0,
      reductionPct,
    },
    queryLatencyMs: {
      median: percentile(sortedLatencies, 0.5),
      p90: percentile(sortedLatencies, 0.9),
      max: sortedLatencies[sortedLatencies.length - 1] ?? 0,
    },
    graphBuildMs: graph.buildMs,
    samples,
  };
}

export async function runTia(
  args: TiaCliArgs,
  webviewsRoot: string,
  repoRoot: string,
): Promise<{ result: TiaResult; graph: TiaGraph }> {
  const totalStart = performance.now();
  const changedFiles =
    args.files !== null
      ? args.files
      : getChangedFilesFromGit(repoRoot, { base: args.base, head: args.head, staged: args.staged });

  const needsFullMetadata = changedFiles.some((f) => !f.startsWith("webviews/") || !existsSync(path.join(repoRoot, f)));
  const graph = await buildTiaGraph({
    webviewsRoot,
    repoRoot,
    useCache: args.useCache,
    useFastSnapshot: !needsFullMetadata,
    cachePath: args.cachePath ?? undefined,
  });

  const q0 = performance.now();
  const durations = args.durationsPath ? loadDurationManifest(args.durationsPath) : undefined;
  const raw = selectImpactedTests(graph, changedFiles, { mode: args.mode, durations });
  let ordered = orderTestsSrpt(raw.impacted, { mode: args.order, durations });
  if (args.max !== null && ordered.length > args.max) {
    ordered = ordered.slice(0, args.max);
  }
  const queryMs = +(performance.now() - q0).toFixed(2);
  const totalMs = +(performance.now() - totalStart).toFixed(2);

  return {
    graph,
    result: {
      ...raw,
      impacted: ordered,
      timingMs: {
        graphMs: graph.buildMs,
        queryMs,
        totalMs,
      },
      cache: {
        hits: graph.cacheHits,
        misses: graph.cacheMisses,
      },
    },
  };
}

function printHelp(): void {
  console.log(`webviews-tia: Deterministic reverse-graph Test Impact Analysis + SRPT fail-fast selector

Usage:
  bun scripts/webviews-tia.ts [options]
  bun run test:impacted [-- [options]]

Options:
  --base <ref>          Git base ref for diff (default: origin/feat-cmux-next)
  --head <ref>          Git head ref for diff (default: working tree)
  --staged              Analyze staged changes only
  --files <a,b,...>     Explicit comma-separated changed paths (repeatable)
  --mode <mode>         focused (default: exact reverse-closure) | strict (+ ambient fs/browser tests)
  --order <mode>        distance-srpt (default) | srpt | alpha
  --durations <file>    Optional JSON duration manifest { "test/x.test.ts": seconds }
  --list                Print webviews-relative test paths (one per line, for CMUX_WEB_TEST_FILES)
  --json                Emit structured JSON report
  --run                 Execute impacted tests one-per-process in SRPT order
  --bail / --no-bail    Stop on first failing test when --run is set (default: --bail)
  --max <N>             Cap selected test count to top N shortest/nearest tests
  --no-cache            Bypass incremental graph cache
  --cache <path>        Override incremental graph cache path
  --verify-history <N>  Replay last N commits touching webviews/ and prove 0% false negatives
  -h, --help            Show this help message`);
}

async function executeImpactedTests(webviewsRoot: string, result: TiaResult, bail: boolean): Promise<number> {
  if (result.impacted.length === 0) {
    console.error(
      `webviews-tia: 0 impacted tests (of ${result.totalTests}) for ${result.changedFiles.length} changed file(s) [${result.timingMs.totalMs} ms]`,
    );
    return 0;
  }

  console.error(
    `webviews-tia: running ${result.impacted.length} of ${result.totalTests} test(s) in SRPT fail-fast order` +
      (result.fullSuite ? ` [full-suite fallback: ${result.fallbackReason}]` : "") +
      ` (selected in ${result.timingMs.totalMs} ms)`,
  );

  let failed = 0;
  for (let i = 0; i < result.impacted.length; i++) {
    const item = result.impacted[i]!;
    const label = `[${i + 1}/${result.impacted.length}] ${item.testPath} (${item.tier}, hop=${item.distance})`;
    console.error(`RUN  ${label}`);
    const t0 = performance.now();
    const proc = Bun.spawnSync(["bun", "test", `./${item.testPath}`], {
      cwd: webviewsRoot,
      stdout: "inherit",
      stderr: "inherit",
    });
    const elapsedMs = Math.round(performance.now() - t0);
    if (proc.exitCode === 0) {
      console.error(`PASS ${item.testPath} (${elapsedMs} ms)`);
    } else {
      failed++;
      console.error(`FAIL ${item.testPath} (exit ${proc.exitCode}, ${elapsedMs} ms)`);
      if (bail) {
        console.error(`webviews-tia: failing fast after ${i + 1}/${result.impacted.length} test(s)`);
        return proc.exitCode || 1;
      }
    }
  }
  return failed > 0 ? 1 : 0;
}

async function main(): Promise<number> {
  const args = parseTiaCliArgs(process.argv.slice(2));
  if (args.help) {
    printHelp();
    return 0;
  }

  const webviewsRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
  const repoRoot = path.resolve(webviewsRoot, "..");

  if (args.verifyHistory !== null) {
    const graph = await buildTiaGraph({
      webviewsRoot,
      repoRoot,
      useCache: args.useCache,
      useFastSnapshot: false,
      cachePath: args.cachePath ?? undefined,
    });
    const report = await verifyHistorySoundness(webviewsRoot, repoRoot, args.verifyHistory, graph);
    if (args.json) {
      console.log(JSON.stringify(report, null, 2));
    } else {
      console.log(
        `TIA History Soundness Verification (${report.commitsAnalyzed} commits touching webviews/, ${report.totalTests} total tests):`,
      );
      console.log(`  Graph build:          ${report.graphBuildMs} ms`);
      console.log(
        `  Query latency:        median=${report.queryLatencyMs.median} ms, p90=${report.queryLatencyMs.p90} ms, max=${report.queryLatencyMs.max} ms`,
      );
      console.log(
        `  Focused commits (${report.focusedOnlyCounts.commits}): median=${report.focusedOnlyCounts.median}, p90=${report.focusedOnlyCounts.p90}, max=${report.focusedOnlyCounts.max} (${report.focusedOnlyCounts.reductionPct}% reduction vs full suite)`,
      );
      console.log(`  Full-suite fallbacks: ${report.fullSuiteFallbacks}`);
      console.log(`  False negatives:      ${report.falseNegatives} (0% miss rate target)`);
      for (const detail of report.falseNegativeDetails) {
        console.log(`    MISS ${detail.commit}: ${detail.missingTests.join(", ")}`);
      }
    }
    return report.falseNegatives > 0 ? 1 : 0;
  }

  const { result } = await runTia(args, webviewsRoot, repoRoot);

  if (args.run) {
    return executeImpactedTests(webviewsRoot, result, args.bail);
  }

  if (args.json) {
    const srptMttffMs = expectedMeanTimeToFailureMs(result.impacted);
    const alphaMttffMs = expectedMeanTimeToFailureMs(
      [...result.impacted].sort((a, b) => a.testPath.localeCompare(b.testPath)),
    );
    console.log(
      JSON.stringify(
        {
          ...result,
          srpt: {
            expectedMttffMs: srptMttffMs,
            alphaExpectedMttffMs: alphaMttffMs,
          },
        },
        null,
        2,
      ),
    );
    return 0;
  }

  if (args.list) {
    for (const item of result.impacted) {
      console.log(item.testPath);
    }
    return 0;
  }

  console.error(
    `webviews-tia: ${result.impacted.length}/${result.totalTests} impacted test(s) for ${result.changedFiles.length} changed file(s) ` +
      `[mode=${result.mode}, total=${result.timingMs.totalMs}ms, graph=${result.timingMs.graphMs}ms (cache ${result.cache.hits} hit / ${result.cache.misses} miss), query=${result.timingMs.queryMs}ms]` +
      (result.fullSuite ? ` FALLBACK: ${result.fallbackReason}` : ""),
  );
  for (const item of result.impacted) {
    console.log(item.testPath);
  }
  return 0;
}

if (import.meta.main) {
  main()
    .then((code) => {
      process.exitCode = code;
    })
    .catch((err: unknown) => {
      console.error(`webviews-tia error: ${err instanceof Error ? err.message : String(err)}`);
      process.exitCode = 2;
    });
}
