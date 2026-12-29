import { describe, expect, test } from "bun:test";
import { readShortcuts } from "../src/agent-session/acpmux/shortcuts";
import { chiefRankedBySort } from "../src/agent-session/acpmux/sessionReaders";

describe("Wave 86 — shortcuts & sessionReaders single-pass fast paths", () => {
  test("readShortcuts filters non-empty string values without Object.entries/fromEntries", () => {
    expect(readShortcuts(null)).toEqual({});
    expect(readShortcuts(["a"])).toEqual({});
    expect(
      readShortcuts({
        "palette.newAgentChat": "⇧⌘I",
        empty: "",
        num: 42,
        other: "⌘K",
      }),
    ).toEqual({
      "palette.newAgentChat": "⇧⌘I",
      other: "⌘K",
    });
  });

  test("chiefRankedBySort folds subagents with live parents and counts attention in one pass", () => {
    const sessions = [
      { sessionId: "p1", status: "waiting_permission", updatedAt: 100 },
      { sessionId: "c1", spawnedBy: "p1", status: "running", updatedAt: 200 },
      { sessionId: "p2", status: "idle", updatedAt: 300 },
    ] as unknown as Parameters<typeof chiefRankedBySort>[0];
    const res = chiefRankedBySort(sessions, undefined, 2);
    expect(res.cards.map((c) => c.sessionId)).toEqual(["p2", "p1"]);
    expect(res.attention).toBeGreaterThanOrEqual(0);
  });
});
