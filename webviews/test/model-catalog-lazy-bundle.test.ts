// Verifies that the 250.4 kB bundled model catalog snapshot (web/data/model-catalog/snapshot.json)
// is kept out of the agent pane's eager startup import graph (pane.js) and loads via lazyChunk.
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import { PROBE_HARNESS_STUBS } from "../src/agent-session/acpmux/modelCatalogData";
import { loadBundledModelCatalog } from "../src/agent-session/acpmux/modelCatalogHost";

const webviews = path.resolve(import.meta.dir, "..");
const entry = path.join(webviews, "src/agent-session/acpmux/main.tsx");

const classicJsx = { compilerOptions: { jsx: "react" as const } };
const transpilers = {
  ts: new Bun.Transpiler({ loader: "ts", tsconfig: classicJsx }),
  tsx: new Bun.Transpiler({ loader: "tsx", tsconfig: classicJsx }),
};

function staticClosure(start: string): Set<string> {
  const seen = new Set([start]);
  const queue = [start];
  while (queue.length) {
    const file = queue.shift()!;
    const ext = path.extname(file);
    if (ext !== ".ts" && ext !== ".tsx") continue;
    const imports = transpilers[ext === ".tsx" ? "tsx" : "ts"].scanImports(readFileSync(file, "utf8"));
    for (const item of imports) {
      if (item.kind !== "import-statement" || !item.path.startsWith(".")) continue;
      let resolved: string;
      try {
        resolved = Bun.resolveSync(item.path, path.dirname(file));
      } catch {
        continue;
      }
      if (seen.has(resolved) || resolved.includes("/node_modules/")) continue;
      seen.add(resolved);
      queue.push(resolved);
    }
  }
  return seen;
}

test("bundledModelCatalog.ts and snapshot.json are not in pane.js eager startup closure", () => {
  const closure = staticClosure(entry);
  expect(closure.size).toBeGreaterThan(500);
  expect(closure.has(path.join(webviews, "src/agent-session/acpmux/bundledModelCatalog.ts"))).toBe(false);
  expect([...closure].some((f) => f.endsWith("model-catalog/snapshot.json"))).toBe(false);
});

test("loadBundledModelCatalog resolves to the full bundled catalog", async () => {
  const catalog = await loadBundledModelCatalog();
  expect(catalog.delivery).toBe("bundled");
  expect(catalog.harnesses.length).toBeGreaterThan(0);
});

test("PROBE_HARNESS_STUBS matches probe-only empty-model harnesses in snapshot.json", () => {
  const snap = JSON.parse(readFileSync(path.join(webviews, "../web/data/model-catalog/snapshot.json"), "utf8")) as {
    harnesses: Array<{ modelSource?: string; models: unknown[] }>;
  };
  const expected = snap.harnesses.filter((h) => h.modelSource === "probe" && h.models.length === 0);
  expect<unknown>(PROBE_HARNESS_STUBS).toEqual(expected);
});
