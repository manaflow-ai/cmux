// l10n-allow-file: test fixture messages, not shipped UI.
// An arrival under a scrolled-up view draws in place in both lists, and a followed view brings the new
// tail in with its entrance (conversation/offscreenRows.ts `entersUnseen`).
//
// jsdom has no layout, so this page gives the lists the least of one: a view 300 px high, rows 50 px
// high, a scroll offset that holds what is written to it, and a scroll height read from the spacer.
import { afterAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "../../../../test/support/domTeardown";
import { actTurn, until } from "../../../../test/support/until";
import type { AcpmuxRow } from "../model";

const VIEW = 300;
/// A row's height on this page now: a case that changes the chat's look changes it.
let rowHeight = 50;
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
const proto = dom.window.HTMLElement.prototype;
const isScroller = (node: HTMLElement) => node.classList.contains("acpmux-scroll");
const offsets = new WeakMap<HTMLElement, number>();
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
    if (!isScroller(this)) return 0;
    return Math.round(Number.parseFloat(this.querySelector<HTMLElement>(".acpmux-spacer")?.style.height ?? "") || 0);
  },
});
Object.defineProperty(proto, "scrollTop", {
  configurable: true,
  get(this: HTMLElement) {
    return offsets.get(this) ?? 0;
  },
  set(this: HTMLElement, value: number) {
    offsets.set(this, Math.max(0, Math.min(Math.round(value), Math.max(0, this.scrollHeight - this.clientHeight))));
  },
});
const px = (value: string | undefined) => Number.parseFloat(value ?? "") || 0;
/// A row is drawn where its frame places it: its `top` and margin in the thread, under the view's offset.
proto.getBoundingClientRect = function (this: HTMLElement) {
  const row = this.closest<HTMLElement>(".acpmux-row");
  const view = this.closest<HTMLElement>(".acpmux-scroll");
  const thread = row?.closest<HTMLElement>(".acpmux-thread");
  const top = row && view ? px(row.style.top) + px(row.style.marginTop) + px(thread?.style.top) - view.scrollTop : 0;
  const height = row === this ? rowHeight : isScroller(this) ? VIEW : 0;
  return { top, bottom: top + height, height, left: 0, right: 760, width: 760, x: 0, y: top, toJSON() {} } as DOMRect;
};
proto.getClientRects = function (this: HTMLElement) {
  return [this.getBoundingClientRect()] as unknown as DOMRectList;
};
(proto as unknown as { animate: unknown }).animate = function () {
  return { cancel() {}, finish() {}, onfinish: null, playState: "running" };
};
// The arrival windows read `performance.now()`: the cases move that clock instead of waiting.
const realNow = performance.now.bind(performance);
let clockSkew = 0;
performance.now = () => realNow() + clockSkew;

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../App");
const { TURN_END_ATTR } = await import("../conversation/turnEndFold");
const { LIVE_THINKING } = await import("../conversation/turns");
const { releaseReaderScroll } = await import("../summary/heldWhileScrolling");
const { CHAT_DISPLAY, changeChatDisplay } = await import("../chatDisplay");
const { TRANSCRIPT_ROW } = await import("../transcriptSelectors");

afterAll(async () => {
  performance.now = realNow;
  dom.window.location.hash = "";
  await teardownDom(saved, { window: dom.window, scope });
});

const row = (id: string, kind: string, text: string): AcpmuxRow => ({ id, version: 1, at: Date.now(), kind, text });
const turns = (count: number) =>
  Array.from({ length: count }, (_, n) =>
    row(`${n % 2 ? "reply" : "prompt"}-${n}`, n % 2 ? "assistant" : "user", `Message ${n}`),
  );
const Row = ({ row: item }: { row: AcpmuxRow }) => <div>{item.text}</div>;
const registry = { user: Row, assistant: Row, working: Row, worked: Row, activity: Row, thinking: Row } as never;
/// Where each list left the view after a case, to compare the two.
const rested = new Map<string, string[]>();
const ENTER = ".acpmux-row--enter, .acpmux-row--message-enter";

for (const list of ["shipped", "anchored"] as const) {
  function mount(name: string) {
    // Named both ways, so the case draws the list it says whichever one is the default.
    dom.window.location.hash = list === "anchored" ? "#anchoredList=1" : "#anchoredList=0";
    const host = dom.window.document.createElement("div");
    dom.window.document.body.append(host);
    const root = createRoot(host);
    // fixed-wait: each list settles over a few frames of the test DOM's 60 Hz clock, and neither
    // tells when its last frame ran; the cases then wait for their own condition (`until`).
    const settle = () => new Promise((resolve) => setTimeout(resolve, 40));
    const render = (rows: AcpmuxRow[]) =>
      act(async () => {
        root.render(
          <VirtualTranscript
            streams
            rows={rows}
            registry={registry}
            sessionId={`${list}-${name}`}
            onToggleActivity={() => {}}
            expanded={new Set()}
          />,
        );
        await settle();
      });
    const scroller = () => host.querySelector<HTMLElement>(".acpmux-scroll")!;
    const node = (id: string) => host.querySelector<HTMLElement>(`[data-row-id="${id}"]`);
    return {
      host,
      render,
      scroller,
      node,
      /// Waits until the view is at the end of rows that overflow it.
      atEnd: () =>
        until(() => {
          const view = scroller();
          return view.scrollHeight > VIEW && view.scrollTop === view.scrollHeight - VIEW;
        }, actTurn),
      /// Waits until row `id` is drawn.
      drawn: (id: string) => until(() => node(id) !== null, actTurn),
      entering: () => [...host.querySelectorAll<HTMLElement>(ENTER)].map((each) => each.dataset.rowId),
      /// The reader wheels the view to `top` and lets go.
      wheelTo: async (top: number) => {
        const node = scroller();
        await act(async () => {
          node.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: top - node.scrollTop, bubbles: true }));
          // The page moves its offset under the reader's wheel: no write to the scroller.
          offsets.set(node, top);
          node.dispatchEvent(new dom.window.Event("scroll"));
          await settle();
        });
        releaseReaderScroll();
        clockSkew += 2000;
      },
      unmount: async () => {
        await act(async () => root.unmount());
        releaseReaderScroll();
        host.remove();
      },
    };
  }

  describe(`the ${list} list`, () => {
    test("a followed view brings a new row at its end in with its entrance", async () => {
      const view = mount("followed");
      try {
        const rows = turns(8);
        await view.render(rows);
        await view.atEnd();
        clockSkew += 2000;
        await view.render([...rows, row("next", "user", "And now?")]);
        await view.drawn("next");
        expect(view.entering()).toEqual(["next"]);
      } finally {
        await view.unmount();
      }
    });

    test("a row that arrives under a scrolled-up view, mounted but not seen, draws in place", async () => {
      const view = mount("scrolled-up");
      try {
        const rows = turns(8);
        await view.render(rows);
        await view.atEnd();
        await view.wheelTo(0);
        await view.render([...rows, row("next", "user", "And now?")]);
        // Mounted in the rows kept around the view, under its foot.
        await view.drawn("next");
        expect(view.scroller().scrollTop).toBe(0);
        expect(view.entering()).toEqual([]);
      } finally {
        await view.unmount();
      }
    });

    // The shipped list reads a drawn row again when its ResizeObserver reports it, and this page has
    // none: only the anchored list, which reads every drawn row in the commit of a new look, is checked.
    test.skipIf(list === "shipped")(
      "a new text size places every drawn row by its new height, with no report from an observer",
      async () => {
        const view = mount("look");
        const tops = () =>
          [...view.host.querySelectorAll<HTMLElement>(TRANSCRIPT_ROW)].map(
            (node) => px(node.style.top) + px(node.style.marginTop),
          );
        try {
          await view.render(turns(8));
          await view.atEnd();
          const before = tops();
          const node = view.scroller();
          const height = node.scrollHeight;
          // The same rows at another text size: each draws 20 px lower now.
          rowHeight = 30;
          await act(async () => changeChatDisplay(CHAT_DISPLAY.fontSize.key, 12));
          await until(() => node.scrollHeight === height - 8 * 20, actTurn);
          const after = tops();
          expect(after.length).toBe(before.length);
          for (let index = 1; index < after.length; index += 1)
            expect(after[index]! - after[index - 1]!).toBe(before[index]! - before[index - 1]! - 20);
          // And the view is at its end still.
          await view.atEnd();
        } finally {
          rowHeight = 50;
          await act(async () => changeChatDisplay(CHAT_DISPLAY.fontSize.key, null));
          await view.unmount();
        }
      },
    );

    test("a turn that ends in the view folds its work, and the view rests where the other list's does", async () => {
      const view = mount("turn-end");
      try {
        const prompt = row("prompt", "user", "Go");
        const answer = row("answer", "assistant", "Done.");
        const running = [
          ...turns(4),
          prompt,
          row("working-u", "working", "Working for"),
          row("work-1", "activity", "Ran a command"),
          row("work-2", "activity", "Ran another command"),
          answer,
          { ...row(LIVE_THINKING, "thinking", ""), below: true },
        ];
        await view.render(running);
        await view.atEnd();
        clockSkew += 2000;
        const thread = view.host.querySelector<HTMLElement>(".acpmux-thread")!;
        expect(thread.hasAttribute(TURN_END_ATTR)).toBe(false);
        const before = view.scroller().scrollTop;
        await view.render([...turns(4), prompt, row("worked-u", "worked", "Worked for"), answer]);
        expect(thread.hasAttribute(TURN_END_ATTR)).toBe(true);
        // The rows the end took away leave drawn copies that fold away.
        expect(thread.querySelectorAll(".acpmux-row:not([data-row-id])").length).toBeGreaterThan(0);
        // The copies fold from where the running rows were drawn.
        const places = (selector: string) =>
          [...thread.querySelectorAll<HTMLElement>(selector)].map(
            (node) => `${node.dataset.rowId ?? `copy of ${node.classList[1]}`} at ${node.style.top}`,
          );
        const copies = places(".acpmux-row:not([data-row-id])");
        // The fold ends: no copy is left, every row is placed by its drawn height, and the view is
        // at its end still.
        const tops = () => [...thread.querySelectorAll<HTMLElement>(".acpmux-row")].map((node) => px(node.style.top));
        await until(
          () =>
            !thread.hasAttribute(TURN_END_ATTR) &&
            tops().every((top, index, all) => !index || top - all[index - 1]! >= rowHeight),
          actTurn,
        );
        expect(places(".acpmux-row:not([data-row-id])")).toEqual([]);
        await view.atEnd();
        const node = view.scroller();
        rested.set(list, [
          ...copies,
          ...places(".acpmux-row"),
          `from ${before}`,
          `to ${node.scrollTop} of ${node.scrollHeight}`,
        ]);
        if (list === "anchored") expect(rested.get("anchored")).toEqual(rested.get("shipped")!);
      } finally {
        await view.unmount();
      }
    });
  });
}
