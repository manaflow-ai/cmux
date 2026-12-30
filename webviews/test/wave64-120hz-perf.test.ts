import { describe, expect, test } from "bun:test";
import { oneRecap } from "../src/agent-session/acpmux/conversation/oneRecap";
import { recapHeight, recapPoints } from "../src/agent-session/acpmux/conversation/recapPoints";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

function recapRow(id: string, key: string): AcpmuxRow {
  return {
    id,
    kind: "recap",
    text: "Summary",
    version: 1,
    at: 0,
    recap: { key, text: "Summary" },
  } as AcpmuxRow;
}

describe("Wave 64 — Cached recapPoints, zero-alloc oneRecap, and zero-alloc fold/bookmark paths", () => {
  test("recapPoints & recapHeight: bounded LRU avoids repeated segmentation and Array.map/filter/flatMap", () => {
    const origMap = Array.prototype.map;
    const origFilter = Array.prototype.filter;
    const origFlatMap = Array.prototype.flatMap;
    let calls = 0;
    Array.prototype.map = function (this: unknown[], cb: Parameters<typeof origMap>[0], thisArg?: unknown) {
      calls += 1;
      return origMap.call(this, cb, thisArg);
    } as typeof Array.prototype.map;
    Array.prototype.filter = function (this: unknown[], cb: Parameters<typeof origFilter>[0], thisArg?: unknown) {
      calls += 1;
      return origFilter.call(this, cb, thisArg);
    } as typeof Array.prototype.filter;
    Array.prototype.flatMap = function (this: unknown[], cb: Parameters<typeof origFlatMap>[0], thisArg?: unknown) {
      calls += 1;
      return origFlatMap.call(this, cb, thisArg);
    } as typeof Array.prototype.flatMap;
    try {
      const bullets = "- First point\n- Second point\n\n- Third point";
      const pts1 = recapPoints(bullets, "en");
      expect(pts1).toEqual(["First point", "Second point", "Third point"]);
      // Mutating returned array does not corrupt cache.
      pts1.push("mutated");
      expect(recapPoints(bullets, "en")).toEqual(["First point", "Second point", "Third point"]);

      const prose = "Ran tests cleanly. Shipped the patch.";
      expect(recapPoints(prose, "en")).toEqual(["Ran tests cleanly.", "Shipped the patch."]);
      const h1 = recapHeight(prose, 420, 20, "en");
      const h2 = recapHeight(prose, 420, 20, "en");
      expect(h1).toBe(h2);
      expect(h1).toBeGreaterThan(24);
      expect(calls).toBe(0);
    } finally {
      Array.prototype.map = origMap;
      Array.prototype.filter = origFilter;
      Array.prototype.flatMap = origFlatMap;
    }
  });

  test("oneRecap: drops older and dismissed recaps with 0 Array.map / Array.some calls", () => {
    const rows: AcpmuxRow[] = [
      { id: "u1", kind: "user", text: "hi", version: 1, at: 1 },
      recapRow("r1", "chat-a:1"),
      recapRow("r2", "chat-a:2"),
      recapRow("r3", "chat-a:3"),
    ];
    const single = [rows[0]!, rows[3]!];
    const origMap = Array.prototype.map;
    const origSome = Array.prototype.some;
    let calls = 0;
    let kept: AcpmuxRow[] = [];
    let keptSingle: AcpmuxRow[] = [];
    let droppedSingle: AcpmuxRow[] = [];
    Array.prototype.map = function (this: unknown[], cb: Parameters<typeof origMap>[0], thisArg?: unknown) {
      calls += 1;
      return origMap.call(this, cb, thisArg);
    } as typeof Array.prototype.map;
    Array.prototype.some = function (this: unknown[], cb: Parameters<typeof origSome>[0], thisArg?: unknown) {
      calls += 1;
      return origSome.call(this, cb, thisArg);
    } as typeof Array.prototype.some;
    try {
      kept = oneRecap(rows, () => ["other-chat:99", "chat-a:1"]);
      keptSingle = oneRecap(single, () => ["chat-a:sub:99", "other-chat:99", "chat-a:2"]);
      droppedSingle = oneRecap(single, () => ["other-chat:99", "chat-a:3"]);
    } finally {
      Array.prototype.map = origMap;
      Array.prototype.some = origSome;
    }
    expect(kept.length).toBe(2);
    expect(kept[1]!.id).toBe("r3");
    expect(keptSingle).toBe(single);
    expect(droppedSingle.length).toBe(1);
    expect(calls).toBe(0);
  });
});
