// Verifies that on-demand New Tab extension scenes (src/apps/scene/), response AnnotationOverlay,
// and the Add Project SourcePicker modal stay out of pane.js's eager startup import closure.
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";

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

test("NewTabAppSlotScene, appSceneMount, AnnotationOverlay, and SourcePicker stay out of pane.js eager closure", () => {
  const closure = staticClosure(entry);
  expect(closure.size).toBeGreaterThan(500);
  expect(closure.has(path.join(webviews, "src/agent-session/acpmux/newtab/NewTabAppSlotScene.tsx"))).toBe(false);
  expect(closure.has(path.join(webviews, "src/apps/scene/appSceneMount.ts"))).toBe(false);
  expect(closure.has(path.join(webviews, "src/annotations/AnnotationOverlay.tsx"))).toBe(false);
  expect(closure.has(path.join(webviews, "src/agent-session/acpmux/SourcePicker.tsx"))).toBe(false);
});
