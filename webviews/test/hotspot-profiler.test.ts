// l10n-allow-file: unit tests for the Queryable WebViews 120Hz Hotspot Profiler CLI.
import { describe, expect, test } from "bun:test";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import type { EncodedSourceMap } from "@jridgewell/trace-mapping";
import { parseHotspotCliArgs } from "../scripts/hotspot-profiler";
import {
  analyzeScenarioProfile,
  compareReports,
  computePerformanceDelta,
  createSourceResolver,
  extractInlineSourceMap,
  formatComparisonTable,
  formatHotspotTable,
  formatScenarioSummary,
  normalizeSourcePath,
  queryHotspots,
} from "../scripts/hotspot-profiler/analyze";
import type { CdpCpuProfile, HotspotProfilerReport, TimelineTraceEvent } from "../scripts/hotspot-profiler/types";

describe("hotspot-profiler CLI arg parser", () => {
  test("parses defaults and full query/compare options", () => {
    const defaults = parseHotspotCliArgs([]);
    expect(defaults.scenarios.length).toBe(5);
    expect(defaults.top).toBe(20);
    expect(defaults.sort).toBe("self_ms");
    expect(defaults.includeVendor).toBe(false);
    expect(defaults.trace).toBe(true);

    const parsed = parseHotspotCliArgs([
      "--scenario",
      "transcript-fling,rail-hover-scrub",
      "--top",
      "10",
      "--sort",
      "layouts",
      "--filter",
      "scrollMotion",
      "--exclude",
      "mock.ts,loadDebug.ts",
      "--turns",
      "500",
      "--duration-ms",
      "1500",
      "--no-trace",
      "--no-inline",
      "--include-vendor",
      "--json",
      "--out",
      "/tmp/out.json",
      "--input",
      "/tmp/in.json",
      "--compare",
      "/tmp/base.json",
    ]);
    expect(parsed.scenarios).toEqual(["transcript-fling", "rail-hover-scrub"]);
    expect(parsed.top).toBe(10);
    expect(parsed.sort).toBe("layouts");
    expect(parsed.filter).toBe("scrollMotion");
    expect(parsed.exclude).toEqual(["mock.ts", "loadDebug.ts"]);
    expect(parsed.turns).toBe(500);
    expect(parsed.durationMs).toBe(1500);
    expect(parsed.trace).toBe(false);
    expect(parsed.noInline).toBe(true);
    expect(parsed.includeVendor).toBe(true);
    expect(parsed.json).toBe(true);
    expect(parsed.outPath).toBe(path.resolve("/tmp/out.json"));
    expect(parsed.inputPath).toBe(path.resolve("/tmp/in.json"));
    expect(parsed.comparePath).toBe(path.resolve("/tmp/base.json"));
  });

  test("rejects unknown scenario, sort key, or flag", () => {
    expect(() => parseHotspotCliArgs(["--scenario", "bogus"])).toThrow(/Unknown --scenario/);
    expect(() => parseHotspotCliArgs(["--sort", "bogus"])).toThrow(/Invalid --sort/);
    expect(() => parseHotspotCliArgs(["--top", "0"])).toThrow(/Invalid --top/);
    expect(() => parseHotspotCliArgs(["--wat"])).toThrow(/Unknown argument/);
  });
});

describe("source path normalization and source-map resolution", () => {
  test("classifies app vs vendor paths cleanly", () => {
    expect(normalizeSourcePath("http://127.0.0.1:4123/src/agent-session/acpmux/App.tsx?t=123")).toEqual({
      file: "webviews/src/agent-session/acpmux/App.tsx",
      isAppCode: true,
    });
    expect(normalizeSourcePath("../../src/ui/Menu.tsx")).toEqual({
      file: "webviews/src/ui/Menu.tsx",
      isAppCode: true,
    });
    expect(normalizeSourcePath("http://127.0.0.1:4123/node_modules/react-dom/client.js")).toEqual({
      file: "node_modules/react-dom/client.js",
      isAppCode: false,
    });
  });

  test("resolves external .map files and inline base64 source maps to exact webviews/src line:col", () => {
    // Simple VLQ map: line 1 col 0 -> source 0 line 42 (0-based 41 -> VLQ "qC") col 4 (VLQ "I")
    const rawMap: EncodedSourceMap = {
      version: 3,
      sources: ["../src/agent-session/acpmux/threadMinimap/scrollMotion.ts"],
      names: [],
      mappings: "AAyCI",
    };

    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "hotspot-map-test-"));
    try {
      fs.mkdirSync(path.join(tmpDir, "assets"), { recursive: true });
      fs.writeFileSync(path.join(tmpDir, "assets", "pane.js.map"), JSON.stringify(rawMap));

      const resolver = createSourceResolver({ distDir: tmpDir });
      const resolved = resolver("http://127.0.0.1:5173/assets/pane.js", 0, 0);
      expect(resolved).toEqual({
        file: "webviews/src/agent-session/acpmux/threadMinimap/scrollMotion.ts",
        line: 42,
        column: 5,
        isAppCode: true,
      });

      const b64 = Buffer.from(JSON.stringify(rawMap)).toString("base64");
      const extracted = extractInlineSourceMap(
        `console.log(1);\n//# sourceMappingURL=data:application/json;charset=utf-8;base64,${b64}\n`,
      );
      expect(extracted?.sources).toEqual(rawMap.sources);
      const inlineResolver = createSourceResolver({
        preloadedMaps: new Map([["/src/bundle.js", extracted!]]),
      });
      const inlineResolved = inlineResolver("http://127.0.0.1:5173/src/bundle.js", 0, 0);
      expect(inlineResolved.file).toBe("webviews/src/agent-session/acpmux/threadMinimap/scrollMotion.ts");
      expect(inlineResolved.line).toBe(42);
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });
});

describe("CPU profile aggregation, timeline layout attribution, query, and compare", () => {
  test("computes self_ms, recursion-deduplicated total_ms, and joins Layout/UpdateLayoutTree onto matching functions", () => {
    const profile: CdpCpuProfile = {
      nodes: [
        { id: 1, callFrame: { functionName: "(root)", url: "", lineNumber: 0, columnNumber: 0 }, children: [2, 5] },
        {
          id: 2,
          callFrame: { functionName: "outer", url: "http://127.0.0.1/src/a.ts", lineNumber: 9, columnNumber: 0 },
          children: [3],
        },
        {
          id: 3,
          callFrame: { functionName: "recurse", url: "http://127.0.0.1/src/b.ts", lineNumber: 19, columnNumber: 0 },
          children: [4],
        },
        {
          id: 4,
          callFrame: { functionName: "recurse", url: "http://127.0.0.1/src/b.ts", lineNumber: 19, columnNumber: 0 },
          children: [],
        },
        { id: 5, callFrame: { functionName: "(idle)", url: "", lineNumber: 0, columnNumber: 0 }, children: [] },
      ],
      samples: [4, 2, 5],
      // timeDeltas[i+1] attributed to samples[i]: 10ms to sample 4, 4ms to sample 2, 20ms to idle (ignored)
      timeDeltas: [0, 10_000, 4_000, 20_000],
    };

    const traceEvents: TimelineTraceEvent[] = [
      {
        name: "Layout",
        ph: "X",
        dur: 3_500,
        args: {
          beginData: {
            stackTrace: [
              // Statement on line 24 inside recurse (declared on line 20)
              { functionName: "recurse", url: "http://127.0.0.1/src/b.ts", lineNumber: 24, columnNumber: 1 },
              { functionName: "outer", url: "http://127.0.0.1/src/a.ts", lineNumber: 12, columnNumber: 1 },
            ],
          },
        },
      },
      {
        name: "UpdateLayoutTree",
        ph: "X",
        dur: 1_500,
        args: {
          beginData: {
            stackTrace: [
              { functionName: "recurse", url: "http://127.0.0.1/src/b.ts", lineNumber: 23, columnNumber: 1 },
            ],
          },
        },
      },
    ];

    const resolve = createSourceResolver({});
    const { hotspots, cpuSamples, cpuSampledMs } = analyzeScenarioProfile({
      scenario: "transcript-fling",
      profile,
      traceEvents,
      resolve,
    });

    expect(cpuSamples).toBe(2);
    expect(cpuSampledMs).toBe(14);

    const recurse = hotspots.find((h) => h.fn === "recurse")!;
    const outer = hotspots.find((h) => h.fn === "outer")!;
    // Recursion deduplication: node 4 -> node 3 must NOT double-count 10ms as 20ms!
    expect(recurse.self_ms).toBe(10);
    expect(recurse.total_ms).toBe(10);
    expect(recurse.layouts).toBe(1);
    expect(recurse.layout_ms).toBe(3.5);
    expect(recurse.recalcs).toBe(1);
    expect(recurse.recalc_ms).toBe(1.5);

    expect(outer.self_ms).toBe(4);
    expect(outer.total_ms).toBe(14);
  });

  test("computes Performance.getMetrics delta, queries/excludes hotspots, and formats before -> after comparison", () => {
    const metrics = computePerformanceDelta(
      [
        { name: "ScriptDuration", value: 0.1 },
        { name: "TaskDuration", value: 0.2 },
        { name: "LayoutCount", value: 5 },
        { name: "LayoutDuration", value: 0.01 },
        { name: "RecalcStyleCount", value: 10 },
        { name: "RecalcStyleDuration", value: 0.02 },
        { name: "JSHeapUsedSize", value: 10 * 1024 * 1024 },
        { name: "Nodes", value: 1000 },
      ],
      [
        { name: "ScriptDuration", value: 0.25 },
        { name: "TaskDuration", value: 0.5 },
        { name: "LayoutCount", value: 25 },
        { name: "LayoutDuration", value: 0.04 },
        { name: "RecalcStyleCount", value: 40 },
        { name: "RecalcStyleDuration", value: 0.07 },
        { name: "JSHeapUsedSize", value: 12 * 1024 * 1024 },
        { name: "Nodes", value: 1120 },
      ],
      1000,
      500,
      150,
    );
    expect(metrics.script_ms).toBe(150);
    expect(metrics.layouts).toBe(20);
    expect(metrics.recalcs).toBe(30);
    expect(metrics.heap_delta_mb).toBe(2);
    expect(metrics.nodes_delta).toBe(120);

    const baseline: HotspotProfilerReport = {
      schemaVersion: 1,
      timestamp: "2026-12-15T00:00:00.000Z",
      mode: "prod",
      turns: 250,
      durationMs: 1000,
      scenarios: [
        {
          scenario: "transcript-fling",
          metrics,
          hotspots: [
            {
              scenario: "transcript-fling",
              fn: "step",
              file: "webviews/src/agent-session/acpmux/threadMinimap/scrollMotion.ts",
              line: 182,
              column: 1,
              isAppCode: true,
              self_ms: 40,
              total_ms: 55,
              samples: 200,
              layouts: 12,
              layout_ms: 8,
              recalcs: 24,
              recalc_ms: 14,
            },
            {
              scenario: "transcript-fling",
              fn: "renderVendor",
              file: "node_modules/react-dom/index.js",
              line: 10,
              column: 1,
              isAppCode: false,
              self_ms: 90,
              total_ms: 90,
              samples: 450,
              layouts: 0,
              layout_ms: 0,
              recalcs: 0,
              recalc_ms: 0,
            },
          ],
        },
      ],
    };

    const candidate: HotspotProfilerReport = {
      ...baseline,
      scenarios: [
        {
          ...baseline.scenarios[0]!,
          metrics: { ...metrics, script_ms: 90, layouts: 4 },
          hotspots: [
            { ...baseline.scenarios[0]!.hotspots[0]!, self_ms: 5, total_ms: 8, layouts: 1, recalcs: 2 },
            baseline.scenarios[0]!.hotspots[1]!,
          ],
        },
      ],
    };

    const queried = queryHotspots(baseline, { top: 10, sort: "self_ms", includeVendor: false });
    expect(queried).toHaveLength(1);
    expect(queried[0]!.fn).toBe("step");

    const excluded = queryHotspots(baseline, {
      top: 10,
      sort: "self_ms",
      includeVendor: false,
      exclude: ["scrollMotion.ts"],
    });
    expect(excluded).toHaveLength(0);

    const diff = compareReports(baseline, candidate, { top: 10, includeVendor: false });
    expect(diff.scenarios[0]!.delta_script_ms).toBe(-60);
    expect(diff.scenarios[0]!.delta_layouts).toBe(-16);
    expect(diff.hotspots[0]!.delta_self_ms).toBe(-35);
    expect(diff.hotspots[0]!.delta_layouts).toBe(-11);

    expect(formatScenarioSummary(baseline)).toContain("transcript-fling");
    expect(formatHotspotTable(queried)).toContain("scrollMotion.ts:182");
    expect(formatComparisonTable(diff)).toContain("-35.00");
  });
});
