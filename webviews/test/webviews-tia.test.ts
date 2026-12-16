import { afterEach, describe, expect, test } from "bun:test";
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { buildTiaGraph, selectImpactedTests, type PathAlias } from "../scripts/tia/graph";
import { expectedMeanTimeToFailureMs, orderTestsSrpt } from "../scripts/tia/srpt";
import { parseTiaCliArgs } from "../scripts/webviews-tia";

const tempDirs: string[] = [];

function createFixtureRepo(files: Record<string, string>): { repoRoot: string; webviewsRoot: string } {
  const repoRoot = mkdtempSync(path.join(os.tmpdir(), "cmux-tia-test-"));
  tempDirs.push(repoRoot);
  const webviewsRoot = path.join(repoRoot, "webviews");
  mkdirSync(webviewsRoot, { recursive: true });
  for (const [rel, content] of Object.entries(files)) {
    const abs = path.join(repoRoot, rel);
    mkdirSync(path.dirname(abs), { recursive: true });
    writeFileSync(abs, content, "utf8");
  }
  return { repoRoot, webviewsRoot };
}

afterEach(() => {
  while (tempDirs.length > 0) {
    const dir = tempDirs.pop()!;
    rmSync(dir, { recursive: true, force: true });
  }
});

describe("webviews TIA reverse-graph selector", () => {
  test("selects direct, transitive, barrel re-export, dynamic import, CSS, JSON, and asset dependents with 0 misses", async () => {
    const { repoRoot, webviewsRoot } = createFixtureRepo({
      "webviews/package.json": JSON.stringify({ name: "fixture" }),
      "webviews/tsconfig.json": JSON.stringify({
        compilerOptions: {
          baseUrl: ".",
          paths: { "@core/*": ["src/core/*"] },
        },
      }),
      "webviews/src/core/leaf.ts": "export const leafValue = 42;\nexport type LeafType = { value: number };\n",
      "webviews/src/core/index.ts": 'export * from "./leaf";\n',
      "webviews/src/mid.ts": 'import { leafValue } from "@core/index";\nexport const mid = leafValue + 1;\n',
      "webviews/src/typeConsumer.ts":
        'import type { LeafType } from "./core/leaf";\nexport function useLeaf(x: LeafType): number { return x.value; }\n',
      "webviews/src/styles/base.css": ":root { --x: 1; }\n",
      "webviews/src/styles/app.css": '@import "./base.css";\n.app { color: red; }\n',
      "webviews/src/data/config.json": '{"version": 1}\n',
      "webviews/src/fixtures/doc.md": "# Fixture\n",
      "webviews/src/styled.tsx":
        'import "./styles/app.css";\nimport cfg from "./data/config.json";\nimport rawDoc from "./fixtures/doc.md?raw";\nexport const styled = { cfg, rawDoc };\n',
      "webviews/src/dynamicLoader.ts": "export const loadLeaf = () => import(`./core/leaf.ts`);\n",
      "webviews/src/unrelated.ts": "export const unrelated = 99;\n",
      "webviews/test/leaf-direct.test.ts":
        'import { leafValue } from "../src/core/leaf";\nexpect(leafValue).toBe(42);\n',
      "webviews/test/barrel-transitive.test.ts": 'import { mid } from "../src/mid";\nexpect(mid).toBe(43);\n',
      "webviews/test/type-only.test.ts":
        'import { useLeaf } from "../src/typeConsumer";\nexpect(useLeaf({ value: 1 })).toBe(1);\n',
      "webviews/test/dynamic.test.ts": 'import { loadLeaf } from "../src/dynamicLoader";\nvoid loadLeaf;\n',
      "webviews/test/styled.test.tsx": 'import { styled } from "../src/styled";\nexpect(styled).toBeDefined();\n',
      "webviews/test/unrelated.test.ts": 'import { unrelated } from "../src/unrelated";\nexpect(unrelated).toBe(99);\n',
      "webviews/test/ambient-fs.test.ts": 'import { readFileSync } from "node:fs";\nvoid readFileSync;\n',
    });

    const graph = await buildTiaGraph({
      webviewsRoot,
      repoRoot,
      useCache: false,
      useGitIndex: false,
    });

    // 1. Leaf change reaches direct, barrel+alias transitive, type-only consumer, and dynamic template-literal import.
    const leafSel = selectImpactedTests(graph, ["webviews/src/core/leaf.ts"], { mode: "focused" });
    expect(leafSel.fullSuite).toBe(false);
    expect(leafSel.impacted.map((t) => t.testPath).sort()).toEqual([
      "test/barrel-transitive.test.ts",
      "test/dynamic.test.ts",
      "test/leaf-direct.test.ts",
      "test/type-only.test.ts",
    ]);

    // 2. Strict mode also includes ambient fs-reading tests.
    const leafStrict = selectImpactedTests(graph, ["webviews/src/core/leaf.ts"], { mode: "strict" });
    expect(leafStrict.impacted.map((t) => t.testPath).sort()).toEqual([
      "test/ambient-fs.test.ts",
      "test/barrel-transitive.test.ts",
      "test/dynamic.test.ts",
      "test/leaf-direct.test.ts",
      "test/type-only.test.ts",
    ]);

    // 3. CSS @import transitive chain -> styled.tsx -> styled.test.tsx
    const cssSel = selectImpactedTests(graph, ["webviews/src/styles/base.css"], { mode: "focused" });
    expect(cssSel.impacted.map((t) => t.testPath)).toEqual(["test/styled.test.tsx"]);

    // 4. JSON import -> styled.tsx -> styled.test.tsx
    const jsonSel = selectImpactedTests(graph, ["webviews/src/data/config.json"], { mode: "focused" });
    expect(jsonSel.impacted.map((t) => t.testPath)).toEqual(["test/styled.test.tsx"]);

    // 5. ?raw asset import -> styled.tsx -> styled.test.tsx
    const rawSel = selectImpactedTests(graph, ["webviews/src/fixtures/doc.md"], { mode: "focused" });
    expect(rawSel.impacted.map((t) => t.testPath)).toEqual(["test/styled.test.tsx"]);

    // 6. Unrelated leaf touches only its own test (1/7 tests!)
    const unrelatedSel = selectImpactedTests(graph, ["webviews/src/unrelated.ts"], { mode: "focused" });
    expect(unrelatedSel.impacted.map((t) => t.testPath)).toEqual(["test/unrelated.test.ts"]);
  });

  test("triggers full-suite fallback on special config files and preload transitive dependencies", async () => {
    const { repoRoot, webviewsRoot } = createFixtureRepo({
      "webviews/package.json": "{}\n",
      "webviews/tsconfig.json": "{}\n",
      "webviews/src/preloadHelper.ts": "export const init = () => {};\n",
      "webviews/test/preload.ts": 'import { init } from "../src/preloadHelper";\ninit();\n',
      "webviews/test/a.test.ts": "export const a = 1;\n",
      "webviews/test/b.test.ts": "export const b = 2;\n",
    });

    const graph = await buildTiaGraph({ webviewsRoot, repoRoot, useCache: false, useGitIndex: false });

    for (const trigger of [
      "webviews/package.json",
      "webviews/tsconfig.json",
      "webviews/bun.lock",
      "webviews/vite.config.ts",
      "webviews/test/preload.ts",
      "webviews/src/preloadHelper.ts",
      "scripts/ci/run-webviews-tests.sh",
    ]) {
      const sel = selectImpactedTests(graph, [trigger]);
      expect(sel.fullSuite).toBe(true);
      expect(sel.impacted.map((t) => t.testPath).sort()).toEqual(["test/a.test.ts", "test/b.test.ts"]);
    }
  });

  test("resolves custom Vite path aliases and TypeScript .js -> .ts ESM specifiers", async () => {
    const { repoRoot, webviewsRoot } = createFixtureRepo({
      "webviews/src/aliasedTarget.ts": "export const target = 1;\n",
      "webviews/src/esmCaller.ts": 'import { target } from "cmux:virtual-target";\nexport const x = target;\n',
      "webviews/test/esm.test.ts": 'import { x } from "../src/esmCaller.js";\nexpect(x).toBe(1);\n',
    });

    const aliases: PathAlias[] = [
      { find: "cmux:virtual-target", replacement: "src/aliasedTarget.ts", isPrefix: false },
    ];
    const graph = await buildTiaGraph({ webviewsRoot, repoRoot, useCache: false, useGitIndex: false, aliases });
    const sel = selectImpactedTests(graph, ["webviews/src/aliasedTarget.ts"]);
    expect(sel.impacted.map((t) => t.testPath)).toEqual(["test/esm.test.ts"]);
  });

  test("handles deleted source files by selecting remaining importers and falling back for ambiguous short names", async () => {
    const { repoRoot, webviewsRoot } = createFixtureRepo({
      "webviews/src/consumer.ts": 'import { gone } from "./deletedModule";\nexport const v = gone;\n',
      "webviews/test/consumer.test.ts": 'import { v } from "../src/consumer";\nexpect(v).toBe(1);\n',
      "webviews/test/other.test.ts": "expect(1).toBe(1);\n",
    });

    const graph = await buildTiaGraph({ webviewsRoot, repoRoot, useCache: false, useGitIndex: false });

    const deletedSel = selectImpactedTests(graph, ["webviews/src/deletedModule.ts"]);
    expect(deletedSel.fullSuite).toBe(false);
    expect(deletedSel.impacted.map((t) => t.testPath)).toEqual(["test/consumer.test.ts"]);

    const shortDeletedSel = selectImpactedTests(graph, ["webviews/src/ab.ts"]);
    expect(shortDeletedSel.fullSuite).toBe(true);
  });

  test("supports early-cutoff hints: skip drops unchanged semantic files, interface-only cuts off type-only edges", async () => {
    const { repoRoot, webviewsRoot } = createFixtureRepo({
      "webviews/src/core.ts": "export type Core = { id: string };\nexport const coreVal = 1;\n",
      "webviews/src/typeOnly.ts": 'import type { Core } from "./core";\nexport const label = (c: Core) => c.id;\n',
      "webviews/src/valueUser.ts": 'import { coreVal } from "./core";\nexport const doubled = coreVal * 2;\n',
      "webviews/test/type-only.test.ts":
        'import { label } from "../src/typeOnly";\nexpect(label({ id: "a" })).toBe("a");\n',
      "webviews/test/value-user.test.ts": 'import { doubled } from "../src/valueUser";\nexpect(doubled).toBe(2);\n',
    });

    const graph = await buildTiaGraph({ webviewsRoot, repoRoot, useCache: false, useGitIndex: false });

    // Full invalidation: both tests run.
    const full = selectImpactedTests(graph, ["webviews/src/core.ts"]);
    expect(full.impacted.map((t) => t.testPath).sort()).toEqual(["test/type-only.test.ts", "test/value-user.test.ts"]);

    // Interface-only cutoff: type-only importer is cut off, value importer still runs!
    const interfaceCutoff = selectImpactedTests(graph, ["webviews/src/core.ts"], {
      cutoffHints: new Map([["src/core.ts", "interface-only"]]),
    });
    expect(interfaceCutoff.impacted.map((t) => t.testPath)).toEqual(["test/value-user.test.ts"]);

    // Full semantic skip (comment/whitespace-only edit): 0 tests run!
    const skipped = selectImpactedTests(graph, ["webviews/src/core.ts"], {
      cutoffHints: new Map([["src/core.ts", "skip"]]),
    });
    expect(skipped.impacted).toEqual([]);
  });

  test("incremental cache hits reuse parsed graph records identically", async () => {
    const { repoRoot, webviewsRoot } = createFixtureRepo({
      "webviews/src/a.ts": "export const a = 1;\n",
      "webviews/test/a.test.ts": 'import { a } from "../src/a";\nexpect(a).toBe(1);\n',
    });
    const cachePath = path.join(repoRoot, ".tia-cache.json");

    const cold = await buildTiaGraph({ webviewsRoot, repoRoot, useCache: true, cachePath, useGitIndex: false });
    expect(cold.cacheHits).toBe(0);
    expect(cold.cacheMisses).toBe(2);

    const warm = await buildTiaGraph({ webviewsRoot, repoRoot, useCache: true, cachePath, useGitIndex: false });
    expect(warm.cacheHits).toBe(2);
    expect(warm.cacheMisses).toBe(0);
    expect(selectImpactedTests(warm, ["webviews/src/a.ts"]).impacted.map((t) => t.testPath)).toEqual([
      "test/a.test.ts",
    ]);
  });
});

describe("SRPT fail-fast scheduler", () => {
  test("orders fast unit tests ahead of jsdom, browser, and dev-server tests and reduces expected MTTFF", () => {
    const unordered = [
      {
        testPath: "test/a-dev.test.ts",
        distance: 1,
        reasons: ["src/x.ts"],
        tier: "dev-server" as const,
        bytes: 800,
        estimatedMs: 0,
      },
      {
        testPath: "test/b-browser.test.ts",
        distance: 1,
        reasons: ["src/x.ts"],
        tier: "browser" as const,
        bytes: 800,
        estimatedMs: 0,
      },
      {
        testPath: "test/c-jsdom.test.tsx",
        distance: 1,
        reasons: ["src/x.ts"],
        tier: "jsdom" as const,
        bytes: 1200,
        estimatedMs: 0,
      },
      {
        testPath: "test/d-unit-big.test.ts",
        distance: 1,
        reasons: ["src/x.ts"],
        tier: "unit" as const,
        bytes: 12000,
        estimatedMs: 0,
      },
      {
        testPath: "test/e-unit-small.test.ts",
        distance: 2,
        reasons: ["src/x.ts"],
        tier: "unit" as const,
        bytes: 400,
        estimatedMs: 0,
      },
      {
        testPath: "test/f-direct-edit.test.ts",
        distance: 0,
        reasons: ["test/f-direct-edit.test.ts"],
        tier: "unit" as const,
        bytes: 2000,
        estimatedMs: 0,
      },
    ];

    const srptOrdered = orderTestsSrpt(unordered, { mode: "distance-srpt" });
    expect(srptOrdered.map((t) => t.testPath)).toEqual([
      "test/f-direct-edit.test.ts",
      "test/e-unit-small.test.ts",
      "test/d-unit-big.test.ts",
      "test/c-jsdom.test.tsx",
      "test/b-browser.test.ts",
      "test/a-dev.test.ts",
    ]);

    const alphaOrdered = orderTestsSrpt(unordered, { mode: "alpha" });
    expect(expectedMeanTimeToFailureMs(srptOrdered)).toBeLessThan(expectedMeanTimeToFailureMs(alphaOrdered));
  });

  test("honors duration manifest in pure SRPT mode", () => {
    const items = [
      { testPath: "test/slow.test.ts", distance: 1, reasons: [], tier: "unit" as const, bytes: 200, estimatedMs: 0 },
      { testPath: "test/fast.test.ts", distance: 2, reasons: [], tier: "jsdom" as const, bytes: 4000, estimatedMs: 0 },
    ];
    const durations = new Map<string, number>([
      ["test/slow.test.ts", 9_000],
      ["test/fast.test.ts", 250],
    ]);
    const ordered = orderTestsSrpt(items, { mode: "srpt", durations });
    expect(ordered.map((t) => t.testPath)).toEqual(["test/fast.test.ts", "test/slow.test.ts"]);
  });

  test("parses CLI flags cleanly", () => {
    const parsed = parseTiaCliArgs([
      "--base",
      "origin/feat-cmux-next",
      "--files",
      "webviews/src/a.ts,webviews/src/b.ts",
      "--mode",
      "strict",
      "--order",
      "srpt",
      "--max",
      "10",
      "--json",
      "--no-cache",
    ]);
    expect(parsed.base).toBe("origin/feat-cmux-next");
    expect(parsed.files).toEqual(["webviews/src/a.ts", "webviews/src/b.ts"]);
    expect(parsed.mode).toBe("strict");
    expect(parsed.order).toBe("srpt");
    expect(parsed.max).toBe(10);
    expect(parsed.json).toBe(true);
    expect(parsed.useCache).toBe(false);
  });
});
