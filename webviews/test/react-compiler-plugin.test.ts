// reactCompilerPlugin.mjs: verifies non-JSX `.ts` fast-skip, worker-thread parity with
// in-process Babel compilation, disk-cache replay, error propagation, and Bun.build support.
import { afterAll, describe, expect, test } from "bun:test";
import { build } from "esbuild";
import { mkdirSync, mkdtempSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { reactCompilerPlugin, shouldSkipBabelTransform } from "../scripts/agent-pane/reactCompilerPlugin.mjs";

const roots: string[] = [];
function makeTempDir(prefix: string): string {
  const dir = mkdtempSync(path.join(tmpdir(), prefix));
  roots.push(dir);
  return dir;
}
afterAll(() => {
  for (const dir of roots) rmSync(dir, { recursive: true, force: true });
});

function countCacheFiles(cacheDir: string): number {
  const bundleDir = path.join(cacheDir, "bundle");
  let count = 0;
  try {
    for (const bucket of readdirSync(bundleDir)) {
      count += readdirSync(path.join(bundleDir, bucket)).filter((name) => name.endsWith(".json")).length;
    }
  } catch {
    return 0;
  }
  return count;
}

describe("shouldSkipBabelTransform", () => {
  test("skips pure non-JSX .ts files without hooks, React factories, or directives", () => {
    expect(shouldSkipBabelTransform("/src/math.ts", "export const add = (a: number, b: number) => a + b;")).toBe(true);
    expect(shouldSkipBabelTransform("/src/types.ts", "export interface Item { id: string; label: string; }")).toBe(
      true,
    );
  });

  test("never skips .tsx files or .ts files with hooks, React factories, or compiler directives", () => {
    expect(shouldSkipBabelTransform("/src/App.tsx", "export const x = 1;")).toBe(false);
    expect(shouldSkipBabelTransform("/src/hook.ts", "export function useLabel(x: string) { return x; }")).toBe(false);
    expect(
      shouldSkipBabelTransform("/src/ctx.ts", "import { use } from 'react'; export const read = (c: any) => use(c);"),
    ).toBe(false);
    expect(
      shouldSkipBabelTransform(
        "/src/el.ts",
        "import { createElement } from 'react'; export const Box = () => createElement('div');",
      ),
    ).toBe(false);
    expect(shouldSkipBabelTransform("/src/dir.ts", "export function f(x: number) { 'use memo'; return x + 1; }")).toBe(
      false,
    );
    expect(
      shouldSkipBabelTransform("/src/m.ts", "import { memo } from 'react'; export const M = memo((x) => x);"),
    ).toBe(false);
  });
});

describe("reactCompilerPlugin", () => {
  function writeFixture(root: string): { entry: string; srcRoot: string } {
    const srcRoot = path.join(root, "src");
    const out = path.join(root, "src");
    writeFileSync(path.join(root, "bun.lock"), "fixture-lock\n");
    mkdirSync(srcRoot, { recursive: true });
    writeFileSync(
      path.join(out, "pureHelper.ts"),
      "export function formatCount(n: number): string { return `count=${n}`; }\n",
    );
    writeFileSync(
      path.join(out, "useCounter.ts"),
      `import { useState } from "react";
export function useCounter(initial: number) {
  const [count, setCount] = useState(initial);
  return { count, inc: () => setCount((c) => c + 1) };
}
`,
    );
    writeFileSync(
      path.join(out, "Badge.tsx"),
      `import { formatCount } from "./pureHelper";
export function Badge({ n }: { n: number }) {
  return <span>{formatCount(n)}</span>;
}
`,
    );
    writeFileSync(
      path.join(out, "Skipped.tsx"),
      `export function Skipped({ label }: { label: string }) {
  "use no memo";
  return <div>{label}</div>;
}
`,
    );
    const entry = path.join(out, "entry.tsx");
    writeFileSync(
      entry,
      `import { Badge } from "./Badge";
import { Skipped } from "./Skipped";
import { useCounter } from "./useCounter";
export function App() {
  const { count } = useCounter(1);
  return (
    <main>
      <Badge n={count} />
      <Skipped label="ok" />
    </main>
  );
}
`,
    );
    return { entry, srcRoot };
  }

  test("worker-pool compilation matches in-process compilation byte-for-byte including diagnostics", async () => {
    const dir = makeTempDir("cmux-rc-parity-");
    const { entry, srcRoot } = writeFixture(dir);

    const runBuild = async (workers: number, cacheDir: string) => {
      const compiled: string[] = [];
      const diagnostics: Array<{
        file: string;
        kind: string;
        function: string | null;
        line: number | null;
        reason: string;
      }> = [];
      const result = await build({
        entryPoints: [entry],
        bundle: true,
        write: false,
        format: "esm",
        platform: "browser",
        external: ["react", "react/jsx-runtime", "react/compiler-runtime"],
        plugins: [
          reactCompilerPlugin({
            mode: "babel",
            srcRoot,
            cacheDir,
            workers,
            onCompiled: (id: string) => compiled.push(id),
            onDiagnostic: (d: (typeof diagnostics)[number]) => diagnostics.push(d),
          }),
        ],
      });
      compiled.sort();
      diagnostics.sort((a, b) => `${a.file}:${a.line}:${a.reason}`.localeCompare(`${b.file}:${b.line}:${b.reason}`));
      return { code: result.outputFiles[0]!.text, compiled, diagnostics };
    };

    const single = await runBuild(1, "");
    const cacheDir = path.join(dir, "cache");
    const parallel = await runBuild(4, cacheDir);
    const cached = await runBuild(4, cacheDir);

    expect(parallel.code).toBe(single.code);
    expect(parallel.code).toContain("react/compiler-runtime");
    expect(parallel.compiled).toEqual(single.compiled);
    expect(parallel.compiled).toEqual(["Badge.tsx:Badge", "entry.tsx:App", "useCounter.ts:useCounter"]);
    expect(parallel.diagnostics).toEqual(single.diagnostics);
    expect(parallel.diagnostics.some((d) => d.file === "Skipped.tsx" && d.kind === "CompileSkip")).toBe(true);

    // Warm cache replays the exact same output, compiled list, and diagnostics.
    expect(cached.code).toBe(parallel.code);
    expect(cached.compiled).toEqual(parallel.compiled);
    expect(cached.diagnostics).toEqual(parallel.diagnostics);

    // Only the 4 compiled files (entry.tsx, Badge.tsx, Skipped.tsx, useCounter.ts) wrote cache entries;
    // pureHelper.ts was fast-skipped without touching the cache.
    expect(countCacheFiles(cacheDir)).toBe(4);
  });

  test("propagates Babel syntax errors cleanly from worker threads", async () => {
    const dir = makeTempDir("cmux-rc-err-");
    const srcRoot = path.join(dir, "src");
    mkdirSync(srcRoot, { recursive: true });
    const bad = path.join(srcRoot, "Broken.tsx");
    writeFileSync(bad, "export function Broken() { return <div>unclosed; }\n");

    await expect(
      build({
        entryPoints: [bad],
        bundle: true,
        write: false,
        logLevel: "silent",
        plugins: [reactCompilerPlugin({ mode: "babel", srcRoot, cacheDir: "", workers: 2 })],
      }),
    ).rejects.toThrow();
  });

  test("works with Bun.build (which does not provide context.onEnd)", async () => {
    const dir = makeTempDir("cmux-rc-bun-");
    const { entry, srcRoot } = writeFixture(dir);
    const compiled: string[] = [];
    const built = await Bun.build({
      entrypoints: [entry],
      outdir: path.join(dir, "out"),
      target: "browser",
      format: "esm",
      external: ["react", "react/jsx-runtime", "react/compiler-runtime"],
      plugins: [
        reactCompilerPlugin({
          mode: "babel",
          srcRoot,
          cacheDir: "",
          workers: 2,
          onCompiled: (id: string) => compiled.push(id),
        }),
      ],
    });
    expect(built.success).toBe(true);
    expect(compiled.sort()).toEqual(["Badge.tsx:Badge", "entry.tsx:App", "useCounter.ts:useCounter"]);
  });

  test("heavy files (>= 64 KiB) compile identically in parallel worker pool and in-process mode", async () => {
    const dir = makeTempDir("cmux-rc-heavy-");
    const srcRoot = path.join(dir, "src");
    mkdirSync(srcRoot, { recursive: true });
    writeFileSync(path.join(dir, "bun.lock"), "fixture-lock\n");

    const pad = `// ${"x".repeat(120)}\n`.repeat(600); // > 72 KiB
    const writeHeavy = (name: string, fn: string) => {
      writeFileSync(
        path.join(srcRoot, name),
        `${pad}export function ${fn}({ n }: { n: number }) { return <span>{n + 1}</span>; }\n`,
      );
    };
    writeHeavy("HeavyA.tsx", "HeavyA");
    writeHeavy("HeavyB.tsx", "HeavyB");
    writeFileSync(
      path.join(srcRoot, "Small.tsx"),
      "export function Small({ n }: { n: number }) { return <b>{n}</b>; }\n",
    );
    const entry = path.join(srcRoot, "entry.tsx");
    writeFileSync(
      entry,
      `import { HeavyA } from "./HeavyA";
import { HeavyB } from "./HeavyB";
import { Small } from "./Small";
export function Root({ n }: { n: number }) {
  return <div><HeavyA n={n} /><HeavyB n={n} /><Small n={n} /></div>;
}
`,
    );

    const run = async (workers: number) => {
      const compiled: string[] = [];
      const res = await build({
        entryPoints: [entry],
        bundle: true,
        write: false,
        format: "esm",
        platform: "browser",
        external: ["react", "react/jsx-runtime", "react/compiler-runtime"],
        plugins: [
          reactCompilerPlugin({
            mode: "babel",
            srcRoot,
            cacheDir: "",
            workers,
            onCompiled: (id: string) => compiled.push(id),
          }),
        ],
      });
      compiled.sort();
      return { code: res.outputFiles[0]!.text, compiled };
    };

    const single = await run(1);
    const parallel = await run(4);
    expect(parallel.code).toBe(single.code);
    expect(parallel.compiled).toEqual(single.compiled);
    expect(parallel.compiled).toEqual(["HeavyA.tsx:HeavyA", "HeavyB.tsx:HeavyB", "Small.tsx:Small", "entry.tsx:Root"]);
  });
});
