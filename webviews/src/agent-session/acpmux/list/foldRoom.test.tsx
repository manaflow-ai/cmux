// l10n-allow-file: test fixture prompts, answers and tool titles, not shipped UI.
// Where a close near the transcript's end leaves the reader, in both lists (Leo, ask-a736047107:
// "WHEN I COLLAPSE IT JUMPS ME UP"; Leo, 2026-11-07: the closed ones "didn't have the wherewithal to
// ... remove the space at the bottom"). The line the reader clicked stays where it was while the rows
// still reach the view's end. When what closes is more than the rows had under the view, the line
// comes down by the rest only: the last row rests at the view's end and no blank room stays under it.
// At the very end the rows come down by all of what closed.
//
// The shipped list gets there with room it keeps for the length of the fold (conversation/foldAnchor.ts
// `foldRoomFor`, VirtualTranscript `startBottomStack`); the anchored list places the held row and
// clamps to the rows' end (listEngine.ts `targetTop`). This file proves where both rest, with the
// folds' motion off. What the rows draw while a fold plays needs a browser
// (test/transcript-fold-room-end.browser.test.ts, test/agent-pane-fold-keeps-place.test.ts).
//
// jsdom has no layout, so this page gives the lists the least of one: a view 600 px high, rows 50 px
// high, a scroll height read from the spacer, and an offset the page clamps to it as a browser does.
import { afterAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "../../../../test/support/domTeardown";
import { mountedSettled } from "../../../../test/support/mountedSettled";
import type { AcpmuxRow } from "../model";

const VIEW = 600;
const ROW = 50;
const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  location: dom.window.location,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  customElements: dom.window.customElements,
  Node: dom.window.Node,
  Range: dom.window.Range,
  MutationObserver: dom.window.MutationObserver,
  IntersectionObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation|KeyboardEvent|CustomEvent)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
// The folds play no motion here: the rows are read where the lists place them.
dom.window.document.documentElement.dataset.agentMotion = "off";
const proto = dom.window.HTMLElement.prototype;
const isScroller = (node: HTMLElement) => node.classList.contains("acpmux-scroll");
const offsets = new WeakMap<HTMLElement, number>();
const px = (value: string | undefined) => Number.parseFloat(value ?? "") || 0;
/// The spacer's height as the list set it, fractions and all: a row's estimate is fractional.
const spacerOf = (node: HTMLElement) => px(node.querySelector<HTMLElement>(".acpmux-spacer")?.style.height);
/// The scroll height a browser reports: whole px. The offset is whole px too (below), so what a
/// close moves by the rows' fractional estimates is read to the nearest px, as the view draws it.
const contentOf = (node: HTMLElement) => Math.round(spacerOf(node));
Object.defineProperty(proto, "clientHeight", {
  configurable: true,
  get(this: HTMLElement) {
    return isScroller(this) ? VIEW : 10_000;
  },
});
Object.defineProperty(proto, "clientWidth", { configurable: true, get: () => 760 });
Object.defineProperty(proto, "scrollHeight", {
  configurable: true,
  get(this: HTMLElement) {
    return isScroller(this) ? Math.max(VIEW, contentOf(this)) : 0;
  },
});
// A browser never shows an offset past the content's end: it is clamped when read, as after the
// content got shorter, and when written.
const clamped = (node: HTMLElement, value: number) => Math.max(0, Math.min(value, node.scrollHeight - VIEW));
Object.defineProperty(proto, "scrollTop", {
  configurable: true,
  get(this: HTMLElement) {
    return isScroller(this) ? clamped(this, offsets.get(this) ?? 0) : 0;
  },
  set(this: HTMLElement, value: number) {
    offsets.set(this, clamped(this, Math.round(value)));
  },
});
/// A row is drawn where its frame places it: its `top` and margin in the thread, under the view's offset.
proto.getBoundingClientRect = function (this: HTMLElement) {
  const row = this.closest<HTMLElement>(".acpmux-row");
  const view = this.closest<HTMLElement>(".acpmux-scroll");
  const thread = row?.closest<HTMLElement>(".acpmux-thread");
  const top = row && view ? px(row.style.top) + px(row.style.marginTop) + px(thread?.style.top) - view.scrollTop : 0;
  const height = row === this ? ROW : isScroller(this) ? VIEW : 0;
  return { top, bottom: top + height, height, left: 0, right: 760, width: 760, x: 0, y: top, toJSON() {} } as DOMRect;
};
proto.getClientRects = function (this: HTMLElement) {
  return [this.getBoundingClientRect()] as unknown as DOMRectList;
};

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../App");
const { turnView, WORKED } = await import("../conversation/turns");
const { releaseReaderScroll } = await import("../summary/heldWhileScrolling");

afterAll(async () => {
  dom.window.location.hash = "";
  await teardownDom(saved, { window: dom.window, scope });
});

let at = 0;
const row = (id: string, kind: string, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at: (at += 1_000),
  ...extra,
});
const call = (id: string) => ({
  kind: "tool",
  text: "",
  tool: { id, title: `Read src/${id}.ts`, kind: "read", status: "completed", output: `contents of ${id}` },
});
/// A turn that worked before it answered, in three steps of a few calls and a note each: its "Worked
/// for" line opens to six rows.
const turn = (index: number) => [
  row(`t${index}-user`, "user", { text: `Question ${index}` }),
  ...Array.from({ length: 3 }, (_, step) => [
    row(`t${index}-run-${step}`, "activity", {
      items: Array.from({ length: 3 }, (_, at) => call(`t${index}-${step}-${at}`)),
    }),
    row(`t${index}-note-${step}`, "assistant", { text: `Step ${step} of turn ${index} is done.` }),
  ]).flat(),
  row(`t${index}-answer`, "assistant", { text: `Answer ${index}.` }),
  row(`t${index}-end`, "turnSummary", { status: "completed", toolCount: 9 }),
];
const TURNS = 12;
const LAST = TURNS - 1;
const source = Array.from({ length: TURNS }, (_, index) => turn(index)).flat();
const workedId = (index: number) => `${WORKED}-t${index}-user`;

for (const list of ["shipped", "anchored"] as const) {
  /// The transcript as the pane draws it, with the last turn's "Worked for" open.
  async function mount(name: string) {
    // Named both ways, so the case draws the list it says whichever one is the default.
    dom.window.location.hash = list === "anchored" ? "#anchoredList=1" : "#anchoredList=0";
    const host = dom.window.document.createElement("div");
    dom.window.document.body.append(host);
    const root = createRoot(host);
    let expanded = new Set([workedId(LAST)]);
    const render = () =>
      root.render(
        <VirtualTranscript
          rows={turnView(source, expanded)}
          sessionId={`${list}-${name}`}
          expanded={expanded}
          onToggleActivity={(id) => {
            const next = new Set(expanded);
            if (next.has(id)) next.delete(id);
            else next.add(id);
            expanded = next;
            render();
          }}
        />,
      );
    await act(async () => render());
    await mountedSettled(dom.window);
    const scroller = () => host.querySelector<HTMLElement>(".acpmux-scroll")!;
    const node = (id: string) => host.querySelector<HTMLElement>(`[data-row-id="${id}"]`)!;
    const top = (id: string) => node(id).getBoundingClientRect().top;
    return {
      scroller,
      top,
      line: () => node(workedId(LAST)).querySelector<HTMLElement>("button.cv-worked")!,
      /// The scroll content's height, and the view's end in it.
      content: () => contentOf(scroller()),
      /// The room between the last row's foot and the content's end. Rows over the view that mount
      /// are measured at their own height, so the content's height alone says nothing of this room.
      roomUnder: () => {
        const view = scroller();
        let foot = 0;
        for (const each of view.querySelectorAll<HTMLElement>(".acpmux-row"))
          foot = Math.max(foot, each.getBoundingClientRect().bottom);
        return spacerOf(view) - (view.scrollTop + foot);
      },
      end: () => scroller().scrollHeight - VIEW,
      /// The reader wheels the view by `delta` px and lets go.
      wheelBy: async (delta: number) => {
        const view = scroller();
        await act(async () => {
          view.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: delta, bubbles: true }));
          // The page moves its offset under the reader's wheel: no write to the scroller.
          offsets.set(view, clamped(view, view.scrollTop + delta));
          view.dispatchEvent(new dom.window.Event("scroll"));
        });
        releaseReaderScroll();
        await mountedSettled(dom.window);
      },
      unmount: async () => {
        await act(async () => root.unmount());
        releaseReaderScroll();
        host.remove();
      },
    };
  }

  describe(`the ${list} list`, () => {
    /// How far the answer sits under the "Worked for" line: it shrinks by what a close takes away.
    const under = (view: Awaited<ReturnType<typeof mount>>) => view.top(`t${LAST}-answer`) - view.top(workedId(LAST));

    test("a close with rows left under the view keeps the clicked line on its pixel", async () => {
      const view = await mount("close-above-end");
      try {
        expect(view.scroller().scrollTop).toBe(view.end());
        // Further from the end than what closes: the rows still reach the view's end after it.
        await view.wheelBy(-500);
        expect(view.scroller().scrollTop).toBe(view.end() - 500);
        const line = view.top(workedId(LAST));
        const prompt = view.top(`t${LAST}-user`);
        expect(line).toBeGreaterThan(0);
        expect(line).toBeLessThan(VIEW);
        const room = view.roomUnder();
        const before = under(view);

        await act(async () => view.line().click());
        await mountedSettled(dom.window);
        expect(view.line().getAttribute("aria-expanded")).toBe("false");
        const closed = before - under(view);
        expect(closed).toBeGreaterThan(ROW);
        expect(closed).toBeLessThan(500);
        expect(view.top(workedId(LAST))).toBe(line);
        expect(view.top(`t${LAST}-user`)).toBe(prompt);
        // No room is kept: the content ends as far under its last row as before. Its height alone is
        // not read: a row over the view that mounts after the close is measured then, at its own
        // height and not its estimate, and moves the content's end with nothing on screen moving.
        expect(view.roomUnder()).toBeCloseTo(room, 0);
      } finally {
        await view.unmount();
      }
    });

    test("a close of more than the rows had under the view brings the line down by the rest, and leaves no blank room", async () => {
      const view = await mount("close-near-end");
      try {
        await view.wheelBy(-300);
        expect(view.scroller().scrollTop).toBe(view.end() - 300);
        const line = view.top(workedId(LAST));
        expect(line).toBeGreaterThan(0);
        expect(line).toBeLessThan(VIEW);
        const room = view.roomUnder();
        const before = under(view);

        await act(async () => view.line().click());
        await mountedSettled(dom.window);
        expect(view.line().getAttribute("aria-expanded")).toBe("false");
        const closed = before - under(view);
        expect(closed).toBeGreaterThan(300 + ROW);
        // The content ends as far under its last row as before, and the view at the content's end.
        expect(view.roomUnder()).toBeCloseTo(room, 0);
        expect(view.scroller().scrollTop).toBe(view.end());
        // The line came down by what the close would have left blank, and no further.
        expect(view.top(workedId(LAST))).toBeCloseTo(line + closed - 300, 0);
      } finally {
        await view.unmount();
      }
    });

    test("a close at the very end brings the rows down to the end", async () => {
      const view = await mount("close-at-end");
      try {
        expect(view.scroller().scrollTop).toBe(view.end());
        const room = view.roomUnder();
        const before = under(view);
        const line = view.top(workedId(LAST));
        await act(async () => view.line().click());
        await mountedSettled(dom.window);
        const closed = before - under(view);
        expect(closed).toBeGreaterThan(ROW);
        expect(view.roomUnder()).toBeCloseTo(room, 0);
        expect(view.scroller().scrollTop).toBe(view.end());
        expect(view.top(workedId(LAST))).toBe(line + closed);
      } finally {
        await view.unmount();
      }
    });
  });
}
