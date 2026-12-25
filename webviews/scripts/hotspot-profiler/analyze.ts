// l10n-allow-file: developer profiling CLI analysis engine, not shipped UI.
import fs from "node:fs";
import path from "node:path";
import { originalPositionFor, TraceMap, type EncodedSourceMap } from "@jridgewell/trace-mapping";
import type {
  CdpCpuProfile,
  CdpPerformanceMetric,
  HotspotComparisonReport,
  HotspotDiffEntry,
  HotspotEntry,
  HotspotProfilerReport,
  HotspotQueryOptions,
  HotspotSortKey,
  ResolvedLocation,
  ScenarioMetrics,
  ScenarioMetricsDiff,
  TimelineTraceEvent,
} from "./types";

const IGNORED_FUNCTIONS = new Set(["(root)", "(idle)", "(program)", "(garbage collector)"]);

const round2 = (n: number) => Math.round(n * 100) / 100;
const round3 = (n: number) => Math.round(n * 1000) / 1000;

/**
 * Normalizes a source-map path or dev-server URL pathname into a stable repo-relative path
 * (`webviews/src/...` for app code, or a clean `node_modules/...` / basename path for vendor code).
 */
export function normalizeSourcePath(raw: string): { file: string; isAppCode: boolean } {
  let cleaned = raw.split("?")[0]!.split("#")[0]!.replace(/\\/g, "/");
  // Strip http(s)://host:port origin if present
  cleaned = cleaned.replace(/^https?:\/\/[^/]+/, "");
  // Strip leading ../ or /@fs/ prefixes
  cleaned = cleaned.replace(/^\/@fs\//, "/");
  const webviewsSrcIdx = cleaned.lastIndexOf("/webviews/src/");
  if (webviewsSrcIdx >= 0) {
    return { file: cleaned.slice(webviewsSrcIdx + 1), isAppCode: true };
  }
  const srcMatch = /(?:^|\/)(src\/.+)$/.exec(cleaned);
  if (srcMatch && !cleaned.includes("node_modules/")) {
    return { file: `webviews/${srcMatch[1]!}`, isAppCode: true };
  }
  const nmIdx = cleaned.indexOf("node_modules/");
  if (nmIdx >= 0) {
    return { file: cleaned.slice(nmIdx), isAppCode: false };
  }
  const stripped = cleaned.replace(/^(\.\.\/)+/, "").replace(/^\/+/, "");
  if (stripped.startsWith("webviews/src/")) {
    return { file: stripped, isAppCode: true };
  }
  return { file: stripped || "(native)", isAppCode: false };
}

export type SourceLocationResolver = (url: string, lineZeroBased: number, columnZeroBased: number) => ResolvedLocation;

const INLINE_MAP_RE =
  /\/\/[#@]\s*sourceMappingURL=data:application\/json(?:;charset=[^;,\s]+)?;base64,([A-Za-z0-9+/=]+)/;

/**
 * Extracts an inline base64 source map from transformed module source text (e.g. Vite dev server).
 */
export function extractInlineSourceMap(code: string): EncodedSourceMap | null {
  const match = INLINE_MAP_RE.exec(code);
  if (!match?.[1]) return null;
  try {
    return JSON.parse(Buffer.from(match[1], "base64").toString("utf8")) as EncodedSourceMap;
  } catch {
    return null;
  }
}

/**
 * Builds a synchronous frame resolver backed by external `.map` files in a dist directory and/or
 * pre-fetched source maps keyed by URL pathname (for Vite dev server inline source maps).
 */
export function createSourceResolver(options: {
  distDir?: string;
  preloadedMaps?: ReadonlyMap<string, EncodedSourceMap>;
}): SourceLocationResolver {
  const cache = new Map<string, TraceMap | null>();

  const loadTraceMap = (url: string): TraceMap | null => {
    const cacheKey = url.split("?")[0]!;
    if (cache.has(cacheKey)) return cache.get(cacheKey)!;

    let rawMap: EncodedSourceMap | undefined;
    if (options.preloadedMaps) {
      rawMap = options.preloadedMaps.get(url) ?? options.preloadedMaps.get(cacheKey);
      if (!rawMap) {
        try {
          const pathname = new URL(url).pathname;
          rawMap = options.preloadedMaps.get(pathname);
        } catch {
          // Not an absolute URL
        }
      }
    }

    if (!rawMap && options.distDir) {
      let pathname = cacheKey;
      try {
        pathname = new URL(cacheKey).pathname;
      } catch {
        // Keep relative path
      }
      const rel = pathname.replace(/^\/+/, "");
      const candidates = [
        path.join(options.distDir, `${rel}.map`),
        path.join(options.distDir, "assets", `${path.basename(rel)}.map`),
      ];
      for (const candidate of candidates) {
        if (fs.existsSync(candidate)) {
          try {
            rawMap = JSON.parse(fs.readFileSync(candidate, "utf8")) as EncodedSourceMap;
            break;
          } catch {
            // Ignore malformed map
          }
        }
      }
    }

    const traceMap = rawMap ? new TraceMap(rawMap) : null;
    cache.set(cacheKey, traceMap);
    return traceMap;
  };

  return (url: string, lineZeroBased: number, columnZeroBased: number): ResolvedLocation => {
    if (!url) {
      return {
        file: "(native)",
        line: Math.max(0, lineZeroBased + 1),
        column: Math.max(0, columnZeroBased + 1),
        isAppCode: false,
      };
    }
    const traceMap = loadTraceMap(url);
    if (traceMap) {
      const mapped = originalPositionFor(traceMap, {
        line: Math.max(1, lineZeroBased + 1),
        column: Math.max(0, columnZeroBased),
      });
      if (mapped.source) {
        const norm = normalizeSourcePath(mapped.source);
        return {
          file: norm.file,
          line: mapped.line ?? Math.max(1, lineZeroBased + 1),
          column: (mapped.column ?? 0) + 1,
          isAppCode: norm.isAppCode,
        };
      }
    }
    const norm = normalizeSourcePath(url);
    return {
      file: norm.file,
      line: Math.max(1, lineZeroBased + 1),
      column: Math.max(1, columnZeroBased + 1),
      isAppCode: norm.isAppCode,
    };
  };
}

/**
 * Computes metric deltas from before/after CDP `Performance.getMetrics` snapshots.
 */
export function computePerformanceDelta(
  before: readonly CdpPerformanceMetric[],
  after: readonly CdpPerformanceMetric[],
  wallMs: number,
  cpuSamples: number,
  cpuSampledMs: number,
): ScenarioMetrics {
  const b = new Map(before.map((m) => [m.name, m.value]));
  const a = new Map(after.map((m) => [m.name, m.value]));
  const delta = (name: string) => Math.max(0, (a.get(name) ?? 0) - (b.get(name) ?? 0));
  const signedDelta = (name: string) => (a.get(name) ?? 0) - (b.get(name) ?? 0);

  return {
    wall_ms: round2(wallMs),
    script_ms: round2(delta("ScriptDuration") * 1000),
    task_ms: round2(delta("TaskDuration") * 1000),
    layouts: Math.round(delta("LayoutCount")),
    layout_ms: round2(delta("LayoutDuration") * 1000),
    recalcs: Math.round(delta("RecalcStyleCount")),
    recalc_ms: round2(delta("RecalcStyleDuration") * 1000),
    heap_delta_mb: round3(signedDelta("JSHeapUsedSize") / (1024 * 1024)),
    nodes_delta: Math.round(signedDelta("Nodes")),
    cpu_samples: cpuSamples,
    cpu_sampled_ms: round2(cpuSampledMs),
  };
}

/**
 * Aggregates a CDP `CPUProfile` and optional Chrome timeline trace (`Layout`/`UpdateLayoutTree`
 * stacks) into per-`function @ file:line` hotspot rows with both `self_ms` and deduplicated
 * inclusive `total_ms`.
 */
export function analyzeScenarioProfile(options: {
  scenario: string;
  profile: CdpCpuProfile;
  traceEvents?: readonly TimelineTraceEvent[];
  resolve: SourceLocationResolver;
}): { hotspots: HotspotEntry[]; cpuSamples: number; cpuSampledMs: number } {
  const { scenario, profile, traceEvents = [], resolve } = options;
  const byId = new Map<number, CdpCpuProfile["nodes"][number]>();
  const parentOf = new Map<number, number>();
  for (const node of profile.nodes) {
    byId.set(node.id, node);
    for (const childId of node.children ?? []) {
      parentOf.set(childId, node.id);
    }
  }

  const resolvedNode = new Map<number, { key: string; fn: string; loc: ResolvedLocation } | null>();
  const getResolvedNode = (nodeId: number) => {
    if (resolvedNode.has(nodeId)) return resolvedNode.get(nodeId)!;
    const node = byId.get(nodeId);
    if (!node) {
      resolvedNode.set(nodeId, null);
      return null;
    }
    const fn = node.callFrame.functionName || "(anonymous)";
    if (IGNORED_FUNCTIONS.has(fn)) {
      resolvedNode.set(nodeId, null);
      return null;
    }
    const loc = resolve(node.callFrame.url, node.callFrame.lineNumber, node.callFrame.columnNumber);
    const key = `${fn}\u0000${loc.file}\u0000${loc.line}`;
    const entry = { key, fn, loc };
    resolvedNode.set(nodeId, entry);
    return entry;
  };

  const hotspots = new Map<string, HotspotEntry>();
  const ensureHotspot = (key: string, fn: string, loc: ResolvedLocation): HotspotEntry => {
    let entry = hotspots.get(key);
    if (!entry) {
      entry = {
        scenario,
        fn,
        file: loc.file,
        line: loc.line,
        column: loc.column,
        isAppCode: loc.isAppCode,
        self_ms: 0,
        total_ms: 0,
        samples: 0,
        layouts: 0,
        layout_ms: 0,
        recalcs: 0,
        recalc_ms: 0,
      };
      hotspots.set(key, entry);
    }
    return entry;
  };

  const samples = profile.samples ?? [];
  const deltas = profile.timeDeltas ?? [];
  let cpuSamples = 0;
  let cpuSampledMs = 0;

  for (let i = 0; i < samples.length; i += 1) {
    const sampleId = samples[i]!;
    // CDP timeDeltas[i] is microseconds elapsed before samples[i]; attribute the next interval (or fallback to current).
    const us = deltas[i + 1] ?? deltas[i] ?? 0;
    const ms = us > 0 ? us / 1000 : 0;

    const leaf = getResolvedNode(sampleId);
    if (!leaf) continue;

    cpuSamples += 1;
    cpuSampledMs += ms;

    const leafEntry = ensureHotspot(leaf.key, leaf.fn, leaf.loc);
    leafEntry.self_ms += ms;
    leafEntry.samples += 1;

    // Walk ancestors for inclusive total_ms, deduplicating recursive frames within a single sample.
    const seenKeys = new Set<string>();
    let cur: number | undefined = sampleId;
    let depth = 0;
    while (cur !== undefined && depth < 256) {
      const info = getResolvedNode(cur);
      if (info && !seenKeys.has(info.key)) {
        seenKeys.add(info.key);
        const entry = ensureHotspot(info.key, info.fn, info.loc);
        entry.total_ms += ms;
      }
      cur = parentOf.get(cur);
      depth += 1;
    }
  }

  // Attribute timeline Layout and UpdateLayoutTree events to the deepest app-code frame (else top script frame).
  for (const ev of traceEvents) {
    if (ev.ph !== "X" || (ev.name !== "Layout" && ev.name !== "UpdateLayoutTree")) continue;
    const stack = ev.args?.beginData?.stackTrace;
    if (!stack?.length) continue;
    const durMs = (ev.dur ?? 0) / 1000;
    let chosen: { fn: string; loc: ResolvedLocation } | undefined;
    for (const frame of stack) {
      if (!frame.url) continue;
      // Timeline stackTrace lineNumber/columnNumber are 1-based in Chromium traces.
      const loc = resolve(
        frame.url,
        Math.max(0, (frame.lineNumber ?? 1) - 1),
        Math.max(0, (frame.columnNumber ?? 1) - 1),
      );
      const fn = frame.functionName || "(anonymous)";
      if (!chosen) chosen = { fn, loc };
      if (loc.isAppCode) {
        chosen = { fn, loc };
        break;
      }
    }
    if (!chosen) continue;
    // V8 CPU profiles report a function's declaration line while Chromium timeline stacks report
    // the exact statement line inside that function. Merge layout/recalc counts onto the nearest
    // matching CPU hotspot in the same file so self_ms, total_ms, layouts, and recalcs unify cleanly.
    let target: HotspotEntry | undefined;
    let bestDist = Infinity;
    for (const existing of hotspots.values()) {
      if (existing.file !== chosen.loc.file) continue;
      if (chosen.fn !== "(anonymous)" && existing.fn !== chosen.fn) continue;
      const dist = chosen.loc.line - existing.line;
      if (dist >= 0 && dist <= 40 && dist < bestDist) {
        bestDist = dist;
        target = existing;
      }
    }
    const entry =
      target ?? ensureHotspot(`${chosen.fn}\u0000${chosen.loc.file}\u0000${chosen.loc.line}`, chosen.fn, chosen.loc);
    if (ev.name === "Layout") {
      entry.layouts += 1;
      entry.layout_ms += durMs;
    } else {
      entry.recalcs += 1;
      entry.recalc_ms += durMs;
    }
  }

  const list = [...hotspots.values()].map((h) => ({
    ...h,
    self_ms: round2(h.self_ms),
    total_ms: round2(h.total_ms),
    layout_ms: round2(h.layout_ms),
    recalc_ms: round2(h.recalc_ms),
  }));

  list.sort((a, b) => b.self_ms - a.self_ms || b.total_ms - a.total_ms || b.layouts - a.layouts);
  return { hotspots: list, cpuSamples, cpuSampledMs: round2(cpuSampledMs) };
}

function sortMetricValue(entry: HotspotEntry, sort: HotspotSortKey): number {
  switch (sort) {
    case "total_ms":
      return entry.total_ms;
    case "layouts":
      return entry.layouts;
    case "recalcs":
      return entry.recalcs;
    case "samples":
      return entry.samples;
    default:
      return entry.self_ms;
  }
}

/**
 * Queries, filters, excludes, and sorts hotspots across one or more scenarios in a report.
 */
export function queryHotspots(report: HotspotProfilerReport, options: HotspotQueryOptions): HotspotEntry[] {
  const scenarioSet = options.scenarios?.length ? new Set(options.scenarios) : undefined;
  const filterNeedle = options.filter?.trim().toLowerCase();
  const excludes = (options.exclude ?? []).map((p) => p.trim().toLowerCase()).filter(Boolean);

  const results: HotspotEntry[] = [];
  for (const sc of report.scenarios) {
    if (scenarioSet && !scenarioSet.has(sc.scenario)) continue;
    for (const h of sc.hotspots) {
      if (!options.includeVendor && !h.isAppCode) continue;
      if (filterNeedle) {
        const hay = `${h.fn} ${h.file}:${h.line} ${h.scenario}`.toLowerCase();
        if (!hay.includes(filterNeedle)) continue;
      }
      if (excludes.length > 0) {
        const fileLower = h.file.toLowerCase();
        if (excludes.some((ex) => fileLower.includes(ex))) continue;
      }
      results.push(h);
    }
  }

  results.sort(
    (a, b) =>
      sortMetricValue(b, options.sort) - sortMetricValue(a, options.sort) ||
      b.self_ms - a.self_ms ||
      b.total_ms - a.total_ms,
  );
  return results.slice(0, Math.max(1, options.top));
}

/**
 * Compares a baseline report against a candidate report, returning per-scenario metric deltas
 * and per-hotspot (`scenario + fn + file:line`) before -> after deltas sorted by largest |delta|.
 */
export function compareReports(
  baseline: HotspotProfilerReport,
  candidate: HotspotProfilerReport,
  options: Pick<HotspotQueryOptions, "scenarios" | "top" | "filter" | "exclude" | "includeVendor">,
): HotspotComparisonReport {
  const scenarioSet = options.scenarios?.length ? new Set(options.scenarios) : undefined;
  const baseScenarios = new Map(baseline.scenarios.map((s) => [s.scenario, s]));
  const candScenarios = new Map(candidate.scenarios.map((s) => [s.scenario, s]));
  const allNames = [...new Set([...baseScenarios.keys(), ...candScenarios.keys()])].filter(
    (name) => !scenarioSet || scenarioSet.has(name),
  );

  const emptyMetrics: ScenarioMetrics = {
    wall_ms: 0,
    script_ms: 0,
    task_ms: 0,
    layouts: 0,
    layout_ms: 0,
    recalcs: 0,
    recalc_ms: 0,
    heap_delta_mb: 0,
    nodes_delta: 0,
    cpu_samples: 0,
    cpu_sampled_ms: 0,
  };

  const scenarioDiffs: ScenarioMetricsDiff[] = allNames.map((scenario) => {
    const before = baseScenarios.get(scenario)?.metrics ?? emptyMetrics;
    const after = candScenarios.get(scenario)?.metrics ?? emptyMetrics;
    return {
      scenario,
      before,
      after,
      delta_script_ms: round2(after.script_ms - before.script_ms),
      delta_layout_ms: round2(after.layout_ms - before.layout_ms),
      delta_layouts: after.layouts - before.layouts,
      delta_recalc_ms: round2(after.recalc_ms - before.recalc_ms),
      delta_recalcs: after.recalcs - before.recalcs,
      delta_heap_mb: round3(after.heap_delta_mb - before.heap_delta_mb),
    };
  });

  const filterNeedle = options.filter?.trim().toLowerCase();
  const excludes = (options.exclude ?? []).map((p) => p.trim().toLowerCase()).filter(Boolean);
  const keep = (h: HotspotEntry) => {
    if (!options.includeVendor && !h.isAppCode) return false;
    if (filterNeedle && !`${h.fn} ${h.file}:${h.line} ${h.scenario}`.toLowerCase().includes(filterNeedle)) return false;
    if (excludes.some((ex) => h.file.toLowerCase().includes(ex))) return false;
    return true;
  };

  const keyOf = (h: HotspotEntry) => `${h.scenario}\u0000${h.fn}\u0000${h.file}\u0000${h.line}`;
  const beforeMap = new Map<string, HotspotEntry>();
  const afterMap = new Map<string, HotspotEntry>();
  for (const name of allNames) {
    for (const h of baseScenarios.get(name)?.hotspots ?? []) if (keep(h)) beforeMap.set(keyOf(h), h);
    for (const h of candScenarios.get(name)?.hotspots ?? []) if (keep(h)) afterMap.set(keyOf(h), h);
  }

  const allKeys = new Set([...beforeMap.keys(), ...afterMap.keys()]);
  const hotspotDiffs: HotspotDiffEntry[] = [];
  for (const key of allKeys) {
    const b = beforeMap.get(key);
    const a = afterMap.get(key);
    const ref = a ?? b!;
    const beforeSelf = b?.self_ms ?? 0;
    const afterSelf = a?.self_ms ?? 0;
    const beforeTotal = b?.total_ms ?? 0;
    const afterTotal = a?.total_ms ?? 0;
    const beforeLayouts = b?.layouts ?? 0;
    const afterLayouts = a?.layouts ?? 0;
    const beforeRecalcs = b?.recalcs ?? 0;
    const afterRecalcs = a?.recalcs ?? 0;
    hotspotDiffs.push({
      scenario: ref.scenario,
      fn: ref.fn,
      file: ref.file,
      line: ref.line,
      before_self_ms: beforeSelf,
      after_self_ms: afterSelf,
      delta_self_ms: round2(afterSelf - beforeSelf),
      before_total_ms: beforeTotal,
      after_total_ms: afterTotal,
      delta_total_ms: round2(afterTotal - beforeTotal),
      before_layouts: beforeLayouts,
      after_layouts: afterLayouts,
      delta_layouts: afterLayouts - beforeLayouts,
      before_recalcs: beforeRecalcs,
      after_recalcs: afterRecalcs,
      delta_recalcs: afterRecalcs - beforeRecalcs,
    });
  }

  hotspotDiffs.sort(
    (a, b) =>
      Math.abs(b.delta_self_ms) - Math.abs(a.delta_self_ms) ||
      Math.abs(b.delta_layouts) - Math.abs(a.delta_layouts) ||
      b.before_self_ms - a.before_self_ms,
  );

  return {
    scenarios: scenarioDiffs,
    hotspots: hotspotDiffs.slice(0, Math.max(1, options.top)),
  };
}

function padR(str: string, width: number): string {
  return str.length >= width ? str.slice(0, width) : str + " ".repeat(width - str.length);
}
function padL(str: string, width: number): string {
  return str.length >= width ? str : " ".repeat(width - str.length) + str;
}

export function formatScenarioSummary(report: HotspotProfilerReport, scenarios?: readonly string[]): string {
  const set = scenarios?.length ? new Set(scenarios) : undefined;
  const rows = report.scenarios.filter((s) => !set || set.has(s.scenario));
  const lines = [
    "Scenario Summary (CDP Performance.getMetrics + CPU Profiler):",
    `${padR("scenario", 18)} | ${padL("script_ms", 9)} | ${padL("task_ms", 8)} | ${padL("layouts", 7)} | ${padL("layout_ms", 9)} | ${padL("recalcs", 7)} | ${padL("recalc_ms", 9)} | ${padL("heap_mb", 8)}`,
    "-".repeat(94),
  ];
  for (const s of rows) {
    const m = s.metrics;
    const heapStr = `${m.heap_delta_mb >= 0 ? "+" : ""}${m.heap_delta_mb.toFixed(2)}`;
    lines.push(
      `${padR(s.scenario, 18)} | ${padL(m.script_ms.toFixed(1), 9)} | ${padL(m.task_ms.toFixed(1), 8)} | ${padL(String(m.layouts), 7)} | ${padL(m.layout_ms.toFixed(1), 9)} | ${padL(String(m.recalcs), 7)} | ${padL(m.recalc_ms.toFixed(1), 9)} | ${padL(heapStr, 8)}`,
    );
  }
  return lines.join("\n");
}

export function formatHotspotTable(entries: readonly HotspotEntry[]): string {
  const header = `${padL("rank", 4)} | ${padR("scenario", 16)} | ${padL("self_ms", 8)} | ${padL("total_ms", 8)} | ${padL("samples", 7)} | ${padL("lay/rec", 9)} | ${padR("function", 28)} | file:line`;
  const lines = [header, "-".repeat(126)];
  entries.forEach((h, idx) => {
    const layRec = `${h.layouts}/${h.recalcs}`;
    lines.push(
      `${padL(String(idx + 1), 4)} | ${padR(h.scenario, 16)} | ${padL(h.self_ms.toFixed(2), 8)} | ${padL(h.total_ms.toFixed(2), 8)} | ${padL(String(h.samples), 7)} | ${padL(layRec, 9)} | ${padR(h.fn, 28)} | ${h.file}:${h.line}`,
    );
  });
  return lines.join("\n");
}

export function formatComparisonTable(diff: HotspotComparisonReport): string {
  const fmtSigned = (n: number, digits = 1) => `${n >= 0 ? "+" : ""}${n.toFixed(digits)}`;
  const lines = [
    "Scenario Delta (Before -> After):",
    `${padR("scenario", 18)} | ${padL("script_ms", 18)} | ${padL("layouts", 15)} | ${padL("layout_ms", 18)} | ${padL("recalcs", 15)}`,
    "-".repeat(96),
  ];
  for (const s of diff.scenarios) {
    lines.push(
      `${padR(s.scenario, 18)} | ${padL(`${s.before.script_ms.toFixed(1)} -> ${s.after.script_ms.toFixed(1)} (${fmtSigned(s.delta_script_ms)})`, 18)} | ${padL(`${s.before.layouts}->${s.after.layouts} (${s.delta_layouts >= 0 ? "+" : ""}${s.delta_layouts})`, 15)} | ${padL(`${s.before.layout_ms.toFixed(1)}->${s.after.layout_ms.toFixed(1)} (${fmtSigned(s.delta_layout_ms)})`, 18)} | ${padL(`${s.before.recalcs}->${s.after.recalcs} (${s.delta_recalcs >= 0 ? "+" : ""}${s.delta_recalcs})`, 15)}`,
    );
  }
  lines.push("");
  lines.push("Hotspot Delta (sorted by |delta_self_ms|):");
  lines.push(
    `${padL("rank", 4)} | ${padR("scenario", 16)} | ${padL("self_before", 11)} | ${padL("self_after", 10)} | ${padL("delta_ms", 9)} | ${padL("d_lay/rec", 9)} | ${padR("function", 24)} | file:line`,
  );
  lines.push("-".repeat(126));
  diff.hotspots.forEach((h, idx) => {
    const dLay = `${h.delta_layouts >= 0 ? "+" : ""}${h.delta_layouts}/${h.delta_recalcs >= 0 ? "+" : ""}${h.delta_recalcs}`;
    lines.push(
      `${padL(String(idx + 1), 4)} | ${padR(h.scenario, 16)} | ${padL(h.before_self_ms.toFixed(2), 11)} | ${padL(h.after_self_ms.toFixed(2), 10)} | ${padL(fmtSigned(h.delta_self_ms, 2), 9)} | ${padL(dLay, 9)} | ${padR(h.fn, 24)} | ${h.file}:${h.line}`,
    );
  });
  return lines.join("\n");
}
