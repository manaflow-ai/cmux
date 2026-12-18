// Expanding a transcript row grows it downward in place: nothing above it moves, on any frame,
// in a live turn with room under it or after the turn ends (the expand-holds-above detector).
import { afterAll, afterEach, beforeEach, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { installJsdomScroller } from "./support/jsdomScroller";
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
  // Any other disclosure (thinking, an agent message, a diff) grows its row by a body once open.
  if (row.querySelector('[aria-expanded="true"]:not([aria-haspopup])'))
    return COLLAPSED_ROW_HEIGHT + EXPANDED_BODY_HEIGHT;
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
const { setChatDisplay, SEND_SCROLLS_TO_TOP_KEY } = await import("../src/agent-session/acpmux/chatDisplay");

// The live turn's viewport floor is the opt-in `agentPane.display.sendScrollsToTop` (off by default).
beforeEach(() => {
  setChatDisplay({ [SEND_SCROLLS_TO_TOP_KEY]: true });
});
afterEach(() => {
  observedEntries.length = 0;
  setChatDisplay({ [SEND_SCROLLS_TO_TOP_KEY]: false });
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

// Detector: expanding a row never moves what is above it (Leo, 2026-12-12: "this jolts for some
// reason. halfway, tool call, it's shifting on merely me clicking to expand the tool call that has
// ample room for it and the thinking thing below to grow?"). Every disclosure kind is opened in a
// live turn that has room under it (the turn's viewport floor), and the screen top of every row
// above it is sampled on each scroll write and each frame; a single sample off by more than half a
// pixel fails. The idle variant runs the same expands with the turn ended.
type Opener = {
  name: string;
  rows: (live: boolean) => AcpmuxRow[];
  toggle: (el: HTMLElement) => HTMLElement | null;
  /** Idle only: the ended turn stays folded under "Worked for" (the opener is that line). */
  keepsFold?: boolean;
  idleOnly?: boolean;
};

const history = (): AcpmuxRow[] =>
  Array.from({ length: 6 }, (_, i) => [
    row(`u-${i}`, "user", { text: `Prompt ${i}` }),
    row(`a-${i}`, "assistant", { text: `Answer ${i}.` }),
    row(`end-${i}`, "turnSummary", { status: "completed", durationMs: 1_000 }),
  ]).flat();

const toolRow = (id: string) =>
  row(id, "activity", {
    items: [
      {
        kind: "tool",
        text: "",
        tool: {
          id: `${id}-tool`,
          kind: "command",
          title: "Listed files",
          command: "rg --files | head -40",
          output: Array.from({ length: 20 }, (_, i) => `file_${i}.ts`).join("\n"),
          status: "completed",
          startedAt: 1_000,
          endedAt: 1_900,
        },
      },
    ],
  });

const openers: Opener[] = [
  {
    name: "tool call",
    rows: () => [toolRow("x-tool")],
    toggle: (el) => el.querySelector<HTMLElement>('button[data-tool-id="x-tool-tool"]'),
  },
  {
    name: "thinking",
    rows: () => [
      row("x-think", "activity", { items: [{ kind: "thought", text: "Thinking about the layout.\n".repeat(8) }] }),
      toolRow("x-after"),
    ],
    toggle: (el) =>
      el.querySelector<HTMLElement>('[data-row-id="x-think"] [aria-expanded="false"]:not([aria-haspopup])'),
  },
  {
    name: "Worked for line",
    rows: () => [toolRow("x-worked")],
    toggle: (el) => el.querySelector<HTMLElement>(`[data-row-id="${WORKED}-u-live"] button.cv-worked`),
    keepsFold: true,
    idleOnly: true,
  },
];

async function expandHoldsAbove(opener: Opener, live: boolean) {
  const base = history();
  const prompt = row("u-live", "user", { text: "Check the layout" });
  let source: AcpmuxRow[] = base;
  let rows: AcpmuxRow[] = turnView(base, new Set());
  let sends = 0;
  let working = false;
  // After the turn ends its steps fold under "Worked for"; the idle variant opens that first, as
  // a reader does, so the row is there to expand.
  let expanded = new Set<string>();
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  const render = () =>
    act(async () => {
      root.render(
        <VirtualTranscript
          streams
          working={working}
          sends={sends}
          sessionId={`expand-holds-${opener.name}-${live}`}
          rows={rows}
          expanded={expanded}
          onToggleActivity={(id) => {
            const next = new Set(expanded);
            if (next.has(id)) next.delete(id);
            else next.add(id);
            expanded = next;
            rows = turnView(source, expanded);
          }}
        />,
      );
    });
  try {
    await render();
    await act(async () => notifyResizes());
    // A send: the prompt lands in the commit that raises `sends`, so the turn owns a viewport floor.
    sends = 1;
    working = true;
    source = [...base, prompt, ...opener.rows(live)];
    rows = turnView(source, expanded);
    await render();
    await act(async () => notifyResizes());
    if (!live) {
      working = false;
      source = [...source, row("end-live", "turnSummary", { status: "completed", toolCount: 1, durationMs: 2_000 })];
      rows = turnView(source, expanded);
      await render();
      await act(async () => notifyResizes());
      if (!opener.keepsFold) {
        const worked = scroller().querySelector<HTMLElement>(`[data-row-id="${WORKED}-u-live"] button.cv-worked`);
        expect(worked).toBeTruthy();
        await act(async () => worked!.click());
        await render();
        await act(async () => notifyResizes());
      }
    }
    const el = scroller();
    const toggle = opener.toggle(el);
    if (!toggle)
      throw new Error(
        `no toggle for ${opener.name}: rows ${[...el.querySelectorAll<HTMLElement>(".acpmux-row")]
          .map(
            (r) =>
              `${r.dataset.rowId}[${[...r.querySelectorAll("[aria-expanded]")].map((t) => `${t.tagName}.${t.className}=${t.getAttribute("aria-expanded")}`).join(",")}]`,
          )
          .join(" ")}`,
      );
    const target = toggle!.closest<HTMLElement>(".acpmux-row")!;
    const above = () =>
      [...el.querySelectorAll<HTMLElement>(".acpmux-row")].filter(
        (r) => r !== target && px(r.style.top) < px(target.style.top),
      );
    const tops = () => [...above(), target].map((r) => [r.dataset.rowId ?? "", r.getBoundingClientRect().top] as const);
    const before = new Map(tops());
    expect(before.size).toBeGreaterThan(1);
    const moves: string[] = [];
    const sample = (when: string) => {
      for (const [id, top] of tops()) {
        const was = before.get(id);
        if (was !== undefined && Math.abs(top - was) > 0.5) moves.push(`${when}: ${id} ${was} -> ${top}`);
      }
    };
    const desc = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "scrollTop")!;
    Object.defineProperty(el, "scrollTop", {
      configurable: true,
      get: () => desc.get!.call(el),
      set: (value: number) => {
        desc.set!.call(el, value);
        sample("scroll write");
      },
    });
    try {
      await act(async () => toggle!.click());
      sample("click");
      for (let frame = 0; frame < 4; frame += 1) {
        await act(async () => {
          notifyResizes(target);
          const spacer = el.querySelector<HTMLElement>(":scope > .acpmux-spacer");
          if (spacer) notifyResizes(spacer);
        });
        await act(async () => new Promise((resolve) => dom.window.requestAnimationFrame(() => resolve(undefined))));
        sample(`frame ${frame}`);
      }
    } finally {
      delete (el as unknown as { scrollTop?: number }).scrollTop;
    }
    if (!opener.keepsFold) expect(heightOfRow(target)).toBeGreaterThan(COLLAPSED_ROW_HEIGHT);
    expect(moves).toEqual([]);
  } finally {
    await act(async () => root.unmount());
  }
}

for (const opener of openers) {
  if (!opener.idleOnly)
    test(`expand holds above: opening a ${opener.name} in a live turn with room below moves nothing above it`, () =>
      expandHoldsAbove(opener, true));
  test(`expand holds above: opening a ${opener.name} after the turn ends moves nothing above it`, () =>
    expandHoldsAbove(opener, false));
}
