// Regression tests for opening/closing disclosures at the bottom of TanStackTranscript:
// - Opening a tool call (CommandRow / useAnchoredCollapse) while at the bottom (including after
//   scrolling up and back down to re-engage follow) keeps scrollTop on its exact pixel on every
//   frame: neither TanStack Virtual's end-anchor (`scrollEndThreshold`) nor the follow layout effect
//   / ResizeObserver jumps scrollTop down to the bottom of the newly expanded body before snapping back.
// - Closing a disclosure while pinned at the very bottom keeps follow pinned to the shorter end.
// - Opening "Worked for" at the bottom while following also keeps the clicked line put.
import { afterAll, afterEach, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { ANCHORED_COLLAPSE_EVENT } from "../src/agent-session/acpmux/conversation/foldAnchor";
import { installJsdomScroller, scrollerEnd } from "./support/jsdomScroller";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;

type ObservedEntry = { target: Element; cb: ResizeObserverCallback };
const observedEntries: ObservedEntry[] = [];

class MockResizeObserver {
  private cb: ResizeObserverCallback;
  private targets = new Set<Element>();
  constructor(cb: ResizeObserverCallback) {
    this.cb = cb;
  }
  observe(target: Element) {
    if (this.targets.has(target)) return;
    this.targets.add(target);
    observedEntries.push({ target, cb: this.cb });
  }
  unobserve(target: Element) {
    this.targets.delete(target);
    for (let i = observedEntries.length - 1; i >= 0; i -= 1) {
      if (observedEntries[i]!.target === target && observedEntries[i]!.cb === this.cb) {
        observedEntries.splice(i, 1);
      }
    }
  }
  disconnect() {
    for (const target of this.targets) this.unobserve(target);
  }
}
(dom.window as unknown as { ResizeObserver: typeof MockResizeObserver }).ResizeObserver = MockResizeObserver;

const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  customElements: dom.window.customElements,
  Node: dom.window.Node,
  MutationObserver: dom.window.MutationObserver,
  WheelEvent: dom.window.WheelEvent,
  KeyboardEvent: dom.window.KeyboardEvent,
  PointerEvent: dom.window.MouseEvent,
  CustomEvent: dom.window.CustomEvent,
  matchMedia: (query: string) => ({ matches: query.includes("reduce"), media: query }),
  IntersectionObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  ResizeObserver: MockResizeObserver,
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const VIEW_HEIGHT = 600;
const VIEW_WIDTH = 760;
const COLLAPSED_ROW_HEIGHT = 40;
const EXPANDED_BODY_HEIGHT = 320;

Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", {
  configurable: true,
  get: () => VIEW_WIDTH,
});
installJsdomScroller(dom.window as never, () => VIEW_HEIGHT);

const px = (value: string | undefined) => Number.parseFloat(value ?? "") || 0;
const heightOfRow = (row: HTMLElement): number => {
  const openFold = row.querySelector<HTMLElement>('.cv-fold[data-open="true"]');
  const expandedWorked = row.querySelector<HTMLElement>('button.cv-worked[aria-expanded="true"]');
  if (openFold) return COLLAPSED_ROW_HEIGHT + EXPANDED_BODY_HEIGHT;
  if (expandedWorked) return COLLAPSED_ROW_HEIGHT + 40;
  return COLLAPSED_ROW_HEIGHT;
};

dom.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
  if (this.classList.contains("acpmux-scroll")) {
    return {
      top: 0,
      bottom: VIEW_HEIGHT,
      height: VIEW_HEIGHT,
      left: 0,
      right: VIEW_WIDTH,
      width: VIEW_WIDTH,
      x: 0,
      y: 0,
      toJSON() {},
    } as DOMRect;
  }
  const row = this.classList.contains("acpmux-row") ? this : this.closest<HTMLElement>(".acpmux-row");
  const view = this.closest<HTMLElement>(".acpmux-scroll");
  if (row && view) {
    const h = heightOfRow(row);
    const top = px(row.style.top) - view.scrollTop;
    return {
      top,
      bottom: top + h,
      height: h,
      left: 0,
      right: VIEW_WIDTH,
      width: VIEW_WIDTH,
      x: 0,
      y: top,
      toJSON() {},
    } as DOMRect;
  }
  return { top: 0, bottom: 0, height: 0, left: 0, right: 0, width: 0, x: 0, y: 0, toJSON() {} } as DOMRect;
};

function notifyResizes(target?: Element) {
  const snapshot = [...observedEntries];
  for (const entry of snapshot) {
    if (target && entry.target !== target && !entry.target.contains(target)) continue;
    if (!entry.target.isConnected) continue;
    const rect = entry.target.getBoundingClientRect();
    const roEntry = {
      target: entry.target,
      contentRect: rect,
      borderBoxSize: [{ blockSize: rect.height, inlineSize: rect.width }],
      contentBoxSize: [{ blockSize: rect.height, inlineSize: rect.width }],
      devicePixelContentBoxSize: [],
    } as unknown as ResizeObserverEntry;
    entry.cb([roEntry], {} as ResizeObserver);
  }
}

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { turnView, WORKED } = await import("../src/agent-session/acpmux/conversation/turns");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");

afterEach(() => {
  observedEntries.length = 0;
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

const row = (id: string, kind: string, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at: 1,
  ...extra,
});

function buildLiveToolTranscript(): AcpmuxRow[] {
  const history = Array.from({ length: 18 }, (_, i) => [
    row(`u-${i}`, "user", { text: `Prompt ${i}` }),
    row(`a-${i}`, "assistant", { text: `Answer ${i} with enough content to fill the transcript.` }),
    row(`end-${i}`, "turnSummary", { status: "completed", durationMs: 1_000 }),
  ]).flat();
  const cmdRow = row("live-cmd-row", "activity", {
    items: [
      {
        kind: "tool",
        text: "",
        tool: {
          id: "listed-cmd-1",
          kind: "command",
          title: "Listed Packages/macOS/CmuxNext",
          command: "rg --files Packages/macOS/CmuxNext | head -260",
          output: Array.from({ length: 20 }, (_, i) => `Packages/macOS/CmuxNext/CEFShim/src/file_${i}.h`).join("\n"),
          status: "completed",
          startedAt: 1_000,
          endedAt: 1_914,
        },
      },
    ],
  });
  return turnView([...history, row("u-live", "user", { text: "Check Chromium" }), cmdRow], new Set());
}

test("scrolling to bottom and opening a tool call at the bottom never jumps scrollTop down", async () => {
  const rows = buildLiveToolTranscript();
  let following = true;
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;

  try {
    await act(async () => {
      root.render(
        <VirtualTranscript
          streams
          working
          sessionId="bottom-tool-open"
          rows={rows}
          expanded={new Set()}
          onToggleActivity={() => {}}
          onFollowingChange={(value) => {
            following = value;
          }}
        />,
      );
    });
    await act(async () => {
      notifyResizes();
    });

    const el = scroller();
    expect(following).toBe(true);
    expect(el.scrollTop).toBe(scrollerEnd(el));

    // Scroll up and scroll back down to the bottom (matching the screen recording's repro).
    await act(async () => {
      el.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -120, bubbles: true }));
      el.scrollTop = Math.max(0, el.scrollTop - 120);
      el.dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(following).toBe(false);

    await act(async () => {
      el.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: 160, bubbles: true }));
      el.scrollTop = scrollerEnd(el);
      el.dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(following).toBe(true);

    const beforeTop = el.scrollTop;
    const beforeEnd = scrollerEnd(el);
    const toggle = el.querySelector<HTMLButtonElement>('button[data-tool-id="listed-cmd-1"]')!;
    expect(toggle).toBeTruthy();
    expect(toggle.getAttribute("aria-expanded")).toBe("false");

    // Spy on every scrollTop write and ANCHORED_COLLAPSE_EVENT handling during the open.
    const observedScrollTops: number[] = [];
    const desc = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "scrollTop")!;
    Object.defineProperty(el, "scrollTop", {
      configurable: true,
      get: () => desc.get!.call(el),
      set: (value: number) => {
        desc.set!.call(el, value);
        observedScrollTops.push(desc.get!.call(el));
      },
    });
    let collapsePrevented = false;
    const onCollapseCheck = (event: Event) => {
      collapsePrevented = event.defaultPrevented;
    };
    el.parentElement!.addEventListener(ANCHORED_COLLAPSE_EVENT, onCollapseCheck);

    // Click to open the tool call at the bottom, then fire ResizeObservers as the browser does.
    await act(async () => {
      toggle.click();
    });
    const cmdRowNode = toggle.closest<HTMLElement>(".acpmux-row")!;
    await act(async () => {
      notifyResizes(cmdRowNode);
      notifyResizes(el.querySelector<HTMLElement>(":scope > .acpmux-spacer")!);
    });
    // Leftover downward momentum tick right after the click must not re-arm follow.
    await act(async () => {
      el.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: 8, bubbles: true }));
    });
    await act(async () => {
      notifyResizes(cmdRowNode);
    });

    expect(toggle.getAttribute("aria-expanded")).toBe("true");
    expect(collapsePrevented).toBe(true);
    expect(following).toBe(false);
    expect(scrollerEnd(el)).toBeGreaterThan(beforeEnd + 100);
    expect(el.scrollTop).toBe(beforeTop);
    // Crucially: scrollTop must NEVER have jumped past beforeTop on any intermediate frame!
    for (const written of observedScrollTops) {
      expect(written).toBeLessThanOrEqual(beforeTop + 1);
    }

    el.parentElement!.removeEventListener(ANCHORED_COLLAPSE_EVENT, onCollapseCheck);
    delete (el as unknown as { scrollTop?: number }).scrollTop;

    // Closing the same tool call (without scrolling down) keeps scrollTop steady and removes the extra height.
    await act(async () => {
      toggle.click();
    });
    await act(async () => {
      notifyResizes(cmdRowNode);
      notifyResizes(el.querySelector<HTMLElement>(":scope > .acpmux-spacer")!);
    });
    expect(toggle.getAttribute("aria-expanded")).toBe("false");
    expect(el.scrollTop).toBe(beforeTop);
  } finally {
    await act(async () => root.unmount());
  }
});

test("closing a tool call while pinned at the very bottom keeps follow pinned to the shorter end", async () => {
  const rows = buildLiveToolTranscript();
  let following = true;
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;

  try {
    await act(async () => {
      root.render(
        <VirtualTranscript
          streams
          sessionId="bottom-tool-close"
          rows={rows}
          expanded={new Set()}
          onToggleActivity={() => {}}
          onFollowingChange={(value) => {
            following = value;
          }}
        />,
      );
    });
    await act(async () => notifyResizes());

    const el = scroller();
    const toggle = el.querySelector<HTMLButtonElement>('button[data-tool-id="listed-cmd-1"]')!;
    const cmdRowNode = toggle.closest<HTMLElement>(".acpmux-row")!;

    // Open, then scroll all the way to the bottom of the expanded output to re-engage follow.
    await act(async () => toggle.click());
    await act(async () => notifyResizes(cmdRowNode));
    await act(async () => {
      el.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: 400, bubbles: true }));
      el.scrollTop = scrollerEnd(el);
      el.dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(following).toBe(true);
    const expandedEnd = scrollerEnd(el);
    expect(el.scrollTop).toBe(expandedEnd);

    // Close while at the very bottom: follow stays true and scrollTop lands at the new shorter end.
    await act(async () => toggle.click());
    await act(async () => {
      notifyResizes(cmdRowNode);
      notifyResizes(el.querySelector<HTMLElement>(":scope > .acpmux-spacer")!);
    });
    expect(toggle.getAttribute("aria-expanded")).toBe("false");
    expect(following).toBe(true);
    expect(scrollerEnd(el)).toBeLessThan(expandedEnd - 100);
    expect(el.scrollTop).toBe(scrollerEnd(el));
  } finally {
    await act(async () => root.unmount());
  }
});

test("opening Worked for at the bottom while following keeps scrollTop steady", async () => {
  const base = Array.from({ length: 14 }, (_, i) => [
    row(`u-${i}`, "user", { text: `Prompt ${i}` }),
    row(`act-${i}`, "activity", {
      items: [
        { kind: "tool", text: "", tool: { id: `t-${i}`, kind: "read", title: `Read a-${i}.ts`, status: "completed" } },
      ],
    }),
    row(`a-${i}`, "assistant", { text: `Answer ${i}.` }),
    row(`end-${i}`, "turnSummary", { status: "completed", toolCount: 1, durationMs: 1_000 }),
  ]).flat();
  let expanded = new Set<string>();
  let following = true;
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  const render = () =>
    act(async () => {
      root.render(
        <VirtualTranscript
          streams
          sessionId="bottom-worked-open"
          rows={turnView(base, expanded)}
          expanded={expanded}
          onToggleActivity={(id) => {
            const next = new Set(expanded);
            if (next.has(id)) next.delete(id);
            else next.add(id);
            expanded = next;
          }}
          onFollowingChange={(value) => {
            following = value;
          }}
        />,
      );
    });

  try {
    await render();
    await act(async () => notifyResizes());
    const el = scroller();
    expect(following).toBe(true);
    const beforeTop = el.scrollTop;
    const workedId = `${WORKED}-u-13`;
    const btn = el.querySelector<HTMLButtonElement>(`[data-row-id="${workedId}"] button.cv-worked`)!;
    expect(btn).toBeTruthy();

    await act(async () => btn.click());
    await render();
    await act(async () => notifyResizes());

    expect(following).toBe(false);
    expect(el.scrollTop).toBe(beforeTop);
  } finally {
    await act(async () => root.unmount());
  }
});
