import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { captureTurnEnd } from "../src/agent-session/acpmux/conversation/turnEndFold";
import { foldSegments, waitingAsks } from "../src/agent-session/acpmux/conversation/turns";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

function makeRow(partial: Partial<AcpmuxRow> & { id: string; kind: AcpmuxRow["kind"] }): AcpmuxRow {
  return { version: 1, at: 1, ...partial } as AcpmuxRow;
}

describe("foldSegments, waitingAsks, and captureTurnEnd linear-time equivalence", () => {
  test("foldSegments preserves exact segment boundaries across steers, compactions, background replies, and incoming messages", () => {
    const opener = makeRow({ id: "u-0", kind: "user", text: "start", at: 1 });
    const rows: AcpmuxRow[] = [
      makeRow({ id: "t-1", kind: "activity", items: [], at: 2 }),
      makeRow({ id: "typing-1", kind: "typing", at: 3 }),
      // Background reply must not flip hasReply for the main stretch.
      makeRow({ id: "bg-1", kind: "assistant", text: "bg note", inBackground: "bg-turn-1", at: 4 }),
      // Visibly empty reply must not flip hasReply.
      makeRow({ id: "empty-1", kind: "assistant", text: "   ", at: 5 }),
      makeRow({ id: "s-1", kind: "user", text: "first steer", continues: true, at: 6 }),
      // Compaction right after a steer stays with the preceding stretch.
      makeRow({ id: "c-1", kind: "compaction", text: "compacted", at: 7 }),
      makeRow({ id: "t-2", kind: "activity", items: [], at: 8 }),
      makeRow({ id: "r-1", kind: "assistant", text: "interim reply", at: 9 }),
      makeRow({ id: "s-2", kind: "user", text: "second steer", continues: true, at: 10 }),
      makeRow({ id: "t-3", kind: "activity", items: [], at: 11 }),
      makeRow({ id: "r-2", kind: "assistant", text: "final answer", at: 12 }),
    ];

    const segs = foldSegments(opener, rows, true);
    expect(segs.map((s) => s.anchor.id)).toEqual(["u-0", "s-1", "s-2"]);
    // Compaction c-1 stayed attached to stretch 0 (under opener u-0), before s-1 opened stretch 1.
    expect(segs[0]!.rows.map((r) => r.id)).toEqual(["t-1", "bg-1", "empty-1", "s-1", "c-1"]);
    expect(segs[1]!.rows.map((r) => r.id)).toEqual(["t-2", "r-1", "s-2"]);
    expect(segs[2]!.rows.map((r) => r.id)).toEqual(["t-3"]);
    expect(segs[2]!.takeaway?.id).toBe("r-2");
    expect(segs[2]!.after).toEqual([]);
  });

  test("foldSegments handles 2,000-row turns in order with exact takeaway placement", () => {
    const opener = makeRow({ id: "u-0", kind: "user", text: "go", at: 1 });
    const rows: AcpmuxRow[] = [];
    for (let i = 0; i < 2_000; i += 1) {
      if (i === 1_000) {
        rows.push(makeRow({ id: "s-1000", kind: "user", text: "steer", continues: true, at: i + 2 }));
      } else if (i === 1_999) {
        rows.push(makeRow({ id: "a-final", kind: "assistant", text: "done", at: i + 2 }));
      } else {
        rows.push(makeRow({ id: `t-${i}`, kind: "activity", items: [], at: i + 2 }));
      }
    }
    const segs = foldSegments(opener, rows, true);
    expect(segs.length).toBe(2);
    expect(segs[0]!.anchor.id).toBe("u-0");
    expect(segs[0]!.rows.length).toBe(1_001);
    expect(segs[1]!.anchor.id).toBe("s-1000");
    expect(segs[1]!.rows.length).toBe(998);
    expect(segs[1]!.takeaway?.id).toBe("a-final");
  });

  test("waitingAsks detects trailing user row without slicing", () => {
    const askRow = makeRow({
      id: "ask-1",
      kind: "assistant",
      text: "Choose",
      nextStep: { ask: { question: "Pick one?", options: [] } } as unknown as AcpmuxRow["nextStep"],
    });
    const workRow = makeRow({ id: "w-1", kind: "activity", items: [] });
    const userRow = makeRow({ id: "u-1", kind: "user", text: "next" });

    expect(waitingAsks({ rows: [askRow, workRow], nextSteps: [{ at: 0, row: askRow, spoke: false }] })).toEqual([]);
    expect(
      waitingAsks({ rows: [askRow, workRow, userRow], nextSteps: [{ at: 0, row: askRow, spoke: false }] }),
    ).toEqual([askRow]);
  });

  test("captureTurnEnd marks kept rows that cross a person message with prefix counts", () => {
    const dom = new JSDOM(
      '<!doctype html><div class="acpmux-scroll"><main class="acpmux-thread" style="--cmux-turn-end-fold-ms: 180"></main></div>',
      { pretendToBeVisual: true },
    );
    const { document, window } = dom.window;
    window.HTMLElement.prototype.animate = (() => ({
      finish() {},
      cancel() {},
      playState: "running",
    })) as unknown as typeof HTMLElement.prototype.animate;
    const prevWindow = globalThis.window;
    const prevDocument = globalThis.document;
    const prevGetComputedStyle = globalThis.getComputedStyle;
    const prevHTMLElement = globalThis.HTMLElement;
    (globalThis as unknown as { window: typeof window }).window = window;
    (globalThis as unknown as { document: typeof document }).document = document;
    (globalThis as unknown as { getComputedStyle: typeof window.getComputedStyle }).getComputedStyle =
      window.getComputedStyle.bind(window);
    (globalThis as unknown as { HTMLElement: typeof window.HTMLElement }).HTMLElement = window.HTMLElement;
    try {
      const scroller = document.querySelector(".acpmux-scroll") as HTMLElement;
      const thread = document.querySelector(".acpmux-thread") as HTMLElement;
      const box = (top: number, height: number) =>
        ({
          top,
          bottom: top + height,
          left: 0,
          right: 400,
          width: 400,
          height,
          x: 0,
          y: top,
          toJSON: () => ({}),
        }) as DOMRect;
      scroller.getBoundingClientRect = () => box(0, 800);
      thread.getBoundingClientRect = () => box(0, 800);

      Object.defineProperty(scroller, "clientHeight", { configurable: true, value: 800 });
      const addRow = (id: string, cls: string, top: number, index: number) => {
        const el = document.createElement("div");
        el.dataset.rowId = id;
        el.setAttribute("aria-posinset", String(index + 1));
        el.className = cls;
        Object.defineProperty(el, "offsetTop", { configurable: true, value: top });
        Object.defineProperty(el, "offsetHeight", { configurable: true, value: 24 });
        el.getBoundingClientRect = () => box(top, 24);
        thread.appendChild(el);
        return el;
      };

      addRow("u-1", "acpmux-row acpmux-user", 0, 0);
      addRow("w-1", "acpmux-row acpmux-worked-running", 30, 1);
      addRow("a-cross", "acpmux-row acpmux-assistant", 60, 2);
      addRow("u-steer", "acpmux-row acpmux-user", 90, 3);
      addRow("a-stay", "acpmux-row acpmux-assistant", 120, 4);

      // After swap: `w-1` folds away and `a-cross` lands below `u-steer` (crossing `u-steer`),
      // while `a-stay` stays below `u-steer`.
      const after: AcpmuxRow[] = [
        makeRow({ id: "u-1", kind: "user", text: "hi" }),
        makeRow({ id: "u-steer", kind: "user", text: "steer" }),
        makeRow({ id: "a-cross", kind: "assistant", text: "crossed" }),
        makeRow({ id: "a-stay", kind: "assistant", text: "stayed" }),
      ];

      const capture = captureTurnEnd(thread, scroller, after, undefined, true);
      expect(capture).toBeDefined();
      const crossedRow = capture!.rows.find((r) => r.id === "a-cross");
      const stayedRow = capture!.rows.find((r) => r.id === "a-stay");
      expect(crossedRow?.crosses).toBe(true);
      expect(stayedRow?.crosses).toBeUndefined();
    } finally {
      (globalThis as unknown as { window: typeof prevWindow }).window = prevWindow;
      (globalThis as unknown as { document: typeof prevDocument }).document = prevDocument;
      (globalThis as unknown as { getComputedStyle: typeof prevGetComputedStyle }).getComputedStyle =
        prevGetComputedStyle;
      (globalThis as unknown as { HTMLElement: typeof prevHTMLElement }).HTMLElement = prevHTMLElement;
      dom.window.close();
    }
  });
});
