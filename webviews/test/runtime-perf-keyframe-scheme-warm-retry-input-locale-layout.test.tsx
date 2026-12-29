import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement } from "react";
import { createRoot } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const scope = globalThis as Record<string, unknown>;

type FakeTimerEntry = { id: number; fn: () => void; dueAt: number; cleared: boolean };

function installFakeTimers(win: Window & typeof globalThis, startMs = 10_000) {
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
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    FocusEvent: win.FocusEvent,
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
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

function makeMediaQuery(initialMatches: boolean) {
  const listeners = new Set<(event: MediaQueryListEvent) => void>();
  let matches = initialMatches;
  return {
    media: "(prefers-color-scheme: dark)",
    get matches() {
      return matches;
    },
    addEventListener(type: string, fn: (event: MediaQueryListEvent) => void) {
      if (type === "change") listeners.add(fn);
    },
    removeEventListener(type: string, fn: (event: MediaQueryListEvent) => void) {
      if (type === "change") listeners.delete(fn);
    },
    listenerCount: () => listeners.size,
    flip(next: boolean) {
      matches = next;
      const evt = { matches: next, media: "(prefers-color-scheme: dark)" } as MediaQueryListEvent;
      for (const fn of Array.from(listeners)) fn(evt);
    },
  };
}

describe("Wave 4V parked-tab hibernation", () => {
  test("keyFrame detaches capture listeners and closes BroadcastChannel while hidden, re-attaching on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    const win = dom.window as unknown as Window & typeof globalThis;
    let keydownCount = 0;
    const origAdd = win.addEventListener.bind(win);
    const origRemove = win.removeEventListener.bind(win);
    win.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "keydown") keydownCount += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof win.addEventListener;
    win.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "keydown") keydownCount -= 1;
      return origRemove(type, fn, opts as EventListenerOptions);
    }) as typeof win.removeEventListener;

    let openChannels = 0;
    class FakeBroadcastChannel {
      onmessage: ((e: MessageEvent) => void) | null = null;
      constructor(public name: string) {
        openChannels += 1;
      }
      postMessage() {}
      close() {
        openChannels -= 1;
      }
    }
    (win as unknown as { BroadcastChannel: unknown }).BroadcastChannel = FakeBroadcastChannel;

    try {
      const { keyFrame, noteKeyForTest, watchKeys } = await importWithDom(
        () => import("../src/agent-session/acpmux/schedule/keyFrame"),
      );
      watchKeys();
      expect(keydownCount).toBe(1);
      expect(openChannels).toBe(1);

      setHidden(true);
      expect(keydownCount).toBe(0);
      expect(openChannels).toBe(0);
      expect(keyFrame(performance.now())).toBe(false);

      setHidden(false);
      expect(keydownCount).toBe(1);
      expect(openChannels).toBe(1);
      noteKeyForTest(Number.NEGATIVE_INFINITY);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("colorScheme hibernates MediaQueryList listener while hidden and syncs on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    const media = makeMediaQuery(true);
    (dom.window as unknown as { matchMedia: () => unknown }).matchMedia = () => media;
    try {
      const { useWindowColorScheme } = await importWithDom(() => import("../src/pages/settings/colorScheme"));
      const seen: string[] = [];
      function Probe() {
        const scheme = useWindowColorScheme();
        seen.push(scheme);
        return createElement("div", null, scheme);
      }
      const host = dom.window.document.getElementById("root")!;
      const root = createRoot(host);
      act(() => root.render(createElement(Probe)));
      expect(media.listenerCount()).toBe(1);
      expect(host.textContent).toBe("dark");

      setHidden(true);
      expect(media.listenerCount()).toBe(0);
      media.flip(false);
      expect(host.textContent).toBe("dark");

      act(() => setHidden(false));
      expect(media.listenerCount()).toBe(1);
      expect(host.textContent).toBe("light");

      act(() => root.unmount());
      expect(media.listenerCount()).toBe(0);
      expect(seen.at(-1)).toBe("light");
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("guest/theme followBrowserTheme hibernates media listener while hidden and catches up on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    const media = makeMediaQuery(false);
    try {
      const { followBrowserTheme } = await importWithDom(() => import("../src/agent-session/guest/theme"));
      followBrowserTheme(media as unknown as MediaQueryList);
      expect(media.listenerCount()).toBe(1);
      expect(dom.window.document.documentElement.dataset.theme).toBe("light");

      setHidden(true);
      expect(media.listenerCount()).toBe(0);
      media.flip(true);
      expect(dom.window.document.documentElement.dataset.theme).toBe("light");

      setHidden(false);
      expect(media.listenerCount()).toBe(1);
      expect(dom.window.document.documentElement.dataset.theme).toBe("dark");
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("warmSnapshot hibernates 2000ms post timer while hidden, guards early wake, and flushes on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    const mod = await importWithDom(() => import("../src/agent-session/acpmux/newtab/warmSnapshot"));
    const timers = installFakeTimers(dom.window as unknown as Window & typeof globalThis);
    try {
      mod.resetWarmNewTabForTests();
      const posted: string[] = [];
      mod.publishWarmNewTab(
        { origin: "local", listedSessions: true, sessions: [{ sessionId: "s1", updatedAt: 100 } as never] },
        (text) => posted.push(text),
      );
      expect(timers.activeCount()).toBe(1);

      timers.fireFirstEarly();
      expect(posted).toHaveLength(0);
      expect(timers.activeCount()).toBe(1);

      setHidden(true);
      expect(timers.activeCount()).toBe(0);
      timers.advance(2500);
      expect(posted).toHaveLength(0);

      setHidden(false);
      expect(posted).toHaveLength(1);
      expect(timers.activeCount()).toBe(0);
    } finally {
      mod.resetWarmNewTabForTests();
      timers.restore();
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("attachmentRetry hibernates backoff timer while hidden, guards early wake, and cleans up on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    const mod = await importWithDom(() => import("../src/pages/shared/attachmentRetry"));
    const timers = installFakeTimers(dom.window as unknown as Window & typeof globalThis);
    const origDelays = mod.attachmentRetry.delaysMs;
    try {
      mod.attachmentRetry.delaysMs = [500];
      let attempts = 0;
      const done = mod.withAttachmentRetries(async () => {
        attempts += 1;
        if (attempts === 1) throw new Error("transient");
        return "ok";
      });
      await Promise.resolve();
      expect(attempts).toBe(1);
      expect(timers.activeCount()).toBe(1);

      timers.fireFirstEarly();
      await Promise.resolve();
      expect(attempts).toBe(1);
      expect(timers.activeCount()).toBe(1);

      setHidden(true);
      expect(timers.activeCount()).toBe(0);
      timers.advance(600);
      await Promise.resolve();
      expect(attempts).toBe(1);

      setHidden(false);
      expect(await done).toBe("ok");
      expect(attempts).toBe(2);
      expect(timers.activeCount()).toBe(0);
    } finally {
      mod.attachmentRetry.delaysMs = origDelays;
      timers.restore();
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("inputReady hibernates focus listener and timer while hidden and reports on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    Object.defineProperty(dom.window.document, "hasFocus", { configurable: true, value: () => false });
    const mod = await importWithDom(() => import("../src/agent-session/acpmux/newtab/inputReady"));
    const timers = installFakeTimers(dom.window as unknown as Window & typeof globalThis);
    try {
      let reports = 0;
      const cancel = mod.reportInputReadyWhenFocused(dom.window as unknown as Window, () => (reports += 1), 300);
      expect(timers.activeCount()).toBe(1);

      timers.fireFirstEarly();
      expect(reports).toBe(0);
      expect(timers.activeCount()).toBe(1);

      setHidden(true);
      expect(timers.activeCount()).toBe(0);
      dom.window.dispatchEvent(new dom.window.FocusEvent("focus"));
      expect(reports).toBe(0);

      timers.advance(400);
      expect(reports).toBe(0);

      setHidden(false);
      expect(reports).toBe(1);
      expect(timers.activeCount()).toBe(0);
      cancel();
    } finally {
      timers.restore();
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("localeScripts hibernates retry timers while hidden and scans script tags without intermediate arrays", async () => {
    const { dom, saved, setHidden } = setupDom();
    const mod = await importWithDom(() => import("../src/pages/shared/localeScripts"));
    const timers = installFakeTimers(dom.window as unknown as Window & typeof globalThis);
    try {
      const s = dom.window.document.createElement("script");
      s.setAttribute("src", "/g/locales/en.js?v=2");
      dom.window.document.head.appendChild(s);
      expect(mod.englishScriptSources(dom.window.document)).toEqual(["/g/locales/en.js?v=2"]);
      expect(mod.hasScript(dom.window.document, "/g/locales/en.js?v=2")).toBe(true);
      expect(mod.localeScriptSource("/g/locales/en.js?v=2", "fr")).toBe("/g/locales/fr.js?v=2");

      let finished: boolean | undefined;
      mod.loadScript(dom.window.document, "locales/fr.js", (ok) => {
        finished = ok;
      });
      const firstScript = dom.window.document.head.querySelector('script[src="locales/fr.js"]');
      expect(firstScript).not.toBeNull();
      firstScript!.dispatchEvent(new dom.window.Event("error"));
      expect(timers.activeCount()).toBe(1);

      timers.fireFirstEarly();
      expect(dom.window.document.head.querySelector('script[src="locales/fr.js"]')).toBeNull();
      expect(timers.activeCount()).toBe(1);

      setHidden(true);
      expect(timers.activeCount()).toBe(0);
      timers.advance(300);
      expect(dom.window.document.head.querySelector('script[src="locales/fr.js"]')).toBeNull();

      setHidden(false);
      const retryScript = dom.window.document.head.querySelector('script[src="locales/fr.js"]');
      expect(retryScript).not.toBeNull();
      retryScript!.dispatchEvent(new dom.window.Event("load"));
      expect(finished).toBe(true);
    } finally {
      timers.restore();
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("firstLayout readAtFirstLayout hibernates ResizeObserver while hidden and observes on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    let activeObservers = 0;
    let latestCallback: (() => void) | undefined;
    class FakeResizeObserver {
      private active = false;
      constructor(private cb: () => void) {}
      observe() {
        if (!this.active) {
          this.active = true;
          activeObservers += 1;
          latestCallback = this.cb;
        }
      }
      disconnect() {
        if (this.active) {
          this.active = false;
          activeObservers -= 1;
        }
      }
    }
    (dom.window as unknown as { ResizeObserver: unknown }).ResizeObserver = FakeResizeObserver;
    try {
      const { readAtFirstLayout } = await importWithDom(() => import("../src/agent-session/acpmux/firstLayout"));
      const el = dom.window.document.getElementById("root")!;
      let reads = 0;
      setHidden(true);
      const stop = readAtFirstLayout(el, () => (reads += 1));
      expect(activeObservers).toBe(0);

      setHidden(false);
      expect(activeObservers).toBe(1);

      setHidden(true);
      expect(activeObservers).toBe(0);

      setHidden(false);
      expect(activeObservers).toBe(1);
      latestCallback!();
      expect(reads).toBe(1);
      expect(activeObservers).toBe(0);
      stop();
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);
});

describe("Wave 4V hot-path allocation & ??= equivalence", () => {
  test("busyWatchdog extracts URL basename without regex split and installs per window", async () => {
    const { BusyWatchdog, installBusyWatchdog, scriptSite } = await import("../src/pages/shared/busyWatchdog");
    expect(
      scriptSite({
        invoker: "Timer",
        sourceURL: "cmux-page://host/assets/chunk.js?v=2#line",
        sourceFunctionName: "tick",
        sourceCharPosition: 42,
        duration: 10,
      }),
    ).toBe("Timer > tick@chunk.js:42");
    expect(scriptSite({ sourceURL: "https://host/dir/", duration: 5 })).toBe("? > (anonymous)@?");
    const reports: string[] = [];
    const dog = new BusyWatchdog((msg) => reports.push(msg));
    dog.add([{ startTime: 0, duration: 10 }]);
    expect(reports).toHaveLength(0);
    const fakeWin = {
      PerformanceObserver: { supportedEntryTypes: ["mark"] },
      document: {},
      console,
    } as unknown as Window & typeof globalThis;
    expect(installBusyWatchdog(fakeWin)).toBe(false);
  });

  test("paneSnapshotLane keepDrawnMembers and KeptMembers preserve identity without Object.keys or ??=", async () => {
    const { KeptMembers, keepDrawnMembers } = await import("../src/agent-session/acpmux/paneSnapshotLane");
    const queue = [{ id: "q1" }];
    const drawn = { sessionId: "s1", rows: [], queue, extra: 1 } as never;
    const same = { sessionId: "s1", rows: [], queue: [{ id: "q1" }], extra: 1 } as never;
    const aliases = new KeptMembers();
    expect(keepDrawnMembers(drawn, same, aliases)).toBe(drawn);

    const changed = { sessionId: "s1", rows: [{ id: "r1" }], queue: [{ id: "q1" }], extra: 1 } as never;
    const kept = keepDrawnMembers(drawn, changed, aliases) as unknown as { queue: unknown };
    expect(kept.queue).toBe(queue);

    const adopted = aliases.adopt({
      sessionId: "s1",
      rows: [],
      queue: (changed as unknown as { queue: unknown }).queue,
      extra: 1,
    } as never) as unknown as { queue: unknown };
    expect(adopted.queue).toBe(queue);
  });

  test("sinceNews SinceTurnHold tracks spans and mutates hints in place without ??=", async () => {
    const { SinceTurnHold, runningTurnFrom, sinceNews } =
      await import("../src/agent-session/acpmux/conversation/sinceNews");
    const rows = [
      { id: "d1", kind: "sinceDivider", version: 1, since: { key: "m1" } },
      { id: "a1", kind: "assistant", version: 1, turnId: "t1", text: "first" },
      { id: "a2", kind: "assistant", version: 1, turnId: "t2", text: "second" },
    ] as never[];
    expect(runningTurnFrom(rows, 0)).toBe(2);
    expect(sinceNews(rows, 0, [{ from: 1, to: 3 }])).toBe(false);
    const hold = new SinceTurnHold();
    const s1 = hold.spans(rows, 0, "m1", true, true);
    expect(s1).toEqual([{ from: 2, to: 3 }]);
    const s2 = hold.spans(rows, 0, "m1", false, true);
    expect(s2).toEqual([{ from: 2, to: 3 }]);
  });

  test("modelVariants groupVariants merges provider offers and tags without ??=", async () => {
    const { groupVariants } = await import("../src/agent-session/acpmux/modelVariants");
    const groups = groupVariants(
      [
        { id: "openrouter/deepseek/v4", name: "OpenRouter/DeepSeek V4" },
        { id: "deepseek/v4", name: "DeepSeek/DeepSeek V4 [New]" },
      ],
      "deepseek/v4",
    );
    expect(groups).toHaveLength(1);
    expect(groups[0]!.model.id).toBe("deepseek/v4");
    expect(groups[0]!.tag).toBe("New");
    expect(groups[0]!.offers).toHaveLength(2);
  });

  test("composerCopyStage stagesComposerCopy early-exits and stageComposerCopy tracks batchToken without ??=", async () => {
    const { stageComposerCopy, stagesComposerCopy } =
      await import("../src/agent-session/acpmux/composer/composerCopyStage");
    expect(stagesComposerCopy({ text: "hi", items: [], parts: [{ text: "hi" }] })).toBe(false);
    const bigText = "a".repeat(100_000);
    expect(stagesComposerCopy({ text: bigText, items: [], parts: [{ text: bigText }] })).toBe(true);
    const calls: string[] = [];
    const reply = await stageComposerCopy(
      { text: bigText, items: [], parts: [{ text: bigText }] },
      async <T,>(method: string, params: Record<string, unknown>): Promise<T> => {
        calls.push(method);
        if (method === "composer.copy.begin") {
          return { token: `tok-${calls.length}`, batchToken: "batch-1", chunkSize: 192 * 1024 } as T;
        }
        if (method === "composer.copy.chunk") {
          const prev = Number(params.offset ?? 0);
          const bytes = Buffer.from(String(params.data), "base64").length;
          return { offset: prev + bytes } as T;
        }
        if (method === "composer.copy.finish") return { reference: `ref-${calls.length}` } as T;
        return { copyID: "ok" } as T;
      },
    );
    expect(reply).toEqual({ copyID: "ok" });
    expect(calls.at(-1)).toBe("composer.copy.staged");
  });

  test("cloud/transfers TransferWatch trims and settles transfers without double filter or ??=", async () => {
    const { TransferWatch } = await import("../src/pages/cloud/transfers");
    let rows: {
      transfer: string;
      machine: string;
      direction: "push" | "pull";
      path: string;
      state: "running" | "done" | "failed" | "cancelled";
      bytes?: number;
      error?: string;
    }[] = [];
    const ended: string[] = [];
    let emit: ((event: unknown) => void) | undefined;
    const client = {
      subscribe: async (_op: string, cb: (event: unknown) => void) => {
        emit = cb;
        return () => {
          emit = undefined;
        };
      },
    };
    const watch = new TransferWatch(client as never, {
      get: () => rows,
      set: (next) => {
        rows = next;
      },
      ended: (ev) => ended.push(ev.transfer),
      unsupported: () => {},
    });
    expect(await watch.watch()).toBe(true);
    const session = watch.begin();
    watch.started(session, { transfer: "t1", machine: "m1", direction: "push", path: "/a" });
    watch.end(session);
    expect(rows).toHaveLength(1);
    emit!({ transfer: "t1", state: "done", bytes: 123 });
    expect(rows[0]!.state).toBe("done");
    expect(rows[0]!.bytes).toBe(123);
    expect(ended).toEqual(["t1"]);
    watch.stop();
  });
});
