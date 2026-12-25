// Verifies that the base64 WebP tool mention tiles (computerUseTile.webp, browserUseTile.webp)
// stay out of pane.js's eager startup import closure and load via lazyChunk.
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import { TOOL_MENTIONS, toolSlashCommands } from "../src/agent-session/acpmux/toolMentions";
import { loadToolMentionTiles } from "../src/agent-session/acpmux/toolMentionTileStore";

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

test("toolMentionTiles.ts and tile images are not in pane.js eager startup closure", () => {
  const closure = staticClosure(entry);
  expect(closure.size).toBeGreaterThan(500);
  expect(closure.has(path.join(webviews, "src/agent-session/acpmux/toolMentionTiles.ts"))).toBe(false);
  expect(closure.has(path.join(webviews, "src/agent-session/acpmux/icons/computerUseTile.webp"))).toBe(false);
  expect(closure.has(path.join(webviews, "src/agent-session/acpmux/icons/browserUseTile.webp"))).toBe(false);
});

test("loadToolMentionTiles populates TOOL_MENTIONS and toolSlashCommands image getters", async () => {
  const tiles = await loadToolMentionTiles();
  expect(tiles["computer-use"]).toBeTruthy();
  expect(tiles["browser-use"]).toBeTruthy();
  expect(TOOL_MENTIONS.find((t) => t.id === "computer-use")?.image).toBe(tiles["computer-use"]);
  expect(TOOL_MENTIONS.find((t) => t.id === "browser-use")?.image).toBe(tiles["browser-use"]);
  const cmds = toolSlashCommands((key) => key);
  expect(cmds.find((c) => c.name === "computer-use")?.image).toBe(tiles["computer-use"]);
  expect(cmds.find((c) => c.name === "browser-use")?.image).toBe(tiles["browser-use"]);
});
