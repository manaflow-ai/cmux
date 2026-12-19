// Compile all first-party pages in one graph: React, the compiler runtime and shared UI ship
// once. Each page keeps its own document, CSS, origin and bridge; chunks are immutable assets.
import { build } from "esbuild";
import { mkdir, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import postcss from "postcss";
import { reactCompilerMode } from "../../reactCompiler.mjs";
import { artifactRuntimePlugin } from "../agent-pane/artifactRuntimePlugin.mjs";
import { createJsonParsePlugin } from "../agent-pane/jsonParsePlugin.mjs";
import { katexStylePlugin } from "../agent-pane/katexStylePlugin.mjs";
import { packedShikiPlugin } from "../agent-pane/packedShikiPlugin.mjs";
import { reactCompilerPlugin } from "../agent-pane/reactCompilerPlugin.mjs";
import { createTailwindPlugin } from "../agent-pane/tailwindCompile.mjs";
import { PACKED_MODULE } from "../packed-shiki-data.mjs";
import focusRingGate from "../postcss/focusRingGate.mjs";
import { factorSharedCss } from "./factor-shared-css.mjs";

const [outdir, ...pages] = process.argv.slice(2);
if (!outdir || !pages.length) throw new Error("usage: bundle.mjs OUTDIR PAGE...");
const srcRoot = fileURLToPath(new URL("../../src", import.meta.url));
const artifactMetafile = process.env.CMUX_ARTIFACT_RUNTIME_METAFILE;
const mode = reactCompilerMode();
const jsonParseSettingsPagePlugin = createJsonParsePlugin({ settingsPageOnly: true });
// Memoize Tailwind compilation across the JS pass and all isolated per-page CSS passes so each
// `tailwind.css` entry runs `@tailwindcss/node` + `@tailwindcss/oxide` once per build.
const memoizedTailwindPlugin = createTailwindPlugin();

// The isolated per-page pass keeps only emitted CSS and discards `styles.js`. Stub pure-JS
// virtual/data modules that never import CSS so esbuild does not re-bundle the artifact runtime
// or parse megabytes of JSON and Shiki grammars 35 times.
const artifactRuntimeCssStubPlugin = {
  name: "artifact-runtime-css-stub",
  setup(builder) {
    builder.onResolve({ filter: /^virtual:cmux-artifact-runtime$/ }, () => ({
      path: "virtual:cmux-artifact-runtime",
      namespace: "artifact-runtime-css-stub",
    }));
    builder.onLoad({ filter: /.*/, namespace: "artifact-runtime-css-stub" }, () => ({
      contents: 'export default "";',
      loader: "js",
    }));
  },
};
const jsonCssStubPlugin = {
  name: "json-css-stub",
  setup(builder) {
    builder.onLoad({ filter: /\.json$/ }, (args) =>
      args.path.replaceAll("\\", "/").includes("/node_modules/")
        ? undefined
        : { contents: "export default {};", loader: "js" },
    );
  },
};
const shikiDataCssStubPlugin = {
  name: "shiki-data-css-stub",
  setup(builder) {
    builder.onLoad({ filter: PACKED_MODULE }, () => ({ contents: "export default {};", loader: "js" }));
  },
};

function resolveCssConcurrency(pageCount) {
  const raw = process.env.CMUX_PAGES_CSS_CONCURRENCY;
  if (raw !== undefined && raw !== "") {
    const parsed = Number.parseInt(raw, 10);
    if (Number.isFinite(parsed) && parsed >= 1) return Math.min(pageCount, parsed);
  }
  const parallelism = typeof os.availableParallelism === "function" ? os.availableParallelism() : os.cpus().length;
  return Math.min(pageCount, Math.max(2, Math.min(parallelism, 6)));
}

async function mapConcurrent(items, limit, fn) {
  const results = Array.from({ length: items.length });
  let next = 0;
  const workerCount = Math.max(1, Math.min(limit, items.length));
  await Promise.all(
    Array.from({ length: workerCount }, async () => {
      while (next < items.length) {
        const index = next;
        next += 1;
        results[index] = await fn(items[index], index);
      }
    }),
  );
  return results;
}

const compiled = new Set();
const bailouts = [];
const result = await build({
  entryPoints: Object.fromEntries(pages.map((page) => [`${page}/app`, path.join(srcRoot, "pages", page, "main.tsx")])),
  outdir,
  bundle: true,
  splitting: true,
  format: "esm",
  platform: "browser",
  target: "es2022",
  define: { "process.env.NODE_ENV": '"production"' },
  minify: true,
  legalComments: "none",
  loader: { ".png": "dataurl", ".webp": "dataurl", ".woff2": "dataurl", ".ttf": "dataurl" },
  alias: { shiki: path.join(srcRoot, "agent-session/acpmux/shiki") },
  chunkNames: "__shared/[name]-[hash]",
  logLevel: "warning",
  metafile: true,
  plugins: [
    reactCompilerPlugin({
      mode,
      srcRoot,
      onCompiled: (id) => compiled.add(id),
      onDiagnostic: (item) => bailouts.push(item),
    }),
    artifactRuntimePlugin({ metafile: artifactMetafile }),
    memoizedTailwindPlugin,
    jsonParseSettingsPagePlugin,
    // Preserve the existing pages' math styling; splitting must not add new styling defaults.
    katexStylePlugin({ split: false }),
    // Shiki's grammars and themes stored deflated, inflated on import (CMUX-570, app size).
    packedShikiPlugin,
  ],
});
// The split JS pass also writes a stylesheet per CSS-importing chunk (`__shared/RunSheet-<hash>.css`
// for a lazy sheet). Nothing loads those: each page's CSS, lazy chunks' rules included, comes from
// the isolated pass below. Drop them so the app does not ship unreferenced copies.
const strayCss = Object.keys(result.metafile.outputs).filter((file) => file.endsWith(".css"));
await Promise.all(strayCss.map((file) => rm(file, { force: true })));
for (const file of strayCss) delete result.metafile.outputs[file];

// esbuild's multi-entry CSS graph can reorder rules shared by different entries. Compile
// each document's CSS with its original isolated import graph; only JavaScript is shared.
// No React Compiler pass is needed to collect stylesheets, and the unused JS stays in memory.
const cssPlugins = [
  artifactRuntimeCssStubPlugin,
  memoizedTailwindPlugin,
  jsonCssStubPlugin,
  shikiDataCssStubPlugin,
  katexStylePlugin({ split: false }),
];
const styleValues = await mapConcurrent(pages, resolveCssConcurrency(pages.length), async (page) => {
  const styles = await build({
    entryPoints: [path.join(srcRoot, "pages", page, "main.tsx")],
    outfile: path.join(outdir, page, "styles.js"),
    bundle: true,
    write: false,
    format: "esm",
    platform: "browser",
    target: "es2022",
    define: { "process.env.NODE_ENV": '"production"' },
    // CSS minification uses whitespace + syntax only; skip JS identifier mangling on discarded JS.
    minifyWhitespace: true,
    minifySyntax: true,
    minifyIdentifiers: false,
    legalComments: "none",
    loader: { ".png": "dataurl", ".webp": "dataurl", ".woff2": "dataurl", ".ttf": "dataurl" },
    alias: { shiki: path.join(srcRoot, page === "github" ? "pages/github/shiki" : "agent-session/acpmux/shiki") },
    logLevel: "warning",
    plugins: cssPlugins,
  });
  const css = styles.outputFiles.find((file) => file.path.endsWith(".css"));
  // Apply the focus-ring transform before factoring so the shared prefix and every remainder
  // receive exactly one pass.
  const gated = await postcss([focusRingGate()]).process(Buffer.from(css?.contents ?? "").toString("utf8"), {
    from: path.join(outdir, page, "app.css"),
    map: false,
  });
  return gated.css;
});

// Every page imports the same first-party chrome layer before its page rules. Factor only an
// exact common prefix ending at a complete rule: this preserves both import order and the
// cascade, while keeping each page's remainder isolated as before.
const { shared: commonStyle, remainders } = factorSharedCss(styleValues);
await mkdir(path.join(outdir, "__shared"), { recursive: true });
await Promise.all([
  writeFile(path.join(outdir, "__shared", "page-base.css"), commonStyle),
  writeFile(path.join(outdir, "metafile.json"), JSON.stringify(result.metafile)),
  ...pages.map((page, index) => writeFile(path.join(outdir, page, "app.css"), remainders[index])),
]);
console.error(`pages CSS shared prefix: ${Buffer.byteLength(commonStyle)} bytes across ${pages.length} pages`);
console.error(`pages React compiler (${mode}): ${compiled.size} compiled; ${bailouts.length} diagnostics`);
for (const item of bailouts) console.error(`${item.file}:${item.line ?? "?"}: ${item.reason}`);

// Start all static dependencies alongside the entry; dynamic imports stay lazy.
await Promise.all(
  pages.map(async (page) => {
    const entry = Object.keys(result.metafile.outputs).find(
      (file) => path.resolve(file) === path.resolve(outdir, page, "app.js"),
    );
    if (!entry) throw new Error(`Missing output for ${page}`);
    const seen = new Set([entry]);
    const queue = [entry];
    for (let i = 0; i < queue.length; i++) {
      for (const item of result.metafile.outputs[queue[i]].imports) {
        if (item.kind !== "import-statement" || item.external || seen.has(item.path)) continue;
        seen.add(item.path);
        queue.push(item.path);
      }
    }
    const links = queue
      .slice(1)
      .map((file) => `<link rel="modulepreload" href="${path.relative(path.dirname(entry), file)}" />`)
      .join("\n");
    await writeFile(path.join(outdir, page, "preloads.html"), links + "\n");
  }),
);
