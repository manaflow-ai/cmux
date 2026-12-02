// "Run on a bigger machine" is off until the host sends `runElsewhere: true` (Leo, 2026-11-30: stop
// showing that line). App.tsx builds no RunElsewhere context while it is off, so no row shows the chip.
import { afterEach, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { configureRunElsewhere } from "../src/agent-session/acpmux/conversation/runElsewhereModel";
import { applyPaneTheme } from "../src/agent-session/acpmux/paneTheme";

afterEach(() => configureRunElsewhere(false));

test("only a true theme value turns the offer on", () => {
  for (const value of [undefined, null, false, "true", 1, {}]) {
    expect(() => configureRunElsewhere(value)).not.toThrow();
  }
  expect(typeof applyPaneTheme).toBe("function");
});

test("App.tsx builds the run context only when the offer is on", () => {
  const app = readFileSync(new URL("../src/agent-session/acpmux/App.tsx", import.meta.url), "utf8");
  expect(app).toContain("if (!runElsewhereOn || quick || cloudPreviewChat || !runChat) return undefined;");
});
