// Compile all first-party pages in one graph: React, the compiler runtime and shared UI ship
// once. Each page keeps its own document, CSS, origin and bridge; chunks are immutable assets.
import { build } from "esbuild";
import { mkdir, rm, writeFile } from "node:fs/promises";
import postcss from "postcss";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { reactCompilerMode } from "../../reactCompiler.mjs";
import { reactCompilerPlugin } from "../agent-pane/reactCompilerPlugin.mjs";
import { artifactRuntimePlugin } from "../agent-pane/artifactRuntimePlugin.mjs";
import { tailwindPlugin } from "../agent-pane/tailwindCompile.mjs";
import { createJsonParsePlugin } from "../agent-pane/jsonParsePlugin.mjs";
import { katexStylePlugin } from "../agent-pane/katexStylePlugin.mjs";
import { packedShikiPlugin } from "../agent-pane/packedShikiPlugin.mjs";
import { factorSharedCss } from "./factor-shared-css.mjs";
import focusRingGate from "../postcss/focusRingGate.mjs";

const [outdir, ...pages] = process.argv.slice(2);
if (!outdir || !pages.length) throw new Error("usage: bundle.mjs OUTDIR PAGE...");
const srcRoot = fileURLToPath(new URL("../../src", import.meta.url));
const artifactMetafile = process.env.CMUX_ARTIFACT_RUNTIME_METAFILE;
const mode = reactCompilerMode();
const jsonParseSettingsPagePlugin = createJsonParsePlugin({ settingsPageOnly: true });
const compiled = new Set();
const bailouts = [];
const SHIPPED_DEFINES = { "process.env.NODE_ENV": '"production"', "globalThis.__cmuxShippedPages": "true" };
const result = await build({
  entryPoints: Object.fromEntries(pages.map((page) => [`${page}/app`, path.join(srcRoot, "pages", page, "main.tsx")])),
  outdir,
  bundle: true,
  splitting: true,
  format: "esm",
  platform: "browser",
  target: "es2022",
  // globalThis.__cmuxShippedPages (shared/localeScripts.ts): the branches that load a split page's
  // whole string table (dev server, gallery, tests) drop out, so the app ships no second copy of it.
  define: SHIPPED_DEFINES,
  minify: true,
  legalComments: "none",
  loader: { ".png": "dataurl", ".woff2": "dataurl", ".ttf": "dataurl" },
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
    tailwindPlugin,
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
for (const file of Object.keys(result.metafile.outputs)) {
  if (!file.endsWith(".css")) continue;
  await rm(file, { force: true });
  delete result.metafile.outputs[file];
}
// esbuild's multi-entry CSS graph can reorder rules shared by different entries. Compile
// each document's CSS with its original isolated import graph; only JavaScript is shared.
// No React Compiler pass is needed to collect stylesheets, and the unused JS stays in memory.
const pageStyles = new Map();
for (const page of pages) {
  const styles = await build({
    entryPoints: [path.join(srcRoot, "pages", page, "main.tsx")],
    outfile: path.join(outdir, page, "styles.js"),
    bundle: true,
    write: false,
    format: "esm",
    platform: "browser",
    target: "es2022",
    define: SHIPPED_DEFINES,
    minify: true,
    legalComments: "none",
    loader: { ".png": "dataurl", ".woff2": "dataurl", ".ttf": "dataurl" },
    alias: { shiki: path.join(srcRoot, page === "github" ? "pages/github/shiki" : "agent-session/acpmux/shiki") },
    logLevel: "warning",
    plugins: [artifactRuntimePlugin(), tailwindPlugin, jsonParseSettingsPagePlugin, katexStylePlugin({ split: false })],
  });
  const css = styles.outputFiles.find((file) => file.path.endsWith(".css"));
  // Apply the focus-ring transform before factoring so the shared prefix and every remainder
  // receive exactly one pass.
  const gated = await postcss([focusRingGate()]).process(Buffer.from(css?.contents ?? "").toString("utf8"), {
    from: path.join(outdir, page, "app.css"),
    map: false,
  });
  pageStyles.set(page, gated.css);
}
// Every page imports the same first-party chrome layer before its page rules. Factor only an
// exact common prefix ending at a complete rule: this preserves both import order and the
// cascade, while keeping each page's remainder isolated as before.
const styleValues = [...pageStyles.values()];
const { shared: commonStyle, remainders } = factorSharedCss(styleValues);
await mkdir(path.join(outdir, "__shared"), { recursive: true });
await writeFile(path.join(outdir, "__shared", "page-base.css"), commonStyle);
for (const [index, page] of pages.entries()) {
  await writeFile(path.join(outdir, page, "app.css"), remainders[index]);
}
console.error(`pages CSS shared prefix: ${Buffer.byteLength(commonStyle)} bytes across ${pages.length} pages`);
await writeFile(path.join(outdir, "metafile.json"), JSON.stringify(result.metafile));
console.error(`pages React compiler (${mode}): ${compiled.size} compiled; ${bailouts.length} diagnostics`);
for (const item of bailouts) console.error(`${item.file}:${item.line ?? "?"}: ${item.reason}`);

// Start all static dependencies alongside the entry; dynamic imports stay lazy.
for (const page of pages) {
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
}
