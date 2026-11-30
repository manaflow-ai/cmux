// Leo, 2026-11-29: "briefly when loading these icons are mismtched alignment". The page drew its header from the
// defaults (Session Info off: the summary's toggle) until the App's first `pane.tabState` reply, then moved every
// icon. The App's look is kept, so the next load's first frame draws the row the App will push.
import { afterAll, expect, test } from "bun:test";

const scope = globalThis as Record<string, unknown>;
const had = "localStorage" in scope;
const saved = scope.localStorage;
const items = new Map<string, string>();
scope.localStorage = {
  getItem: (key: string) => items.get(key) ?? null,
  setItem: (key: string, value: string) => void items.set(key, value),
  removeItem: (key: string) => void items.delete(key),
};
afterAll(() => {
  if (had) scope.localStorage = saved;
  else delete scope.localStorage;
});

test("the App's header look is kept for the next load, and only the App's own state is", async () => {
  const { setHeaderState, resetHeaderStateForTests } = await import("../src/agent-session/acpmux/header/headerState");
  resetHeaderStateForTests();
  // A version 0 state is the page's own guess: nothing kept.
  setHeaderState({ inspector: false, version: 0, pinned: true });
  expect(items.get("cmux.agentChat.headerLook")).toBeUndefined();
  setHeaderState({ inspector: true, headerIcons: "contextual", version: 3 });
  const look = JSON.parse(items.get("cmux.agentChat.headerLook") ?? "{}");
  expect(look.sessionInfo).toBe(true);
  expect(look.headerIcons).toBe("contextual");
  // Fields that are no part of the look (the pin, the lit splits) are not kept.
  expect(look.pinned).toBeUndefined();
  resetHeaderStateForTests();
});
