import { describe, expect, test } from "bun:test";
import { PERF_BUDGET_STILL, startPerfBudgets, type PerfBudgetViolation } from "../src/devkit/perfBudgets";
import { search, type Searchable } from "../src/icon-picker/search";
import { AppearanceHistory, HISTORY_LIMIT, type HistoryEntry } from "../src/pages/settings/appearanceHistory";

function makeEntry(id: number): HistoryEntry {
  return {
    label: `change-${id}`,
    changes: [
      {
        before: { kind: "setting", key: `a.${id}`, value: id - 1, customized: false },
        after: { kind: "setting", key: `a.${id}`, value: id, customized: true },
      },
      {
        before: { kind: "setting", key: `b.${id}`, value: "old", customized: false },
        after: { kind: "setting", key: `b.${id}`, value: "new", customized: true },
      },
    ],
  };
}

describe("Wave 71 — O(1) circular rings & zero-shift queues across icon-picker/search, sidebarSearch, AppearanceHistory, perfBudgets, fullFiles & useDiffComments", () => {
  test("icon-picker/search: circular history ring wraps past MAX_HISTORY with 0 Array.prototype.shift and exact narrowing", () => {
    const items: Searchable[] = [];
    for (let i = 0; i < 64; i += 1) {
      const name = i % 2 === 0 ? `arrow-${i}` : `terminal-${i}`;
      items.push({
        index: i,
        nameText: name,
        searchText: `${name} kw${i} ${i % 2 === 0 ? "direction" : "shell"}`,
      });
    }

    const origShift = Array.prototype.shift;
    let shifts = 0;
    Array.prototype.shift = function (...args: unknown[]) {
      shifts += 1;
      return origShift.apply(this, args as []);
    };
    try {
      // Run > 12 queries to wrap MAX_HISTORY (4) multiple times and exercise narrowing
      const queries = [
        "a",
        "ar",
        "arr",
        "arrow",
        "arrow-1",
        "t",
        "te",
        "ter",
        "term",
        "terminal",
        "terminal-1",
        "shell",
        "direction",
      ];
      for (const q of queries) {
        const res = search(items, q, undefined, 50);
        expect(res.length).toBeGreaterThan(0);
      }
      // Narrowed result for "arrow-10" matches exact item
      const narrowed = search(items, "arrow-10", undefined, 10);
      expect(narrowed.map((it) => it.nameText)).toEqual(["arrow-10"]);
      expect(shifts).toBe(0);
    } finally {
      Array.prototype.shift = origShift;
    }
  });

  test("AppearanceHistory: O(1) bounded undo deque wraps past HISTORY_LIMIT with 0 Array.prototype.shift and exact reverse before-order", () => {
    const history = new AppearanceHistory();
    const origShift = Array.prototype.shift;
    let shifts = 0;
    Array.prototype.shift = function (...args: unknown[]) {
      shifts += 1;
      return origShift.apply(this, args as []);
    };
    try {
      // Push 220 entries (> 2 * HISTORY_LIMIT) to trigger multiple head evictions & in-place compaction
      for (let i = 1; i <= 220; i += 1) {
        expect(history.record(makeEntry(i))).toBe(true);
      }
      expect(history.canUndo).toBe(true);
      expect(history.canRedo).toBe(false);
      expect(history.nextUndo?.label).toBe("change-220");

      // Undo all retained entries: must be exactly HISTORY_LIMIT (100), from 220 down to 121
      const undone: string[] = [];
      while (history.canUndo) {
        const step = history.takeUndo();
        expect(step).not.toBeNull();
        undone.push(step!.entry.label);
        // `apply` must yield `before` states in reverse order (b then a)
        expect(step!.apply.length).toBe(2);
        expect((step!.apply[0] as { key: string }).key.startsWith("b.")).toBe(true);
        expect((step!.apply[1] as { key: string }).key.startsWith("a.")).toBe(true);
      }
      expect(undone.length).toBe(HISTORY_LIMIT);
      expect(undone[0]).toBe("change-220");
      expect(undone[HISTORY_LIMIT - 1]).toBe("change-121");

      // Redo and restore round-trip
      const redone = history.takeRedo();
      expect(redone?.entry.label).toBe("change-121");
      expect((redone!.apply[0] as { key: string }).key).toBe("a.121");
      history.restore("redo", redone!.entry);
      expect(history.nextRedo?.label).toBe("change-121");
      expect(history.canUndo).toBe(false);

      // Full 100-entry undo stack + external pushUndone + takeRedo + failed restore("redo") must preserve all 100 entries.
      const full = new AppearanceHistory();
      for (let i = 1; i <= HISTORY_LIMIT; i += 1) {
        full.record(makeEntry(i));
      }
      const external = makeEntry(999);
      full.pushUndone(external);
      const redoAttempt = full.takeRedo();
      expect(redoAttempt?.entry).toBe(external);
      // Host apply failed -> restore("redo", external) moves it back to Redo without losing change-1.
      full.restore("redo", external);
      expect(full.nextRedo).toBe(external);
      const preserved: string[] = [];
      while (full.canUndo) {
        preserved.push(full.takeUndo()!.entry.label);
      }
      expect(preserved.length).toBe(HISTORY_LIMIT);
      expect(preserved[0]).toBe(`change-${HISTORY_LIMIT}`);
      expect(preserved[HISTORY_LIMIT - 1]).toBe("change-1");

      expect(shifts).toBe(0);
    } finally {
      Array.prototype.shift = origShift;
    }
  });

  test("devkit/perfBudgets: still-surface sliding second ring evicts past 10s window with 0 Array.prototype.shift", () => {
    let clockMs = 10_000;
    const observers: Array<{ cb: MutationCallback }> = [];
    const surface = {
      nodeType: 1,
      tagName: "DIV",
      id: "still-panel",
      classList: [],
      hasAttribute: (name: string) => name === PERF_BUDGET_STILL,
      getAttribute: () => null,
      closest: (selector: string) => (selector === `[${PERF_BUDGET_STILL}]` ? surface : null),
      ownerDocument: null as unknown,
    } as unknown as Element;

    const fakeDoc = {
      readyState: "complete",
      documentElement: {
        hasAttribute: () => false,
        getAttribute: () => null,
        querySelectorAll: () => [surface],
      },
      visibilityState: "visible",
      querySelectorAll: () => [surface],
      addEventListener: () => undefined,
      removeEventListener: () => undefined,
    };
    (surface as unknown as { ownerDocument: unknown }).ownerDocument = fakeDoc;

    class FakeMutationObserver {
      cb: MutationCallback;
      constructor(cb: MutationCallback) {
        this.cb = cb;
        observers.push(this);
      }
      observe() {}
      disconnect() {}
      takeRecords() {
        return [];
      }
    }

    const fakeWin = {
      document: fakeDoc,
      performance: { now: () => clockMs },
      MutationObserver: FakeMutationObserver,
      setTimeout: () => 1,
      clearTimeout: () => undefined,
      addEventListener: () => undefined,
      removeEventListener: () => undefined,
    } as unknown as Window;

    const violations: PerfBudgetViolation[] = [];
    const origShift = Array.prototype.shift;
    let shifts = 0;
    Array.prototype.shift = function (...args: unknown[]) {
      shifts += 1;
      return origShift.apply(this, args as []);
    };
    const handle = startPerfBudgets(fakeWin, {
      mode: "collect",
      classes: ["still-surface"],
      settleMs: 0,
      onViolation: (v) => violations.push(v),
    });
    try {
      const stillCb = observers[0]!.cb;
      // Redraw every 3 seconds across 30s -> never more than 4 of 10s, so 0 violations & 0 shifts
      for (let step = 0; step < 10; step += 1) {
        clockMs += 3_000;
        stillCb([{ type: "attributes", target: surface } as unknown as MutationRecord], {} as MutationObserver);
      }
      expect(violations.length).toBe(0);

      // Now redraw every 1 second for 8 consecutive seconds (> stillSeconds=6) -> triggers violation
      clockMs += 15_000;
      for (let step = 0; step < 8; step += 1) {
        clockMs += 1_000;
        stillCb([{ type: "attributes", target: surface } as unknown as MutationRecord], {} as MutationObserver);
      }
      expect(violations.length).toBe(1);
      expect(violations[0]!.kind).toBe("still-surface");
      expect(shifts).toBe(0);
    } finally {
      handle.stop();
      Array.prototype.shift = origShift;
    }
  });
});
