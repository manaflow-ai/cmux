import { expect, test } from "bun:test";
import crypto from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { build } from "esbuild";
import { classicLazyPath, classicScript } from "../scripts/agent-pane/classicScript.mjs";
import { boundaries, siteSource, writeFrameSites } from "../scripts/agent-pane/frameSites.mjs";
import { catalogFiles } from "../scripts/pages/catalog.mjs";
import { PAGES, writeStrings } from "../scripts/pages/gen-strings.mjs";

const webviewsRoot = path.resolve(import.meta.dir, "..");
const repoRoot = path.resolve(webviewsRoot, "..");

/** Reference VLQ boundaries decoder (Map + split) to verify exact parity of the fast scanner. */
function referenceBoundaries(
  map: { sources: string[]; mappings: string },
  toSource: (source: string) => string,
  sources: string[],
): number[] {
  const b64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  const digit = new Map(b64.split("").map((char, index) => [char, index]));
  const decode = (text: string) => {
    const values: number[] = [];
    let shift = 0;
    let value = 0;
    for (const char of text) {
      const d = digit.get(char);
      if (d === undefined) throw new Error(`frame sites: bad source map character ${char}`);
      value += (d & 31) << shift;
      if (d & 32) shift += 5;
      else {
        values.push(value & 1 ? -(value >>> 1) : value >>> 1);
        shift = 0;
        value = 0;
      }
    }
    return values;
  };
  const index = new Map(sources.map((name, at) => [name, at]));
  const named = map.sources.map((source) => {
    const name = toSource(source);
    if (!index.has(name)) {
      index.set(name, sources.length);
      sources.push(name);
    }
    return index.get(name)!;
  });
  const marks: number[] = [];
  let source = 0;
  let last = -1;
  map.mappings.split(";").forEach((line, lineIndex) => {
    let column = 0;
    for (const segment of line.split(",")) {
      if (!segment) continue;
      const values = decode(segment);
      column += values[0]!;
      if (values.length < 4) continue;
      source += values[1]!;
      const at = named[source]!;
      if (at === last) continue;
      last = at;
      marks.push(lineIndex, column, at);
    }
  });
  return marks;
}

test("frameSites fast VLQ scanner matches reference decoder across complex/empty/multi-line maps and rejects bad chars", () => {
  const maps = [
    { sources: ["src/a.ts", "src/b.ts", "src/c.ts"], mappings: "" },
    { sources: ["src/a.ts", "src/b.ts"], mappings: ";;;AAAA,KAAK,,ICAC;ACAA,EAAA,KACAA;" },
    {
      sources: ["src/a.ts", "src/b.ts", "src/c.ts"],
      // Negative deltas, 5-field segments (with name index), 1-field unmapped segments, multi-byte VLQ
      mappings: "AAAA,uCAAuC,K,CCAC,EDAD,MAAOA;+BAAC,ECAD;AAAE,CAAC",
    },
  ];
  for (const map of maps) {
    const refSources: string[] = [];
    const fastSources: string[] = [];
    const expected = referenceBoundaries(map, (s) => s, refSources);
    const actual = boundaries(map, (s) => s, fastSources);
    expect(actual).toEqual(expected);
    expect(fastSources).toEqual(refSources);
  }
  expect(() => boundaries({ sources: ["src/a.ts"], mappings: "AA!A" }, (s) => s, [])).toThrow(
    /bad source map character !/,
  );
  expect(() => boundaries({ sources: ["src/a.ts"], mappings: "AA\u00e9A" }, (s) => s, [])).toThrow(
    /bad source map character/,
  );
});

test("writeFrameSites preserves deterministic source ordering and deletes .map files across many chunks", async () => {
  const dir = mkdtempSync(path.join(tmpdir(), "cmux-wave29-framesites-"));
  try {
    const outdir = path.join(dir, "out");
    mkdirSync(path.join(outdir, "chunks"), { recursive: true });
    const outputs = ["pane.js", "chunks/a.js", "chunks/b.js", "chunks/style.css"];
    writeFileSync(path.join(outdir, "pane.js"), "console.log(1);\n");
    writeFileSync(path.join(outdir, "pane.js.map"), JSON.stringify({ sources: ["src/pane.ts"], mappings: "AAAA" }));
    writeFileSync(path.join(outdir, "chunks/a.js"), "export const a = 1;\n");
    writeFileSync(
      path.join(outdir, "chunks/a.js.map"),
      JSON.stringify({ sources: ["../src/b.ts", "../src/a.ts"], mappings: "AAAA,ICAA" }),
    );
    writeFileSync(path.join(outdir, "chunks/b.js"), "export const b = 2;\n");
    writeFileSync(
      path.join(outdir, "chunks/b.js.map"),
      JSON.stringify({ sources: ["../src/a.ts", "../src/c.ts"], mappings: "AAAA;MCAA" }),
    );
    writeFileSync(path.join(outdir, "chunks/style.css"), "body{}\n");
    writeFileSync(path.join(outdir, "chunks/style.css.map"), "{}");

    const siteFile = path.join(outdir, "chunks/frame-sites.js");
    const stats = await writeFrameSites({ outdir, outputs, file: siteFile, webviewsRoot: dir });
    expect(stats).toEqual({ sources: 4, files: 3 });
    for (const out of outputs) {
      expect(existsSync(path.join(outdir, `${out}.map`))).toBe(false);
    }
    const mod = await import(`${siteFile}?t=${Date.now()}`);
    expect(Object.keys(mod.default.files)).toEqual(["pane.js", "chunks/a.js", "chunks/b.js"]);
    expect(siteSource("src/pane.ts", outdir, dir, path.dirname(outdir))).toBe("out/src/pane.ts");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("classicScript batched classicLazy builds nested/sibling lazy chunks cleanly and removes .classic-tmp", async () => {
  const dir = mkdtempSync(path.join(tmpdir(), "cmux-wave29-classic-"));
  try {
    const src = path.join(dir, "src");
    const outdir = path.join(dir, "out");
    mkdirSync(src, { recursive: true });
    writeFileSync(path.join(src, "shared.js"), `export const tag = "shared-ok";\n`);
    writeFileSync(path.join(src, "leaf.js"), `import { tag } from "./shared.js"; export const leaf = tag + ":leaf";\n`);
    writeFileSync(
      path.join(src, "mid.js"),
      `import { tag } from "./shared.js"; export const mid = () => import("./leaf.js").then((m) => tag + ":" + m.leaf);\n`,
    );
    writeFileSync(
      path.join(src, "entry.js"),
      `import { tag } from "./shared.js"; globalThis.__w29 = { tag, load: () => import("./mid.js") };\n`,
    );

    const res = await build({
      entryPoints: [path.join(src, "entry.js")],
      bundle: true,
      splitting: true,
      format: "esm",
      platform: "browser",
      target: "es2022",
      minify: true,
      metafile: true,
      sourcemap: "external",
      outdir,
      entryNames: "pane",
      chunkNames: "chunks/[name]-[hash]",
    });

    const outputs = res.metafile.outputs;
    const entryOut = Object.keys(outputs).find((o) => path.resolve(o) === path.join(outdir, "pane.js"))!;
    const staticOut: string[] = [];
    const seen = new Set([entryOut]);
    const queue = [entryOut];
    while (queue.length) {
      for (const item of outputs[queue.shift()!]!.imports ?? []) {
        if (item.kind !== "import-statement" || item.external || seen.has(item.path)) continue;
        seen.add(item.path);
        staticOut.push(item.path);
        queue.push(item.path);
      }
    }

    const written = await classicScript({ outdir, outputs, staticOut, entryOut, maps: true, emitClassicLazy: true });
    expect(existsSync(path.join(outdir, ".classic-tmp"))).toBe(false);
    const lazyJs = written.filter((f: string) => f.startsWith("chunks/") && !f.startsWith("chunks/c/"));
    expect(lazyJs.length).toBeGreaterThanOrEqual(2);
    for (const key of lazyJs) {
      const copy = classicLazyPath(key);
      expect(written).toContain(copy);
      expect(existsSync(path.join(outdir, copy))).toBe(true);
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("gen-strings per-catalog digest buffer produces the exact SHA-256 stamp as per-file hashing", () => {
  // Run writeStrings on a page that reads a .xcstrings.d directory catalog (agentPane) and one
  // single-file catalog (viewerEmpty), then independently recompute the exact expected input SHA-256.
  const failed = writeStrings({ only: ["agentPane", "viewerEmpty"], log: () => {} });
  expect(failed).toBe(0);

  const selfPath = path.join(webviewsRoot, "scripts/pages/gen-strings.mjs");
  for (const name of ["agentPane", "viewerEmpty"] as const) {
    const page = PAGES[name];
    const stampPath = path.join(webviewsRoot, "node_modules/.cache/gen-strings", `${name}.json`);
    const stamp = JSON.parse(readFileSync(stampPath, "utf8")) as { inputs: string; outputs: string[]; digest: string };

    const files = [
      selfPath,
      ...page.catalogs.flatMap((c: { file: string }) => catalogFiles(path.join(repoRoot, c.file))),
      ...((page as { inputs?: string[] }).inputs ?? []).map((f: string) => path.join(repoRoot, f)),
    ];
    const hash = crypto.createHash("sha256");
    for (const file of files) {
      hash
        .update(`${path.relative(repoRoot, file)}\0`)
        .update(readFileSync(file))
        .update("\0");
    }
    expect(stamp.inputs).toBe(hash.digest("hex"));
  }
});
