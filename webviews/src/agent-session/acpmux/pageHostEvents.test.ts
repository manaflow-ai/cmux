import { expect, test } from "bun:test";
import { readdirSync, readFileSync } from "node:fs";
import path from "node:path";

const repoRoot = path.resolve(import.meta.dir, "../../../..");
const swiftDir = path.join(repoRoot, "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane");
const pageHostPath = path.join(import.meta.dir, "pageHost.ts");

test("every AgentPageEvent kind sent by CmuxNextAgentPane is handled in pageHost.ts", () => {
  const pageHost = readFileSync(pageHostPath, "utf8");
  const handled = new Set<string>();
  for (const match of pageHost.matchAll(/case\s+"([^"]+)"\s*:/g)) {
    handled.add(match[1]!);
  }

  const missing: string[] = [];
  for (const file of readdirSync(swiftDir)) {
    if (!file.endsWith(".swift")) continue;
    const text = readFileSync(path.join(swiftDir, file), "utf8");
    for (const match of text.matchAll(/AgentPageEvent\(\s*kind:\s*"([^"]+)"/g)) {
      const kind = match[1]!;
      if (!handled.has(kind)) missing.push(`${kind} (${file})`);
    }
  }
  expect(missing).toEqual([]);
});
