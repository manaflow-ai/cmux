import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement } from "react";
import { createRoot } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const scope = globalThis as Record<string, unknown>;

type FakeTimerEntry = { id: number; fn: () => void; dueAt: number; cleared: boolean };

function installFakeTimers(win: Window & typeof globalThis, startMs = 30_000) {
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

describe("Wave 4X parked-tab hibernation", () => {
  test("useHomeKeys hibernates window keydown listener while hidden", async () => {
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
      return origRemove(type, fn, opts as AddEventListenerOptions);
    }) as typeof win.removeEventListener;

    try {
      const { useHomeKeys } = await importWithDom(() => import("../src/pages/home-channels/useHomeKeys"));
      let replies = 0;
      const actions = {
        openPalette() {},
        move() {},
        escape: () => false,
        back: () => false,
        step() {},
        reply: () => {
          replies += 1;
        },
        thread() {},
        copyLink() {},
        resolve() {},
      };
      function Probe() {
        useHomeKeys(actions);
        return createElement("div");
      }
      const host = dom.window.document.getElementById("root")!;
      const root = createRoot(host);
      act(() => root.render(createElement(Probe)));
      expect(keyListeners).toBe(1);

      setHidden(true);
      expect(keyListeners).toBe(0);
      win.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "r", bubbles: true, cancelable: true }));
      expect(replies).toBe(0);

      setHidden(false);
      expect(keyListeners).toBe(1);
      win.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "r", bubbles: true, cancelable: true }));
      expect(replies).toBe(1);

      act(() => root.unmount());
      expect(keyListeners).toBe(0);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("runInBackground useBackgroundKey hibernates capture window keydown listener while hidden", async () => {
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
      return origRemove(type, fn, opts as AddEventListenerOptions);
    }) as typeof win.removeEventListener;

    try {
      const { foregroundCalls, useBackgroundKey } = await importWithDom(
        () => import("../src/agent-session/acpmux/conversation/runInBackground"),
      );
      expect(
        foregroundCalls([
          {
            id: "a1",
            kind: "activity",
            version: 1,
            items: [{ kind: "tool", tool: { id: "t1", kind: "execute", status: "in_progress" } }],
          } as never,
        ]),
      ).toEqual(["t1"]);

      let triggered = 0;
      function Probe() {
        useBackgroundKey(true, () => {
          triggered += 1;
        });
        return createElement("div");
      }
      const host = dom.window.document.getElementById("root")!;
      const root = createRoot(host);
      act(() => root.render(createElement(Probe)));
      expect(keyListeners).toBe(1);

      setHidden(true);
      expect(keyListeners).toBe(0);
      win.dispatchEvent(
        new dom.window.KeyboardEvent("keydown", { key: "b", ctrlKey: true, bubbles: true, cancelable: true }),
      );
      expect(triggered).toBe(0);

      setHidden(false);
      expect(keyListeners).toBe(1);
      win.dispatchEvent(
        new dom.window.KeyboardEvent("keydown", { key: "b", ctrlKey: true, bubbles: true, cancelable: true }),
      );
      expect(triggered).toBe(1);

      act(() => root.unmount());
      expect(keyListeners).toBe(0);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("floatingChatModel useFloatingKeys hibernates document keydown listener while hidden", async () => {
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
      return origRemove(type, fn, opts as AddEventListenerOptions);
    }) as typeof doc.removeEventListener;

    try {
      const { useFloatingKeys } = await importWithDom(() => import("../src/agent-session/acpmux/floatingChatModel"));
      let toggled = 0;
      const floating = {
        state: { holding: true, collapsed: false, onTop: false },
        status: "idle" as const,
        title: "Chat",
        setOnTop() {},
        setCollapsed() {
          toggled += 1;
        },
        moveToTab() {},
        includeContext() {},
      };
      function Probe() {
        useFloatingKeys(floating as never);
        return createElement("div");
      }
      const host = doc.getElementById("root")!;
      const root = createRoot(host);
      act(() => root.render(createElement(Probe)));
      expect(keyListeners).toBe(1);

      setHidden(true);
      expect(keyListeners).toBe(0);
      doc.dispatchEvent(
        new dom.window.KeyboardEvent("keydown", { key: "j", metaKey: true, bubbles: true, cancelable: true }),
      );
      expect(toggled).toBe(0);

      setHidden(false);
      expect(keyListeners).toBe(1);
      doc.dispatchEvent(
        new dom.window.KeyboardEvent("keydown", { key: "j", metaKey: true, bubbles: true, cancelable: true }),
      );
      expect(toggled).toBe(1);

      act(() => root.unmount());
      expect(keyListeners).toBe(0);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("permissions/upkeep hibernates all 3 window permission event listeners while hidden", async () => {
    const { dom, saved, setHidden } = setupDom();
    const win = dom.window as unknown as Window & typeof globalThis;
    let permListeners = 0;
    const origAdd = win.addEventListener.bind(win);
    const origRemove = win.removeEventListener.bind(win);
    win.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type.startsWith("cmux-acpmux-permission")) permListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof win.addEventListener;
    win.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type.startsWith("cmux-acpmux-permission")) permListeners -= 1;
      return origRemove(type, fn, opts as AddEventListenerOptions);
    }) as typeof win.removeEventListener;

    try {
      const { usePermissionUpkeep } = await importWithDom(
        () => import("../src/agent-session/acpmux/permissions/upkeep"),
      );
      let retried = 0;
      const state = { supported: true, ready: false, uncertain: true, loading: false, busy: false } as never;
      const actions = {
        onRetry: () => (retried += 1),
        onRevoke() {},
        onRefresh() {},
      };
      function Probe() {
        usePermissionUpkeep(state, actions, true, true);
        return createElement("div");
      }
      const host = dom.window.document.getElementById("root")!;
      const root = createRoot(host);
      act(() => root.render(createElement(Probe)));
      expect(permListeners).toBe(3);

      setHidden(true);
      expect(permListeners).toBe(0);
      win.dispatchEvent(new dom.window.Event("cmux-acpmux-permissionRetry"));
      expect(retried).toBe(0);

      setHidden(false);
      expect(permListeners).toBe(3);
      win.dispatchEvent(new dom.window.Event("cmux-acpmux-permissionRetry"));
      expect(retried).toBe(1);

      act(() => root.unmount());
      expect(permListeners).toBe(0);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("nativeEditorMenu hibernates capture contextmenu listener while hidden and builds rows without flatMap", async () => {
    const { dom, saved, setHidden } = setupDom();
    const container = dom.window.document.getElementById("root")!;
    let menuListeners = 0;
    const origAdd = container.addEventListener.bind(container);
    const origRemove = container.removeEventListener.bind(container);
    container.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "contextmenu") menuListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof container.addEventListener;
    container.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "contextmenu") menuListeners -= 1;
      return origRemove(type, fn, opts as AddEventListenerOptions);
    }) as typeof container.removeEventListener;

    try {
      const { editorMenuRows, installNativeEditorMenu } = await importWithDom(
        () => import("../src/pages/editor/nativeEditorMenu"),
      );
      const editor = {
        getAction: (id: string) =>
          id === "editor.action.changeAll" || id === "editor.action.clipboardCopyAction"
            ? { id, label: id, isSupported: () => true, run: async () => {} }
            : null,
      } as never;
      const rows = editorMenuRows(editor);
      expect(rows.map((r) => r.id)).toEqual([
        "editor.action.changeAll",
        "separator:editor.action.clipboardCopyAction",
        "editor.action.clipboardCopyAction",
      ]);

      const handle = installNativeEditorMenu(editor, container);
      expect(menuListeners).toBe(1);

      setHidden(true);
      expect(menuListeners).toBe(0);

      setHidden(false);
      expect(menuListeners).toBe(1);

      handle.dispose();
      expect(menuListeners).toBe(0);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("localizedRoot renderLocalized hibernates languagechange listener while hidden and catches up on reveal", async () => {
    const { dom, saved, setHidden } = setupDom();
    const win = dom.window as unknown as Window & typeof globalThis;
    let langListeners = 0;
    const origAdd = win.addEventListener.bind(win);
    const origRemove = win.removeEventListener.bind(win);
    win.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "languagechange") langListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof win.addEventListener;
    win.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "languagechange") langListeners -= 1;
      return origRemove(type, fn, opts as AddEventListenerOptions);
    }) as typeof win.removeEventListener;

    try {
      const { renderLocalized } = await importWithDom(() => import("../src/pages/shared/localizedRoot"));
      const renders: string[] = [];
      const fakeRoot = {
        render(node: unknown) {
          renders.push(String(node));
        },
      } as never;
      renderLocalized(
        fakeRoot,
        { en: { hello: "Hello" }, fr: { hello: "Bonjour" } },
        (s) => s.language,
        (s) => s.t("hello"),
      );
      const activeListeners = langListeners;
      expect(activeListeners).toBeGreaterThanOrEqual(1);
      expect(renders).toHaveLength(1);

      setHidden(true);
      expect(langListeners).toBe(activeListeners - 1);
      Object.defineProperty(dom.window.navigator, "languages", { configurable: true, value: ["fr"] });
      win.dispatchEvent(new dom.window.Event("languagechange"));
      expect(renders).toHaveLength(1);

      setHidden(false);
      expect(langListeners).toBe(activeListeners);
      expect(renders).toHaveLength(2);
      expect(dom.window.document.title).toBe("Bonjour");
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("cloudSignIn hibernates deadline timer while hidden, guards early wake, and expires on reveal past deadline", async () => {
    const { dom, saved, setHidden } = setupDom();
    const { CLOUD_SIGN_IN_ANSWERS, waitForCloudSignIn } = await importWithDom(
      () => import("../src/agent-session/acpmux/cloudSignIn"),
    );
    const timers = installFakeTimers(dom.window as unknown as Window & typeof globalThis);
    try {
      const cancelled: unknown[] = [];
      const wait = waitForCloudSignIn(
        async (method, params) => {
          if (method === "cloud.signInCancel") cancelled.push(params);
          return new Promise(() => {});
        },
        "k1",
        5000,
      );
      expect(timers.activeCount()).toBe(1);

      timers.fireFirstEarly();
      expect(timers.activeCount()).toBe(1);
      expect(cancelled).toHaveLength(0);

      setHidden(true);
      expect(timers.activeCount()).toBe(0);
      timers.advance(6000);
      expect(cancelled).toHaveLength(0);

      setHidden(false);
      expect(await wait.ended).toEqual(CLOUD_SIGN_IN_ANSWERS.expired);
      expect(cancelled).toEqual([{ expired: true }]);
      expect(timers.activeCount()).toBe(0);
    } finally {
      timers.restore();
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);

  test("attachmentSources hibernates deadline timer while hidden, guards early wake, and cleans up on resolve", async () => {
    const { dom, saved, setHidden } = setupDom();
    const { attachSources } = await importWithDom(
      () => import("../src/agent-session/acpmux/composer/attachmentSources"),
    );
    const timers = installFakeTimers(dom.window as unknown as Window & typeof globalThis);
    try {
      const files = [{ name: "a.png" }] as unknown as File[];
      const p = attachSources("paste", files, () => new Promise(() => {}), 1000);
      expect(timers.activeCount()).toBe(1);

      timers.fireFirstEarly();
      await Promise.resolve();
      expect(timers.activeCount()).toBe(1);

      setHidden(true);
      expect(timers.activeCount()).toBe(0);
      timers.advance(2000);

      setHidden(false);
      expect(await p).toEqual([undefined]);
      expect(timers.activeCount()).toBe(0);
    } finally {
      timers.restore();
      await teardownDom(saved, { window: dom.window });
    }
  }, 15_000);
});

describe("Wave 4X hot-path allocation & ??= equivalence", () => {
  test("modelCatalogHost sessionCatalogKey and reset work cleanly without ??=", async () => {
    const { modelCatalogState, resetModelCatalogForTests, sessionCatalogKey } =
      await import("../src/agent-session/acpmux/modelCatalogHost");
    resetModelCatalogForTests();
    expect(modelCatalogState().provisional).toBe(true);
    expect(sessionCatalogKey({ harness: "claude", model: "opus" })).toBe("6:claude,4:opus,u");
  });

  test("lazyAgentPaneChunks exports chunk getters cleanly without ??=", async () => {
    const { loadedModelPicker } = await import("../src/agent-session/acpmux/lazyAgentPaneChunks");
    expect(typeof loadedModelPicker).toBe("function");
  });

  test("pageHostClient agentPageOp maps renamed methods cleanly without ??=", async () => {
    const { agentPageOp, pageHostClient } = await import("../src/agent-session/acpmux/pageHostClient");
    expect(agentPageOp("ready")).toBe("cmux.agent.handshake");
    expect(agentPageOp("chat.persistSession")).toBe("cmux.agent.session.persist");
    expect(agentPageOp("models.catalog")).toBe("cmux.agent.models.catalog");
    expect(pageHostClient()).toBeNull();
  });

  test("previewCardTime formats and caches minute labels cleanly without ??=", async () => {
    const { resetTimeLabelCache, timeLabel } =
      await import("../src/agent-session/acpmux/threadMinimap/previewCardTime");
    resetTimeLabelCache();
    const t = Date.UTC(2026, 0, 1, 12, 30, 0);
    const first = timeLabel(t);
    expect(timeLabel(t + 15_000)).toBe(first);
    expect(first.length).toBeGreaterThan(0);
    resetTimeLabelCache();
  });

  test("composerV2 resolves cleanly without ??=", async () => {
    const mod = await import("../src/agent-session/acpmux/composerV2");
    expect(typeof mod.useComposerV2).toBe("function");
    expect(typeof mod.useComposerLookWithV2).toBe("function");
  });

  test("harnessIcons remembers icons and notifies listeners without ??= or forEach closures", async () => {
    const { harnessIcon, rememberHarnessIcons, subscribeHarnessIcons } =
      await import("../src/agent-session/shared/harnessIcons");
    let notifications = 0;
    const unsub = subscribeHarnessIcons(() => {
      notifications += 1;
    });
    rememberHarnessIcons([{ id: "w4x-harness", iconSpec: { kind: "emoji", text: "⚡", source: "profile" } }]);
    expect(harnessIcon("w4x-harness")).toEqual({ kind: "emoji", text: "⚡", source: "profile" });
    expect(notifications).toBe(1);
    rememberHarnessIcons([{ id: "w4x-harness", iconSpec: { kind: "emoji", text: "⚡", source: "profile" } }]);
    expect(notifications).toBe(1);
    unsub();
  });
});
