// createTailwindPlugin (scripts/agent-pane/tailwindCompile.mjs): verifies in-process memoization
// across repeated and concurrent esbuild passes and ensures failed compilations do not poison the cache.
import { afterAll, describe, expect, test } from "bun:test";
import { build } from "esbuild";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { createTailwindPlugin } from "../scripts/agent-pane/tailwindCompile.mjs";

const dirs: string[] = [];
afterAll(() => {
  for (const dir of dirs) rmSync(dir, { recursive: true, force: true });
});

function makeFixture() {
  const dir = mkdtempSync(path.join(tmpdir(), "cmux-tw-cache-"));
  dirs.push(dir);
  const tw = path.join(dir, "tailwind.css");
  const entryA = path.join(dir, "a.js");
  const entryB = path.join(dir, "b.js");
  writeFileSync(tw, "/* source */\n");
  writeFileSync(entryA, 'import "./tailwind.css"; export const a = 1;\n');
  writeFileSync(entryB, 'import "./tailwind.css"; export const b = 2;\n');
  return { dir, tw, entryA, entryB };
}

describe("createTailwindPlugin", () => {
  test("compiles each tailwind.css entry once across concurrent and sequential esbuild builds", async () => {
    const { dir, entryA, entryB } = makeFixture();
    let calls = 0;
    let release!: () => void;
    let markStarted!: () => void;
    const gate = new Promise<void>((resolve) => {
      release = resolve;
    });
    const started = new Promise<void>((resolve) => {
      markStarted = resolve;
    });
    const plugin = createTailwindPlugin({
      compiler: async () => {
        calls += 1;
        markStarted();
        await gate;
        return "@layer utilities { .flex { display: flex; } }\n";
      },
    });

    const run = (entry: string, name: string) =>
      build({
        entryPoints: [entry],
        outfile: path.join(dir, `${name}.js`),
        bundle: true,
        write: false,
        plugins: [plugin],
      });

    const p1 = run(entryA, "out1");
    const p2 = run(entryB, "out2");
    await started;
    release();
    const [r1, r2] = await Promise.all([p1, p2]);
    const r3 = await run(entryA, "out3");

    expect(calls).toBe(1);
    for (const res of [r1, r2, r3]) {
      const css = res.outputFiles.find((f) => f.path.endsWith(".css"));
      expect(css?.text).toContain(".flex");
    }
  });

  test("evicts rejected compilations from cache so a subsequent build can succeed", async () => {
    const { dir, entryA } = makeFixture();
    let attempt = 0;
    const plugin = createTailwindPlugin({
      compiler: async () => {
        attempt += 1;
        if (attempt === 1) throw new Error("transient tailwind failure");
        return "@layer utilities { .grid { display: grid; } }\n";
      },
    });

    await expect(
      build({
        entryPoints: [entryA],
        outfile: path.join(dir, "fail.js"),
        bundle: true,
        write: false,
        logLevel: "silent",
        plugins: [plugin],
      }),
    ).rejects.toThrow(/transient tailwind failure/);

    const ok = await build({
      entryPoints: [entryA],
      outfile: path.join(dir, "ok.js"),
      bundle: true,
      write: false,
      plugins: [plugin],
    });
    expect(attempt).toBe(2);
    expect(ok.outputFiles.find((f) => f.path.endsWith(".css"))?.text).toContain(".grid");
  });
});
