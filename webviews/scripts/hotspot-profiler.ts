#!/usr/bin/env bun
// l10n-allow-file: developer profiling CLI, not shipped UI.
/// <reference types="bun" />
/**
 * Queryable WebViews 120Hz Hotspot Profiler CLI.
 *
 * Boots a single real headless Chromium instance against the live `?mock` pane, collects CDP
 * `Profiler` CPU samples + `Performance.getMetrics` + `Layout`/`UpdateLayoutTree` timeline stacks,
 * resolves every frame via source maps to exact `webviews/src/...:line:col`, and outputs a ranked
 * table, machine-readable JSON, or before -> after `--compare` diff.
 *
 * Usage:
 *   bun scripts/hotspot-profiler.ts [--scenario all|a,b] [--top 20] [--sort self_ms|total_ms|layouts|recalcs|samples]
 *                                   [--filter substr] [--exclude a,b] [--include-vendor]
 *                                   [--turns 250] [--duration-ms 1200] [--no-trace] [--no-inline]
 *                                   [--dev | --dist DIR] [--json] [--out FILE] [--compare BASELINE.json]
 *   bun scripts/hotspot-profiler.ts --input SAVED.json [--scenario ...] [--sort ...] [--top N] [--filter ...] [--compare BASE.json]
 */
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import type { EncodedSourceMap } from "@jridgewell/trace-mapping";
import { chromium, type Browser } from "playwright";
import {
  NO_PLAYWRIGHT_ON_MACS,
  playwrightRefusedHere,
  useSystemChrome as enableSystemChrome,
} from "../test/support/systemChrome";
import {
  compareReports,
  createSourceResolver,
  extractInlineSourceMap,
  formatComparisonTable,
  formatHotspotTable,
  formatScenarioSummary,
  queryHotspots,
} from "./hotspot-profiler/analyze";
import { prepareScenarioPage, profilePreparedScenario, type PreparedScenarioPage } from "./hotspot-profiler/scenarios";
import {
  ALL_HOTSPOT_SCENARIOS,
  HOTSPOT_SORT_KEYS,
  type HotspotProfilerReport,
  type HotspotScenarioName,
  type HotspotSortKey,
} from "./hotspot-profiler/types";

export type HotspotCliOptions = {
  scenarios: HotspotScenarioName[];
  top: number;
  sort: HotspotSortKey;
  filter?: string;
  exclude: string[];
  includeVendor: boolean;
  turns: number;
  durationMs: number;
  trace: boolean;
  noInline: boolean;
  dev: boolean;
  distDir?: string;
  json: boolean;
  outPath?: string;
  inputPath?: string;
  comparePath?: string;
};

export function parseHotspotCliArgs(argv: readonly string[]): HotspotCliOptions {
  let scenarios: HotspotScenarioName[] = [...ALL_HOTSPOT_SCENARIOS];
  let top = 20;
  let sort: HotspotSortKey = "self_ms";
  let filter: string | undefined;
  let exclude: string[] = [];
  let includeVendor = false;
  let turns = 250;
  let durationMs = 1200;
  let trace = true;
  let noInline = false;
  let dev = false;
  let distDir: string | undefined;
  let json = false;
  let outPath: string | undefined;
  let inputPath: string | undefined;
  let comparePath: string | undefined;

  const validScenarios = new Set<string>(ALL_HOTSPOT_SCENARIOS);
  const validSorts = new Set<string>(HOTSPOT_SORT_KEYS);

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]!;
    if (arg === "--json") {
      json = true;
    } else if (arg === "--include-vendor") {
      includeVendor = true;
    } else if (arg === "--no-trace") {
      trace = false;
    } else if (arg === "--no-inline") {
      noInline = true;
    } else if (arg === "--dev") {
      dev = true;
    } else if (arg === "--scenario" && argv[i + 1]) {
      const raw = argv[++i]!;
      if (raw === "all") {
        scenarios = [...ALL_HOTSPOT_SCENARIOS];
      } else {
        const list = raw
          .split(",")
          .map((s) => s.trim())
          .filter(Boolean);
        const bad = list.filter((s) => !validScenarios.has(s));
        if (bad.length > 0) {
          throw new Error(
            `Unknown --scenario value(s): ${bad.join(", ")}. Valid: all, ${ALL_HOTSPOT_SCENARIOS.join(", ")}`,
          );
        }
        scenarios = list as HotspotScenarioName[];
      }
    } else if (arg === "--top" && argv[i + 1]) {
      const parsed = Number(argv[++i]);
      if (!Number.isInteger(parsed) || parsed < 1 || parsed > 500) {
        throw new Error(`Invalid --top value: ${argv[i]}`);
      }
      top = parsed;
    } else if (arg === "--sort" && argv[i + 1]) {
      const raw = argv[++i]!;
      if (!validSorts.has(raw)) {
        throw new Error(`Invalid --sort value: ${raw}. Valid: ${HOTSPOT_SORT_KEYS.join(", ")}`);
      }
      sort = raw as HotspotSortKey;
    } else if (arg === "--filter" && argv[i + 1]) {
      filter = argv[++i];
    } else if (arg === "--exclude" && argv[i + 1]) {
      exclude = argv[++i]!.split(",")
        .map((s) => s.trim())
        .filter(Boolean);
    } else if (arg === "--turns" && argv[i + 1]) {
      const parsed = Number(argv[++i]);
      if (!Number.isInteger(parsed) || parsed < 10 || parsed > 10_000) {
        throw new Error(`Invalid --turns value: ${argv[i]}`);
      }
      turns = parsed;
    } else if (arg === "--duration-ms" && argv[i + 1]) {
      const parsed = Number(argv[++i]);
      if (!Number.isFinite(parsed) || parsed < 100 || parsed > 30_000) {
        throw new Error(`Invalid --duration-ms value: ${argv[i]}`);
      }
      durationMs = parsed;
    } else if (arg === "--dist" && argv[i + 1]) {
      distDir = path.resolve(argv[++i]!);
    } else if (arg === "--out" && argv[i + 1]) {
      outPath = path.resolve(argv[++i]!);
    } else if (arg === "--input" && argv[i + 1]) {
      inputPath = path.resolve(argv[++i]!);
    } else if (arg === "--compare" && argv[i + 1]) {
      comparePath = path.resolve(argv[++i]!);
    } else if (arg === "--help" || arg === "-h") {
      console.log(
        [
          "Usage: bun scripts/hotspot-profiler.ts [options]",
          "",
          "  --scenario all|a,b     Scenarios: " + ALL_HOTSPOT_SCENARIOS.join(", "),
          "  --top N                Rows to print (default: 20)",
          "  --sort KEY             Sort by: " + HOTSPOT_SORT_KEYS.join(", "),
          "  --filter SUBSTR        Filter function or file:line by substring",
          "  --exclude A,B          Comma-separated file path substrings to exclude",
          "  --include-vendor       Include node_modules/runtime frames (default: app code only)",
          "  --turns N              Seeded conversation turns (default: 250)",
          "  --duration-ms N        Workload window per scenario in ms (default: 1200)",
          "  --no-trace             Skip Chromium timeline layout/recalc stack tracing",
          "  --no-inline            Pass --max-inlined-bytecode-size=0 to V8 for finer frames",
          "  --dev                  Serve via Vite dev server instead of production sourcemap build",
          "  --dist DIR             Reuse an existing production sourcemap build directory",
          "  --input FILE.json      Re-query a saved JSON report offline (no browser launch)",
          "  --compare BASE.json    Compare against a baseline JSON report (before -> after)",
          "  --out FILE.json        Save full JSON report to file",
          "  --json                 Print machine-readable JSON to stdout",
        ].join("\n"),
      );
      process.exit(0);
    } else {
      throw new Error(`Unknown argument: ${arg}`);
    }
  }

  return {
    scenarios,
    top,
    sort,
    filter,
    exclude,
    includeVendor,
    turns,
    durationMs,
    trace,
    noInline,
    dev,
    distDir,
    json,
    outPath,
    inputPath,
    comparePath,
  };
}

async function startPaneServer(
  webviewsRoot: string,
  options: Pick<HotspotCliOptions, "dev" | "distDir">,
  cleanups: (() => Promise<void> | void)[],
): Promise<{
  baseUrl: string;
  distDir?: string;
  preloadedMaps?: Map<string, EncodedSourceMap>;
  mode: "prod" | "dev" | "dist";
}> {
  const configFile = path.join(webviewsRoot, "vite.config.acpmux-pane.mjs");
  if (options.dev) {
    const { createServer } = await import("vite");
    const { warmViteServer } = await import("../test/support/warmDevServer");
    const preloadedMaps = new Map<string, EncodedSourceMap>();
    const vite = await createServer({
      configFile,
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    cleanups.push(() => vite.close());
    await vite.listen();
    const { port } = vite.httpServer!.address() as { port: number };
    const baseUrl = `http://127.0.0.1:${port}`;
    await warmViteServer(vite, "/?mock");

    // Capture inline source maps from Vite's transformed module graph for exact line resolution.
    for (const mod of vite.moduleGraph.urlToModuleMap.values()) {
      const code = mod.transformResult?.code;
      if (code && mod.url.includes("/src/")) {
        const inlineMap = extractInlineSourceMap(code);
        if (inlineMap) preloadedMaps.set(mod.url.split("?")[0]!, inlineMap);
      }
    }
    return { baseUrl, preloadedMaps, mode: "dev" };
  }

  let outDir = options.distDir;
  const cachedReady = outDir ? fs.existsSync(path.join(outDir, "index.html")) : false;
  const mode: "prod" | "dist" = cachedReady ? "dist" : "prod";
  if (!cachedReady) {
    if (!outDir) {
      outDir = fs.mkdtempSync(path.join(process.env.TMPDIR ?? os.tmpdir(), "cmux-hotspot-pane-"));
      cleanups.push(() => fs.rmSync(outDir!, { recursive: true, force: true }));
    } else {
      fs.mkdirSync(outDir, { recursive: true });
    }
    const { build } = await import("vite");
    await build({
      configFile,
      build: {
        outDir,
        emptyOutDir: true,
        // Keep function names legible while still running production React + Vite bundling + source maps.
        minify: false,
        sourcemap: true,
      },
      logLevel: "error",
    });
  }

  const serveDir = outDir!;
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    async fetch(request) {
      const pathname = new URL(request.url).pathname;
      const file = Bun.file(path.join(serveDir, pathname === "/" ? "index.html" : pathname));
      return (await file.exists()) ? new Response(file) : new Response("not found", { status: 404 });
    },
  });
  cleanups.push(() => server.stop(true));
  return { baseUrl: `http://127.0.0.1:${server.port}`, distDir: serveDir, mode };
}

export async function runLiveProfiler(
  webviewsRoot: string,
  options: HotspotCliOptions,
): Promise<HotspotProfilerReport> {
  if (playwrightRefusedHere()) {
    throw new Error(NO_PLAYWRIGHT_ON_MACS);
  }
  const cleanups: (() => Promise<void> | void)[] = [];
  let browser: Browser | undefined;
  try {
    const served = await startPaneServer(webviewsRoot, options, cleanups);
    const resolve = createSourceResolver({
      distDir: served.distDir,
      preloadedMaps: served.preloadedMaps,
    });

    const jsFlags = ["--min-semi-space-size=32"];
    if (options.noInline) jsFlags.push("--max-inlined-bytecode-size=0");
    enableSystemChrome(chromium);
    browser = await chromium.launch({
      headless: true,
      args: [`--js-flags=${jsFlags.join(" ")}`],
    });

    // Pre-seed scenario pages concurrently so multi-scenario runs stay under 15s, then profile
    // each page strictly one at a time to avoid cross-scenario CPU contention.
    const prepared: PreparedScenarioPage[] = [];
    try {
      const settled = await Promise.all(
        options.scenarios.map((scenario) => prepareScenarioPage(browser!, scenario, served.baseUrl, options.turns)),
      );
      prepared.push(...settled);
    } catch (error) {
      await Promise.all(prepared.map((item) => item.context.close().catch(() => {})));
      throw error;
    }

    const scenarioReports: HotspotProfilerReport["scenarios"] = [];
    try {
      while (prepared.length > 0) {
        const next = prepared.shift()!;
        const result = await profilePreparedScenario(browser, next, {
          durationMs: options.durationMs,
          trace: options.trace,
          resolve,
        });
        scenarioReports.push(result);
      }
    } finally {
      await Promise.all(prepared.map((item) => item.context.close().catch(() => {})));
    }

    return {
      schemaVersion: 1,
      timestamp: new Date().toISOString(),
      mode: served.mode,
      turns: options.turns,
      durationMs: options.durationMs,
      scenarios: scenarioReports,
    };
  } finally {
    await browser?.close().catch(() => {});
    while (cleanups.length > 0) {
      await Promise.resolve(cleanups.pop()?.()).catch(() => {});
    }
  }
}

async function main(): Promise<void> {
  const options = parseHotspotCliArgs(process.argv.slice(2));
  const webviewsRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");

  const report: HotspotProfilerReport = options.inputPath
    ? (JSON.parse(fs.readFileSync(options.inputPath, "utf8")) as HotspotProfilerReport)
    : await runLiveProfiler(webviewsRoot, options);

  if (options.outPath) {
    fs.mkdirSync(path.dirname(options.outPath), { recursive: true });
    fs.writeFileSync(options.outPath, JSON.stringify(report, null, 2));
  }

  if (options.comparePath) {
    const baseline = JSON.parse(fs.readFileSync(options.comparePath, "utf8")) as HotspotProfilerReport;
    const diff = compareReports(baseline, report, {
      scenarios: options.scenarios,
      top: options.top,
      filter: options.filter,
      exclude: options.exclude,
      includeVendor: options.includeVendor,
    });
    if (options.json) {
      console.log(JSON.stringify(diff, null, 2));
    } else {
      console.log(formatComparisonTable(diff));
    }
    return;
  }

  const ranked = queryHotspots(report, {
    scenarios: options.scenarios,
    top: options.top,
    sort: options.sort,
    filter: options.filter,
    exclude: options.exclude,
    includeVendor: options.includeVendor,
  });

  if (options.json) {
    console.log(JSON.stringify({ report, query: ranked }, null, 2));
  } else {
    console.log(formatScenarioSummary(report, options.scenarios));
    console.log("");
    console.log(
      `Top ${ranked.length} Hotspots (sort=${options.sort}${options.filter ? ` filter=${options.filter}` : ""}${options.exclude.length ? ` exclude=${options.exclude.join(",")}` : ""}):`,
    );
    console.log(formatHotspotTable(ranked));
  }
}

if (import.meta.main) {
  main().catch((err) => {
    console.error(err instanceof Error ? err.message : String(err));
    process.exit(1);
  });
}
