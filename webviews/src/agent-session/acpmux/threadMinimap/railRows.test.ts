import { expect, test } from "bun:test";
import { isPendingRailRow, pendingTurn } from "./railRows";

test("count-only history rows are identified without treating loaded prompts as placeholders", () => {
  expect(isPendingRailRow(pendingTurn("chat", 0))).toBe(true);
  expect(isPendingRailRow({ key: "chat#user-1", id: "user-1", prompt: "loaded" })).toBe(false);
});
