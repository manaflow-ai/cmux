import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement, useRef } from "react";
import { createRoot } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const scope = globalThis as Record<string, unknown>;

type FakeTimerEntry = { id: number; fn: () => void; dueAt: number; cleared: boolean };

function installFakeTimers(win: Window & typeof globalThis, startMs = 40_000) {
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
    localStorage: win.localStorage,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    MouseEvent: win.MouseEvent,
    WheelEvent: win.WheelEvent,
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

describe("Wave 4Z parked-tab hibernation", () => {
  test("useFileUndo hibernates capture beforeinput listener while hidden", async () => {
    const { dom, saved, setHidden } = setupDom();
    const box = dom.window.document.createElement("div");
    dom.window.document.body.appendChild(box);
    let inputListeners = 0;
    const origAdd = box.addEventListener.bind(box);
    const origRemove = box.removeEventListener.bind(box);
    box.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "beforeinput") inputListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof box.addEventListener;
    box.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "beforeinput") inputListeners -= 1;
      return origRemove(type, fn, opts as AddEventListenerOptions);
    }) as typeof box.removeEventListener;

    try {
      const { useFileUndo } = await importWithDom(() => import("../src/pages/home-channels/useFileUndo"));
      function Probe() {
        const editor = useRef(null);
        const rootRef = useRef<HTMLElement | null>(box);
        useFileUndo(editor, rootRef, {
          takeOut() {},
          putBack() {},
          current: (items) => items,
        });
        return createElement("div");
      }
      const host = dom.window.document.getElementById("root")!;
      const root = createRoot(host);
      act(() => root.render(createElement(Probe)));
      expect(inputListeners).toBe(1);

      setHidden(true);
      expect(inputListeners).toBe(0);

      setHidden(false);
      expect(inputListeners).toBe(1);

      act(() => root.unmount());
      expect(inputListeners).toBe(0);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("focusLossWatch hibernates pointerdown/keydown/focusout capture listeners while hidden", async () => {
    const { dom, saved, setHidden } = setupDom();
    const win = dom.window as unknown as Window & typeof globalThis;
    const doc = dom.window.document;
    let winListeners = 0;
    let docListeners = 0;
    const origWinAdd = win.addEventListener.bind(win);
    const origWinRemove = win.removeEventListener.bind(win);
    win.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "pointerdown" || type === "keydown") winListeners += 1;
      return origWinAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof win.addEventListener;
    win.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "pointerdown" || type === "keydown") winListeners -= 1;
      return origWinRemove(type, fn, opts as EventListenerOptions);
    }) as typeof win.removeEventListener;

    const origDocAdd = doc.addEventListener.bind(doc);
    const origDocRemove = doc.removeEventListener.bind(doc);
    doc.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "focusout") docListeners += 1;
      return origDocAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof doc.addEventListener;
    doc.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "focusout") docListeners -= 1;
      return origDocRemove(type, fn, opts as EventListenerOptions);
    }) as typeof doc.removeEventListener;

    try {
      const { isTextInput, watchFocusLoss } = await importWithDom(
        () => import("../src/agent-session/acpmux/focusLossWatch"),
      );
      const textInput = doc.createElement("input");
      textInput.type = "text";
      const checkbox = doc.createElement("input");
      checkbox.type = "checkbox";
      expect(isTextInput(textInput)).toBe(true);
      expect(isTextInput(checkbox)).toBe(false);

      const stop = watchFocusLoss(win, () => {});
      expect(winListeners).toBe(2);
      expect(docListeners).toBe(1);

      setHidden(true);
      expect(winListeners).toBe(0);
      expect(docListeners).toBe(0);

      setHidden(false);
      expect(winListeners).toBe(2);
      expect(docListeners).toBe(1);

      stop();
      expect(winListeners).toBe(0);
      expect(docListeners).toBe(0);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("harnessHealthNoticeModel discoverAfterInstall hibernates retry timer while hidden", async () => {
    const { dom, saved, setHidden } = setupDom();
    const { discoverAfterInstall } = await importWithDom(
      () => import("../src/agent-session/acpmux/harnessHealthNoticeModel"),
    );
    const timers = installFakeTimers(dom.window as unknown as Window & typeof globalThis);
    try {
      let reads = 0;
      const p = discoverAfterInstall(
        async () => {
          reads += 1;
          return reads === 1 ? { id: "claude", verdict: "missing" } : { id: "claude", verdict: "ready" };
        },
        () => true,
        500,
      );
      await Promise.resolve();
      expect(reads).toBe(1);
      expect(timers.activeCount()).toBe(1);

      timers.fireFirstEarly();
      await Promise.resolve();
      expect(reads).toBe(1);
      expect(timers.activeCount()).toBe(1);

      setHidden(true);
      expect(timers.activeCount()).toBe(0);
      timers.advance(600);
      await Promise.resolve();
      expect(reads).toBe(1);

      setHidden(false);
      expect(await p).toEqual({ id: "claude", verdict: "ready" });
      expect(reads).toBe(2);
      expect(timers.activeCount()).toBe(0);
    } finally {
      timers.restore();
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("mathCopy hibernates document copy listener while hidden and re-attaches on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    const doc = dom.window.document;
    let copyListeners = 0;
    const origAdd = doc.addEventListener.bind(doc);
    const origRemove = doc.removeEventListener.bind(doc);
    doc.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "copy") copyListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof doc.addEventListener;
    doc.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "copy") copyListeners -= 1;
      return origRemove(type, fn, opts as AddEventListenerOptions);
    }) as typeof doc.removeEventListener;

    try {
      const { installMathCopy } = await importWithDom(
        () => import("../src/agent-session/acpmux/conversation/mathCopy"),
      );
      installMathCopy();
      expect(copyListeners).toBe(1);

      setHidden(true);
      expect(copyListeners).toBe(0);

      setHidden(false);
      expect(copyListeners).toBe(1);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("stopThroughReconnect hibernates awaitsDisconnect timeout while hidden and retries on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    const { useStopThroughReconnect } = await importWithDom(
      () => import("../src/agent-session/acpmux/stopThroughReconnect"),
    );
    const timers = installFakeTimers(dom.window as unknown as Window & typeof globalThis);
    try {
      let cancelCalls = 0;
      let triggerStop: (() => void) | undefined;
      function Probe() {
        const { stop } = useStopThroughReconnect(
          { sessionId: "s1", connection: "connected", isWorking: true, turnPrompt: "hello" },
          async () => {
            cancelCalls += 1;
            if (cancelCalls === 1) throw { code: "transport.closed" };
          },
        );
        triggerStop = stop;
        return createElement("div");
      }
      const host = dom.window.document.getElementById("root")!;
      const root = createRoot(host);
      act(() => root.render(createElement(Probe)));
      await act(async () => {
        triggerStop!();
        await Promise.resolve();
      });
      expect(cancelCalls).toBe(1);
      expect(timers.activeCount()).toBe(1);

      timers.fireFirstEarly();
      expect(cancelCalls).toBe(1);
      expect(timers.activeCount()).toBe(1);

      setHidden(true);
      expect(timers.activeCount()).toBe(0);
      timers.advance(3500);
      expect(cancelCalls).toBe(1);

      await act(async () => {
        setHidden(false);
        await Promise.resolve();
      });
      expect(cancelCalls).toBe(2);
      expect(timers.activeCount()).toBe(0);

      act(() => root.unmount());
    } finally {
      timers.restore();
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("onboarding/store hibernates window focus listener while hidden and removes it on stop", async () => {
    const { dom, saved, setHidden } = setupDom();
    const win = dom.window as unknown as Window & typeof globalThis;
    let focusListeners = 0;
    const origAdd = win.addEventListener.bind(win);
    const origRemove = win.removeEventListener.bind(win);
    win.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "focus") focusListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof win.addEventListener;
    win.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "focus") focusListeners -= 1;
      return origRemove(type, fn, opts as EventListenerOptions);
    }) as typeof win.removeEventListener;

    try {
      const { OnboardingStore } = await importWithDom(() => import("../src/pages/onboarding/store"));
      const client = {
        subscribe: async () => () => {},
        call: async () => ({ step: "done" }),
      };
      const store = new OnboardingStore(client as never);
      await store.start();
      expect(focusListeners).toBe(1);

      setHidden(true);
      expect(focusListeners).toBe(0);

      setHidden(false);
      expect(focusListeners).toBe(1);

      store.stop();
      expect(focusListeners).toBe(0);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("sectionStrip followStripWheel hibernates blocking wheel listener while hidden", async () => {
    const { dom, saved, setHidden } = setupDom();
    const strip = dom.window.document.createElement("div");
    dom.window.document.body.appendChild(strip);
    let wheelListeners = 0;
    const origAdd = strip.addEventListener.bind(strip);
    const origRemove = strip.removeEventListener.bind(strip);
    strip.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "wheel") wheelListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof strip.addEventListener;
    strip.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "wheel") wheelListeners -= 1;
      return origRemove(type, fn, opts as EventListenerOptions);
    }) as typeof strip.removeEventListener;

    try {
      const { followStripWheel } = await importWithDom(() => import("../src/pages/settings/components/sectionStrip"));
      const stop = followStripWheel(strip);
      expect(wheelListeners).toBe(1);

      setHidden(true);
      expect(wheelListeners).toBe(0);

      setHidden(false);
      expect(wheelListeners).toBe(1);

      stop();
      expect(wheelListeners).toBe(0);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("queueing hibernates shared storage listener while hidden and syncs on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    let storageListeners = 0;
    const origAdd = globalThis.addEventListener;
    const origRemove = globalThis.removeEventListener;
    (globalThis as unknown as { addEventListener: unknown }).addEventListener = (
      type: string,
      fn: EventListenerOrEventListenerObject,
      opts?: unknown,
    ) => {
      if (type === "storage") storageListeners += 1;
      return origAdd?.call(globalThis, type, fn, opts as AddEventListenerOptions);
    };
    (globalThis as unknown as { removeEventListener: unknown }).removeEventListener = (
      type: string,
      fn: EventListenerOrEventListenerObject,
      opts?: unknown,
    ) => {
      if (type === "storage") storageListeners -= 1;
      return origRemove?.call(globalThis, type, fn, opts as AddEventListenerOptions);
    };

    try {
      const { useQueueing } = await importWithDom(() => import("../src/agent-session/acpmux/queueing"));
      function Probe() {
        return createElement("div", null, useQueueing() ? "on" : "off");
      }
      const host = dom.window.document.getElementById("root")!;
      const root = createRoot(host);
      act(() => root.render(createElement(Probe)));
      expect(storageListeners).toBe(1);
      expect(host.textContent).toBe("on");

      setHidden(true);
      expect(storageListeners).toBe(0);
      dom.window.localStorage.setItem("cmux.acpmux.queueing", "off");
      expect(host.textContent).toBe("on");

      act(() => setHidden(false));
      expect(storageListeners).toBe(1);
      expect(host.textContent).toBe("off");

      dom.window.localStorage.removeItem("cmux.acpmux.queueing");
      act(() => root.unmount());
      expect(storageListeners).toBe(0);
    } finally {
      (globalThis as unknown as { addEventListener: unknown }).addEventListener = origAdd;
      (globalThis as unknown as { removeEventListener: unknown }).removeEventListener = origRemove;
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);
});

describe("Wave 4Z hot-path allocation & ??= equivalence", () => {
  test("doodleFont loads cleanly without ??=", async () => {
    const { DOODLE_FONT_FAMILY, loadDoodleFont } = await import("../src/pages/changelog/doodle/doodleFont");
    expect(DOODLE_FONT_FAMILY).toBe("cmux-doodle");
    await expect(loadDoodleFont()).resolves.toBeUndefined();
  });

  test("teamTagModel resolves active team and personal fallback in one pass", async () => {
    const { activeTeamFromReply } = await import("../src/agent-session/acpmux/teamTagModel");
    const teams = [
      { id: "t1", name: "Personal", personal: true },
      { id: "t2", name: "Acme", personal: false },
    ];
    expect(activeTeamFromReply({ id: "t2", name: "Acme", personal: false }, teams)).toEqual({
      name: "Acme",
      personal: false,
    });
    expect(activeTeamFromReply({ id: "t-removed", name: "Old", personal: false }, teams)).toEqual({
      name: "Personal",
      personal: true,
    });
  });

  test("composerQueueModel deduplicates uniqueById and formats retry rows without array chains", async () => {
    const { uniqueById } = await import("../src/agent-session/acpmux/composerQueueModel");
    expect(uniqueById([{ id: "a" }, { id: "b" }, { id: "a" }])).toEqual([{ id: "a" }, { id: "b" }]);
  });

  test("settings/tailnet selects IPv4 and formats address without find/filter chains", async () => {
    const { tailnetView } = await import("../src/pages/settings/tailnet");
    expect(tailnetView({ state: "running", dns_name: "mac.ts.net", ips: ["fd7a::1", "100.64.0.1"] } as never)).toEqual({
      kind: "signedIn",
      address: "mac.ts.net · 100.64.0.1",
    });
  });

  test("cloud/spendCap builds banners without conditional spreads or filter chains", async () => {
    const { capBanner } = await import("../src/pages/cloud/spendCap");
    expect(capBanner({ state: "near", spent_usd: 40, cap_usd: 50, period_end: 1000 } as never)).toEqual({
      kind: "near",
      spent: 40,
      cap: 50,
      periodEnd: 1000,
    });
    expect(capBanner({ state: "at_cap", paused_at: 999, spent_usd: 50 } as never)).toEqual({
      kind: "paused",
      spent: 50,
    });
  });

  test("walkthroughModel parses steps and envelopes without slice/map/filter or Object.values", async () => {
    const { parseWalkthrough } = await import("../src/agent-session/acpmux/conversation/walkthroughModel");
    const parsed = parseWalkthrough(
      JSON.stringify({
        walkthrough: 1,
        url: "http://localhost:3000",
        passed: true,
        steps: [
          { n: 1, line: "open", ok: true, screenshot: "[Image 1280x720 jpeg: /tmp/s1.jpg]" },
          { n: 2, line: "click", ok: false, error: "missing" },
        ],
      }),
    );
    expect(parsed).toEqual({
      url: "http://localhost:3000",
      passed: false,
      steps: [
        { n: 1, line: "open", ok: true, skipped: false, image: "/tmp/s1.jpg" },
        { n: 2, line: "click", ok: false, skipped: false, error: "missing" },
      ],
    });
  });
});
