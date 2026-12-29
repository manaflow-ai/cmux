import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";
const PAGE_HIDDEN_ATTRIBUTE = "data-cmux-page-hidden";

const scope = globalThis as Record<string, unknown>;

type DomEnv = {
  dom: JSDOM;
  win: JSDOM["window"];
  doc: Document;
  saved: Array<readonly [string, boolean, unknown]>;
  setHidden: (hidden: boolean) => void;
};

function setupDom(url = "https://cmux.test/"): DomEnv {
  const dom = new JSDOM("<!doctype html><html><body><div id=root></div></body></html>", {
    url,
    pretendToBeVisual: true,
  });
  const win = dom.window;
  const doc = win.document;
  const keys = [
    "window",
    "document",
    "location",
    "navigator",
    "HTMLElement",
    "HTMLInputElement",
    "Element",
    "Node",
    "Event",
    "CustomEvent",
    "KeyboardEvent",
    "FocusEvent",
    "PointerEvent",
    "MutationObserver",
    "ResizeObserver",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "IS_REACT_ACT_ENVIRONMENT",
    "__cmuxPaintAfter",
  ];
  const saved: Array<readonly [string, boolean, unknown]> = keys.map((key) => [key, key in scope, scope[key]]);
  let hiddenFlag = false;
  Object.defineProperty(doc, "hidden", {
    configurable: true,
    get: () => hiddenFlag,
  });
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    get: () => (hiddenFlag ? "hidden" : "visible"),
  });
  Object.assign(scope, {
    window: win,
    document: doc,
    location: win.location,
    navigator: win.navigator,
    HTMLElement: win.HTMLElement,
    HTMLInputElement: win.HTMLInputElement,
    Element: win.Element,
    Node: win.Node,
    Event: win.Event,
    CustomEvent: win.CustomEvent,
    KeyboardEvent: win.KeyboardEvent,
    FocusEvent: win.FocusEvent,
    PointerEvent: (win as unknown as Record<string, unknown>).PointerEvent ?? win.MouseEvent,
    MutationObserver: win.MutationObserver,
    getComputedStyle: win.getComputedStyle.bind(win),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  const setHidden = (hidden: boolean) => {
    hiddenFlag = hidden;
    if (hidden) doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
    else doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    doc.dispatchEvent(new win.Event("visibilitychange"));
  };
  return { dom, win, doc, saved, setHidden };
}

function installFakeTimers(win: JSDOM["window"]) {
  const origSet = globalThis.setTimeout;
  const origClear = globalThis.clearTimeout;
  const origNow = Date.now;
  const origPerfNow = performance.now.bind(performance);
  const origWinSet = win.setTimeout;
  const origWinClear = win.clearTimeout;
  let now = 10_000;
  let nextId = 1;
  const pending = new Map<number, { due: number; fn: () => void }>();

  const fakeSet = ((fn: () => void, ms = 0) => {
    const id = nextId++;
    pending.set(id, { due: now + Math.max(0, ms), fn });
    return id as unknown as ReturnType<typeof setTimeout>;
  }) as unknown as typeof setTimeout;
  const fakeClear = ((id: unknown) => {
    pending.delete(Number(id));
  }) as unknown as typeof clearTimeout;

  scope.setTimeout = fakeSet;
  scope.clearTimeout = fakeClear;
  Date.now = () => now;
  performance.now = () => now;
  win.setTimeout = fakeSet as unknown as typeof win.setTimeout;
  win.clearTimeout = fakeClear as unknown as typeof win.clearTimeout;

  return {
    now: () => now,
    count: () => pending.size,
    advance(ms: number) {
      const target = now + ms;
      while (true) {
        let earliestId: number | undefined;
        let earliestDue = Infinity;
        for (const [id, item] of pending) {
          if (item.due <= target && item.due < earliestDue) {
            earliestDue = item.due;
            earliestId = id;
          }
        }
        if (earliestId === undefined) break;
        const item = pending.get(earliestId)!;
        pending.delete(earliestId);
        now = item.due;
        item.fn();
      }
      now = target;
    },
    restore() {
      pending.clear();
      scope.setTimeout = origSet;
      scope.clearTimeout = origClear;
      Date.now = origNow;
      performance.now = origPerfNow;
      win.setTimeout = origWinSet;
      win.clearTimeout = origWinClear;
    },
  };
}

test("interfaceScale hibernates window scale listener while hidden and reconciles on reveal", async () => {
  const env = setupDom();
  try {
    const mod = await importWithDom(() => import("../src/ui/interfaceScale"));
    let activeScaleListeners = 0;
    const origAdd = env.win.addEventListener.bind(env.win);
    const origRemove = env.win.removeEventListener.bind(env.win);
    env.win.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === mod.INTERFACE_SCALE_EVENT) activeScaleListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof env.win.addEventListener;
    env.win.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === mod.INTERFACE_SCALE_EVENT) activeScaleListeners -= 1;
      return origRemove(type, fn, opts as EventListenerOptions);
    }) as typeof env.win.removeEventListener;

    env.doc.documentElement.style.setProperty("--cmux-interface-scale", "1");
    expect(mod.interfaceScale(env.win as unknown as Window)).toBe(1);

    let hits = 0;
    const stop = mod.onInterfaceScaleChange(
      () => {
        hits += 1;
      },
      env.win as unknown as Window,
    );
    expect(activeScaleListeners).toBe(1);

    env.win.dispatchEvent(new env.win.Event(mod.INTERFACE_SCALE_EVENT));
    expect(hits).toBe(1);

    // Hide: detaches listener and ignores scale events while parked.
    env.setHidden(true);
    expect(activeScaleListeners).toBe(0);
    env.win.dispatchEvent(new env.win.Event(mod.INTERFACE_SCALE_EVENT));
    expect(hits).toBe(1);

    // Scale changes while hidden -> reveal re-attaches and reconciles once.
    env.doc.documentElement.style.setProperty("--cmux-interface-scale", "1.25");
    env.setHidden(false);
    expect(activeScaleListeners).toBe(1);
    expect(hits).toBe(2);
    expect(mod.interfaceScale(env.win as unknown as Window)).toBe(1.25);

    stop();
    expect(activeScaleListeners).toBe(0);
  } finally {
    await teardownDom(env.saved, { window: env.dom.window });
  }
}, 15_000);

test("useMenuWindow hibernates capture keyboard listeners while hidden and cleans up on unmount", async () => {
  const env = setupDom();
  try {
    const [{ act }, { createRoot }, mod] = await importWithDom(() =>
      Promise.all([import("react"), import("react-dom/client"), import("../src/ui/menuWindow")]),
    );
    let keyListeners = 0;
    const origAdd = env.doc.addEventListener.bind(env.doc);
    const origRemove = env.doc.removeEventListener.bind(env.doc);
    env.doc.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "keydown" || type === "keyup") keyListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof env.doc.addEventListener;
    env.doc.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "keydown" || type === "keyup") keyListeners -= 1;
      return origRemove(type, fn, opts as EventListenerOptions);
    }) as typeof env.doc.removeEventListener;

    const label = (i: number) => `Item ${i}`;
    const sizes = [30, 30];
    let captured: unknown;
    function Harness({ open }: { open: boolean }) {
      captured = mod.useMenuWindow(open, sizes, label, 0);
      return <div />;
    }

    const rootEl = env.doc.getElementById("root")!;
    const root = createRoot(rootEl);
    await act(async () => {
      root.render(<Harness open={true} />);
    });
    expect(captured).toBeDefined();
    expect(keyListeners).toBe(2);

    env.setHidden(true);
    expect(keyListeners).toBe(0);

    env.setHidden(false);
    expect(keyListeners).toBe(2);

    await act(async () => {
      root.unmount();
    });
    expect(keyListeners).toBe(0);
  } finally {
    await teardownDom(env.saved, { window: env.dom.window });
  }
}, 15_000);

test("followScrollEdges hibernates MutationObserver and scroll listener while hidden and catches up on reveal", async () => {
  const env = setupDom();
  try {
    let moActive = 0;
    const OrigMO = env.win.MutationObserver;
    const WrappedMO = class extends OrigMO {
      private active = false;
      override observe(target: Node, options?: MutationObserverInit) {
        if (!this.active) {
          this.active = true;
          moActive += 1;
        }
        super.observe(target, options);
      }
      override disconnect() {
        if (this.active) {
          this.active = false;
          moActive -= 1;
        }
        super.disconnect();
      }
    };
    scope.MutationObserver = WrappedMO;
    env.win.MutationObserver = WrappedMO as unknown as typeof env.win.MutationObserver;
    scope.ResizeObserver = class {
      observe() {}
      unobserve() {}
      disconnect() {}
    };
    let nextFrameId = 1;
    const frames = new Map<number, () => void>();
    scope.requestAnimationFrame = (fn: () => void) => {
      const id = nextFrameId++;
      frames.set(id, fn);
      return id;
    };
    scope.cancelAnimationFrame = (id: number) => {
      frames.delete(id);
    };

    const mod = await importWithDom(() => import("../src/ui/scrollEdges"));
    const scroller = env.doc.createElement("div");
    env.doc.body.appendChild(scroller);
    Object.defineProperty(scroller, "scrollHeight", { configurable: true, get: () => 300 });
    Object.defineProperty(scroller, "clientHeight", { configurable: true, get: () => 100 });
    Object.defineProperty(scroller, "scrollTop", { configurable: true, value: 0, writable: true });

    let scrollListeners = 0;
    const origAdd = scroller.addEventListener.bind(scroller);
    const origRemove = scroller.removeEventListener.bind(scroller);
    scroller.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "scroll") scrollListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof scroller.addEventListener;
    scroller.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "scroll") scrollListeners -= 1;
      return origRemove(type, fn, opts as EventListenerOptions);
    }) as typeof scroller.removeEventListener;

    const moBefore = moActive;
    const stop = mod.followScrollEdges(scroller, "y");
    expect(scrollListeners).toBe(1);
    // 1 observer for scrollEdges + 1 shared rootAttributeObserver (from onPageVisibilityChange)
    const moWhileVisible = moActive - moBefore;
    expect(moWhileVisible).toBeGreaterThanOrEqual(1);
    expect(scroller.hasAttribute("data-fade-bottom")).toBe(true);

    env.setHidden(true);
    expect(scrollListeners).toBe(0);
    expect(moActive - moBefore).toBe(moWhileVisible - 1);
    expect(frames.size).toBe(0);

    scroller.scrollTop = 100;
    env.setHidden(false);
    expect(scrollListeners).toBe(1);
    expect(moActive - moBefore).toBe(moWhileVisible);
    expect(frames.size).toBe(1);
    const queued = Array.from(frames.values());
    frames.clear();
    for (const fn of queued) fn();
    frames.clear();
    expect(scroller.hasAttribute("data-fade-top")).toBe(true);
    expect(scroller.hasAttribute("data-fade-bottom")).toBe(true);

    stop();
    expect(scrollListeners).toBe(0);
    expect(frames.size).toBe(0);
  } finally {
    await teardownDom(env.saved, { window: env.dom.window });
  }
}, 15_000);

test("FilesEmptyState cancels in-flight window drag listeners when page hides mid-drag", async () => {
  const env = setupDom();
  try {
    const [{ act }, { createRoot }, { FilesEmptyState }] = await importWithDom(() =>
      Promise.all([import("react"), import("react-dom/client"), import("../src/pages/files/FilesEmptyState")]),
    );
    let pointerListeners = 0;
    const origAdd = env.win.addEventListener.bind(env.win);
    const origRemove = env.win.removeEventListener.bind(env.win);
    env.win.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "pointermove" || type === "pointerup" || type === "pointercancel") pointerListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof env.win.addEventListener;
    env.win.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "pointermove" || type === "pointerup" || type === "pointercancel") pointerListeners -= 1;
      return origRemove(type, fn, opts as EventListenerOptions);
    }) as typeof env.win.removeEventListener;

    const rootEl = env.doc.getElementById("root")!;
    const root = createRoot(rootEl);
    await act(async () => {
      root.render(
        <FilesEmptyState
          homeDir="/Users/dev"
          recentFolders={[{ name: "cmux", path: "/Users/dev/cmux/", openedAt: 1 }]}
          draggingPath={undefined}
          notice={undefined}
          onChooseFolder={() => {}}
          onOpenFolder={() => {}}
          onStartDragFolder={() => {}}
        />,
      );
    });
    const rowBtn = rootEl.querySelector<HTMLButtonElement>(".fv-home-row");
    expect(rowBtn).toBeTruthy();
    expect(rowBtn!.textContent).toContain("~");

    await act(async () => {
      rowBtn!.dispatchEvent(
        new env.win.MouseEvent("pointerdown", { bubbles: true, button: 0, clientX: 10, clientY: 10 }),
      );
    });
    expect(pointerListeners).toBe(3);

    // Hiding the page mid-drag releases all 3 window pointer listeners immediately.
    env.setHidden(true);
    expect(pointerListeners).toBe(0);

    await act(async () => {
      root.unmount();
    });
  } finally {
    await teardownDom(env.saved, { window: env.dom.window });
  }
}, 15_000);

test("onboarding useOnline hibernates online/offline window listeners while hidden and catches up on reveal", async () => {
  const env = setupDom();
  try {
    let onlineState = true;
    Object.defineProperty(env.win.navigator, "onLine", {
      configurable: true,
      get: () => onlineState,
    });
    const [{ act }, { createRoot }, { useOnline }] = await importWithDom(() =>
      Promise.all([import("react"), import("react-dom/client"), import("../src/pages/onboarding/parts")]),
    );
    let netListeners = 0;
    const origAdd = env.win.addEventListener.bind(env.win);
    const origRemove = env.win.removeEventListener.bind(env.win);
    env.win.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "online" || type === "offline") netListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof env.win.addEventListener;
    env.win.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "online" || type === "offline") netListeners -= 1;
      return origRemove(type, fn, opts as EventListenerOptions);
    }) as typeof env.win.removeEventListener;

    function Probe() {
      const online = useOnline();
      return <span data-online={String(online)} />;
    }

    const rootEl = env.doc.getElementById("root")!;
    const root = createRoot(rootEl);
    await act(async () => {
      root.render(<Probe />);
    });
    expect(netListeners).toBe(2);
    expect(rootEl.querySelector("span")!.getAttribute("data-online")).toBe("true");

    env.setHidden(true);
    expect(netListeners).toBe(0);

    onlineState = false;
    await act(async () => {
      env.setHidden(false);
    });
    expect(netListeners).toBe(2);
    expect(rootEl.querySelector("span")!.getAttribute("data-online")).toBe("false");

    await act(async () => {
      root.unmount();
    });
    expect(netListeners).toBe(0);
  } finally {
    await teardownDom(env.saved, { window: env.dom.window });
  }
}, 15_000);

test("mountChangelogPage hibernates hashchange and languagechange listeners while hidden and reconciles on reveal", async () => {
  const env = setupDom("https://cmux.test/#/?to=1.0.0");
  try {
    const [{ act }, mod] = await importWithDom(() =>
      Promise.all([import("react"), import("../src/pages/changelog/main")]),
    );
    const timers = installFakeTimers(env.win);
    try {
      let hashListeners = 0;
      let langListeners = 0;
      const origAdd = env.win.addEventListener.bind(env.win);
      const origRemove = env.win.removeEventListener.bind(env.win);
      env.win.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
        if (type === "hashchange") hashListeners += 1;
        if (type === "languagechange") langListeners += 1;
        return origAdd(type, fn, opts as AddEventListenerOptions);
      }) as typeof env.win.addEventListener;
      env.win.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
        if (type === "hashchange") hashListeners -= 1;
        if (type === "languagechange") langListeners -= 1;
        return origRemove(type, fn, opts as EventListenerOptions);
      }) as typeof env.win.removeEventListener;

      const fakeClient = {
        call: async (method: string) => {
          if (method === "changelog.list") return { builds: [], current: "1.0.0" };
          return {};
        },
        on: () => () => {},
      };
      const rootEl = env.doc.getElementById("root")!;
      let store!: ReturnType<typeof mod.mountChangelogPage>;
      await act(async () => {
        store = mod.mountChangelogPage(rootEl, fakeClient as never);
        await Promise.resolve();
        await Promise.resolve();
      });
      const spans: Array<string | undefined> = [];
      const origSetSpan = store.setSpan.bind(store);
      store.setSpan = (span) => {
        spans.push(span?.to);
        return origSetSpan(span);
      };
      const initialHashCount = hashListeners;
      const initialLangCount = langListeners;
      expect(initialHashCount).toBeGreaterThanOrEqual(1);
      expect(initialLangCount).toBeGreaterThanOrEqual(1);

      env.setHidden(true);
      expect(hashListeners).toBe(initialHashCount - 1);
      expect(langListeners).toBe(initialLangCount - 1);

      env.win.location.hash = "#/?to=2.0.0";
      env.win.dispatchEvent(new env.win.Event("hashchange"));
      expect(spans).toEqual([]);

      await act(async () => {
        env.setHidden(false);
        await Promise.resolve();
      });
      expect(hashListeners).toBe(initialHashCount);
      expect(langListeners).toBe(initialLangCount);
      expect(spans).toEqual(["2.0.0"]);
      await act(async () => {
        timers.advance(500);
      });
    } finally {
      timers.restore();
    }
  } finally {
    await teardownDom(env.saved, { window: env.dom.window });
  }
}, 15_000);

test("GuestSendQueue and ChiefOutbox hibernate retry timers while hidden and respect early-wake remaining delay", async () => {
  const env = setupDom();
  try {
    const [
      { GuestPrompts },
      { GuestSendQueue, GUEST_PROMPT_GAP_MS },
      { ChiefOutbox },
      { ChiefUnavailable },
      { memoryStorage },
    ] = await importWithDom(() =>
      Promise.all([
        import("../src/agent-session/guest/guestPrompts"),
        import("../src/agent-session/guest/guestSendQueue"),
        import("../src/chief-web/outbox"),
        import("../src/chief-web/api"),
        import("../src/agent-session/guest/fixtures/liveChat"),
      ]),
    );
    const timers = installFakeTimers(env.win);
    try {
      // 1. GuestSendQueue pacing hibernation + early-wake guard
      const prompts = new GuestPrompts("guest-hib", memoryStorage());
      prompts.add("first");
      prompts.add("second");
      const sent: string[] = [];
      const queue = new GuestSendQueue(prompts, (p) => {
        sent.push(p.text);
        return true;
      });
      queue.snapshot([]);
      expect(sent).toEqual(["first"]);
      expect(timers.count()).toBe(1);

      env.setHidden(true);
      expect(timers.count()).toBe(0);

      // Advance only part of the gap while hidden -> reveal must re-arm remaining delay, not fire early.
      timers.advance(200);
      env.setHidden(false);
      expect(sent).toEqual(["first"]);
      expect(timers.count()).toBe(1);

      timers.advance(GUEST_PROMPT_GAP_MS - 200);
      expect(sent).toEqual(["first", "second"]);
      expect(timers.count()).toBe(0);
      queue.stop();

      // 2. ChiefOutbox backoff hibernation + overdue catch-up on reveal
      const chiefPrompts = new GuestPrompts("chief-hib", memoryStorage());
      chiefPrompts.add("ping");
      let calls = 0;
      const outbox = new ChiefOutbox(
        chiefPrompts,
        {
          send: async () => {
            calls += 1;
            if (calls === 1) throw new ChiefUnavailable();
          },
        },
        () => {},
      );
      outbox.connected();
      await Promise.resolve();
      await Promise.resolve();
      expect(calls).toBe(1);
      expect(timers.count()).toBe(1);

      env.setHidden(true);
      expect(timers.count()).toBe(0);

      // Advance past the 1s backoff while hidden -> reveal fires immediately with 0 timers left.
      timers.advance(1_500);
      expect(calls).toBe(1);
      env.setHidden(false);
      await Promise.resolve();
      await Promise.resolve();
      expect(calls).toBe(2);
      expect(timers.count()).toBe(0);
      outbox.stop();
    } finally {
      timers.restore();
    }
  } finally {
    await teardownDom(env.saved, { window: env.dom.window });
  }
}, 15_000);

test("hot-path allocation cuts preserve exact outputs across catalog, incoming, picker, menus, and subagentShown", async () => {
  const [catalog, incoming, picker, menus, subagent] = await Promise.all([
    import("../src/agent-session/acpmux/direct/catalog"),
    import("../src/agent-session/acpmux/rows/incoming"),
    import("../src/agent-session/acpmux/composerPickerEntries"),
    import("../src/agent-session/acpmux/header/nativeMenuBindings"),
    import("../src/agent-session/acpmux/subagents/subagentShown"),
  ]);

  // 1. direct/catalog
  const folderCatalog = catalog.normalizeFolderProfiles({
    folderProfiles: [
      {
        id: "p1",
        folder: "/repo",
        path: "/repo/.cmux",
        state: "enabled",
        displayName: "Repo Profile",
        family: "claude",
        icon: "spark",
        diagnostics: [{ message: "ok" }],
        models: [
          {
            id: "m1",
            name: "Model 1",
            efforts: ["low", 42, "high"],
            serviceTiers: ["flex", { id: "priority", name: "Priority", description: "Fast" }],
            contextWindow: 200_000,
            isDefault: true,
          },
        ],
      },
    ],
  });
  expect(folderCatalog).toHaveLength(1);
  expect(folderCatalog[0]!.folder).toEqual({
    folder: "/repo",
    path: "/repo/.cmux",
    state: "enabled",
    diagnostic: "ok",
  });
  expect(folderCatalog[0]!.models[0]!.efforts).toEqual(["low", "high"]);
  expect(folderCatalog[0]!.models[0]!.serviceTiers).toEqual([
    "flex",
    { id: "priority", name: "Priority", description: "Fast" },
  ]);

  const normalized = catalog.normalizeCatalog({
    defaultHarness: "missing",
    harnesses: {
      claude: {
        displayName: "Claude",
        kind: "agent",
        family: "claude",
        models: [{ id: "sonnet" }],
        start: { model: "sonnet", effort: "high", modelSource: "saved", newTab: { model: "opus", effort: "low" } },
        reported: { startModeId: "auto", modes: [{ id: "auto", name: "Auto" }] },
        auth: { login: "alice" },
      },
    },
  });
  expect(normalized[0]!.noDefault).toBe(true);
  expect(normalized[0]!.start?.newTab).toEqual({ model: "opus", effort: "low" });
  expect(normalized[0]!.ownStartMode).toBe("auto");
  expect(normalized[0]!.auth).toEqual({ login: "alice" });

  // 3. rows/incoming
  const msgRow = incoming.userPrompt({
    content: "hello from peer",
    incoming: { kind: "message", sender: { name: "Bot", harness: "codex", relay: "peer-1", unverified: true } },
    sentFrom: { promptId: "p1", harness: "codex", label: "Codex", confirmed: true },
  });
  expect(msgRow.untyped).toBe(true);
  expect(msgRow.sentFrom).toEqual({ promptId: "p1", harness: "codex", label: "Codex", confirmed: true });
  expect(msgRow.incoming?.kind).toBe("message");
  if (msgRow.incoming?.kind === "message") {
    expect(msgRow.incoming.message.name).toBe("Bot");
    expect(msgRow.incoming.message.lookup).toBe("peer-1");
    expect(msgRow.incoming.message.unverified).toBe(true);
  }

  // 4. composerPickerEntries
  const entries = picker.composerPickerEntries({
    catalog: [
      { id: "gemini", name: "Gemini", models: [] },
      { id: "claude", name: "Claude", models: [] },
    ],
  } as never);
  expect(entries.map((e) => e.id)).toEqual(["claude"]);

  // 5. nativeMenuBindings
  let picked = "";
  const binding = menus.nativeChatMenu([
    { key: "wrap", label: "Wrap", icon: "wrap", onSelect: () => void (picked = "wrap") },
    "separator",
    {
      key: "mode",
      label: "Mode",
      icon: "mode",
      children: [{ key: "auto", label: "Auto", on: true, onSelect: () => void (picked = "auto") }],
    },
  ]);
  expect(binding?.items).toHaveLength(2);
  expect(binding?.items[1]?.separatorBefore).toBe(true);
  expect(binding?.items[1]?.children?.[0]?.checked).toBe(true);
  binding?.invoke("mode/auto");
  expect(picked).toBe("auto");

  const custom = menus.nativeCustomizeMenu([
    {
      id: "pin",
      label: "Pin",
      checked: true,
      destructive: true,
      separatorBefore: true,
      onSelect: () => void (picked = "pin"),
    },
  ]);
  expect(custom.items[0]).toEqual({
    id: "context:pin",
    label: "Pin",
    enabled: true,
    checked: true,
    role: "destructive",
    separatorBefore: true,
  });
  custom.invoke("context:pin");
  expect(picked).toBe("pin");

  // 6. subagentShown
  expect(
    subagent.shownSubagentFacts({ state: "running", startedAt: 1000, endedAt: 2000, model: "sonnet" }, 50),
  ).toEqual({
    state: "running",
    sinceMs: 1050,
    model: "sonnet",
  });
  expect(subagent.shownSubagentFacts({ state: "done", startedAt: 0, endedAt: 0, model: undefined })).toEqual({
    state: "done",
  });
}, 15_000);
