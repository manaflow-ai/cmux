import { describe, expect, test } from "bun:test";
import type { ComposerAttachment } from "../src/agent-session/acpmux/attachments";
import { draftAttachmentsStore } from "../src/agent-session/acpmux/composer/draftAttachmentsStore";
import {
  customizeRunState,
  dispatchCustomizeRun,
  resetCustomizeRunsForTest,
} from "../src/agent-session/acpmux/conversation/customizeRun";
import {
  DISMISSED_LIMIT,
  dismissFailure,
  isFailureDismissed,
} from "../src/agent-session/acpmux/conversation/dismissedFailures";
import { barState } from "../src/agent-session/acpmux/customizeBar/customizeBarModel";

describe("Wave 61 — Single-pass models, O(1) LRU persistence, and O(C+F) attachment hydration", () => {
  test("customizeBarModel.barState: computes parts, files, byHand, and problems in a single pass with 0 .map/.filter calls", () => {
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
      const state = barState({
        current: { n: 7 },
        changes: [
          { part: "styles", by_hand: false },
          { part: "settings", by_hand: true },
          null,
          { part: "styles", by_hand: false },
          { part: "unknown-part" },
        ],
        draft: { asks: [{ text: "  make it crisp  " }] },
        problems: [{ path: "a.css", line: 12, message: "bad token" }, { path: "ignored-no-message" }],
      });
      expect(mapCalls).toBe(0);
      expect(filterCalls).toBe(0);
      expect(state).toEqual({
        kind: "preview",
        wish: "make it crisp",
        parts: ["settings", "styles"],
        files: 4,
        byHand: true,
        problems: [{ path: "a.css", line: 12, message: "bad token" }],
        canApply: false,
        generation: 7,
      });
    } finally {
      Array.prototype.map = origMap;
      Array.prototype.filter = origFilter;
    }
  });

  test("dismissedFailures: enforces DISMISSED_LIMIT in O(1) in-place without rebuilding the Set or calling Array.slice", () => {
    const origSlice = Array.prototype.slice;
    let slices = 0;
    Array.prototype.slice = function (this: unknown[], start?: number, end?: number) {
      slices += 1;
      return origSlice.call(this, start, end);
    } as typeof Array.prototype.slice;
    try {
      const prefix = `wave61-${Date.now()}`;
      for (let i = 0; i < DISMISSED_LIMIT + 15; i += 1) {
        dismissFailure(prefix, `row-${i}`);
      }
      expect(slices).toBe(0);
      expect(isFailureDismissed(prefix, "row-0")).toBe(false);
      expect(isFailureDismissed(prefix, "row-14")).toBe(false);
      expect(isFailureDismissed(prefix, "row-15")).toBe(true);
      expect(isFailureDismissed(prefix, `row-${DISMISSED_LIMIT + 14}`)).toBe(true);
    } finally {
      Array.prototype.slice = origSlice;
    }
  });

  test("customizeRun: persists settled runs in O(1) Map LRU past RUNS_CAP without Object.entries/slice churn", () => {
    resetCustomizeRunsForTest();
    const origEntries = Object.entries;
    const origParse = JSON.parse;
    let entryCalls = 0;
    let parseCalls = 0;
    try {
      JSON.parse = function (text: string, reviver?: Parameters<typeof origParse>[1]) {
        parseCalls += 1;
        return origParse.call(JSON, text, reviver);
      } as typeof JSON.parse;
      // Reading an unknown key with empty storage skips JSON.parse("{}").
      expect(customizeRunState("wave61-missing").phase).toBe("idle");
      expect(parseCalls).toBe(0);
      JSON.parse = origParse;

      Object.entries = function (obj: object) {
        entryCalls += 1;
        return origEntries.call(Object, obj);
      } as typeof Object.entries;
      for (let i = 0; i < 60; i += 1) {
        const key = `wave61-run-${i}`;
        dispatchCustomizeRun(key, { type: "start", run: { customize: "try", target: "pr:123" } });
        dispatchCustomizeRun(key, { type: "done", run: { customize: "try", target: "pr:123" }, ok: true });
      }
      expect(entryCalls).toBe(0);
      expect(customizeRunState("wave61-run-59").phase).toBe("tried");
    } finally {
      Object.entries = origEntries;
      JSON.parse = origParse;
      resetCustomizeRunsForTest();
    }
  });

  test("draftAttachmentsStore: O(C+F) receipt check & content hydration with 0 Array.find / Array.filter calls", async () => {
    const chipsWithData: ComposerAttachment[] = [];
    const chipsWithoutData: ComposerAttachment[] = [];
    for (let i = 0; i < 20; i += 1) {
      chipsWithData.push({
        id: `chip-${i}`,
        name: `file-${i}.txt`,
        kind: "text",
        text: `body-${i}`,
      } as ComposerAttachment);
      chipsWithoutData.push({
        id: `chip-${i}`,
        name: `file-${i}.txt`,
        kind: "text",
      } as ComposerAttachment);
    }
    const hostWritten: ComposerAttachment[][] = [];
    let failDaemon = false;
    const store = draftAttachmentsStore(
      () => ({
        read: async () => ({ attachments: chipsWithData }),
        write: async (_sid, items) => {
          if (failDaemon) throw new Error("offline");
          return { held: items.map((item) => item.id) };
        },
      }),
      {
        read: async () => [],
        write: async (_sid, items) => {
          hostWritten.push(items);
          return { held: items.map((item) => item.id) };
        },
      },
    );

    const origFilter = Array.prototype.filter;
    const origFind = Array.prototype.find;
    let filters = 0;
    let finds = 0;
    Array.prototype.filter = function (this: unknown[], cb: Parameters<typeof origFilter>[0], thisArg?: unknown) {
      filters += 1;
      return origFilter.call(this, cb, thisArg);
    } as typeof Array.prototype.filter;
    Array.prototype.find = function (this: unknown[], cb: Parameters<typeof origFind>[0], thisArg?: unknown) {
      finds += 1;
      return origFind.call(this, cb, thisArg);
    } as typeof Array.prototype.find;
    try {
      await store.write("wave61-chat", chipsWithData);
      failDaemon = true;
      await store.write("wave61-chat", chipsWithoutData);
      expect(filters).toBe(0);
      expect(finds).toBe(0);
      expect(hostWritten.length).toBe(1);
      expect(hostWritten[0]!.length).toBe(20);
      expect((hostWritten[0]![19] as { text?: string }).text).toBe("body-19");
    } finally {
      Array.prototype.filter = origFilter;
      Array.prototype.find = origFind;
    }
  });
});
