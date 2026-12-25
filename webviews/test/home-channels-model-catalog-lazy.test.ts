// Verifies that the 251 kB bundled model catalog snapshot (web/data/model-catalog/snapshot.json)
// stays out of the unpacked first-window home-channels startup closure and loads on demand when
// Chief backends are listed, while BUNDLED_HARNESS_NAMES stays verbatim in sync with snapshot.json.
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import { BUNDLED_HARNESS_NAMES, chiefBackendDisplayName } from "../src/pages/home-channels/chiefNames";
import { parseBackends } from "../src/pages/home-channels/chiefEditing";

const webviews = path.resolve(import.meta.dir, "..");
const snapshotPath = path.join(webviews, "../web/data/model-catalog/snapshot.json");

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

test("home-channels startup closure does not statically import bundledModelCatalog or snapshot.json", () => {
  const closure = staticClosure(path.join(webviews, "src/pages/home-channels/main.tsx"));
  expect(closure.size).toBeGreaterThan(50);
  expect(closure.has(path.join(webviews, "src/agent-session/acpmux/bundledModelCatalog.ts"))).toBe(false);
  expect([...closure].some((file) => file.endsWith("model-catalog/snapshot.json"))).toBe(false);
});

test("BUNDLED_HARNESS_NAMES matches every harness display name in snapshot.json", () => {
  const snapshot = JSON.parse(readFileSync(snapshotPath, "utf8")) as {
    harnesses: Array<{ id: string; name?: string }>;
  };
  const expected: Record<string, string> = {};
  for (const harness of snapshot.harnesses) {
    if (harness.name) expected[harness.id] = harness.name;
  }
  expect(BUNDLED_HARNESS_NAMES).toEqual(expected);
  for (const [id, name] of Object.entries(expected)) {
    expect(chiefBackendDisplayName(id)).toBe(name);
  }
});

test("parseBackends enriches harness models and efforts when passed the lazy-loaded bundled catalog", async () => {
  const { BUNDLED_MODEL_CATALOG } = await import("../src/agent-session/acpmux/bundledModelCatalog");
  const list = parseBackends(
    {
      harnesses: {
        defaultHarness: "claude",
        harnesses: { claude: { id: "claude", family: "claude", pickable: true } },
      },
      models: { harnesses: [] },
    },
    BUNDLED_MODEL_CATALOG,
  );
  expect(list).toHaveLength(1);
  expect(list[0]!.name).toBe("Claude Code");
  expect(list[0]!.models.length).toBeGreaterThan(0);
});
