// New Tab keeps the ordinary header row so the top-right ellipsis uses its normal fade. The
// consolidated layouts intentionally grow their controls leftward from the trailing control, which
// is useful for chat panes but is the motion Leo called out on New Tab.
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";

const SRC = join(import.meta.dir, "../src/agent-session/acpmux");
const header = readFileSync(join(SRC, "header/ChatHeaderTools.tsx"), "utf8");
const pane = readFileSync(join(SRC, "pane/PaneBody.tsx"), "utf8");

test("New Tab opts out of the leftward consolidated top-right motion", () => {
  expect(header).toContain("newTab = false");
  expect(header).toContain("topRightLayout !== \"row\" &&");
  expect(header).toContain("!newTab &&");
  expect(pane).toContain("<ChatHeaderTools");
  expect(pane).toContain("newTab={showNewTab}");
});
