// Verifies that custom Vite/Rolldown plugins in webviews/ attach native Rust-side hook filters
// so unrelated modules and imports never cross the Rust->JS FFI boundary, and that the tight
// React Compiler code filter preserves every valid compilation trigger (JSX, hooks, directives).
import { describe, expect, test } from "bun:test";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { build } from "vite";
import config from "../vite.config";
import { REACT_COMPILER_CODE_FILTER, reactWithCompiler } from "../reactCompiler.mjs";
import { packedShikiData } from "../scripts/packed-shiki-data.mjs";
import { artifactRuntimeVite } from "../scripts/agent-pane/artifactRuntimePlugin.mjs";

type HookObj = { filter?: { id?: RegExp | { include?: RegExp[]; exclude?: RegExp[] }; code?: RegExp | RegExp[] } };
type VitePlugin = {
  name?: string;
  resolveId?: HookObj | ((...args: unknown[]) => unknown);
  load?: HookObj | ((...args: unknown[]) => unknown);
  transform?: HookObj | ((...args: unknown[]) => unknown);
};

async function collectPlugins(items: unknown, out: VitePlugin[]): Promise<void> {
  const resolved = await items;
  if (Array.isArray(resolved)) {
    for (const item of resolved) await collectPlugins(item, out);
  } else if (resolved && typeof resolved === "object") {
    out.push(resolved as VitePlugin);
  }
}

async function resolvedPlugins(): Promise<VitePlugin[]> {
  const out: VitePlugin[] = [];
  await collectPlugins(config.plugins ?? [], out);
  return out;
}

describe("Rolldown native plugin hook filters", () => {
  test("cmux-editor-own-copies filters resolveId to the 5 editor-owned specifiers", async () => {
    const plugin = (await resolvedPlugins()).find((p) => p.name === "cmux-editor-own-copies");
    expect(plugin).toBeDefined();
    const hook = plugin!.resolveId as HookObj;
    expect(typeof hook).toBe("object");
    const idFilter = hook.filter?.id as RegExp;
    expect(idFilter).toBeInstanceOf(RegExp);

    for (const hit of [
      "../shared/pageStreams",
      "../shared/pageStreams.ts",
      "../shared/desktop",
      "./desktop.css",
      "../../diff-languages/detect",
      "../../diff-languages/pack",
    ]) {
      expect(idFilter.test(hit)).toBe(true);
    }
    for (const miss of [
      "react",
      "monaco-editor/editor/editor.api.js",
      "./store",
      "./EditorPage",
      "../shared/pageClient",
      "shiki/core",
    ]) {
      expect(idFilter.test(miss)).toBe(false);
    }
  });

  test("cmux-katex-woff2-only and cmux-diff-worker-side-effects filter transform by id", async () => {
    const plugins = await resolvedPlugins();
    const katex = plugins.find((p) => p.name === "cmux-katex-woff2-only");
    const worker = plugins.find((p) => p.name === "cmux-diff-worker-side-effects");
    expect(((katex?.transform as HookObj)?.filter?.id as RegExp)?.test("/x/katex/dist/katex.min.css")).toBe(true);
    expect(((katex?.transform as HookObj)?.filter?.id as RegExp)?.test("/x/src/styles.css")).toBe(false);
    expect(((worker?.transform as HookObj)?.filter?.id as RegExp)?.test("/x/@pierre/diffs/dist/worker/worker.js")).toBe(
      true,
    );
    expect(((worker?.transform as HookObj)?.filter?.id as RegExp)?.test("/x/src/main.tsx")).toBe(false);
  });

  test("@tailwindcss/vite:generate:build filters transform by Tailwind CSS code directives", async () => {
    const tw = (await resolvedPlugins()).find((p) => p.name === "@tailwindcss/vite:generate:build");
    expect(tw).toBeDefined();
    const codeFilter = (tw!.transform as HookObj)?.filter?.code as RegExp;
    expect(codeFilter).toBeInstanceOf(RegExp);
    expect(codeFilter.test('@import "tailwindcss";')).toBe(true);
    expect(codeFilter.test(".foo { @apply flex; }")).toBe(true);
    expect(codeFilter.test("@theme inline { --color-a: red; }")).toBe(true);
    expect(codeFilter.test(".monaco-editor .view-lines { position: relative; color: #fff; }")).toBe(false);
  });

  test("packedShikiData and artifactRuntimeVite declare native hook filters", () => {
    const shiki = packedShikiData() as unknown as VitePlugin;
    const shikiFilter = (shiki.load as HookObj).filter?.id as RegExp;
    expect(shikiFilter.test("/x/@shikijs/langs/dist/typescript.mjs")).toBe(true);
    expect(shikiFilter.test("/x/monaco-editor/esm/vs/nls/lang/fr.js")).toBe(true);
    expect(shikiFilter.test("/x/src/main.tsx")).toBe(false);

    const artifact = artifactRuntimeVite() as unknown as VitePlugin;
    const resolveFilter = (artifact.resolveId as HookObj).filter?.id as RegExp;
    const loadFilter = (artifact.load as HookObj).filter?.id as RegExp;
    expect(resolveFilter.test("virtual:cmux-artifact-runtime")).toBe(true);
    expect(resolveFilter.test("react")).toBe(false);
    expect(loadFilter.test("\0virtual:cmux-artifact-runtime")).toBe(true);
    expect(loadFilter.test("/x/src/main.tsx")).toBe(false);
  });

  test("REACT_COMPILER_CODE_FILTER matches JSX, hooks, and directives while skipping plain TS", () => {
    for (const hit of [
      "export function A() { return <div />; }",
      "export function B() { return <div>hi</div>; }",
      "export function C() { return <>hi</>; }",
      "export function useFoo() { return useState(0); }",
      "export function D() { return React.useMemo(() => 1, []); }",
      'export function E() { "use memo"; return 1; }',
      "export function F() { 'use forget'; return 1; }",
    ]) {
      expect(REACT_COMPILER_CODE_FILTER.test(hit)).toBe(true);
    }
    for (const miss of [
      "export const MAP = new Map<string, Array<Record<string, number>>>();",
      "export function parseUrl(input: string): URL { return new URL(input); }",
      "export interface SessionInfo { id: string; user: string; used: boolean; }",
    ]) {
      expect(REACT_COMPILER_CODE_FILTER.test(miss)).toBe(false);
    }
  });

  test("build-mode React Compiler compiles JSX components and custom hooks via worker pool", async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "cmux-rc-worker-"));
    try {
      const entry = path.join(dir, "entry.tsx");
      const hookFile = path.join(dir, "useCounter.ts");
      const plainFile = path.join(dir, "plain.ts");
      fs.writeFileSync(plainFile, 'export const LABEL: string = "ok";\n');
      fs.writeFileSync(
        hookFile,
        'import { useState } from "react";\nexport function useCounter(n: number) { const [v] = useState(n); return { v }; }\n',
      );
      fs.writeFileSync(
        entry,
        'import { LABEL } from "./plain";\nimport { useCounter } from "./useCounter";\nexport function Widget({ n }: { n: number }) { const { v } = useCounter(n); return <span>{LABEL}:{v}</span>; }\n',
      );
      const outDir = path.join(dir, "out");
      await build({
        configFile: false,
        root: dir,
        logLevel: "silent",
        plugins: reactWithCompiler("babel"),
        build: {
          outDir,
          minify: false,
          lib: { entry, formats: ["es"], fileName: () => "bundle.mjs" },
          rolldownOptions: {
            external: ["react", "react/jsx-runtime", "react/jsx-dev-runtime", "react/compiler-runtime"],
          },
        },
      });
      const bundle = fs.readFileSync(path.join(outDir, "bundle.mjs"), "utf8");
      expect(bundle).toContain("react/compiler-runtime");
      // Both useCounter (in .ts) and Widget (in .tsx) must be memoized by React Compiler.
      expect((bundle.match(/\b_?c\(\d+\)/g) ?? []).length).toBeGreaterThanOrEqual(2);
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  }, 30_000);
});
