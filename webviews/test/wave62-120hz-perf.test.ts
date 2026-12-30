import { describe, expect, test } from "bun:test";
import { grouped, parseInventory } from "../src/agent-session/acpmux/context/contextInventory";
import { messageRevealTarget } from "../src/agent-session/acpmux/conversation/turns";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

function makeRow(id: string, kind: AcpmuxRow["kind"] = "assistant", text = "hi"): AcpmuxRow {
  return { id, kind, text, version: 1, at: 0 };
}

describe("Wave 62 — Single-pass inventory bucketing and O(R+M) messageRevealTarget", () => {
  test("contextInventory: parseInventory() and grouped() run in single pass with 0 .map/.filter calls", () => {
    const origMap = Array.prototype.map;
    const origFilter = Array.prototype.filter;
    let mapCalls = 0;
    let filterCalls = 0;
    Array.prototype.map = function (this: unknown[], cb: Parameters<typeof origMap>[0], thisArg?: unknown) {
      mapCalls += 1;
      return origMap.call(this, cb, thisArg);
    } as typeof Array.prototype.map;
    Array.prototype.filter = function (this: unknown[], cb: Parameters<typeof origFilter>[0], thisArg?: unknown) {
      filterCalls += 1;
      return origFilter.call(this, cb, thisArg);
    } as typeof Array.prototype.filter;
    try {
      const inv = parseInventory({
        totalTokens: 500,
        cmuxTokens: 120,
        parts: [
          {
            id: "s1",
            source: "skill",
            label: "Skill A",
            tokens: 50,
            included: true,
            editable: false,
            measurement: "measured",
          },
          {
            id: "c1",
            source: "cmux-guidance",
            label: "Guide",
            tokens: 120,
            included: true,
            editable: true,
            measurement: "estimated",
            text: "abc",
          },
          {
            id: "m1",
            source: "mcp",
            label: "MCP",
            tokens: 80,
            included: true,
            editable: false,
            measurement: "measured",
          },
          {
            id: "s2",
            source: "skill",
            label: "Skill B",
            tokens: 30,
            included: true,
            editable: false,
            measurement: "measured",
          },
          { invalid: true },
        ],
      });
      expect(inv).toBeDefined();
      const groups = grouped(inv!);
      expect(mapCalls).toBe(0);
      expect(filterCalls).toBe(0);
      expect(groups.map).toBeDefined();
      expect(groups.length).toBe(3);
      expect(groups[0]!.id).toBe("cmux");
      expect(groups[0]!.parts.length).toBe(1);
      expect(groups[1]!.id).toBe("mcp");
      expect(groups[1]!.parts.length).toBe(1);
      expect(groups[2]!.id).toBe("skill");
      expect(groups[2]!.parts.length).toBe(2);
      expect(groups[2]!.parts[0]!.id).toBe("s1");
      expect(groups[2]!.parts[1]!.id).toBe("s2");
    } finally {
      Array.prototype.map = origMap;
      Array.prototype.filter = origFilter;
    }
  });

  test("turns.messageRevealTarget: O(R+M) single scan finds drawn target in messageRows order with 0 .map/.filter calls", () => {
    const rows: AcpmuxRow[] = [];
    for (let i = 0; i < 400; i += 1) {
      rows.push(makeRow(`row-${i}`, i % 10 === 0 ? "user" : "assistant", `text-${i}`));
    }
    const drawn: AcpmuxRow[] = [rows[0]!, rows[250]!, rows[350]!];
    const messageRows = ["missing-1", "row-100", "row-350", "row-250"];

    const origMap = Array.prototype.map;
    const origFilter = Array.prototype.filter;
    let mapCalls = 0;
    let filterCalls = 0;
    Array.prototype.map = function (this: unknown[], cb: Parameters<typeof origMap>[0], thisArg?: unknown) {
      mapCalls += 1;
      return origMap.call(this, cb, thisArg);
    } as typeof Array.prototype.map;
    Array.prototype.filter = function (this: unknown[], cb: Parameters<typeof origFilter>[0], thisArg?: unknown) {
      filterCalls += 1;
      return origFilter.call(this, cb, thisArg);
    } as typeof Array.prototype.filter;
    try {
      // Respects messageRows priority order ("row-350" comes before "row-250").
      expect(messageRevealTarget(rows, drawn, messageRows)).toEqual({ rowId: "row-350" });
      // Single-row fast path.
      expect(messageRevealTarget(rows, drawn, ["row-250"])).toEqual({ rowId: "row-250" });
      // Missing rows return undefined.
      expect(messageRevealTarget(rows, drawn, ["missing-a", "missing-b"])).toBeUndefined();
      expect(mapCalls).toBe(0);
      expect(filterCalls).toBe(0);
    } finally {
      Array.prototype.map = origMap;
      Array.prototype.filter = origFilter;
    }
  });
});
