// A row whose gap below changes while its own box keeps its height gets no ResizeObserver entry, so
// TanStack Virtual kept its cached size (box + the old gap) and every row under it stood that far off
// until something else resized it (Leo, 2026-12-12: "this thing sometimes has a gap for no reason and
// then it goes back down... this layout shift neesd to be fixed"): a failed turn's footer whose card
// goes, the row under a reply changing kind. The transcript re-measures such a row in the same commit,
// so the rows under it stand where a fresh mount of the same rows places them.
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { installJsdomScroller } from "./support/jsdomScroller";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=a></div><div id=b></div>", {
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
    for (let i = observedEntries.length - 1; i >= 0; i -= 1)
      if (observedEntries[i]!.target === target && observedEntries[i]!.cb === this.cb) observedEntries.splice(i, 1);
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
// Every row draws 40 px high whatever it holds: only gaps can move a row.
const ROW_HEIGHT = 40;
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => VIEW_WIDTH });
installJsdomScroller(dom.window as never, () => VIEW_HEIGHT);
const px = (value: string | undefined) => Number.parseFloat(value ?? "") || 0;
dom.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
  const view = this.closest<HTMLElement>(".acpmux-scroll");
  const row = this.classList.contains("acpmux-row") ? this : this.closest<HTMLElement>(".acpmux-row");
  if (this.classList.contains("acpmux-scroll"))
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
  if (row && view) {
    const top = px(row.style.top) - view.scrollTop;
    return {
      top,
      bottom: top + ROW_HEIGHT,
      height: ROW_HEIGHT,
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

const row = (id: string, kind: string, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at: 1,
  ...extra,
});
const history = (): AcpmuxRow[] =>
  Array.from({ length: 6 }, (_, i) => [
    row(`u-${i}`, "user", { text: `Prompt ${i}` }),
    row(`a-${i}`, "assistant", { text: `Answer ${i}.` }),
    row(`end-${i}`, "turnSummary", { status: "completed", durationMs: 1_000 }),
  ]).flat();
// The live turn: a reply, then its footer. Failed, the footer stands a block gap under the reply;
// once the turn ends well it hugs the reply. The reply itself never changes.
const live = (status: "failed" | "completed"): AcpmuxRow[] => [
  ...history(),
  row("u-live", "user", { text: "Rerun the macOS build" }),
  row("a-live", "assistant", { text: "Rerunning it now." }),
  row("end-live", "turnSummary", {
    version: status === "failed" ? 1 : 2,
    status,
    durationMs: 2_000,
    ...(status === "failed" ? { error: "API Error: 429 rate_limit_error" } : { text: "Done." }),
  }),
];

const topOf = (host: Element, id: string) => {
  const node = host.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${id}"]`);
  expect(node).toBeTruthy();
  return px(node!.style.top);
};
const gapUnder = (host: Element) => topOf(host, "end-live") - (topOf(host, "a-live") + ROW_HEIGHT);

async function mount(id: string, rows: AcpmuxRow[]) {
  const host = dom.window.document.getElementById(id)!;
  const root = createRoot(host);
  const render = (next: AcpmuxRow[]) =>
    root.render(
      <VirtualTranscript
        streams
        working
        sessionId={`gap-${id}`}
        rows={next}
        expanded={new Set()}
        onToggleActivity={() => {}}
      />,
    );
  await act(async () => render(rows));
  await act(async () => notifyResizes());
  return { host, root, render };
}

test("a row whose gap below changes, its box unchanged, moves the rows under it at once", async () => {
  const fresh = await mount("b", live("completed"));
  const want = gapUnder(fresh.host);
  await act(async () => fresh.root.unmount());

  const list = await mount("a", live("failed"));
  const failedGap = gapUnder(list.host);
  // The two states stand different gaps, or this test proves nothing.
  expect(failedGap).not.toBe(want);
  // The footer changes; the reply over it keeps its box, so no ResizeObserver entry comes for it.
  await act(async () => list.render(live("completed")));
  expect(gapUnder(list.host)).toBe(want);
  await act(async () => list.root.unmount());
});
