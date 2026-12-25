import { describe, expect, test } from "bun:test";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import {
  agentPaneCSS,
  agentPaneStylesheets,
  agentPaneStylesheetsAsync,
  deriveStylesheetsFromEntry,
} from "../dev-server/galleryHost";
import {
  fillAlpha,
  fillKind,
  findMissingGlassMarkup,
  findOpaqueGlass,
  findOpaqueOverlays,
  findSolidRoleTooltips,
  findSolidTooltipMarkup,
  glassContextRules,
} from "../scripts/check-glass-never-opaque";
import { buildTiaGraph, extractMissesInWorkers, resolveTiaWorkerCount } from "../scripts/tia/graph";

const WEBVIEWS_ROOT = path.resolve(import.meta.dir, "..");

function makeTempDir(prefix: string): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

describe("galleryHost oxc-parser stylesheet walker (wave 30)", () => {
  test("sync and async agentPaneStylesheets match exactly and produce valid pane CSS", async () => {
    const syncSheets = agentPaneStylesheets();
    const asyncSheets = await agentPaneStylesheetsAsync();
    expect(asyncSheets).toEqual(syncSheets);
    expect(syncSheets.length).toBeGreaterThan(100);
    expect(syncSheets.some((file) => file.endsWith("shared/styles.css"))).toBe(true);
    expect(syncSheets.at(-1)?.endsWith("acpmux/tailwind.css")).toBe(true);
    const css = agentPaneCSS();
    expect(css.length).toBeGreaterThan(100_000);
    expect(css).toContain("@source ");
  });

  test("handles type-only imports, mixed re-exports, .js->.ts, UTF-16 dynamic imports, CSS @import, and ?query", () => {
    const dir = makeTempDir("cmux-wave30-gallery-");
    try {
      fs.writeFileSync(path.join(dir, "ignored-empty-type.css"), ".a { color: red; }\n");
      fs.writeFileSync(path.join(dir, "ignored-type-mod.ts"), 'import "./ignored-type.css"; export type T = string;\n');
      fs.writeFileSync(path.join(dir, "ignored-type.css"), ".b { color: red; }\n");
      fs.writeFileSync(path.join(dir, "ignored-reexport.ts"), 'import "./ignored-reexport.css"; export type R = 1;\n');
      fs.writeFileSync(path.join(dir, "ignored-reexport.css"), ".c { color: red; }\n");
      fs.writeFileSync(path.join(dir, "query-ignored.css"), ".q { color: red; }\n");
      fs.writeFileSync(path.join(dir, "commented.css"), ".cm { color: red; }\n");

      fs.writeFileSync(path.join(dir, "bare-rel.css"), ".bare { color: blue; }\n");
      fs.writeFileSync(path.join(dir, "url-rel.css"), ".url { color: blue; }\n");
      fs.writeFileSync(
        path.join(dir, "root.css"),
        '/* @import "./commented.css"; */\n@import "bare-rel.css";\n@import url(./url-rel.css);\n.root {}\n',
      );
      fs.writeFileSync(
        path.join(dir, "mixed-reexport.ts"),
        'import "./mixed.css"; export type A = 1; export const val = 2;\n',
      );
      fs.writeFileSync(path.join(dir, "mixed.css"), ".m { color: green; }\n");
      fs.writeFileSync(path.join(dir, "esm-target.ts"), 'import "./esm.css"; export const ok = true;\n');
      fs.writeFileSync(path.join(dir, "esm.css"), ".e { color: green; }\n");
      fs.writeFileSync(path.join(dir, "dyn-emoji.css"), ".d1 { color: purple; }\n");
      fs.writeFileSync(path.join(dir, "dyn-tpl.css"), ".d2 { color: purple; }\n");

      const entry = path.join(dir, "entry.tsx");
      fs.writeFileSync(
        entry,
        [
          "// 🎉 café multibyte prefix for UTF-16 offset verification",
          'import type {} from "./ignored-empty-type.css";',
          'import type { T } from "./ignored-type-mod";',
          'export type * from "./ignored-reexport";',
          'import raw from "./query-ignored.css?raw";',
          'import "./root.css";',
          'export { type A, val } from "./mixed-reexport";',
          'import { ok } from "./esm-target.js";',
          'export const load1 = () => import("./dyn-emoji.css");',
          "export const load2 = () => import(`./dyn-tpl.css`);",
          "export const keep = [raw, ok];",
        ].join("\n"),
      );

      const sheets = deriveStylesheetsFromEntry(entry).map((f) => path.basename(f));
      expect(sheets).toEqual([
        "bare-rel.css",
        "url-rel.css",
        "root.css",
        "mixed.css",
        "esm.css",
        "dyn-emoji.css",
        "dyn-tpl.css",
      ]);
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  test("throws on syntax errors instead of returning a truncated stylesheet list", () => {
    const dir = makeTempDir("cmux-wave30-gallery-syntax-");
    try {
      const entry = path.join(dir, "broken.tsx");
      fs.writeFileSync(entry, "export const x = <div\n");
      expect(() => deriveStylesheetsFromEntry(entry)).toThrow(/syntax error/);
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });
});

describe("TIA bounded worker extraction (wave 30)", () => {
  test("resolveTiaWorkerCount honors CMUX_CI_CPU_BUDGET and CMUX_TIA_WORKERS edge inputs", () => {
    expect(resolveTiaWorkerCount(10, {})).toBe(1);
    expect(resolveTiaWorkerCount(255, {})).toBe(1);
    const cap2 = Math.min(2, Math.max(1, os.availableParallelism()));
    expect(resolveTiaWorkerCount(2000, { CMUX_CI_CPU_BUDGET: "2" })).toBe(cap2);
    expect(resolveTiaWorkerCount(2000, { CMUX_CI_CPU_BUDGET: "2", CMUX_TIA_WORKERS: "8" })).toBe(cap2);
    expect(resolveTiaWorkerCount(2000, { CMUX_CI_CPU_BUDGET: "4", CMUX_TIA_WORKERS: "0" })).toBe(1);
    expect(resolveTiaWorkerCount(2000, { CMUX_CI_CPU_BUDGET: "4", CMUX_TIA_WORKERS: "1" })).toBe(1);
    expect(resolveTiaWorkerCount(2000, { CMUX_CI_CPU_BUDGET: "4", CMUX_TIA_WORKERS: "-1" })).toBe(
      Math.min(4, Math.max(1, os.availableParallelism())),
    );
    expect(resolveTiaWorkerCount(2000, { CMUX_CI_CPU_BUDGET: "4", CMUX_TIA_WORKERS: "NaN" })).toBe(
      Math.min(4, Math.max(1, os.availableParallelism())),
    );
    expect(resolveTiaWorkerCount(2000, { CMUX_CI_CPU_BUDGET: "4", CMUX_TIA_WORKERS: "2foo" })).toBe(
      Math.min(4, Math.max(1, os.availableParallelism())),
    );
  });

  test("extractMissesInWorkers handles empty misses, non-finite workerCount, and terminates siblings on silent exit 0", async () => {
    expect(await extractMissesInWorkers(WEBVIEWS_ROOT, [], 4)).toEqual([]);

    const dir = makeTempDir("cmux-wave30-tia-worker-");
    try {
      fs.writeFileSync(path.join(dir, "a.ts"), "export const a = 1;\n");
      const res = await extractMissesInWorkers(dir, [{ relPath: "a.ts", hash: "h1" }], Number.NaN);
      expect(res.length).toBe(1);
      expect(res[0]?.index).toBe(0);

      // Worker 0 exits cleanly with code 0 without posting; worker 1 stays alive on setInterval.
      const faultyWorker = path.join(dir, "silent-exit-worker.mjs");
      fs.writeFileSync(
        faultyWorker,
        [
          'import { workerData } from "node:worker_threads";',
          "if (workerData.entries[0].index === 0) {",
          "  process.exit(0);",
          "} else {",
          "  setInterval(() => {}, 10_000);",
          "}",
        ].join("\n"),
      );
      const startMs = performance.now();
      await expect(
        extractMissesInWorkers(
          dir,
          [
            { relPath: "a.ts", hash: "h1" },
            { relPath: "a.ts", hash: "h2" },
          ],
          2,
          faultyWorker,
        ),
      ).rejects.toThrow(/exited with code 0 before posting a result/);
      expect(performance.now() - startMs).toBeLessThan(5_000);
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  test("buildTiaGraph produces identical digest in parallel worker mode vs CMUX_TIA_WORKERS=1", async () => {
    const dir = makeTempDir("cmux-wave30-tia-graph-");
    const prevWorkers = process.env.CMUX_TIA_WORKERS;
    const prevBudget = process.env.CMUX_CI_CPU_BUDGET;
    try {
      const srcDir = path.join(dir, "src");
      fs.mkdirSync(srcDir, { recursive: true });
      for (let i = 0; i < 320; i += 1) {
        const prev = i > 0 ? `import { v${i - 1} } from "./f${i - 1}";\n` : "";
        const typeImp = i > 1 ? `import type { T${i - 2} } from "./f${i - 2}";\n` : "";
        const dynImp = i % 25 === 0 && i > 0 ? `export const d${i} = () => import(\`./f${i - 1}\`);\n` : "";
        fs.writeFileSync(
          path.join(srcDir, `f${i}.ts`),
          `${prev}${typeImp}${dynImp}export type T${i} = number;\nexport const v${i} = ${i};\n`,
        );
      }

      const digest = (g: Awaited<ReturnType<typeof buildTiaGraph>>) => {
        const h = crypto.createHash("sha256");
        for (const k of [...g.files.keys()].sort()) {
          const f = g.files.get(k)!;
          h.update(`${k}\0${f.hash}\0${f.bytes}\0${f.tier}\0${f.untracked}\0${JSON.stringify(f.edges)}\n`);
        }
        return h.digest("hex");
      };

      process.env.CMUX_CI_CPU_BUDGET = "4";
      process.env.CMUX_TIA_WORKERS = "2";
      const gParallel = await buildTiaGraph({ webviewsRoot: dir, useCache: false, useGitIndex: false });

      process.env.CMUX_TIA_WORKERS = "1";
      const gSerial = await buildTiaGraph({ webviewsRoot: dir, useCache: false, useGitIndex: false });

      expect(gParallel.files.size).toBe(320);
      expect(digest(gParallel)).toBe(digest(gSerial));
    } finally {
      if (prevWorkers === undefined) delete process.env.CMUX_TIA_WORKERS;
      else process.env.CMUX_TIA_WORKERS = prevWorkers;
      if (prevBudget === undefined) delete process.env.CMUX_CI_CPU_BUDGET;
      else process.env.CMUX_CI_CPU_BUDGET = prevBudget;
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });
});

describe("check-glass-never-opaque memoization & prefilters (wave 30)", () => {
  test("handles cyclic CSS custom properties, inline comments, strings with braces, and markup line numbers", () => {
    const dir = makeTempDir("cmux-wave30-glass-");
    try {
      fs.writeFileSync(
        path.join(dir, "tokens.css"),
        [
          ":root {",
          "  --cyc-a: var(--cyc-b);",
          "  --cyc-b: var(--cyc-a);",
          "  --mix-x: var(--mix-y);",
          "  --mix-y: var(--mix-z);",
          "  --mix-z: var(--mix-x);",
          "  --mix-z: rgba(0, 0, 0, 0.4);",
          "  --solid-dup: #112233;",
          "  --solid-dup: #112233;",
          "  --near-solid: rgba(10, 10, 10, 0.95);",
          "}",
          '.foo/*comment*/.ui-glass { content: "{;}" ; background: var(--solid-dup); }',
          ".ok-glass.ui-glass { /* glass-opaque-allow: intentional test */ background: #ffffff; }",
          ".my-popover { background: var(--near-solid); }",
          ".cyc-glass.ui-glass { background: var(--cyc-a); }",
          ".mix-glass.ui-glass { background: var(--mix-x); }",
        ].join("\n"),
      );
      fs.writeFileSync(
        path.join(dir, "Comp.tsx"),
        [
          "export function Comp() {",
          '  return <div className="ui-tooltip">tip</div>;',
          "}",
          "export function Comp2() {",
          '  return <div className="page-menu">menu</div>;',
          "}",
          "export function Comp3() {",
          '  return <div role="tooltip" className="plain-tip">hover</div>;',
          "}",
        ].join("\n"),
      );

      glassContextRules(dir);
      expect(fillKind("var(--cyc-a)")).toBe("unknown");
      expect(fillKind("var(--mix-x)")).toBe("translucent");
      expect(fillKind("var(--solid-dup)")).toBe("opaque");
      expect(fillAlpha("none")).toBe(0);
      expect(fillAlpha("var(--cyc-a)")).toBeNull();
      expect(fillAlpha("var(--near-solid)")).toBeCloseTo(0.95, 5);

      expect(findOpaqueGlass(dir)).toEqual(["tokens.css:12: .foo.ui-glass { background: var(--solid-dup) }"]);
      expect(findOpaqueOverlays(dir)).toEqual(["tokens.css:14: .my-popover { background: var(--near-solid) }"]);
      expect(findSolidTooltipMarkup(dir)).toEqual(['Comp.tsx:2: "ui-tooltip"']);
      expect(findMissingGlassMarkup(dir)).toEqual(['Comp.tsx:5: "page-menu"']);
      expect(findSolidRoleTooltips(dir)).toEqual(['Comp.tsx:8: "plain-tip"']);
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });
});
