// l10n-allow-file: test fixture prompts, replies and tool calls, not shipped UI.
// Reproduces Leo's 2026-12-19 recording on the default TanStackTranscript scroller:
//   1. Expand "Working for"
//   2. Expand an inner thought / tool call (~540px, cached in virtualizer.itemSizeCache)
//   3. Collapse "Working for" (forgetting inner open disclosures via forgetInsideTurn; liveTailRoom holds the floor)
//   4. Re-open "Working for"
//
// Two bugs combined to teleport "Working for" ~400px down on re-open:
// - `useChatVirtualizer` kept stale `itemSizeCache` entries for rows removed when "Working for" collapsed.
// - `TanStackTranscript` wiped `liveTailFloor` to 0 on Render 1 whenever `naturalEnd >= liveTailFloor`
//   (from stale cached or overestimated heights), so when `measureElement` / ResizeObserver shrank the
//   collapsed inner row moments later, `liveTailRoom` stayed 0 and `scrollTop` clamped down.
import { afterAll, beforeEach, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});

const VIEWPORT = 600;
const measuredHeights = new Map<string, number>();
const observers = new Map<Element, Set<ResizeObserverCallback>>();

class TestResizeObserver {
  private readonly cb: ResizeObserverCallback;
  private readonly targets = new Set<Element>();
  constructor(cb: ResizeObserverCallback) {
    this.cb = cb;
  }
  observe(target: Element) {
    this.targets.add(target);
    let set = observers.get(target);
    if (!set) {
      set = new Set();
      observers.set(target, set);
    }
    set.add(this.cb);
    if ((target as HTMLElement).classList?.contains("acpmux-scroll")) {
      const entry = {
        target,
        contentRect: { width: 760, height: VIEWPORT, top: 0, left: 0, right: 760, bottom: VIEWPORT, x: 0, y: 0 },
        borderBoxSize: [{ inlineSize: 760, blockSize: VIEWPORT }],
        contentBoxSize: [{ inlineSize: 760, blockSize: VIEWPORT }],
        devicePixelContentBoxSize: [{ inlineSize: 760, blockSize: VIEWPORT }],
      } as unknown as ResizeObserverEntry;
      this.cb([entry], this as unknown as ResizeObserver);
    }
  }
  unobserve(target: Element) {
    this.targets.delete(target);
    observers.get(target)?.delete(this.cb);
  }
  disconnect() {
    for (const t of this.targets) observers.get(t)?.delete(this.cb);
    this.targets.clear();
  }
}

const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  customElements: dom.window.customElements,
  Node: dom.window.Node,
  MutationObserver: dom.window.MutationObserver,
  IntersectionObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  ResizeObserver: TestResizeObserver,
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
(dom.window as unknown as Record<string, unknown>).ResizeObserver = TestResizeObserver;

const spacer = () => dom.window.document.querySelector<HTMLElement>(".acpmux-spacer");
const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
const spacerHeight = () => parseFloat(spacer()?.style.height || "0") || 0;

Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => VIEWPORT });
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });
Object.defineProperty(dom.window.HTMLElement.prototype, "scrollHeight", {
  configurable: true,
  get(this: HTMLElement) {
    if (this.classList?.contains("acpmux-scroll")) return Math.max(VIEWPORT, spacerHeight());
    return VIEWPORT;
  },
});

const offsets = new WeakMap<object, number>();
Object.defineProperty(dom.window.HTMLElement.prototype, "scrollTop", {
  configurable: true,
  get(this: HTMLElement) {
    const raw = offsets.get(this) ?? 0;
    if (this.classList?.contains("acpmux-scroll")) {
      const max = Math.max(0, spacerHeight() - VIEWPORT);
      return Math.max(0, Math.min(raw, max));
    }
    return raw;
  },
  set(this: HTMLElement, value: number) {
    if (this.classList?.contains("acpmux-scroll")) {
      const max = Math.max(0, spacerHeight() - VIEWPORT);
      offsets.set(this, Math.max(0, Math.min(value, max)));
    } else {
      offsets.set(this, value);
    }
  },
});

dom.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
  const row = this.closest<HTMLElement>(".acpmux-row");
  const at = row ? (Number.parseFloat(row.style.top) || 0) + (Number.parseFloat(row.style.marginTop) || 0) : 0;
  const thread = row?.closest<HTMLElement>(".acpmux-thread");
  const shift = thread ? Number.parseFloat(thread.style.top) || 0 : 0;
  const top = row ? at + shift - (scroller()?.scrollTop ?? 0) : 0;
  const id = row?.dataset.rowId;
  const height = id ? (measuredHeights.get(id) ?? 0) : this.classList?.contains("acpmux-scroll") ? VIEWPORT : 0;
  return {
    top,
    bottom: top + height,
    left: 0,
    right: 760,
    width: 760,
    height,
    x: 0,
    y: top,
    toJSON() {},
  } as DOMRect;
};
dom.window.HTMLElement.prototype.getClientRects = function (this: HTMLElement) {
  return [this.getBoundingClientRect()] as unknown as DOMRectList;
};

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");
const { tanStackVirtualEnabled } = await import("../src/agent-session/acpmux/list/listFlag");
const { turnView, WORKED } = await import("../src/agent-session/acpmux/conversation/turns");
const { resetPageScrollQuietForTests } = await import("../src/agent-session/acpmux/scrollQuiet");

beforeEach(() => {
  measuredHeights.clear();
  observers.clear();
  dom.window.document.body.innerHTML = "<div id=root></div>";
  resetPageScrollQuietForTests();
});

afterAll(async () => {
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
  tool: {
    id,
    title: `Read src/${id}.ts`,
    kind: "read",
    status: "completed",
    output: Array.from({ length: 18 }, (_, i) => `line ${i + 1}: ${id}`).join("\n"),
  },
});
const finishedTurn = (index: number) => [
  row(`t${index}-user`, "user", { text: `Question ${index}` }),
  row(`t${index}-run`, "activity", { items: Array.from({ length: 4 }, (_, step) => call(`t${index}-${step}`)) }),
  row(`t${index}-answer`, "assistant", { text: `Answer ${index}.\n\nSecond paragraph for realistic turn height.` }),
  row(`t${index}-end`, "turnSummary", { status: "completed", durationMs: 12_000, toolCount: 4 }),
];
const runningTail = () => [
  row("live-user", "user", { text: "Check the running turn collapse and reopen" }),
  row("live-run", "activity", {
    items: [
      { kind: "thought", text: "Thinking through the fold state machine across collapse and re-open." },
      call("live-0"),
    ],
  }),
  row("live-note", "assistant", { text: "Inspecting the fold transition.", assistantPhase: "commentary" }),
];

const reportRowHeight = async (baseId: string, height: number) => {
  const node = dom.window.document.querySelector<HTMLElement>(
    `[data-row-id="${baseId}"], [data-row-id="${baseId}:fold"]`,
  );
  expect(node).toBeTruthy();
  const actualId = node!.dataset.rowId!;
  measuredHeights.set(actualId, height);
  const cbs = observers.get(node!);
  expect(cbs?.size ?? 0).toBeGreaterThan(0);
  const entry = {
    target: node!,
    borderBoxSize: [{ blockSize: height, inlineSize: 760 }],
    contentRect: { height, width: 760, top: 0, left: 0, right: 760, bottom: height, x: 0, y: 0 },
  } as unknown as ResizeObserverEntry;
  await act(async () => {
    for (const cb of cbs!) cb([entry], {} as ResizeObserver);
  });
};

test("TanStackTranscript (default scroller): expand Working for -> expand inner thought -> collapse -> re-open never teleports scroll", async () => {
  // Confirm we are testing the default TanStackTranscript path (NOT TranscriptView).
  expect(tanStackVirtualEnabled()).toBe(true);

  const rows = [...Array.from({ length: 10 }, (_, i) => finishedTurn(i)).flat(), ...runningTail()];
  const root = createRoot(dom.window.document.getElementById("root")!);
  let expanded = new Set<string>();
  const render = () =>
    root.render(
      <VirtualTranscript
        rows={turnView(rows, expanded, { working: true })}
        sessionId="tanstack-reopen-session"
        working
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

  const workingBtn = () =>
    dom.window.document.querySelector<HTMLElement>(
      `[data-row-id="${WORKED}-live-user"] button.cv-worked__toggle, [data-row-id="${WORKED}-live-user"] button.cv-worked`,
    )!;

  try {
    await act(async () => render());
    expect(workingBtn()).toBeTruthy();

    // 1. Expand Working for
    await act(async () => workingBtn().click());
    expect(workingBtn().getAttribute("aria-expanded")).toBe("true");

    // 2. Expand inner thought/tool call (~540px tall) so virtualizer.itemSizeCache caches 540px for `live-run`
    await reportRowHeight("live-run", 540);
    const expandedSpacer = spacerHeight();

    // Position viewport so Working for is visible while scrollTop sits near the expanded bottom
    const targetScroll = Math.max(0, expandedSpacer - VIEWPORT - 20);
    await act(async () => {
      scroller().scrollTop = targetScroll;
      scroller().dispatchEvent(new dom.window.Event("scroll"));
    });
    const scrollBeforeCollapse = scroller().scrollTop;
    const topBeforeCollapse = workingBtn().getBoundingClientRect().top;

    // 3. Collapse Working for -> liveTailRoom holds the floor so Working for stays put under the cursor
    await act(async () => workingBtn().click());
    expect(workingBtn().getAttribute("aria-expanded")).toBe("false");
    expect(scroller().scrollTop).toBeCloseTo(scrollBeforeCollapse, 0);
    expect(workingBtn().getBoundingClientRect().top).toBeCloseTo(topBeforeCollapse, 0);

    // 4. Re-open Working for:
    //    Even if Render 1 transiently measures a taller pre-collapse height (540px, making nextLiveRoom -> 0)
    //    and ResizeObserver then shrinks `live-run` to its collapsed 90px height, `liveTailFloor` stays alive
    //    through the disclosure settle so `scrollTop` never clamps and Working for never teleports.
    const scrollBeforeReopen = scroller().scrollTop;
    const topBeforeReopen = workingBtn().getBoundingClientRect().top;
    await act(async () => workingBtn().click());
    expect(workingBtn().getAttribute("aria-expanded")).toBe("true");

    // Simulate post-commit ResizeObserver reporting the collapsed 90px height of `live-run`
    await reportRowHeight("live-run", 90);

    // Zero teleport: scrollTop and Working for's viewport top stay anchored where clicked
    expect(scroller().scrollTop).toBeCloseTo(scrollBeforeReopen, 0);
    expect(workingBtn().getBoundingClientRect().top).toBeCloseTo(topBeforeReopen, 0);

    // Subsequent streaming render keeps Working for anchored with liveTailRoom intact
    await act(async () => render());
    expect(scroller().scrollTop).toBeCloseTo(scrollBeforeReopen, 0);
    expect(workingBtn().getBoundingClientRect().top).toBeCloseTo(topBeforeReopen, 0);
  } finally {
    await act(async () => root.unmount());
  }
});
