// Verifies that the 28 kB cmuxIconsCustom.json overlay (Debug Settings `icons.family = custom`)
// stays out of the eager startup static closures of agent-pane and pages, and loads on demand
// when requested.
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import {
  bundledIconPack,
  loadCustomIconPack,
  loadedCustomIconPack,
  subscribeIconFamily,
} from "../src/agent-session/acpmux/icons/iconPack";

const webviews = path.resolve(import.meta.dir, "..");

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

test("agent-pane and home-channels startup closures do not statically import cmuxIconsCustom.json", () => {
  for (const rel of ["src/agent-session/acpmux/main.tsx", "src/pages/home-channels/main.tsx"]) {
    const closure = staticClosure(path.join(webviews, rel));
    expect(closure.size).toBeGreaterThan(50);
    expect([...closure].some((file) => file.endsWith("icons/cmuxIconsCustom.json"))).toBe(false);
    expect([...closure].some((file) => file.endsWith("icons/customIconPack.ts"))).toBe(false);
  }
});

test("loadCustomIconPack resolves the merged custom pack and notifies subscribers", async () => {
  let notifications = 0;
  const off = subscribeIconFamily(() => {
    notifications += 1;
  });
  try {
    const wasLoaded = loadedCustomIconPack() !== undefined;
    const pack = await loadCustomIconPack();
    expect(loadedCustomIconPack()).toBe(pack);
    expect(pack).not.toBe(bundledIconPack);
    expect(pack.icons["agent.chat"]).toBeDefined();
    expect(pack.icons["tab.close"]).toEqual(bundledIconPack.icons["tab.close"]);
    if (!wasLoaded) expect(notifications).toBeGreaterThanOrEqual(1);
  } finally {
    off();
  }
});
