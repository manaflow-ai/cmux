import { afterEach, beforeEach, describe, expect, mock, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import type { AcpmuxRow, AcpmuxSnapshot, PlacedLayout } from "../src/agent-session/acpmux/model";
import {
  selectionReplyTarget,
  transcriptClip,
  transcriptTextProbe,
} from "../src/agent-session/acpmux/conversation/selectionReplyModel";
import { VirtualListAdapter } from "../src/agent-session/acpmux/list/virtualAdapter";
import { useListFind } from "../src/agent-session/acpmux/list/useListReveal";
import { SessionInfoPresence } from "../src/agent-session/acpmux/session-info/SessionInfoPresence";
import type { SessionInfoLists } from "../src/agent-session/acpmux/session-info/useSessionInfoLists";
import { FIND_ACTIVE_HIGHLIGHT } from "../src/agent-session/acpmux/conversation/chatFind";

describe("Wave 66 hidden-tab guards", () => {
  let dom: JSDOM;
  let roots: Root[] = [];
  const savedGlobals: Array<[string, PropertyDescriptor | undefined]> = [];

  const installGlobal = (name: string, value: unknown) => {
    savedGlobals.push([name, Object.getOwnPropertyDescriptor(globalThis, name)]);
    Object.defineProperty(globalThis, name, {
      configurable: true,
      writable: true,
      value,
    });
  };

  const setPageHidden = (hidden: boolean) => {
    if (hidden) {
      dom.window.document.documentElement.setAttribute("data-cmux-page-hidden", "1");
    } else {
      dom.window.document.documentElement.removeAttribute("data-cmux-page-hidden");
    }
  };

  const flushMutations = async () => {
    await act(async () => {
      await Promise.resolve();
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
  };

  const createHost = () => {
    const host = dom.window.document.createElement("div");
    dom.window.document.body.appendChild(host);
    const root = createRoot(host);
    roots.push(root);
    return { host, root };
  };

  beforeEach(() => {
    dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
    (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
    for (const key of [
      "window",
      "document",
      "navigator",
      "HTMLElement",
      "Element",
      "Node",
      "NodeFilter",
      "Text",
      "Range",
      "MutationObserver",
      "Event",
      "MouseEvent",
      "KeyboardEvent",
    ]) {
      installGlobal(key, (dom.window as unknown as Record<string, unknown>)[key]);
    }
    installGlobal("getComputedStyle", dom.window.getComputedStyle.bind(dom.window));
    roots = [];
  });

  afterEach(async () => {
    for (const root of roots) {
      await act(async () => {
        root.unmount();
      });
    }
    roots = [];
    for (let i = savedGlobals.length - 1; i >= 0; i -= 1) {
      const [name, desc] = savedGlobals[i]!;
      if (desc) Object.defineProperty(globalThis, name, desc);
      else delete (globalThis as Record<string, unknown>)[name];
    }
    savedGlobals.length = 0;
    dom.window.close();
  });

  test("selectionReplyModel skips layout reads in target, clip, and text probe while hidden", () => {
    const scroller = dom.window.document.createElement("div");
    scroller.className = "acpmux-scroll";
    scroller.style.overflowY = "auto";
    const row = dom.window.document.createElement("div");
    row.dataset.rowId = "row-1";
    const md = dom.window.document.createElement("div");
    md.className = "cv-md";
    const p = dom.window.document.createElement("p");
    p.textContent = "Hello selection world";
    md.appendChild(p);
    row.appendChild(md);
    scroller.appendChild(row);
    dom.window.document.body.appendChild(scroller);

    let scrollerReads = 0;
    let rowReads = 0;
    scroller.getBoundingClientRect = () => {
      scrollerReads += 1;
      return {
        left: 0,
        top: 40,
        right: 600,
        bottom: 500,
        width: 600,
        height: 460,
        x: 0,
        y: 40,
        toJSON: () => ({}),
      } as DOMRect;
    };
    row.getBoundingClientRect = () => {
      rowReads += 1;
      return {
        left: 20,
        top: 60,
        right: 520,
        bottom: 100,
        width: 500,
        height: 40,
        x: 20,
        y: 60,
        toJSON: () => ({}),
      } as DOMRect;
    };
    const range = dom.window.document.createRange();
    range.setStart(p.firstChild!, 0);
    range.setEnd(p.firstChild!, 5);
    const sel = dom.window.document.getSelection()!;
    sel.removeAllRanges();
    sel.addRange(range);

    let clientRectReads = 0;
    const origGetClientRects = dom.window.Range.prototype.getClientRects;
    dom.window.Range.prototype.getClientRects = function () {
      clientRectReads += 1;
      return [
        {
          left: 24,
          top: 64,
          right: 84,
          bottom: 84,
          width: 60,
          height: 20,
          x: 24,
          y: 64,
          toJSON: () => ({}),
        } as DOMRect,
      ] as unknown as DOMRectList;
    };

    try {
      const probe = transcriptTextProbe(dom.window.document);

      setPageHidden(true);
      expect(selectionReplyTarget(dom.window.document)).toBeUndefined();
      expect(transcriptClip(dom.window.document, p)).toEqual({ top: 0, bottom: dom.window.innerHeight });
      expect(probe({ left: 0, top: 0, right: 600, bottom: 200 })).toEqual([]);
      expect(scrollerReads).toBe(0);
      expect(rowReads).toBe(0);
      expect(clientRectReads).toBe(0);

      setPageHidden(false);
      expect(selectionReplyTarget(dom.window.document)?.text).toBe("Hello");
      expect(transcriptClip(dom.window.document, p)).toEqual({ top: 40, bottom: 500 });
      expect(probe({ left: 0, top: 0, right: 600, bottom: 200 }).length).toBeGreaterThan(0);
      expect(scrollerReads).toBeGreaterThan(0);
      expect(rowReads).toBeGreaterThan(0);
      expect(clientRectReads).toBeGreaterThan(0);
    } finally {
      dom.window.Range.prototype.getClientRects = origGetClientRects;
    }
  });

  test("VirtualListAdapter.showPart skips layout reads and scroll writes while page is hidden", () => {
    const scroller = dom.window.document.createElement("div");
    const thread = dom.window.document.createElement("div");
    const rowEl = dom.window.document.createElement("div");
    rowEl.className = "acpmux-row";
    rowEl.dataset.rowId = "r1";
    const partEl = dom.window.document.createElement("span");
    partEl.textContent = "match";
    rowEl.appendChild(partEl);
    thread.appendChild(rowEl);
    scroller.appendChild(thread);
    dom.window.document.body.appendChild(scroller);

    let partReads = 0;
    let scrollerReads = 0;
    partEl.getBoundingClientRect = () => {
      partReads += 1;
      return {
        left: 0,
        top: 600,
        right: 100,
        bottom: 620,
        width: 100,
        height: 20,
        x: 0,
        y: 600,
        toJSON: () => ({}),
      } as DOMRect;
    };
    rowEl.getBoundingClientRect = () =>
      ({
        left: 0,
        top: 580,
        right: 400,
        bottom: 640,
        width: 400,
        height: 60,
        x: 0,
        y: 580,
        toJSON: () => ({}),
      }) as DOMRect;
    scroller.getBoundingClientRect = () => {
      scrollerReads += 1;
      return {
        left: 0,
        top: 0,
        right: 500,
        bottom: 400,
        width: 500,
        height: 400,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };

    const onScrollToRow = mock(() => true);
    const adapter = new VirtualListAdapter();
    adapter.sync({
      scroller,
      thread,
      rows: [{ id: "r1", kind: "assistant", text: "match" } as unknown as AcpmuxRow],
      layout: {
        geometry: {
          count: 1,
          topAt: () => 500,
          heightAt: () => 60,
          totalHeight: 560,
        },
      } as unknown as PlacedLayout,
      viewHeight: 400,
      topInset: 0,
      dockSpace: 0,
      footRoom: 0,
      following: false,
      released: false,
      onScrollToRow,
      onStay: () => {},
    });

    setPageHidden(true);
    expect(adapter.showPart(partEl, 100)).toBeUndefined();
    expect(partReads).toBe(0);
    expect(scrollerReads).toBe(0);
    expect(onScrollToRow).not.toHaveBeenCalled();

    setPageHidden(false);
    expect(adapter.showPart(partEl, 100)).toBe(520);
    expect(partReads).toBe(1);
    expect(scrollerReads).toBe(1);
    expect(onScrollToRow).toHaveBeenCalledTimes(1);
  });

  test("useListFind pauses rAF reveal loop while hidden and resumes when visible", async () => {
    const rafCallbacks: FrameRequestCallback[] = [];
    let rafId = 0;
    installGlobal("requestAnimationFrame", (cb: FrameRequestCallback) => {
      rafCallbacks.push(cb);
      return ++rafId;
    });
    installGlobal("cancelAnimationFrame", () => {});

    const showPart = mock(() => 100);
    const engine = {
      untilInput: () => () => true,
      jumps: 0,
      following: false,
      shows: () => true,
      stay: () => {},
      scrollToRow: () => true,
      showPart,
    };
    const row: AcpmuxRow = { id: "r1", kind: "assistant", text: "needle here" } as unknown as AcpmuxRow;
    const find = {
      open: true,
      query: "needle",
      settledQuery: "needle",
      matches: [{ rowId: "r1", occurrence: 0 }],
      active: 0,
    };

    const prevCss = (globalThis as { CSS?: unknown }).CSS;
    const rangeMap = new Map<string, Set<Range>>();
    class FakeHighlight extends Set<Range> {
      priority = 0;
      constructor(...ranges: Range[]) {
        super(ranges);
      }
    }
    (globalThis as { CSS?: unknown }).CSS = { highlights: rangeMap };
    installGlobal("Highlight", FakeHighlight);

    function Harness() {
      const scroller = useRef<HTMLDivElement | null>(null);
      useListFind(engine, scroller, {
        rows: [row],
        find: find as unknown as Parameters<typeof useListFind>[2]["find"],
        viewHeight: 400,
        window: { start: 0, end: 1, key: "0:1" } as unknown as Parameters<typeof useListFind>[2]["window"],
      });
      return (
        <div ref={scroller}>
          <div className="acpmux-row" data-row-id="r1">
            <div className="cv-md">needle here</div>
          </div>
        </div>
      );
    }

    try {
      setPageHidden(true);
      const { root } = createHost();
      await act(async () => {
        root.render(<Harness />);
      });
      await flushMutations();

      // While hidden, no rAF reveal loop runs and showPart is skipped.
      expect(rafCallbacks.length).toBe(0);
      expect(showPart).not.toHaveBeenCalled();

      // Returning to visible resumes the paused reveal loop.
      const activeRange = rangeMap.get(FIND_ACTIVE_HIGHLIGHT);
      if (activeRange) {
        for (const r of activeRange) {
          r.getBoundingClientRect = () =>
            ({
              left: 0,
              top: 20,
              right: 80,
              bottom: 40,
              width: 80,
              height: 20,
              x: 0,
              y: 20,
              toJSON: () => ({}),
            }) as DOMRect;
        }
      }
      setPageHidden(false);
      await flushMutations();
      expect(rafCallbacks.length).toBeGreaterThan(0);

      // Running the resumed frame calls showPart once visible.
      const cb = rafCallbacks.shift()!;
      cb(performance.now());
      expect(showPart).toHaveBeenCalled();
    } finally {
      (globalThis as { CSS?: unknown }).CSS = prevCss;
    }
  });

  test("SessionInfoPresence defers overflow layout reads while hidden and measures once visible", async () => {
    const shell = dom.window.document.createElement("div");
    shell.className = "acpmux-shell";
    const main = dom.window.document.createElement("div");
    main.className = "acpmux-main";
    shell.appendChild(main);
    dom.window.document.body.appendChild(shell);

    let mainReads = 0;
    main.getBoundingClientRect = () => {
      mainReads += 1;
      return {
        left: 0,
        top: 0,
        right: 520,
        bottom: 600,
        width: 520,
        height: 600,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };
    Object.defineProperty(shell, "clientWidth", { configurable: true, value: 640 });
    shell.getBoundingClientRect = () =>
      ({
        left: 0,
        top: 0,
        right: 640,
        bottom: 600,
        width: 640,
        height: 600,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      }) as DOMRect;

    const emptyLists: SessionInfoLists = {
      summary: null,
      made: [],
      links: [],
      produced: [],
      outputFiles: [],
      artifacts: [],
      documents: [],
      agents: [],
      transcriptTasks: [],
      processes: [],
      toolCalls: [],
      rows: [],
      rowCount: 1,
    } as unknown as SessionInfoLists;
    const snapshot = {
      type: "snapshot",
      protocolVersion: 1,
      sessionId: "sess-1",
      rows: [],
      queue: [],
      permissions: [],
      questions: [],
      isWorking: false,
    } as unknown as AcpmuxSnapshot;

    setPageHidden(true);
    const { root } = createHost();
    await act(async () => {
      root.render(
        <SessionInfoPresence
          chat="sess-1"
          shown
          snapshot={snapshot}
          lists={emptyLists}
          pullRequest={undefined}
          shell={shell}
          openedOutputAt={{ current: 0 }}
          onSuppress={() => {}}
          onStepAside={() => {}}
          onStepBack={() => {}}
          onRevealed={() => {}}
        />,
      );
    });
    await flushMutations();
    expect(mainReads).toBe(0);

    setPageHidden(false);
    await flushMutations();
    expect(mainReads).toBeGreaterThan(0);
    shell.remove();
  });
});
