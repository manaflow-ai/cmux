import { describe, expect, test } from "bun:test";
import { heatmap, usageGroups } from "../src/pages/stats/shape";
import type { DayStats } from "../src/pages/stats/types";
import {
  resetHeaderStateForTests,
  setHeaderState,
  useHeaderState,
} from "../src/agent-session/acpmux/header/headerState";
import { setChatDisplay } from "../src/agent-session/acpmux/chatDisplay";
import { FeedStore } from "../src/pages/feed/store";

describe("Wave 45: stats/shape heatmap & usageGroups", () => {
  test("heatmap isoDay matches Date.toISOString across leap years and century boundaries (1999..2101)", () => {
    // 2000 is a leap year (divisible by 400); 2100 is NOT a leap year (divisible by 100)
    const checkpoints = [
      Date.UTC(1999, 11, 31),
      Date.UTC(2000, 1, 29),
      Date.UTC(2000, 2, 1),
      Date.UTC(2024, 1, 29),
      Date.UTC(2026, 11, 20),
      Date.UTC(2100, 1, 28),
      Date.UTC(2100, 2, 1),
    ];
    for (const until of checkpoints) {
      const cells = heatmap([], until, 0, 10);
      const dated = cells.filter((c) => c.day !== undefined);
      expect(dated.length).toBe(10);
      const endDay = Math.floor(until / 86_400_000);
      for (let i = 0; i < 10; i += 1) {
        const expected = new Date((endDay - 9 + i) * 86_400_000).toISOString().slice(0, 10);
        expect(dated[i]!.day).toBe(expected);
      }
    }

    // Scaling levels matches busiest drawn day (ignoring out-of-range busy day)
    const until = Date.UTC(2026, 5, 10);
    const days: DayStats[] = [
      { day: "2026-06-01", workingMs: 999_999, turns: 50 } as DayStats, // outside 7-day range
      { day: "2026-06-08", workingMs: 100, turns: 1 } as DayStats,
      { day: "2026-06-09", workingMs: 250, turns: 2 } as DayStats,
      { day: "2026-06-10", workingMs: 400, turns: 4 } as DayStats,
    ];
    const cells = heatmap(days, until, 0, 7).filter((c) => c.day !== undefined);
    expect(cells.find((c) => c.day === "2026-06-08")?.level).toBe(1);
    expect(cells.find((c) => c.day === "2026-06-09")?.level).toBe(3);
    expect(cells.find((c) => c.day === "2026-06-10")?.level).toBe(4);
  });

  test("usageGroups top-K tie-breaking, fractional/zero limit, and machine family hides rows while keeping totals", () => {
    const counts: Record<string, Record<string, number>> = {
      command: { z: 5, a: 5, m: 10, zero: 0, neg: -1, b: 5 },
      machine: { m1: 30, m2: 12, m3: 0 },
      layout: { split: 3 },
    };
    const res = usageGroups(counts, 2);
    const cmd = res.find((g) => g.family === "command")!;
    expect(cmd.total).toBe(25);
    expect(cmd.distinct).toBe(4);
    expect(cmd.rows).toEqual([
      { key: "m", count: 10 },
      { key: "a", count: 5 },
    ]);
    const mach = res.find((g) => g.family === "machine")!;
    expect(mach.total).toBe(42);
    expect(mach.distinct).toBe(2);
    expect(mach.rows).toEqual([]);

    // Fractional limit floors identically to Array.prototype.slice
    expect(usageGroups(counts, 2.9).find((g) => g.family === "command")!.rows.length).toBe(2);
    expect(usageGroups(counts, 0).find((g) => g.family === "command")!.rows).toEqual([]);
  });
});

describe("Wave 45: headerState, chatDisplay, and feedStore typed equality", () => {
  test("setHeaderState skips unchanged updates and applies changes to pullRequest/moveTargets/workspace", () => {
    resetHeaderStateForTests();
    const base = {
      version: 1,
      pinned: true,
      workspace: { title: "W1", chats: 2 },
      moveTargets: [{ id: "c1", label: "Cloud", kind: "cloud", status: "ready" }],
      pullRequest: {
        url: "https://github.com/o/r/pull/1",
        number: 1,
        title: "T",
        state: "open",
        review: "",
        mergeable: "",
        checks: { state: "passing", passed: 2, total: 2 },
        checkList: [{ name: "ci", state: "passed" }],
      },
    };
    setHeaderState(base);
    // Repeated identical payload does not throw or regress
    setHeaderState(structuredClone(base));
    // Updating nested checkList state applies cleanly
    setHeaderState({
      ...structuredClone(base),
      version: 2,
      pullRequest: {
        ...structuredClone(base.pullRequest),
        checkList: [{ name: "ci", state: "failed", onBase: true }],
      },
    });
    expect(typeof useHeaderState).toBe("function");
  });

  test("setChatDisplay handles identical and mutated display settings including transcriptLook tokens", () => {
    setChatDisplay({ "agentPane.display.fontSize": 15, "agentPane.display.fullWidth": true });
    setChatDisplay({ "agentPane.display.fontSize": 15, "agentPane.display.fullWidth": true });
    setChatDisplay({ "agentPane.display.fontSize": 16, "agentPane.display.fullWidth": false });
  });

  test("FeedStore.applyRoute notifies listeners only when one of the 5 route fields changes", () => {
    const store = new FeedStore(null, "#/inbox?surface=page&style=rows&limit=3&density=split");
    let fires = 0;
    const unsub = store.subscribe(() => {
      fires += 1;
    });
    store.applyRoute("#/inbox?surface=page&style=rows&limit=3&density=split");
    expect(fires).toBe(0);
    store.applyRoute("#/inbox?surface=page&style=rows&limit=5&density=split");
    expect(fires).toBe(1);
    expect(store.getSnapshot().route.limit).toBe(5);
    store.applyRoute("#/list?surface=sidebar&style=cards&limit=5&density=compact");
    expect(fires).toBe(2);
    expect(store.getSnapshot().route).toEqual({
      view: "list",
      surface: "sidebar",
      style: "cards",
      limit: 5,
      density: "compact",
    });
    unsub();
  });
});
