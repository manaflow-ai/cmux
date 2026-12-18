// l10n-allow-file: fixture transcript text, never shipped UI.
// Regression tests for zero-blink / zero-remount continuity on New Tab -> Agent Chat transitions:
// 1. TanStackTranscript never flashes data-pending-scroll (visibility: hidden) on the initial
//    sessionless prompt paint when leaving New Tab, nor when session/new resolves (undefined -> sessionId).
// 2. TanStackTranscript preserves the exact mounted DOM row element across undefined -> sessionId
//    (zero unmount/remount, zero virtualizer itemKeyVersion churn).
// 3. Real chat-to-chat switches (sessionA -> sessionB) and opening an existing chat directly from
//    an empty New Tab (rows=[] under undefined -> existing session) still run normal cold-open positioning.
import { afterAll, afterEach, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
let vis: DocumentVisibilityState = "visible";
Object.defineProperty(dom.window.document, "visibilityState", {
  configurable: true,
  get: () => vis,
});

let viewportHeight = 600;
const resizeCallbacks: (() => void)[] = [];
const offsets = new WeakMap<object, number>();
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });
Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", {
  configurable: true,
  get: () => viewportHeight,
});
Object.defineProperty(dom.window.HTMLElement.prototype, "scrollHeight", {
  configurable: true,
  get(this: HTMLElement) {
    const spacer = this.querySelector?.<HTMLElement>(":scope > .acpmux-spacer");
    const height = spacer ? parseFloat(spacer.style.height) : NaN;
    return Number.isFinite(height) ? Math.round(height) : viewportHeight;
  },
});
Object.defineProperty(dom.window.HTMLElement.prototype, "scrollTop", {
  configurable: true,
  get(this: object) {
    return offsets.get(this) ?? 0;
  },
  set(this: HTMLElement, value: number) {
    if (viewportHeight <= 0) {
      offsets.set(this, 0);
      return;
    }
    const max = Math.max(0, this.scrollHeight - viewportHeight);
    offsets.set(this, Math.max(0, Math.min(Math.floor(value), max)));
  },
});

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
  CustomEvent: dom.window.CustomEvent,
  matchMedia: (query: string) => ({ matches: query.includes("reduce"), media: query }),
  IntersectionObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  ResizeObserver: class {
    private cb: () => void;
    constructor(cb: () => void) {
      this.cb = cb;
      resizeCallbacks.push(cb);
    }
    observe() {}
    unobserve() {}
    disconnect() {
      const idx = resizeCallbacks.indexOf(this.cb);
      if (idx >= 0) resizeCallbacks.splice(idx, 1);
    }
  },
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { turnView } = await import("../src/agent-session/acpmux/conversation/turns");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");

afterEach(() => {
  vis = "visible";
  viewportHeight = 600;
  resizeCallbacks.length = 0;
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

const row = (id: string, kind: string, text?: string): AcpmuxRow => ({ id, kind, text, version: 1, at: 1 });
const turnsOf = (count: number) =>
  Array.from({ length: count }, (_, index) => [
    row(`user-${index + 1}`, "user", `Question ${index + 1}`),
    row(`a-${index + 1}`, "assistant", `Answer ${index + 1}.\n\nSecond paragraph for realistic turn height.`),
    { ...row(`end-${index + 1}`, "turnSummary"), status: "completed", durationMs: 1_000 },
  ]).flat();

test("New Tab prompt submit and session adoption never flash data-pending-scroll or remount the prompt row", async () => {
  viewportHeight = 600;
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  const pendingScrollWrites: string[] = [];

  try {
    // Phase 0: Premounted parked under New Tab (empty rows, no sessionId).
    await act(async () =>
      root.render(
        <VirtualTranscript streams sessionId={undefined} rows={[]} onToggleActivity={() => {}} expanded={new Set()} />,
      ),
    );
    const scrollerEl = scroller();
    const origSetAttr = scrollerEl.setAttribute.bind(scrollerEl);
    scrollerEl.setAttribute = (name: string, value: string) => {
      if (name === "data-pending-scroll") pendingScrollWrites.push(value);
      return origSetAttr(name, value);
    };

    // Phase 1: User submits prompt from New Tab -> harnessSwitch.applySwitch sets placeholder
    // summary.sessionId === "" while session/new is in flight (`undefined -> ""`).
    const firstRows = turnView([row("local-prompt-1", "user", "Eliminate the transition blink")], new Set());
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          working
          sessionId=""
          rows={firstRows}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    expect(scrollerEl.hasAttribute("data-pending-scroll")).toBe(false);
    expect(pendingScrollWrites).toEqual([]);
    const promptNodeBefore = scrollerEl.querySelector<HTMLElement>('[data-row-id="local-prompt-1"]');
    expect(promptNodeBefore).not.toBeNull();

    // Phase 2: session/new resolves -> sessionId transitions undefined -> "sess-new-1".
    const adoptedRows = turnView(
      [
        row("local-prompt-1", "user", "Eliminate the transition blink"),
        row("a-stream-1", "assistant", "Working on it..."),
      ],
      new Set(),
    );
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          working
          sessionId="sess-new-1"
          rows={adoptedRows}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    // Zero data-pending-scroll flash (visibility: hidden) and the exact same DOM row stays mounted!
    expect(scrollerEl.hasAttribute("data-pending-scroll")).toBe(false);
    expect(pendingScrollWrites).toEqual([]);
    const promptNodeAfter = scrollerEl.querySelector<HTMLElement>('[data-row-id="local-prompt-1"]');
    expect(promptNodeAfter).toBe(promptNodeBefore);

    // Phase 3: Real chat-to-chat switch ("sess-new-1" -> "sess-existing-2") still positions cleanly at tail.
    const existingRows = turnView(turnsOf(20), new Set());
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId="sess-existing-2"
          rows={existingRows}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    expect(scrollerEl.hasAttribute("data-pending-scroll")).toBe(false);
    expect(scrollerEl.scrollTop).toBe(scrollerEl.scrollHeight - viewportHeight);
  } finally {
    await act(async () => root.unmount());
  }
});

test("clicking an existing chat directly from an empty New Tab still runs cold-open tail positioning", async () => {
  viewportHeight = 600;
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  try {
    // Parked under New Tab with no rows drawn under sessionId=undefined.
    await act(async () =>
      root.render(
        <VirtualTranscript streams sessionId={undefined} rows={[]} onToggleActivity={() => {}} expanded={new Set()} />,
      ),
    );
    // Open an existing 20-turn chat directly from New Tab.
    const existingRows = turnView(turnsOf(20), new Set());
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId="sess-existing-from-newtab"
          rows={existingRows}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    expect(scroller().hasAttribute("data-pending-scroll")).toBe(false);
    expect(scroller().scrollTop).toBe(scroller().scrollHeight - viewportHeight);
  } finally {
    await act(async () => root.unmount());
  }
});
