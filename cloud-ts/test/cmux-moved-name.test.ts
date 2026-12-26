import { expect, test } from "bun:test";
import { shownName } from "../apps/cmux-bridge/src/acpmux";

test("a moved chat goes by the name the person knows, never by one the daemon made up", () => {
  const lane = { title: "Retry failed uploads" };
  expect(shownName({ harness: "claude", name: "uploads", nameGiven: true, lane })).toBe("uploads");
  expect(shownName({ harness: "claude", name: "claude-3", nameGiven: true, lane })).toBe("claude-3");
  // From before the daemon kept who gave a name. On a DEV build such a chat was called "Chat" after its move.
  expect(shownName({ harness: "claude", name: "uploads" })).toBe("uploads");
  expect(shownName({ harness: "claude", name: "claude-3", lane })).toBe("Retry failed uploads");
  expect(shownName({ harness: "claude", name: "claude", lane })).toBe("Retry failed uploads");
  expect(shownName({ harness: "claude", name: "claude-3" })).toBeUndefined();
  expect(shownName({ harness: "claude", name: " ", lane: { title: "" } })).toBeUndefined();
});
