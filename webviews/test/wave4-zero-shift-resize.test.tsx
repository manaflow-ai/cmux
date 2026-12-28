// Wave 4 zero-shift regression tests proving two-phase ResizeObserver (Phase-1 pure reads,
// Phase-2 pre-paint flushSync/style writes) and 0-size hidden-tab resilience across:
// 1. Subagent tray HeadSummary (agent-session/acpmux/subagents/HeadSummary.tsx)
// 2. SubagentDoneLine ReportPreview (agent-session/acpmux/subagents/SubagentDoneLine.tsx)
// 3. Conversation ClampedText (agent-session/acpmux/conversation/ClampedText.tsx)
// 4. MarkdownPage paneWidth CSS variable (pages/markdown/MarkdownPage.tsx)
// 5. Artifacts DiffLines virtualizer (pages/artifacts/DiffLines.tsx)
// 6. Feed DiffLines virtualizer (pages/feed/DiffLines.tsx)
// 7. Shared SlidingIndicator highlight (ui/motion/SlidingIndicator.tsx)
import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

type MockROEntry = {
  target: Element;
  contentRect?: { width: number; height: number };
};

type MockRORecord = {
  callback: ResizeObserverCallback;
  targets: Set<Element>;
  disconnected: boolean;
};

const roRecords: MockRORecord[] = [];

class FakeResizeObserver {
  readonly rec: MockRORecord;
  constructor(callback: ResizeObserverCallback) {
    this.rec = { callback, targets: new Set(), disconnected: false };
    roRecords.push(this.rec);
  }
  observe(target: Element) {
    this.rec.targets.add(target);
  }
  unobserve(target: Element) {
    this.rec.targets.delete(target);
  }
  disconnect() {
    this.rec.targets.clear();
    this.rec.disconnected = true;
  }
}

function fireResize(entries: MockROEntry[]) {
  const full = entries.map(
    (entry) =>
      ({
        target: entry.target,
        contentRect: {
          x: 0,
          y: 0,
          left: 0,
          top: 0,
          width: entry.contentRect?.width ?? (entry.target as HTMLElement).clientWidth,
          height: entry.contentRect?.height ?? (entry.target as HTMLElement).clientHeight,
          right: entry.contentRect?.width ?? (entry.target as HTMLElement).clientWidth,
          bottom: entry.contentRect?.height ?? (entry.target as HTMLElement).clientHeight,
          toJSON() {
            return {};
          },
        },
      }) as unknown as ResizeObserverEntry,
  );
  for (const rec of roRecords.slice()) {
    if (rec.disconnected) continue;
    const matched = full.filter((e) => rec.targets.has(e.target));
    if (matched.length > 0) rec.callback(matched, {} as ResizeObserver);
  }
}

const virtualConsole = new VirtualConsole();
const dom = new JSDOM("<!doctype html><html><body><div id=root></div></body></html>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole,
});

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "HTMLDivElement",
  "HTMLSpanElement",
  "SVGElement",
  "Element",
  "Node",
  "DOMRect",
  "Event",
  "CustomEvent",
  "MouseEvent",
  "KeyboardEvent",
  "getComputedStyle",
  "ResizeObserver",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "matchMedia",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

const saved = keys.map((k) => [k, k in scope, scope[k]] as const);
const win = dom.window as unknown as Record<string, unknown>;
for (const k of keys) {
  if (k === "window") scope[k] = dom.window;
  else if (k === "ResizeObserver") scope[k] = FakeResizeObserver;
  else if (k === "getComputedStyle") scope[k] = dom.window.getComputedStyle.bind(dom.window);
  else if (k === "requestAnimationFrame") scope[k] = () => 1;
  else if (k === "cancelAnimationFrame") scope[k] = () => {};
  else if (k === "matchMedia") {
    scope[k] = () => ({
      matches: false,
      media: "",
      addEventListener() {},
      removeEventListener() {},
      addListener() {},
      removeListener() {},
    });
  } else if (k === "IS_REACT_ACT_ENVIRONMENT") scope[k] = true;
  else scope[k] = win[k];
}
(dom.window as unknown as Record<string, unknown>).ResizeObserver = FakeResizeObserver;
(dom.window as unknown as Record<string, unknown>).matchMedia = scope.matchMedia;

const { observeElementResize } = await import("../src/ui/sharedResizeObserver");
const { HeadSummary } = await import("../src/agent-session/acpmux/subagents/HeadSummary");
const { SubagentDoneLine } = await import("../src/agent-session/acpmux/subagents/SubagentDoneLine");
const { DoneReportLookContext } = await import("../src/agent-session/acpmux/subagents/subagentDoneLineModel");
const { ClampedText } = await import("../src/agent-session/acpmux/conversation/ClampedText");
const { MarkdownPage } = await import("../src/pages/markdown/MarkdownPage");
const { MarkdownStore } = await import("../src/pages/markdown/store");
const { createStrings } = await import("../src/pages/shared/i18n");
const markdownStringsTable = (await import("../src/pages/markdown/generated/strings.json")).default;
const { DiffLines: ArtifactsDiffLines, diffModel } = await import("../src/pages/artifacts/DiffLines");
const { SUBAGENT_DONE } = await import("../src/agent-session/acpmux/subagents/subagentRows");
const { DiffLines: FeedDiffLines } = await import("../src/pages/feed/DiffLines");
const { SlidingIndicator } = await import("../src/ui/motion/SlidingIndicator");

let activeRoot: Root | null = null;

afterEach(() => {
  act(() => {
    activeRoot?.unmount();
  });
  activeRoot = null;
  const mount = dom.window.document.getElementById("root");
  if (mount) mount.innerHTML = "";
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

describe("Wave 4: two-phase pre-paint resize & 0-size hidden-tab resilience", () => {
  test("HeadSummary switches summary form synchronously pre-paint on resize and ignores 0-width hidden deliveries", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let lineWidth = 420;
    const origClientWidth = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "clientWidth");
    const origGetRect = dom.window.HTMLElement.prototype.getBoundingClientRect;
    Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("acpmux-running-tray__summary-line")) return lineWidth;
        return 0;
      },
    });
    dom.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
      const form = this.getAttribute("data-form");
      if (form === "long")
        return { width: 160, height: 18, top: 0, left: 0, right: 160, bottom: 18, x: 0, y: 0, toJSON() {} } as DOMRect;
      if (form === "short")
        return { width: 110, height: 18, top: 0, left: 0, right: 110, bottom: 18, x: 0, y: 0, toJSON() {} } as DOMRect;
      if (form === "count")
        return { width: 42, height: 18, top: 0, left: 0, right: 42, bottom: 18, x: 0, y: 0, toJSON() {} } as DOMRect;
      if (this.getAttribute("data-probe") === "sep")
        return { width: 12, height: 18, top: 0, left: 0, right: 12, bottom: 18, x: 0, y: 0, toJSON() {} } as DOMRect;
      if (this.getAttribute("data-probe") === "more")
        return { width: 28, height: 18, top: 0, left: 0, right: 28, bottom: 18, x: 0, y: 0, toJSON() {} } as DOMRect;
      return origGetRect.call(this);
    };

    try {
      const parts = [
        {
          key: "subagent:claude",
          kind: "subagent" as const,
          harness: "claude",
          items: [
            { id: "a", kind: "subagent" as const, harness: "claude", label: "A", detail: "", startedAt: 0 },
            { id: "b", kind: "subagent" as const, harness: "claude", label: "B", detail: "", startedAt: 0 },
          ],
        },
        {
          key: "command",
          kind: "command" as const,
          items: [{ id: "c", kind: "command" as const, label: "C", detail: "", startedAt: 0 }],
        },
      ];
      act(() => {
        activeRoot!.render(
          <HeadSummary
            t={((k: string) => k) as never}
            parts={parts as never}
            separator=" · "
            markSize={12}
            mark={() => <span>*</span>}
            nameOf={(item) => item.id}
          />,
        );
      });

      const summary = mount.querySelector<HTMLElement>(".acpmux-running-tray__summary")!;
      const line = mount.querySelector<HTMLElement>(".acpmux-running-tray__summary-line")!;
      expect(summary.dataset.summary).toBe("long");

      // Narrow to 240px (short fits 110+12+110=232, long 160+12+160=332 does not) WITHOUT act() -> must commit synchronously!
      lineWidth = 240;
      fireResize([{ target: line, contentRect: { width: 240, height: 18 } }]);
      expect(summary.dataset.summary).toBe("short");

      // Hidden/parked tab (width 0) -> must NOT collapse to folded "count" form!
      lineWidth = 0;
      fireResize([{ target: line, contentRect: { width: 0, height: 0 } }]);
      expect(summary.dataset.summary).toBe("short");
    } finally {
      if (origClientWidth) Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", origClientWidth);
      dom.window.HTMLElement.prototype.getBoundingClientRect = origGetRect;
    }
  });

  test("SubagentDoneLine ReportPreview updates overflow synchronously pre-paint and ignores 0-height hidden deliveries", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let scrollH = 36;
    let clientH = 40;
    const origScrollH = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "scrollHeight");
    const origClientH = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "clientHeight");
    Object.defineProperty(dom.window.HTMLElement.prototype, "scrollHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("cv-subagent-done__markdown")) return scrollH;
        return 0;
      },
    });
    Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("cv-subagent-done__markdown")) return clientH;
        return 0;
      },
    });

    try {
      act(() => {
        activeRoot!.render(
          <DoneReportLookContext.Provider value="preview">
            <SubagentDoneLine
              row={{
                id: "done-0",
                version: 1,
                at: 5_000,
                kind: SUBAGENT_DONE,
                subagents: [
                  {
                    id: "sa-1",
                    parent: null,
                    name: "Worker",
                    task: "Audit",
                    state: "completed",
                    startedAt: 0,
                    endedAt: 5_000,
                    result: "Line one\n\nLine two\n\nLine three",
                  },
                ],
              }}
            />
          </DoneReportLookContext.Provider>,
        );
      });

      const md = mount.querySelector<HTMLElement>(".cv-subagent-done__markdown")!;
      expect(md).toBeTruthy();
      expect(md.hasAttribute("data-more")).toBe(false);

      // Pane narrows so text wraps taller than 2-line clamp -> call fireResize directly (NO act())!
      scrollH = 96;
      clientH = 40;
      fireResize([{ target: md, contentRect: { width: 220, height: 40 } }]);
      expect(md.hasAttribute("data-more")).toBe(true);

      // Hidden/parked tab (0 height) -> must NOT clear data-more / Show more!
      scrollH = 0;
      clientH = 0;
      fireResize([{ target: md, contentRect: { width: 0, height: 0 } }]);
      expect(md.hasAttribute("data-more")).toBe(true);
    } finally {
      if (origScrollH) Object.defineProperty(dom.window.HTMLElement.prototype, "scrollHeight", origScrollH);
      if (origClientH) Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", origClientH);
    }
  });

  test("ClampedText updates clamp synchronously pre-paint on resize and ignores 0-size hidden deliveries", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let scrollH = 60;
    let boxW = 480;
    let boxH = 60;
    const origScrollH = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "scrollHeight");
    const origClientW = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "clientWidth");
    const origClientH = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "clientHeight");
    const origGCS = dom.window.getComputedStyle.bind(dom.window);
    const origRangeRects = (dom.window.Range.prototype as unknown as { getClientRects?: unknown }).getClientRects;
    (dom.window.Range.prototype as unknown as { getClientRects: () => DOMRectList }).getClientRects = () =>
      [
        { top: 0, bottom: 20, height: 20, width: 200, left: 0, right: 200, x: 0, y: 0, toJSON() {} },
      ] as unknown as DOMRectList;
    Object.defineProperty(dom.window.HTMLElement.prototype, "scrollHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("clamp-box")) return scrollH;
        return 0;
      },
    });
    Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("clamp-box")) return boxW;
        return 0;
      },
    });
    Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("clamp-box")) return boxH;
        return 0;
      },
    });
    const patchedGCS = ((el: Element, pseudo?: string | null) => {
      const style = origGCS(el, pseudo);
      if (el.classList.contains("clamp-box")) {
        return new Proxy(style, {
          get(target, prop) {
            if (prop === "lineHeight") return "20px";
            const v = Reflect.get(target, prop);
            return typeof v === "function" ? v.bind(target) : v;
          },
        });
      }
      return style;
    }) as typeof dom.window.getComputedStyle;
    dom.window.getComputedStyle = patchedGCS;
    scope.getComputedStyle = patchedGCS;

    try {
      act(() => {
        activeRoot!.render(
          <ClampedText expanded={false} onExpand={() => {}} watch="msg" className="clamp-box" lines={4}>
            <p>Long wrapped message text</p>
          </ClampedText>,
        );
      });

      const box = mount.querySelector<HTMLElement>(".clamp-box")!;
      expect(box.classList.contains("is-cut")).toBe(false);

      // Narrow pane makes text overflow 4*20=80px -> direct fireResize (NO act()) must clamp synchronously!
      scrollH = 140;
      boxW = 240;
      boxH = 80;
      fireResize([{ target: box, contentRect: { width: 240, height: 80 } }]);
      expect(box.classList.contains("is-cut")).toBe(true);

      // Hidden/parked tab (0x0) -> must NOT drop .is-cut!
      scrollH = 0;
      boxW = 0;
      boxH = 0;
      fireResize([{ target: box, contentRect: { width: 0, height: 0 } }]);
      expect(box.classList.contains("is-cut")).toBe(true);
    } finally {
      if (origScrollH) Object.defineProperty(dom.window.HTMLElement.prototype, "scrollHeight", origScrollH);
      if (origClientW) Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", origClientW);
      if (origClientH) Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", origClientH);
      dom.window.getComputedStyle = origGCS;
      scope.getComputedStyle = origGCS;
      if (origRangeRects === undefined)
        delete (dom.window.Range.prototype as unknown as { getClientRects?: unknown }).getClientRects;
      else (dom.window.Range.prototype as unknown as { getClientRects?: unknown }).getClientRects = origRangeRects;
    }
  });

  test("MarkdownPage writes --md-pane-width in Phase 2 (no Phase-1 style thrash) and ignores 0-width hidden deliveries", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    const store = new MarkdownStore({
      async call<R>(): Promise<R> {
        return {} as R;
      },
      async subscribe() {
        return () => undefined;
      },
      handle() {
        return () => undefined;
      },
    });
    // Put store into ready rich-mode state so `.md-scroll` mounts with `ref={paneWidth}`.
    (store as unknown as { state: unknown }).state = {
      ...store.getState(),
      phase: "ready",
      mode: "rich",
      path: "/tmp/doc.md",
      content: "# Hello",
    };

    const strings = createStrings(markdownStringsTable);
    act(() => {
      activeRoot!.render(<MarkdownPage store={store} strings={strings} editorRef={() => undefined} />);
    });

    const scroll = mount.querySelector<HTMLElement>(".md-scroll")!;
    expect(scroll).toBeTruthy();

    // Register a sibling Phase-1 reader on the same element: --md-pane-width must NOT mutate during Phase 1!
    let valueSeenInPhase1 = "";
    const stopSibling = observeElementResize(scroll, () => {
      valueSeenInPhase1 = scroll.style.getPropertyValue("--md-pane-width");
    });

    try {
      fireResize([{ target: scroll, contentRect: { width: 720, height: 500 } }]);
      // Phase-1 sibling ran BEFORE Phase-2 style write, so it saw the pre-write value (""), and after flush it is 720px!
      expect(valueSeenInPhase1).toBe("");
      expect(scroll.style.getPropertyValue("--md-pane-width")).toBe("720px");

      // Hidden/parked tab (width 0) -> must NOT clobber --md-pane-width to 0px!
      fireResize([{ target: scroll, contentRect: { width: 0, height: 0 } }]);
      expect(scroll.style.getPropertyValue("--md-pane-width")).toBe("720px");
    } finally {
      stopSibling();
    }
  });

  test("Artifacts DiffLines ignores 0-height hidden deliveries and commits resize synchronously via flushSync", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let scrollerHeight = 160;
    const origOffsetHeight = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "offsetHeight");
    const origClientHeight = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "clientHeight");
    Object.defineProperty(dom.window.HTMLElement.prototype, "offsetHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("test-scroller")) return scrollerHeight;
        if (this.classList.contains("artifacts-line")) return 16;
        return 0;
      },
    });
    Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("test-scroller")) return scrollerHeight;
        if (this.classList.contains("artifacts-line")) return 16;
        return 0;
      },
    });

    try {
      const model = diffModel([
        Array.from({ length: 120 }, (_, i) => ({
          type: "add" as const,
          text: `added line ${i}`,
        })),
      ]);
      act(() => {
        activeRoot!.render(
          <div className="test-scroller" style={{ overflowY: "auto" }}>
            <ArtifactsDiffLines model={model} noNewline="No newline" />
          </div>,
        );
      });

      const scroller = mount.querySelector<HTMLElement>(".test-scroller")!;
      const mountedAt160 = mount.querySelectorAll("[data-line]").length;
      expect(mountedAt160).toBeGreaterThan(8);

      // Grow viewport to 560px directly (NO act()) -> overscan grows synchronously pre-paint!
      scrollerHeight = 560;
      fireResize([{ target: scroller, contentRect: { width: 600, height: 560 } }]);
      const mountedAt560 = mount.querySelectorAll("[data-line]").length;
      expect(mountedAt560).toBeGreaterThan(mountedAt160);

      // Hidden/parked tab (height 0) -> must NOT collapse mounted window!
      scrollerHeight = 0;
      fireResize([{ target: scroller, contentRect: { width: 0, height: 0 } }]);
      expect(mount.querySelectorAll("[data-line]").length).toBe(mountedAt560);
    } finally {
      if (origOffsetHeight) Object.defineProperty(dom.window.HTMLElement.prototype, "offsetHeight", origOffsetHeight);
      if (origClientHeight) Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", origClientHeight);
    }
  });

  test("Feed DiffLines ignores 0-height hidden deliveries and commits resize synchronously via flushSync", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let scrollerHeight = 160;
    const origOffsetHeight = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "offsetHeight");
    const origClientHeight = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "clientHeight");
    Object.defineProperty(dom.window.HTMLElement.prototype, "offsetHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("test-feed-scroller")) return scrollerHeight;
        if (this.classList.contains("feed-diff-line")) return 16;
        return 0;
      },
    });
    Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("test-feed-scroller")) return scrollerHeight;
        if (this.classList.contains("feed-diff-line")) return 16;
        return 0;
      },
    });

    try {
      const lines = Array.from({ length: 120 }, (_, i) => `+feed diff line ${i}`);
      act(() => {
        activeRoot!.render(
          <div className="test-feed-scroller" style={{ overflowY: "auto" }}>
            <FeedDiffLines lines={lines} tone={() => "add"} />
          </div>,
        );
      });

      const scroller = mount.querySelector<HTMLElement>(".test-feed-scroller")!;
      const mountedAt160 = mount.querySelectorAll("[data-line]").length;
      expect(mountedAt160).toBeGreaterThan(8);

      // Grow viewport to 560px directly (NO act()) -> overscan grows synchronously pre-paint!
      scrollerHeight = 560;
      fireResize([{ target: scroller, contentRect: { width: 600, height: 560 } }]);
      const mountedAt560 = mount.querySelectorAll("[data-line]").length;
      expect(mountedAt560).toBeGreaterThan(mountedAt160);

      // Hidden/parked tab (height 0) -> must NOT collapse mounted window!
      scrollerHeight = 0;
      fireResize([{ target: scroller, contentRect: { width: 0, height: 0 } }]);
      expect(mount.querySelectorAll("[data-line]").length).toBe(mountedAt560);
    } finally {
      if (origOffsetHeight) Object.defineProperty(dom.window.HTMLElement.prototype, "offsetHeight", origOffsetHeight);
      if (origClientHeight) Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", origClientHeight);
    }
  });

  test("SlidingIndicator writes geometry in Phase 2 (no Phase-1 thrash) and ignores 0x0 hidden-tab deliveries", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let tabBox = { x: 10, y: 4, w: 80, h: 24 };
    const origRect = dom.window.HTMLElement.prototype.getBoundingClientRect;
    dom.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
      if (this.classList.contains("slide-host")) {
        return { x: 0, y: 0, left: 0, top: 0, width: 200, height: 32, right: 200, bottom: 32, toJSON() {} } as DOMRect;
      }
      if (this.getAttribute("aria-selected") === "true") {
        return {
          x: tabBox.x,
          y: tabBox.y,
          left: tabBox.x,
          top: tabBox.y,
          width: tabBox.w,
          height: tabBox.h,
          right: tabBox.x + tabBox.w,
          bottom: tabBox.y + tabBox.h,
          toJSON() {},
        } as DOMRect;
      }
      return origRect.call(this);
    };

    try {
      act(() => {
        activeRoot!.render(
          <div className="slide-host">
            <SlidingIndicator selected={0} look="pill" />
            <button type="button" role="tab" aria-selected="true">
              Tab A
            </button>
          </div>,
        );
      });

      const host = mount.querySelector<HTMLElement>(".slide-host")!;
      const mark = mount.querySelector<HTMLElement>(".ui-slide-indicator")!;
      expect(mark.style.width).toBe("80px");

      // Sibling Phase-1 observer must see the OLD width (80px) before Phase-2 updates it to 120px!
      let widthSeenInPhase1 = "";
      const stopSibling = observeElementResize(host, () => {
        widthSeenInPhase1 = mark.style.width;
      });

      try {
        tabBox = { x: 10, y: 4, w: 120, h: 24 };
        fireResize([{ target: host, contentRect: { width: 260, height: 32 } }]);
        expect(widthSeenInPhase1).toBe("80px");
        expect(mark.style.width).toBe("120px");

        // Hidden/parked tab reports 0x0 -> indicator must NOT collapse to 0px!
        tabBox = { x: 0, y: 0, w: 0, h: 0 };
        fireResize([{ target: host, contentRect: { width: 0, height: 0 } }]);
        expect(mark.style.width).toBe("120px");
      } finally {
        stopSibling();
      }
    } finally {
      dom.window.HTMLElement.prototype.getBoundingClientRect = origRect;
    }
  });
});
