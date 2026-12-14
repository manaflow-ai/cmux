import { describe, expect, test } from "bun:test";
import {
  continuationStart,
  liveClock,
  liveTurnShapes,
  turnViewFrom,
} from "../src/agent-session/acpmux/conversation/turns";
import { isBareAgentText, isVisiblyEmptyText } from "../src/agent-session/acpmux/conversation/visibleMessage";
import { activity, assistant, tool, user } from "../src/gallery/fixtures/acpmux";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

describe("hot-path fast paths preserve exact semantics", () => {
  test("incremental liveClock and continuationStart match fresh scans across appends and middle mutations", () => {
    const start = 1_000_000;
    const rows: AcpmuxRow[] = [];
    for (let i = 0; i < 60; i += 1) {
      const at = start + (i + 1) * 1_000;
      if (i % 10 === 9) {
        rows.push(
          user(`msg ${i}`, 0, {
            id: `u-${i}`,
            at,
            incoming: { kind: "message", message: { name: `peer-${i}`, text: `msg ${i}`, raw: `msg ${i}` } },
            continues: true,
          }),
        );
      } else if (i % 5 === 4) {
        rows.push(assistant(`reply ${i}`, 0, { id: `a-${i}`, at }));
      } else if (i % 7 === 0) {
        rows.push(
          activity([{ kind: "thought", text: `thinking ${i}`, startedAt: at, endedAt: at + 400 }], 0, {
            id: `th-${i}`,
            at,
          }),
        );
      } else {
        rows.push(
          activity(
            [tool(`cmd ${i}`, "execute", "completed", { command: `echo ${i}`, startedAt: at, endedAt: at + 100 })],
            0,
            { id: `c-${i}`, at },
          ),
        );
      }
      // Prefix append path:
      const incClock = liveClock(rows, start, 50);
      const incCont = continuationStart(rows, start);
      // Force a cold scan via a different start, then re-read with `start` on a fresh copy:
      liveClock([], start + 1, 0);
      continuationStart([], start + 1);
      const freshClock = liveClock(rows.slice(), start, 50);
      const freshCont = continuationStart(rows.slice(), start);
      expect(incClock).toEqual(freshClock);
      expect(incCont).toEqual(freshCont);
    }

    // Mutate a row in the middle of a same-length array: prefix cache must detect the change and rescan.
    const mutated = rows.slice();
    const bumpAt = start + 500_000;
    mutated[10] = assistant("late reply", 0, { id: "a-mut", at: bumpAt });
    const mutClock = liveClock(mutated, start, 50);
    liveClock([], start + 1, 0);
    expect(mutClock).toEqual(liveClock(mutated.slice(), start, 50));

    mutated[20] = user("notice", 0, {
      id: "u-mut",
      at: bumpAt + 1_000,
      incoming: { kind: "message", message: { name: "peer", text: "notice", raw: "notice" } },
      continues: true,
    });
    const mutCont = continuationStart(mutated, start);
    continuationStart([], start + 1);
    expect(mutCont).toEqual(continuationStart(mutated.slice(), start));
  });

  test("lazy liveTurnShapes.last().shaped yields the drawn rows on demand", () => {
    liveTurnShapes.reset();
    const start = 1_000_000;
    const rows: AcpmuxRow[] = [
      user("run checks", 0, { id: "u0", at: start }),
      activity([tool("echo hi", "execute", "completed", { command: "echo hi" })], 0, { id: "a1", at: start + 1_000 }),
      assistant("Working on it.", 0, { id: "r1", at: start + 2_000 }),
    ];
    turnViewFrom(rows, new Set(), { working: true, turnStartedAtMs: start, now: start + 5_000 });
    const shape = liveTurnShapes.last();
    expect(shape).toBeDefined();
    const firstRead = shape!.shaped;
    expect(firstRead.length).toBeGreaterThan(0);
    // Repeated reads return the same memoized array.
    expect(shape!.shaped).toBe(firstRead);
    expect(liveTurnShapes.reshape(shape!, shape!.turn)).toEqual([...firstRead]);
  });

  test("visibleMessage ASCII fast path matches edge cases (empty, zero-width, dot, unicode)", () => {
    const emptyCases = [undefined, "", " ", "\t\n\r", "\u200B", "\u200C\u200D\uFEFF\u2060", "  \u200B  \n "];
    for (const text of emptyCases) {
      expect(isVisiblyEmptyText(text)).toBe(true);
      expect(isBareAgentText(text)).toBe(true);
    }
    const bareDotCases = [".", " . ", "\n.\t"];
    for (const text of bareDotCases) {
      expect(isVisiblyEmptyText(text)).toBe(false);
      expect(isBareAgentText(text)).toBe(true);
    }
    const visibleCases = ["a", "...", ".a", "a.", "  hello  ", "\u200B.", "\u200Ba", "こんにちは", "🚀"];
    for (const text of visibleCases) {
      expect(isVisiblyEmptyText(text)).toBe(false);
      expect(isBareAgentText(text)).toBe(false);
    }
  });
});
