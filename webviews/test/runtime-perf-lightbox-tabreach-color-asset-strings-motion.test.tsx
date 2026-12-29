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

function setupDom(): DomEnv {
  const dom = new JSDOM("<!doctype html><html><body><div id=root></div></body></html>", {
    url: "https://cmux.test/",
    pretendToBeVisual: true,
  });
  const win = dom.window;
  const doc = win.document;
  const keys = [
    "window",
    "document",
    "location",
    "navigator",
    "localStorage",
    "HTMLElement",
    "HTMLInputElement",
    "Element",
    "Node",
    "Event",
    "CustomEvent",
    "KeyboardEvent",
    "MouseEvent",
    "FocusEvent",
    "PointerEvent",
    "MutationObserver",
    "ResizeObserver",
    "getComputedStyle",
    "matchMedia",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "IS_REACT_ACT_ENVIRONMENT",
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
    localStorage: win.localStorage,
    HTMLElement: win.HTMLElement,
    HTMLInputElement: win.HTMLInputElement,
    Element: win.Element,
    Node: win.Node,
    Event: win.Event,
    CustomEvent: win.CustomEvent,
    KeyboardEvent: win.KeyboardEvent,
    MouseEvent: win.MouseEvent,
    FocusEvent: win.FocusEvent,
    PointerEvent: (win as unknown as Record<string, unknown>).PointerEvent ?? win.MouseEvent,
    MutationObserver: win.MutationObserver,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: win.requestAnimationFrame.bind(win),
    cancelAnimationFrame: win.cancelAnimationFrame.bind(win),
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
  const origWinSet = win.setTimeout;
  const origWinClear = win.clearTimeout;
  let now = 20_000;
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
  win.setTimeout = fakeSet as unknown as typeof win.setTimeout;
  win.clearTimeout = fakeClear as unknown as typeof win.clearTimeout;

  return {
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
      win.setTimeout = origWinSet;
      win.clearTimeout = origWinClear;
    },
  };
}

test("tabReach keepTabOnScreen and leaveOnScreenRef hibernate keydown listeners while hidden", async () => {
  const env = setupDom();
  try {
    const mod = await importWithDom(() => import("../src/ui/tabReach"));
    const region = env.doc.createElement("div");
    const btn = env.doc.createElement("button");
    btn.textContent = "Jump";
    region.appendChild(btn);
    env.doc.body.appendChild(region);

    let docKeys = 0;
    const origDocAdd = env.doc.addEventListener.bind(env.doc);
    const origDocRemove = env.doc.removeEventListener.bind(env.doc);
    env.doc.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "keydown") docKeys += 1;
      return origDocAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof env.doc.addEventListener;
    env.doc.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "keydown") docKeys -= 1;
      return origDocRemove(type, fn, opts as EventListenerOptions);
    }) as typeof env.doc.removeEventListener;

    let elKeys = 0;
    const origElAdd = btn.addEventListener.bind(btn);
    const origElRemove = btn.removeEventListener.bind(btn);
    btn.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "keydown") elKeys += 1;
      return origElAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof btn.addEventListener;
    btn.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "keydown") elKeys -= 1;
      return origElRemove(type, fn, opts as EventListenerOptions);
    }) as typeof btn.removeEventListener;

    expect(mod.tabStops(region)).toEqual([btn]);
    const stopKeep = mod.keepTabOnScreen(region);
    const stopLeave = mod.leaveOnScreenRef(btn);
    expect(docKeys).toBe(1);
    expect(elKeys).toBe(1);

    env.setHidden(true);
    expect(docKeys).toBe(0);
    expect(elKeys).toBe(0);

    env.setHidden(false);
    expect(docKeys).toBe(1);
    expect(elKeys).toBe(1);

    stopKeep();
    stopLeave?.();
    expect(docKeys).toBe(0);
    expect(elKeys).toBe(0);
  } finally {
    await teardownDom(env.saved, { window: env.dom.window });
  }
}, 15_000);

test("DiagramLightbox hibernates wheel and gesture stage listeners while hidden", async () => {
  const env = setupDom();
  try {
    const [{ act }, { createRoot }, { DiagramLightboxHost }, { DiagramLightboxStore }, { createStrings }] =
      await importWithDom(() =>
        Promise.all([
          import("react"),
          import("react-dom/client"),
          import("../src/pages/markdown/DiagramLightbox"),
          import("../src/pages/markdown/diagramLightboxStore"),
          import("../src/pages/shared/i18n"),
        ]),
      );

    let wheelAndGesture = 0;
    const origAdd = env.win.HTMLElement.prototype.addEventListener;
    const origRemove = env.win.HTMLElement.prototype.removeEventListener;
    env.win.HTMLElement.prototype.addEventListener = function (
      type: string,
      fn: EventListenerOrEventListenerObject,
      opts?: boolean | AddEventListenerOptions,
    ) {
      if (
        this.classList?.contains("md-diagram-lightbox-stage") &&
        (type === "wheel" || type === "gesturestart" || type === "gesturechange" || type === "gestureend")
      ) {
        wheelAndGesture += 1;
      }
      return origAdd.call(this, type, fn, opts);
    };
    env.win.HTMLElement.prototype.removeEventListener = function (
      type: string,
      fn: EventListenerOrEventListenerObject,
      opts?: boolean | EventListenerOptions,
    ) {
      if (
        this.classList?.contains("md-diagram-lightbox-stage") &&
        (type === "wheel" || type === "gesturestart" || type === "gesturechange" || type === "gestureend")
      ) {
        wheelAndGesture -= 1;
      }
      return origRemove.call(this, type, fn, opts);
    };

    const store = new DiagramLightboxStore();
    const svg = env.doc.createElementNS("http://www.w3.org/2000/svg", "svg");
    svg.setAttribute("viewBox", "0 0 100 100");
    store.open("Flow", svg);
    const strings = createStrings({ en: {} });

    const rootEl = env.doc.getElementById("root")!;
    const root = createRoot(rootEl);
    try {
      await act(async () => {
        root.render(<DiagramLightboxHost store={store} strings={strings} />);
      });
      expect(wheelAndGesture).toBe(4);

      env.setHidden(true);
      expect(wheelAndGesture).toBe(0);

      env.setHidden(false);
      expect(wheelAndGesture).toBe(4);

      await act(async () => {
        root.unmount();
      });
      expect(wheelAndGesture).toBe(0);
    } finally {
      env.win.HTMLElement.prototype.addEventListener = origAdd;
      env.win.HTMLElement.prototype.removeEventListener = origRemove;
    }
  } finally {
    await teardownDom(env.saved, { window: env.dom.window });
  }
}, 15_000);

test("ColorEditor hibernates prefers-color-scheme media listener while hidden and re-attaches on reveal", async () => {
  const env = setupDom();
  try {
    let mediaListeners = 0;
    const fakeMql = {
      matches: false,
      media: "(prefers-color-scheme: dark)",
      addEventListener: (_type: string, _fn: () => void) => {
        mediaListeners += 1;
      },
      removeEventListener: (_type: string, _fn: () => void) => {
        mediaListeners -= 1;
      },
    };
    const matchMedia = () => fakeMql as unknown as MediaQueryList;
    scope.matchMedia = matchMedia;
    env.win.matchMedia = matchMedia as unknown as typeof env.win.matchMedia;

    const [{ act }, { createRoot }, { ColorEditor }, { SettingsContext }] = await importWithDom(() =>
      Promise.all([
        import("react"),
        import("react-dom/client"),
        import("../src/pages/settings/editors/ColorEditor"),
        import("../src/pages/settings/context"),
      ]),
    );

    const fakeStore = {
      subscribe: () => () => {},
      getSnapshot: () => ({
        rows: new Map(),
        previews: new Map(),
        pending: new Map(),
        errors: new Map(),
        loaded: true,
      }),
      set: async () => {},
      preview: () => {},
      previewEnd: () => {},
    };
    const rootEl = env.doc.getElementById("root")!;
    const root = createRoot(rootEl);
    await act(async () => {
      root.render(
        <SettingsContext.Provider value={{ store: fakeStore as never, router: {} as never }}>
          <ColorEditor
            row={{ key: "home.bubbleColors.sent", default_label: "#0284FE" } as never}
            value=""
            disabled={false}
            labelId="lbl"
          />
        </SettingsContext.Provider>,
      );
    });
    expect(mediaListeners).toBe(1);

    env.setHidden(true);
    expect(mediaListeners).toBe(0);

    await act(async () => {
      env.setHidden(false);
    });
    expect(mediaListeners).toBe(1);

    await act(async () => {
      root.unmount();
    });
    expect(mediaListeners).toBe(0);
  } finally {
    await teardownDom(env.saved, { window: env.dom.window });
  }
}, 15_000);

test("AssetTab clears dragging state and releases dragend/blur window listeners when page hides mid-drag", async () => {
  const env = setupDom();
  try {
    const [{ act }, { createRoot }, { AssetTab }, { createStrings }] = await importWithDom(() =>
      Promise.all([
        import("react"),
        import("react-dom/client"),
        import("../src/icon-picker/AssetTab"),
        import("../src/pages/shared/i18n"),
      ]),
    );
    let dragListeners = 0;
    const origAdd = env.win.addEventListener.bind(env.win);
    const origRemove = env.win.removeEventListener.bind(env.win);
    env.win.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "dragend" || type === "blur") dragListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof env.win.addEventListener;
    env.win.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "dragend" || type === "blur") dragListeners -= 1;
      return origRemove(type, fn, opts as AddEventListenerOptions);
    }) as typeof env.win.removeEventListener;

    const rootEl = env.doc.getElementById("root")!;
    const root = createRoot(rootEl);
    await act(async () => {
      root.render(<AssetTab kind="image" sink={undefined} strings={createStrings({ en: {} })} onPicked={() => {}} />);
    });
    const container = rootEl.querySelector<HTMLDivElement>(".icon-asset")!;
    await act(async () => {
      container.dispatchEvent(new env.win.Event("dragover", { bubbles: true, cancelable: true }));
    });
    expect(container.hasAttribute("data-dragging")).toBe(true);
    expect(dragListeners).toBe(2);

    await act(async () => {
      env.setHidden(true);
    });
    expect(container.hasAttribute("data-dragging")).toBe(false);
    expect(dragListeners).toBe(0);

    await act(async () => {
      root.unmount();
    });
  } finally {
    await teardownDom(env.saved, { window: env.dom.window });
  }
}, 15_000);

test("useConnectStrings and useSignInStrings hibernate languagechange listeners while hidden and reconcile on reveal", async () => {
  const env = setupDom();
  try {
    let langs: readonly string[] = ["en-US"];
    Object.defineProperty(env.win.navigator, "languages", {
      configurable: true,
      get: () => langs,
    });
    const [{ act }, { createRoot }, connectMod, signInMod] = await importWithDom(() =>
      Promise.all([
        import("react"),
        import("react-dom/client"),
        import("../src/pages/shared/connect/strings"),
        import("../src/pages/shared/signIn/strings"),
      ]),
    );

    let langListeners = 0;
    const origAdd = env.win.addEventListener.bind(env.win);
    const origRemove = env.win.removeEventListener.bind(env.win);
    env.win.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "languagechange") langListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof env.win.addEventListener;
    env.win.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "languagechange") langListeners -= 1;
      return origRemove(type, fn, opts as AddEventListenerOptions);
    }) as typeof env.win.removeEventListener;

    function Probe() {
      const c = connectMod.useConnectStrings();
      const s = signInMod.useSignInStrings();
      return <span data-c={c.language} data-s={s.language} />;
    }

    const rootEl = env.doc.getElementById("root")!;
    const root = createRoot(rootEl);
    await act(async () => {
      root.render(<Probe />);
    });
    const activeBeforeHide = langListeners;
    expect(activeBeforeHide).toBeGreaterThanOrEqual(2);

    env.setHidden(true);
    expect(langListeners).toBe(activeBeforeHide - 2);

    langs = ["ja"];
    await act(async () => {
      env.setHidden(false);
    });
    expect(langListeners).toBe(activeBeforeHide);

    await act(async () => {
      root.unmount();
    });
    expect(langListeners).toBe(activeBeforeHide - 2);
  } finally {
    await teardownDom(env.saved, { window: env.dom.window });
  }
}, 15_000);

test("motionOwner transition hibernates end timer while hidden and respects early-wake remaining delay", async () => {
  const env = setupDom();
  try {
    const mod = await importWithDom(() => import("../src/agent-session/acpmux/conversation/motionOwner"));
    const timers = installFakeTimers(env.win);
    try {
      let settled = 0;
      const list = {
        offsetOf: () => 0,
        scrollBy: () => {},
        rowsAfter: () => ["r2"],
        settle: () => {
          settled += 1;
        },
      };
      const t = mod.transition(list, { cause: "disclosure", anchorRow: "r1", ms: 400 });
      expect(t.ended).toBe(false);
      expect(timers.count()).toBe(1);

      env.setHidden(true);
      expect(timers.count()).toBe(0);

      // Partial advance while hidden -> reveal re-arms remaining 250ms, does not settle early.
      timers.advance(150);
      env.setHidden(false);
      expect(t.ended).toBe(false);
      expect(settled).toBe(0);
      expect(timers.count()).toBe(1);

      timers.advance(250);
      expect(t.ended).toBe(true);
      expect(settled).toBe(1);
      expect(timers.count()).toBe(0);

      // Overdue while hidden -> settles immediately on reveal.
      const t2 = mod.transition(list, { cause: "append", anchorRow: "r1", ms: 200 });
      env.setHidden(true);
      expect(timers.count()).toBe(0);
      timers.advance(500);
      expect(t2.ended).toBe(false);
      env.setHidden(false);
      expect(t2.ended).toBe(true);
      expect(settled).toBe(2);
      expect(timers.count()).toBe(0);
    } finally {
      timers.restore();
    }
  } finally {
    await teardownDom(env.saved, { window: env.dom.window });
  }
}, 15_000);

test("hot-path spread cuts preserve exact outputs across cloudLastPick, chatStartPick, hostConfig, seedAdoption, contextInventory, cloudStartResume, and chipFace", async () => {
  const env = setupDom();
  try {
    const [cloudLast, chatStart, hostCfg, seed, ctxInv, cloudResume, chip] = await importWithDom(() =>
      Promise.all([
        import("../src/agent-session/acpmux/cloudLastPick"),
        import("../src/agent-session/acpmux/chatStartPick"),
        import("../src/agent-session/acpmux/direct/hostConfig"),
        import("../src/agent-session/acpmux/newtab/seedAdoption"),
        import("../src/agent-session/acpmux/context/contextInventory"),
        import("../src/agent-session/acpmux/cloudStartResume"),
        import("../src/agent-session/acpmux/chipFace"),
      ]),
    );

    // 1. cloudLastPick
    cloudLast.clearCloudLastPick();
    const sent: Array<[string, Record<string, unknown>]> = [];
    cloudLast.rememberCloudPick({ harness: "claude", model: "opus", effort: "high" }, async (m, p) => {
      sent.push([m, p]);
    });
    expect(cloudLast.cloudLastPick()).toEqual({ harness: "claude", model: "opus", effort: "high" });
    expect(sent[0]).toEqual(["newTab.remember", { agent: "claude", place: "cloud", model: "opus", effort: "high" }]);
    cloudLast.clearCloudLastPick();

    // 2. chatStartPick
    expect(
      chatStart.readStartAs({ harness: "codex", model: "gpt-5", effort: "medium", place: "machine", peer: "mac-2" }),
    ).toEqual({
      harness: "codex",
      model: "gpt-5",
      effort: "medium",
      place: "machine",
      peer: "mac-2",
    });
    expect(chatStart.readStartAs({ place: "local" })).toEqual({ place: "local" });

    // 3. direct/hostConfig
    expect(
      hostCfg.newSessionParams(
        { cwd: "/repo", peer: "peer-1" },
        "claude",
        true,
        "sonnet",
        ["/extra"],
        true,
        "reg-1",
        true,
      ),
    ).toEqual({
      cwd: "/repo",
      mcpServers: [],
      additionalDirectories: ["/extra"],
      _meta: {
        acpmux: {
          harness: "claude",
          peer: "peer-1",
          cloudRegistryId: "reg-1",
          model: "sonnet",
          noProject: true,
          restricted: true,
          autoPlace: true,
        },
      },
    });
    expect(hostCfg.liveDetails({ canFork: true, command: "claude" })).toEqual({ canFork: true, command: "claude" });

    // 4. seedAdoption
    expect(
      seed.seedAdoption({
        cwd: "/repo",
        draft: "hello",
        prompt: "go",
        promptTicket: { promptId: "p1", ticket: "t1" },
        harness: "claude",
        model: "opus",
        effort: "high",
        chooseFolder: true,
        githubRepository: "manaflow-ai/cmux",
      }),
    ).toEqual({
      cwd: "/repo",
      draft: "hello",
      prompt: "go",
      promptTicket: { promptId: "p1", ticket: "t1" },
      harness: "claude",
      model: "opus",
      effort: "high",
      chooseFolder: true,
      githubRepository: "manaflow-ai/cmux",
    });

    // 5. contextInventory
    const inv = ctxInv.parseInventory({
      parts: [{ id: "p1", source: "cmux-rules", label: "Rules", tokens: 100, channel: "main", text: "abc" }],
      totalTokens: 100,
      providerTotalTokens: 120,
      cmuxTokens: 100,
      maxTokens: 200_000,
      canEditOverrides: true,
      overrides: {
        cwd: "/repo",
        defaultText: "def",
        user: "usr",
        project: "prj",
        parts: { k1: { label: "K1", defaultText: "d1", user: "u1", project: "p1" } },
      },
    });
    expect(inv?.providerTotalTokens).toBe(120);
    expect(inv?.prompts.k1).toEqual({ label: "K1", defaultText: "d1", user: "u1", project: "p1" });

    // 6. cloudStartResume
    expect(
      cloudResume.readCloudStartResume({
        key: "k1",
        task: "ship",
        cwd: "/repo",
        home: true,
        harness: "claude",
        progress: { step: 1 },
        ended: { ok: false, code: "err", message: "boom", retryable: true },
        startedAtMs: 5000,
      }),
    ).toEqual({
      key: "k1",
      task: "ship",
      cwd: "/repo",
      home: true,
      harness: "claude",
      progress: { step: 1 },
      ended: { ok: false, code: "err", message: "boom", retryable: true },
      startedAt: 5000,
    });

    // 7. chipFace
    const mf = chip.modelFace("claude-opus-4", "Opus", "claude", {
      detail: "Medium",
      detailShort: "Med",
      detailUnfit: "unfit",
    });
    expect(mf).toEqual({
      mark: "claude",
      name: "Opus",
      model: "claude-opus-4",
      detail: "Medium",
      detailShort: "Med",
      detailUnfit: "unfit",
    } as never);
  } finally {
    await teardownDom(env.saved, { window: env.dom.window });
  }
}, 15_000);
