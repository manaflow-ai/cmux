// Regression tests for cold-opened chats rendering blank until a tab switch:
// 1. Cold open while visibilityState="hidden" and clientHeight=0 clears data-pending-scroll as soon
//    as the pane becomes visible/sized, even when its height matches the cached lastBox height.
// 2. Cold open where el.scrollTop clamps to 0 before spacer layout keeps TanStack Virtual synced to
//    the actual scrollTop (never mounting rows offscreen) and settles at latest once layout resolves.
// 3. Adopted spare whose premounted transcript released its rows while hidden restores rows on
//    adoption/sessionId assignment without waiting for a tab switch.
// 4. Direct client cold open while document.visibilityState="hidden" emits the attached snapshot
//    instead of swallowing it in hiddenEmit.
import { afterAll, afterEach, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import type { EventRecord } from "../src/agent-session/acpmux/eventRecord";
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
let clampToZero = false;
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
    if (clampToZero) return viewportHeight;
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
    if (clampToZero || viewportHeight <= 0) {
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
const { createWarmTabRetentionTimer, setHiddenReleasePolicy } =
  await import("../src/agent-session/acpmux/transcript/hiddenReleasePolicy");

afterEach(() => {
  vis = "visible";
  viewportHeight = 600;
  clampToZero = false;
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

test("cold open while hidden with 0px height clears data-pending-scroll on show even when height matches lastBox", async () => {
  vis = "hidden";
  viewportHeight = 0;
  const rows = turnView(turnsOf(16), new Set());
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  try {
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId="cold-hidden-zero"
          rows={rows}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    expect(scroller().hasAttribute("data-pending-scroll")).toBe(true);

    // Tab becomes visible at 600px (same height as lastBox default!): data-pending-scroll must clear.
    vis = "visible";
    viewportHeight = 600;
    await act(async () => {
      dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
      for (const cb of resizeCallbacks.slice()) cb();
    });
    expect(scroller().hasAttribute("data-pending-scroll")).toBe(false);
    expect(scroller().querySelectorAll(".acpmux-row").length).toBeGreaterThan(0);
    expect(scroller().scrollTop).toBe(scroller().scrollHeight - viewportHeight);
  } finally {
    await act(async () => root.unmount());
  }
});

test("cold open where scrollTop clamps to 0 before spacer layout never leaves mounted rows offscreen", async () => {
  clampToZero = true;
  viewportHeight = 600;
  const rows = turnView(turnsOf(24), new Set());
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  try {
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId="cold-clamped"
          rows={rows}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    expect(scroller().hasAttribute("data-pending-scroll")).toBe(false);
    // While clamped at scrollTop=0, visible rows near top (y=0..600) are mounted — never blank.
    const mountedWhileClamped = [...scroller().querySelectorAll<HTMLElement>(".acpmux-row")];
    expect(mountedWhileClamped.length).toBeGreaterThan(0);
    expect(mountedWhileClamped.some((node) => node.dataset.rowId === "user-1")).toBe(true);

    // Once spacer layout resolves and ResizeObserver fires, scroller settles at latest and mounts tail rows.
    clampToZero = false;
    await act(async () => {
      for (const cb of resizeCallbacks.slice()) cb();
    });
    expect(scroller().scrollTop).toBe(scroller().scrollHeight - viewportHeight);
    const mountedAtEnd = [...scroller().querySelectorAll<HTMLElement>(".acpmux-row")];
    expect(mountedAtEnd.some((node) => node.dataset.rowId === "user-24")).toBe(true);
  } finally {
    await act(async () => root.unmount());
  }
});

test("premounted spare transcript that released rows while hidden restores immediately on session adoption", async () => {
  const rows = turnView(turnsOf(12), new Set());
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  const restorePolicy = setHiddenReleasePolicy(dom.window.document, {
    retentionMs: 0,
    timer: createWarmTabRetentionTimer(dom.window as unknown as Window),
  });
  try {
    // Premount as parked spare (no sessionId yet) and hide it so useHiddenRelease sets released=true.
    await act(async () =>
      root.render(
        <VirtualTranscript streams sessionId={undefined} rows={[]} onToggleActivity={() => {}} expanded={new Set()} />,
      ),
    );
    vis = "hidden";
    await act(async () => {
      dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
      await new Promise((r) => setTimeout(r, 0));
    });
    expect(scroller().hasAttribute("data-rows-released")).toBe(true);

    // Adopt into a cold chat without a fresh visibilitychange: rows must mount and show immediately.
    await act(async () => {
      dom.window.dispatchEvent(
        new dom.window.CustomEvent("acpmux-session-adopt", { detail: { sessionId: "adopted-1" } }),
      );
      root.render(
        <VirtualTranscript
          streams
          sessionId="adopted-1"
          rows={rows}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      );
    });
    expect(scroller().hasAttribute("data-rows-released")).toBe(false);
    expect(scroller().hasAttribute("data-pending-scroll")).toBe(false);
    expect(scroller().querySelectorAll(".acpmux-row").length).toBeGreaterThan(0);
  } finally {
    restorePolicy();
    await act(async () => root.unmount());
  }
});

test("direct client delivers the initial attached snapshot even while visibilityState is hidden", async () => {
  vis = "hidden";
  const { AcpmuxDirectClient } = await import("../src/agent-session/acpmux/direct");
  const { MockAcpmuxSocket, mockHost } = await import("../src/agent-session/acpmux/mock");
  const sessionId = "hidden-cold-chat";
  const summary = {
    sessionId,
    harness: "claude",
    title: "Hidden cold",
    cwd: "/tmp",
    createdAt: 1,
    updatedAt: 10,
    lastSeq: 2,
  };
  const events: EventRecord[] = [
    { sessionId, seq: 1, at: 1_700_000_001_000, dir: "mux", kind: "user_message", msg: { text: "Hello cold chat" } },
    { sessionId, seq: 2, at: 1_700_000_002_000, dir: "mux", kind: "turn_result", msg: { status: "completed" } },
  ];

  class HiddenColdSocket extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const self = this as unknown as { answer: (method: string, params: any) => Promise<unknown> };
      const answer = self.answer.bind(this);
      self.answer = async (method, params) => {
        if (method === "_acpmux/list") return { sessions: [summary] };
        if (method === "_acpmux/attach" && params.sessionId === sessionId) {
          const base = (await answer(method, params)) as Record<string, unknown>;
          return { ...base, session: summary, events, hasMore: false, lastSeq: 2, pageThrough: 2, turnOpener: null };
        }
        return answer(method, params);
      };
    }
  }

  let snapshot: { sessionId?: string; rows?: { id: string }[]; chatRead?: boolean } = {};
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (next) => (snapshot = next as unknown as typeof snapshot),
    undefined,
    () => new HiddenColdSocket() as unknown as WebSocket,
  );
  try {
    await client.select(sessionId, true);
    expect(snapshot.sessionId).toBe(sessionId);
    expect(snapshot.chatRead).toBe(true);
    expect(snapshot.rows?.length).toBeGreaterThan(0);
  } finally {
    client.close?.();
  }
});

test("reader scroll cancels an armed clamp retry so later spacer resizes never teleport scrollTop", async () => {
  clampToZero = true;
  viewportHeight = 600;
  const rows = turnView(turnsOf(24), new Set());
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  try {
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId="clamp-retry-cancel"
          rows={rows}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    // Spacer now has real height, but the reader scrolls to 300 before the retry ResizeObserver fires.
    clampToZero = false;
    await act(async () => {
      scroller().dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -120, bubbles: true }));
      scroller().scrollTop = 300;
      scroller().dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(scroller().scrollTop).toBe(300);

    // Subsequent ResizeObserver firing must NOT teleport scrollTop back to the stale open target.
    await act(async () => {
      for (const cb of resizeCallbacks.slice()) cb();
    });
    expect(scroller().scrollTop).toBe(300);
  } finally {
    await act(async () => root.unmount());
  }
});

test("session adoption cancels a queued hide timer before rows can be released", async () => {
  const rows = turnView(turnsOf(12), new Set());
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  try {
    await act(async () =>
      root.render(
        <VirtualTranscript streams sessionId={undefined} rows={[]} onToggleActivity={() => {}} expanded={new Set()} />,
      ),
    );
    // Hide queues a setTimeout(..., 0) to set released=true; adopt synchronously before that timer fires.
    vis = "hidden";
    await act(async () => {
      dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
      dom.window.dispatchEvent(
        new dom.window.CustomEvent("acpmux-session-adopt", { detail: { sessionId: "adopted-before-timer" } }),
      );
      root.render(
        <VirtualTranscript
          streams
          sessionId="adopted-before-timer"
          rows={rows}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      );
      await new Promise((r) => setTimeout(r, 0));
    });
    expect(scroller().hasAttribute("data-rows-released")).toBe(false);
    expect(scroller().querySelectorAll(".acpmux-row").length).toBeGreaterThan(0);
  } finally {
    await act(async () => root.unmount());
  }
});
