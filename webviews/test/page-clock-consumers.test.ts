import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";

const files = [
  "src/chat/transcript/clock.ts",
  "src/chat/transcript/conversation/WorkingFor.tsx",
  "src/chat/transcript/subagents/SubagentGroup.tsx",
  "src/chat/transcript/subagents/subagentGroupModel.ts",
  // Per-card second timers (plans/cmux-next/resource-efficiency-DESIGN.md section 9, row 6).
  "src/pages/home-channels/RunCard.tsx",
  "src/chat/transcript/CloudStartView.tsx",
  "src/chat/transcript/newtab/NowPlayingPlayer.tsx",
];

test("clock consumers use the page-owned clock and declare no private repeating timer", () => {
  const source = files.map((file) => readFileSync(path.resolve(import.meta.dir, "../", file), "utf8")).join("\n");
  expect(source).toContain("subscribePageMinute");
  expect(source).toContain("usePageNow");
  expect(source).not.toMatch(/setInterval\s*\(/);
  expect(source).not.toMatch(/addEventListener\(\s*["']visibilitychange/);
});
