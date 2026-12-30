// esbuild plugin for scripts/pages/bundle.mjs: replaces a split page's generated string catalog
// with the live window global populated by split-strings.mjs in <head> before app.js runs.
// Dev server, gallery, unit tests, and direct bundle.mjs benches do not set CMUX_PAGES_SPLIT_*
// and continue importing the generated JSON directly.
import { realpathSync } from "node:fs";
import path from "node:path";

function canonicalPath(filePath) {
  try {
    return realpathSync(filePath);
  } catch {
    return path.resolve(filePath);
  }
}

/** Parses a whitespace-separated page list env var into the subset present in `pages`. */
export function parseSplitPages(raw, pages) {
  if (!raw) return [];
  const built = new Set(pages);
  return [
    ...new Set(
      raw
        .trim()
        .split(/\s+/)
        .filter((page) => built.has(page)),
    ),
  ];
}

/** Builds the esbuild plugin and target map for split page string catalogs. */
export function createSplitStringsPlugin({ splitPages, splitPanePages, srcRoot }) {
  const targets = new Map();
  for (const page of splitPages) {
    targets.set(canonicalPath(path.join(srcRoot, "pages", page, "generated", "strings.json")), {
      page,
      global: "__cmuxStrings",
    });
  }
  for (const page of splitPanePages) {
    targets.set(canonicalPath(path.join(srcRoot, "pages", page, "generated", "pane-strings.json")), {
      page,
      global: "__cmuxPaneStrings",
    });
  }
  const plugin = {
    name: "split-page-strings",
    setup(build) {
      if (targets.size === 0) return;
      build.onLoad({ filter: /generated\/(?:pane-)?strings\.json$/ }, (args) => {
        const entry = targets.get(canonicalPath(args.path));
        if (!entry) return undefined;
        return {
          contents: `export default (globalThis.${entry.global} = globalThis.${entry.global} || {});\n`,
          loader: "js",
        };
      });
    },
  };
  return { plugin, targets };
}

/**
 * Verifies every split generated string table in `metafile` is only reachable from its own page.
 * A cross-page import would read the wrong page's window.__cmuxStrings / __cmuxPaneStrings global.
 */
export function assertSplitStringsIsolated({ metafile, pages, outdir, targets }) {
  if (!targets.size) return;
  const outputs = metafile.outputs ?? {};
  const byResolvedOut = new Map();
  for (const key of Object.keys(outputs)) byResolvedOut.set(canonicalPath(key), key);

  const reachableByOutput = new Map();
  for (const page of pages) {
    const entry = byResolvedOut.get(canonicalPath(path.join(outdir, page, "app.js")));
    if (!entry) continue;
    const seen = new Set([entry]);
    const queue = [entry];
    for (let i = 0; i < queue.length; i++) {
      for (const imp of outputs[queue[i]]?.imports ?? []) {
        if (imp.external || !outputs[imp.path] || seen.has(imp.path)) continue;
        seen.add(imp.path);
        queue.push(imp.path);
      }
    }
    for (const outKey of seen) {
      let owners = reachableByOutput.get(outKey);
      if (!owners) {
        owners = new Set();
        reachableByOutput.set(outKey, owners);
      }
      owners.add(page);
    }
  }

  for (const [outKey, info] of Object.entries(outputs)) {
    for (const inputKey of Object.keys(info.inputs ?? {})) {
      const target = targets.get(canonicalPath(inputKey));
      if (!target) continue;
      const owners = reachableByOutput.get(outKey) ?? new Set();
      const foreign = [...owners].filter((owner) => owner !== target.page).sort((a, b) => a.localeCompare(b));
      if (foreign.length) {
        throw new Error(
          `split-page-strings: ${inputKey} belongs to page "${target.page}" but is also imported by ${foreign.join(", ")} (remove "${target.page}" from SPLIT_STRINGS / SPLIT_PANE_STRINGS or stop cross-importing its generated strings)`,
        );
      }
    }
  }
}
