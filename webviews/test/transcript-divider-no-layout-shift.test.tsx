// l10n-allow-file: fixture text for TanStackTranscript divider no-layout-shift test, not shipped UI.
// End-to-end DOM check on TanStackTranscript: inserting, combining, or removing DateLine
// ("Today 7:02 PM") and SinceDivider ("new line") shifts no content row by even 1px, and
// consecutive zero-height dividers share the real gap above the next content row.
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { SINCE_DIVIDER, type AcpmuxRow } from "../src/agent-session/acpmux/model";
import { DATE } from "../src/agent-session/acpmux/conversation/turns";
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
      if (observedEntries[i]!.target === target && observedEntries[i]!.cb === this.cb) observedEntries.splice(i, 1);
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

const viewportHeight = 600;
const viewportWidth = 760;
const ROW_HEIGHT = 44;
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", {
  configurable: true,
  get: () => viewportWidth,
});
installJsdomScroller(dom.window as never, () => viewportHeight);
const px = (value: string | undefined) => Number.parseFloat(value ?? "") || 0;
dom.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
  const view = this.closest<HTMLElement>(".acpmux-scroll");
  const row = this.classList.contains("acpmux-row") ? this : this.closest<HTMLElement>(".acpmux-row");
  if (this.classList.contains("acpmux-scroll")) {
    return {
      top: 0,
      bottom: viewportHeight,
      height: viewportHeight,
      left: 0,
      right: viewportWidth,
      width: viewportWidth,
      x: 0,
      y: 0,
      toJSON() {},
    } as DOMRect;
  }
  if (row && view) {
    const isZeroOverlay =
      row.classList.contains("acpmux-date") ||
      (row.classList.contains("acpmux-sinceDivider") && !row.querySelector(".cv-since[data-recap]"));
    const height = isZeroOverlay ? 0 : ROW_HEIGHT;
    const top = px(row.style.top) - view.scrollTop;
    return {
      top,
      bottom: top + height,
      height,
      left: 0,
      right: viewportWidth,
      width: viewportWidth,
      x: 0,
      y: top,
      toJSON() {},
    } as DOMRect;
  }
  return { top: 0, bottom: 0, height: 0, left: 0, right: 0, width: 0, x: 0, y: 0, toJSON() {} } as DOMRect;
};

function notifyResizes() {
  for (const entry of [...observedEntries]) {
    if (!entry.target.isConnected) continue;
    const rect = entry.target.getBoundingClientRect();
    entry.cb(
      [
        {
          target: entry.target,
          contentRect: rect,
          borderBoxSize: [{ blockSize: rect.height, inlineSize: rect.width }],
          contentBoxSize: [{ blockSize: rect.height, inlineSize: rect.width }],
          devicePixelContentBoxSize: [],
        } as unknown as ResizeObserverEntry,
      ],
      {} as ResizeObserver,
    );
  }
}

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

const BASE_AT = Date.UTC(2026, 11, 11, 19, 0, 0);
const makeRow = (id: string, kind: string, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at: BASE_AT,
  ...extra,
});

const baseRows = (): AcpmuxRow[] => [
  makeRow("u1", "user", { text: "First prompt", at: BASE_AT }),
  makeRow("a1", "assistant", { text: "First answer with a couple of sentences.", at: BASE_AT + 2_000 }),
  makeRow("f1", "turnSummary", { status: "completed", text: "12s", durationMs: 12_000, at: BASE_AT + 3_000 }),
  makeRow("u2", "user", { text: "Second prompt after an hour", at: BASE_AT + 2 * 36e5 }),
  makeRow("a2", "assistant", { text: "Second answer.", at: BASE_AT + 2 * 36e5 + 2_000 }),
  makeRow("f2", "turnSummary", { status: "completed", text: "8s", durationMs: 8_000, at: BASE_AT + 2 * 36e5 + 3_000 }),
];

const rowTops = (container: HTMLElement, ids: readonly string[]) => {
  const tops: Record<string, number> = {};
  for (const id of ids) {
    const node = container.querySelector<HTMLElement>(`article.acpmux-row[data-row-id="${id}"]`);
    expect(node, `missing row ${id}`).not.toBeNull();
    tops[id] = parseFloat(node!.style.top) + (parseFloat(node!.style.marginTop) || 0);
  }
  return tops;
};

test("TanStackTranscript: inserting, combining, and removing DateLine and SinceDivider shifts zero content rows", async () => {
  const container = document.getElementById("root")!;
  const root = createRoot(container);
  const plain = baseRows();
  const contentIds = plain.map((row) => row.id);
  const noop = () => {};

  const renderRows = async (rows: AcpmuxRow[], sinceKey?: string) => {
    await act(async () => {
      root.render(
        <VirtualTranscript
          sessionId="divider-shift-test"
          rows={rows}
          expanded={new Set()}
          onToggleActivity={noop}
          sinceKey={sinceKey}
          onJumpToSince={noop}
        />,
      );
    });
  };

  try {
    await renderRows(plain);
    // Fire ResizeObserver so every row's real measured height + gapBelow is cached in itemSizeCache.
    await act(async () => notifyResizes());
    const baseline = rowTops(container, contentIds);
    // Confirm ResizeObserver measurements populated real row spacing (u2 stands below f1 + ROW_HEIGHT).
    expect(baseline.u2! - baseline.f1!).toBeGreaterThan(ROW_HEIGHT);

    // 1. DateLine appears at index 0 (e.g. first turn crosses 1 hour old).
    const topDate: AcpmuxRow = makeRow("date-u1", DATE, { at: BASE_AT });
    await renderRows([topDate, ...plain]);
    expect(rowTops(container, contentIds)).toEqual(baseline);
    const topDateEl = container.querySelector<HTMLElement>('article.acpmux-row[data-row-id="date-u1"]');
    expect(topDateEl).not.toBeNull();
    expect(topDateEl!.getAttribute("data-date-edge")).toBe("top");
    expect(topDateEl!.style.getPropertyValue("--cv-date-gap")).toBe("0px");

    // 2. DateLine + SinceDivider both appear at the turn 1 -> turn 2 boundary.
    const midDate: AcpmuxRow = makeRow("date-u2", DATE, { at: BASE_AT + 2 * 36e5 });
    const midSince: AcpmuxRow = makeRow(SINCE_DIVIDER, SINCE_DIVIDER, {
      at: BASE_AT + 10_000,
      since: { key: "divider-shift-test:41", seq: 41, turns: 1 },
    });
    await renderRows([topDate, ...plain.slice(0, 3), midSince, midDate, ...plain.slice(3)], "divider-shift-test:41");
    expect(rowTops(container, contentIds)).toEqual(baseline);
    await act(async () => notifyResizes());
    expect(rowTops(container, contentIds)).toEqual(baseline);

    // Both consecutive zero-height dividers receive the real 32px turn gap (neither reads 0px from the other).
    const sinceEl = container.querySelector<HTMLElement>(`article.acpmux-row[data-row-id="${SINCE_DIVIDER}"]`);
    const midDateEl = container.querySelector<HTMLElement>('article.acpmux-row[data-row-id="date-u2"]');
    expect(sinceEl).not.toBeNull();
    expect(midDateEl).not.toBeNull();
    expect(parseFloat(sinceEl!.style.getPropertyValue("--cv-since-gap"))).toBeGreaterThan(0);
    expect(midDateEl!.style.getPropertyValue("--cv-date-gap")).toBe(sinceEl!.style.getPropertyValue("--cv-since-gap"));
    expect(midDateEl!.getAttribute("data-date-edge")).toBeNull();

    // 3. Remove both dividers: every content row stays at the exact baseline pixel (no gap collapse).
    await renderRows(plain);
    expect(rowTops(container, contentIds)).toEqual(baseline);
  } finally {
    await act(async () => root.unmount());
  }
});
