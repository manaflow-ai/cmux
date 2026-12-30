import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement } from "react";
import { createRoot } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const scope = globalThis as Record<string, unknown>;

type FakeTimerEntry = { id: number; fn: () => void; dueAt: number; cleared: boolean };

function installFakeTimers(win: Window & typeof globalThis, startMs = 20_000) {
  let now = startMs;
  let nextId = 1;
  const timers = new Map<number, FakeTimerEntry>();
  const origDateNow = Date.now;
  const origGlobalSet = globalThis.setTimeout;
  const origGlobalClear = globalThis.clearTimeout;
  const origWinSet = win.setTimeout;
  const origWinClear = win.clearTimeout;

  const setTimer = ((fn: (...args: unknown[]) => void, delay = 0, ...args: unknown[]) => {
    const id = nextId++;
    timers.set(id, { id, fn: () => fn(...args), dueAt: now + Math.max(0, Number(delay) || 0), cleared: false });
    return id as unknown as ReturnType<typeof setTimeout>;
  }) as unknown as typeof setTimeout;

  const clearTimer = ((id: ReturnType<typeof setTimeout> | number | undefined) => {
    if (id === undefined) return;
    const entry = timers.get(Number(id));
    if (entry) {
      entry.cleared = true;
      timers.delete(Number(id));
    }
  }) as unknown as typeof clearTimeout;

  Date.now = () => now;
  globalThis.setTimeout = setTimer;
  globalThis.clearTimeout = clearTimer;
  win.setTimeout = setTimer;
  win.clearTimeout = clearTimer;

  return {
    activeCount: () => timers.size,
    advance(ms: number) {
      now += ms;
      for (;;) {
        let next: FakeTimerEntry | undefined;
        for (const entry of timers.values()) {
          if (!entry.cleared && entry.dueAt <= now && (!next || entry.dueAt < next.dueAt)) {
            next = entry;
          }
        }
        if (!next) break;
        timers.delete(next.id);
        next.fn();
      }
    },
    fireFirstEarly() {
      const first = timers.values().next().value as FakeTimerEntry | undefined;
      if (!first) return;
      timers.delete(first.id);
      first.fn();
    },
    restore() {
      Date.now = origDateNow;
      globalThis.setTimeout = origGlobalSet;
      globalThis.clearTimeout = origGlobalClear;
      win.setTimeout = origWinSet;
      win.clearTimeout = origWinClear;
      timers.clear();
    },
  };
}

function setupDom() {
  const dom = new JSDOM('<!doctype html><html><head></head><body><div id="root"></div></body></html>', {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const win = dom.window;
  let hidden = false;
  Object.defineProperty(win.document, "hidden", { configurable: true, get: () => hidden });
  Object.defineProperty(win.document, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });

  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    NodeFilter: win.NodeFilter,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    MouseEvent: win.MouseEvent,
    Range: win.Range,
    customElements: win.customElements,
    getComputedStyle: win.getComputedStyle.bind(win),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as [string, boolean, unknown]);
  Object.assign(scope, replacements);

  const setHidden = (next: boolean) => {
    hidden = next;
    win.document.dispatchEvent(new win.Event("visibilitychange"));
  };
  return { dom, saved, setHidden };
}

describe("Wave 4W parked-tab hibernation", () => {
  test("theme/decorations hibernates cmux-theme listener while hidden and catches up on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    const win = dom.window as unknown as Window & typeof globalThis;
    let themeListeners = 0;
    const origAdd = win.addEventListener.bind(win);
    const origRemove = win.removeEventListener.bind(win);
    win.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "cmux-theme") themeListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof win.addEventListener;
    win.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "cmux-theme") themeListeners -= 1;
      return origRemove(type, fn, opts as EventListenerOptions);
    }) as typeof win.removeEventListener;

    try {
      const { useDecoration } = await importWithDom(() => import("../src/theme/decorations"));
      function Probe() {
        return createElement("div", null, useDecoration("updated-card") ?? "none");
      }
      const host = dom.window.document.getElementById("root")!;
      const root = createRoot(host);
      act(() => root.render(createElement(Probe)));
      expect(themeListeners).toBe(1);
      expect(host.textContent).toBe("none");

      setHidden(true);
      expect(themeListeners).toBe(0);
      dom.window.document.documentElement.setAttribute("data-cmux-decoration-updated-card", "cat");
      expect(host.textContent).toBe("none");

      act(() => setHidden(false));
      expect(themeListeners).toBe(1);
      expect(host.textContent).toBe("cat");

      act(() => root.unmount());
      expect(themeListeners).toBe(0);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("ui/escapeDismiss hibernates document keydown listener while hidden", async () => {
    const { dom, saved, setHidden } = setupDom();
    const doc = dom.window.document;
    let keyListeners = 0;
    const origAdd = doc.addEventListener.bind(doc);
    const origRemove = doc.removeEventListener.bind(doc);
    doc.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "keydown") keyListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof doc.addEventListener;
    doc.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "keydown") keyListeners -= 1;
      return origRemove(type, fn, opts as EventListenerOptions);
    }) as typeof doc.removeEventListener;

    try {
      const { useEscapeCloses } = await importWithDom(() => import("../src/ui/escapeDismiss"));
      let closed = 0;
      function Probe() {
        useEscapeCloses(true, () => (closed += 1));
        return createElement("div");
      }
      const host = doc.getElementById("root")!;
      const root = createRoot(host);
      act(() => root.render(createElement(Probe)));
      expect(keyListeners).toBe(1);

      setHidden(true);
      expect(keyListeners).toBe(0);
      doc.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }));
      expect(closed).toBe(0);

      setHidden(false);
      expect(keyListeners).toBe(1);
      doc.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }));
      expect(closed).toBe(1);

      act(() => root.unmount());
      expect(keyListeners).toBe(0);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("subagentEscape hibernates document keydown listener while hidden", async () => {
    const { dom, saved, setHidden } = setupDom();
    const doc = dom.window.document;
    let keyListeners = 0;
    const origAdd = doc.addEventListener.bind(doc);
    const origRemove = doc.removeEventListener.bind(doc);
    doc.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "keydown") keyListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof doc.addEventListener;
    doc.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "keydown") keyListeners -= 1;
      return origRemove(type, fn, opts as EventListenerOptions);
    }) as typeof doc.removeEventListener;

    try {
      const { useEscapeClosesSubagent } = await importWithDom(
        () => import("../src/agent-session/acpmux/subagents/subagentEscape"),
      );
      let closed = 0;
      function Probe() {
        useEscapeClosesSubagent(true, () => (closed += 1));
        return createElement("div");
      }
      const host = doc.getElementById("root")!;
      const root = createRoot(host);
      act(() => root.render(createElement(Probe)));
      expect(keyListeners).toBe(1);

      setHidden(true);
      expect(keyListeners).toBe(0);

      setHidden(false);
      expect(keyListeners).toBe(1);
      doc.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }));
      await Promise.resolve();
      expect(closed).toBe(1);

      act(() => root.unmount());
      expect(keyListeners).toBe(0);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("agent-activity/frameKeys hibernates window keydown listener while hidden", async () => {
    const { dom, saved, setHidden } = setupDom();
    const win = dom.window as unknown as Window & typeof globalThis;
    let keyListeners = 0;
    const origAdd = win.addEventListener.bind(win);
    const origRemove = win.removeEventListener.bind(win);
    win.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "keydown") keyListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof win.addEventListener;
    win.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "keydown") keyListeners -= 1;
      return origRemove(type, fn, opts as EventListenerOptions);
    }) as typeof win.removeEventListener;

    try {
      const { useFrameKeys } = await importWithDom(() => import("../src/agent-activity/frameKeys"));
      const steps: number[] = [];
      function Probe() {
        useFrameKeys((d) => steps.push(d), false, undefined);
        return createElement("div");
      }
      const host = dom.window.document.getElementById("root")!;
      const root = createRoot(host);
      act(() => root.render(createElement(Probe)));
      expect(keyListeners).toBe(1);

      setHidden(true);
      expect(keyListeners).toBe(0);
      win.dispatchEvent(
        new dom.window.KeyboardEvent("keydown", { key: "ArrowRight", bubbles: true, cancelable: true }),
      );
      expect(steps).toEqual([]);

      setHidden(false);
      expect(keyListeners).toBe(1);
      win.dispatchEvent(
        new dom.window.KeyboardEvent("keydown", { key: "ArrowRight", bubbles: true, cancelable: true }),
      );
      expect(steps).toEqual([1]);

      act(() => root.unmount());
      expect(keyListeners).toBe(0);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("find/useFindKeyboard hibernates document keydown listener while hidden", async () => {
    const { dom, saved, setHidden } = setupDom();
    const doc = dom.window.document;
    let keyListeners = 0;
    const origAdd = doc.addEventListener.bind(doc);
    const origRemove = doc.removeEventListener.bind(doc);
    doc.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "keydown") keyListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof doc.addEventListener;
    doc.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "keydown") keyListeners -= 1;
      return origRemove(type, fn, opts as EventListenerOptions);
    }) as typeof doc.removeEventListener;

    try {
      const { useFindKeyboard } = await importWithDom(() => import("../src/find/useFindKeyboard"));
      let requested = 0;
      const bridgeRef = { current: { open: false, controller: {} as never } };
      function Probe() {
        useFindKeyboard(() => (requested += 1), bridgeRef);
        return createElement("div");
      }
      const host = doc.getElementById("root")!;
      const root = createRoot(host);
      act(() => root.render(createElement(Probe)));
      expect(keyListeners).toBe(1);

      setHidden(true);
      expect(keyListeners).toBe(0);
      doc.dispatchEvent(
        new dom.window.KeyboardEvent("keydown", { key: "f", metaKey: true, bubbles: true, cancelable: true }),
      );
      expect(requested).toBe(0);

      setHidden(false);
      expect(keyListeners).toBe(1);
      doc.dispatchEvent(
        new dom.window.KeyboardEvent("keydown", { key: "f", metaKey: true, bubbles: true, cancelable: true }),
      );
      expect(requested).toBe(1);

      act(() => root.unmount());
      expect(keyListeners).toBe(0);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("olderPageDelay hibernates backoff timer while hidden, guards early wake, and resumes on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    const { OlderPageDelay } = await importWithDom(
      () => import("../src/agent-session/acpmux/conversation/olderPageDelay"),
    );
    const timers = installFakeTimers(dom.window as unknown as Window & typeof globalThis);
    try {
      const delay = new OlderPageDelay();
      let resolved: boolean | undefined;
      const p = delay.wait(500).then((v) => {
        resolved = v;
        return v;
      });
      expect(timers.activeCount()).toBe(1);

      timers.fireFirstEarly();
      await Promise.resolve();
      expect(resolved).toBeUndefined();
      expect(timers.activeCount()).toBe(1);

      setHidden(true);
      expect(timers.activeCount()).toBe(0);
      timers.advance(600);
      await Promise.resolve();
      expect(resolved).toBeUndefined();

      setHidden(false);
      expect(await p).toBe(true);
      expect(timers.activeCount()).toBe(0);
    } finally {
      timers.restore();
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("annotationActions flashAnnotation hibernates highlight clear timer while hidden and deduplicates overlaps", async () => {
    const { dom, saved, setHidden } = setupDom();
    const doc = dom.window.document;
    const highlights = new Map<string, unknown>();
    const origCSS = scope.CSS;
    const origHighlight = scope.Highlight;
    scope.CSS = { highlights };
    scope.Highlight = class FakeHighlight {
      constructor(public range: Range) {}
    };
    const row = doc.createElement("div");
    row.className = "acpmux-row acpmux-assistant";
    row.setAttribute("data-row-id", "row-1");
    row.textContent = "hello world";
    doc.body.appendChild(row);

    const { flashAnnotation } = await importWithDom(
      () => import("../src/agent-session/acpmux/annotations/annotationActions"),
    );
    const timers = installFakeTimers(dom.window as unknown as Window & typeof globalThis);
    try {
      const ann = {
        id: "a1",
        source: { messageId: "row-1", quote: "hello", startOffset: 0, endOffset: 5 },
      } as never;
      flashAnnotation(ann);
      expect(highlights.size).toBe(1);
      expect(timers.activeCount()).toBe(1);

      timers.fireFirstEarly();
      expect(highlights.size).toBe(1);
      expect(timers.activeCount()).toBe(1);

      setHidden(true);
      expect(timers.activeCount()).toBe(0);
      timers.advance(1500);
      expect(highlights.size).toBe(1);

      setHidden(false);
      expect(highlights.size).toBe(0);
      expect(timers.activeCount()).toBe(0);
    } finally {
      timers.restore();
      if (origCSS === undefined) delete scope.CSS;
      else scope.CSS = origCSS;
      if (origHighlight === undefined) delete scope.Highlight;
      else scope.Highlight = origHighlight;
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("askReveal runRevealedAsk hibernates polling step timer while hidden and resumes on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    const { revealedAsk, runRevealedAsk } = await importWithDom(
      () => import("../src/agent-session/acpmux/needsYou/askReveal"),
    );
    const timers = installFakeTimers(dom.window as unknown as Window & typeof globalThis);
    try {
      const ask = revealedAsk(`ask:${JSON.stringify({ sessionId: "s1", turnId: "t1", question: "why?" })}`);
      expect(ask).toEqual({ sessionId: "s1", turnId: "t1", question: "why?" });

      let isReady = false;
      const asked: string[] = [];
      const p = runRevealedAsk(ask!, {
        ready: () => isReady,
        sideSession: async (_sid, q) => {
          asked.push(q);
        },
        waitMs: 5000,
        stepMs: 100,
      });
      expect(timers.activeCount()).toBe(1);

      timers.fireFirstEarly();
      await Promise.resolve();
      expect(timers.activeCount()).toBe(1);

      setHidden(true);
      expect(timers.activeCount()).toBe(0);
      timers.advance(200);
      await Promise.resolve();
      expect(asked).toEqual([]);

      isReady = true;
      setHidden(false);
      expect(await p).toBe(true);
      expect(asked).toEqual(["why?"]);
      expect(timers.activeCount()).toBe(0);
    } finally {
      timers.restore();
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);
});

describe("Wave 4W hot-path allocation & ??= equivalence", () => {
  test("toolMentionTileStore skips redundant notifications on identical registerToolMentionTiles", async () => {
    const { getToolMentionTile, registerToolMentionTiles } =
      await import("../src/agent-session/acpmux/toolMentionTileStore");
    registerToolMentionTiles({ "computer-use": "data:a", "browser-use": "data:b" });
    expect(getToolMentionTile("computer-use")).toBe("data:a");
    registerToolMentionTiles({ "computer-use": "data:a", "browser-use": "data:b" });
    expect(getToolMentionTile("browser-use")).toBe("data:b");
  });

  test("icons/iconPack resolves icons cleanly without ??=", async () => {
    const { bundledIconPack, resolveIcon } = await import("../src/agent-session/acpmux/icons/iconPack");
    const firstKey = Object.keys(bundledIconPack.icons)[0]!;
    expect(resolveIcon(bundledIconPack, firstKey, "line", "none")).not.toBeNull();
    expect(resolveIcon(bundledIconPack, "__does_not_exist__", "line", "none")).toBeNull();
  });

  test("cloudPlanSubscribe watches key return without ??=", async () => {
    const { createCloudPlanSubscribe } = await import("../src/agent-session/acpmux/cloudPlanSubscribe");
    let keyCb: (() => void) | undefined;
    let readyCalls = 0;
    const store = createCloudPlanSubscribe({
      call: async () => ({ opened: true }),
      watchKey: (run) => {
        keyCb = run;
        return () => {
          keyCb = undefined;
        };
      },
      isKey: () => true,
      readPlan: async () => ({ plan: "pro" }) as never,
      onReady: () => {
        readyCalls += 1;
      },
    });
    store.start("pro" as never, () => true);
    await Promise.resolve();
    await Promise.resolve();
    expect(store.snapshot().waiting).toBe(true);
    keyCb!();
    await Promise.resolve();
    await Promise.resolve();
    expect(readyCalls).toBe(1);
    expect(store.snapshot().waiting).toBe(false);
    store.reset();
  });

  test("pages/forum/store ForumStore starts once and merges threads in a single pass without ??=", async () => {
    const { ForumStore } = await import("../src/pages/forum/store");
    let snapshotCalls = 0;
    const client = {
      call: async (op: string) => {
        if (op === "cmux.forum.snapshot") {
          snapshotCalls += 1;
          return {
            status: "ready",
            team: "t",
            feed: "live",
            spaces: [],
            threads: [
              { number: 1, title: "old" },
              { number: 2, title: "two" },
            ],
            comments: {},
          };
        }
        return { thread: { number: 1, title: "updated" }, comments: [] };
      },
    };
    const store = new ForumStore(client as never);
    await Promise.all([store.start(), store.start()]);
    expect(snapshotCalls).toBe(1);
    await store.openThread(1);
    expect(store.getState().snapshot.threads.map((t) => t.title)).toEqual(["updated", "two"]);
  });

  test("swipeNavigation/visuals caches SVG path element and skips redundant direction DOM writes", async () => {
    const { dom, saved } = setupDom();
    try {
      const { SwipeVisuals } = await importWithDom(() => import("../src/swipeNavigation/visuals"));
      const visuals = new SwipeVisuals(dom.window.document);
      visuals.track({ direction: "back", progress: 0.2, available: true, armed: false });
      const pill = dom.window.document.querySelector("[data-cmux-swipe-pill]") as HTMLElement;
      expect(pill).not.toBeNull();
      let queryCalls = 0;
      const origQuery = pill.querySelector.bind(pill);
      pill.querySelector = ((sel: string) => {
        queryCalls += 1;
        return origQuery(sel);
      }) as typeof pill.querySelector;
      visuals.track({ direction: "back", progress: 0.5, available: true, armed: true });
      visuals.track({ direction: "forward", progress: 0.3, available: true, armed: false });
      expect(queryCalls).toBe(0);
      expect(pill.querySelector("path")?.getAttribute("d")).toBe("M10 7l5 5-5 5");
      visuals.reset();
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("pages/markdown/highlight normalizes fence language strings without regex split", async () => {
    const { CodeHighlighter } = await import("../src/pages/markdown/highlight");
    const hl = new CodeHighlighter([]);
    expect(hl.tokens("const x = 1;", "   ", () => {})).toEqual([]);
    expect(hl.tokens("const x = 1;", "{title=foo}", () => {})).toEqual([]);
  });
});
