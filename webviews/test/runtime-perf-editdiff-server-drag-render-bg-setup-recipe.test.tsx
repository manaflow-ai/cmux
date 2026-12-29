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
    "localStorage",
    "HTMLElement",
    "HTMLInputElement",
    "Element",
    "Node",
    "Event",
    "CustomEvent",
    "StorageEvent",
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
    "addEventListener",
    "removeEventListener",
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
    StorageEvent: win.StorageEvent,
    KeyboardEvent: win.KeyboardEvent,
    MouseEvent: win.MouseEvent,
    FocusEvent: win.FocusEvent,
    PointerEvent: (win as unknown as Record<string, unknown>).PointerEvent ?? win.MouseEvent,
    MutationObserver: win.MutationObserver,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: win.requestAnimationFrame.bind(win),
    cancelAnimationFrame: win.cancelAnimationFrame.bind(win),
    addEventListener: win.addEventListener.bind(win),
    removeEventListener: win.removeEventListener.bind(win),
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
  let now = 30_000;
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

test("dragOut hibernates capture dragstart listener while hidden and re-attaches on reveal", async () => {
  const env = setupDom();
  try {
    const { installDragOut } = await importWithDom(() => import("../src/agent-session/acpmux/conversation/dragOut"));
    let dragListeners = 0;
    const origAdd = env.doc.addEventListener.bind(env.doc);
    const origRemove = env.doc.removeEventListener.bind(env.doc);
    env.doc.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "dragstart") dragListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof env.doc.addEventListener;
    env.doc.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "dragstart") dragListeners -= 1;
      return origRemove(type, fn, opts as AddEventListenerOptions);
    }) as typeof env.doc.removeEventListener;

    const sent: Array<[string, Record<string, unknown>]> = [];
    const stop = installDragOut(env.doc, async (method, params) => {
      sent.push([method, params]);
    });
    expect(dragListeners).toBe(1);

    const chip = env.doc.createElement("span");
    chip.setAttribute("data-path", "/repo/a.ts");
    env.doc.body.appendChild(chip);

    env.setHidden(true);
    expect(dragListeners).toBe(0);
    chip.dispatchEvent(new env.win.Event("dragstart", { bubbles: true, cancelable: true }));
    expect(sent).toEqual([]);

    env.setHidden(false);
    expect(dragListeners).toBe(1);
    chip.dispatchEvent(new env.win.Event("dragstart", { bubbles: true, cancelable: true }));
    expect(sent).toEqual([["file.drag", { path: "/repo/a.ts" }]]);

    stop();
    expect(dragListeners).toBe(0);
  } finally {
    await teardownDom(env.saved, { window: env.dom.window });
  }
}, 15_000);

test("renderBase hibernates theme/media listeners while hidden and refreshes cache epoch on reveal", async () => {
  const env = setupDom();
  try {
    let mediaListeners = 0;
    const fakeMql = {
      matches: false,
      media: "(prefers-color-scheme: dark)",
      addEventListener: () => {
        mediaListeners += 1;
      },
      removeEventListener: () => {
        mediaListeners -= 1;
      },
    };
    const matchMedia = () => fakeMql as unknown as MediaQueryList;
    scope.matchMedia = matchMedia;
    env.win.matchMedia = matchMedia as unknown as typeof env.win.matchMedia;

    let themeListeners = 0;
    const origAdd = env.win.addEventListener.bind(env.win);
    const origRemove = env.win.removeEventListener.bind(env.win);
    env.win.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "cmux-theme") themeListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof env.win.addEventListener;
    env.win.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "cmux-theme") themeListeners -= 1;
      return origRemove(type, fn, opts as AddEventListenerOptions);
    }) as typeof env.win.removeEventListener;

    const { renderFrameCSS } = await importWithDom(() => import("../src/agent-session/acpmux/conversation/renderBase"));
    const css1 = renderFrameCSS();
    expect(css1).toContain("--cmux-text:");
    expect(themeListeners).toBe(1);
    expect(mediaListeners).toBe(1);

    env.setHidden(true);
    expect(themeListeners).toBe(0);
    expect(mediaListeners).toBe(0);

    env.setHidden(false);
    expect(themeListeners).toBe(1);
    expect(mediaListeners).toBe(1);
    expect(renderFrameCSS()).toContain("--cmux-text:");
  } finally {
    await teardownDom(env.saved, { window: env.dom.window });
  }
}, 15_000);

test("ServerCardsPage and CloudEnvironmentEditorContent hibernate hashchange/languagechange while hidden", async () => {
  const env = setupDom("https://cmux.test/#/");
  try {
    const [
      { act },
      { createRoot },
      { ServerCardsPage },
      { default: CloudEnvironmentEditorContent },
      { createStrings },
    ] = await importWithDom(() =>
      Promise.all([
        import("react"),
        import("react-dom/client"),
        import("../src/pages/server-cards/ServerCardsPage"),
        import("../src/agent-session/acpmux/CloudEnvironmentEditorContent"),
        import("../src/pages/shared/i18n"),
      ]),
    );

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
      return origRemove(type, fn, opts as AddEventListenerOptions);
    }) as typeof env.win.removeEventListener;

    const rootEl = env.doc.getElementById("root")!;
    const root = createRoot(rootEl);
    await act(async () => {
      root.render(
        <>
          <ServerCardsPage client={null} strings={createStrings({ en: {} })} />
          <CloudEnvironmentEditorContent />
        </>,
      );
    });
    const baseHash = hashListeners;
    const baseLang = langListeners;
    expect(baseHash).toBeGreaterThanOrEqual(1);
    expect(baseLang).toBeGreaterThanOrEqual(1);

    env.setHidden(true);
    expect(hashListeners).toBe(baseHash - 1);
    expect(langListeners).toBe(baseLang - 1);

    await act(async () => {
      env.setHidden(false);
    });
    expect(hashListeners).toBe(baseHash);
    expect(langListeners).toBe(baseLang);

    await act(async () => {
      root.unmount();
    });
    expect(hashListeners).toBe(baseHash - 1);
    expect(langListeners).toBe(baseLang - 1);
  } finally {
    await teardownDom(env.saved, { window: env.dom.window });
  }
}, 15_000);

test("openBackgroundTasks hibernates storage listener while hidden and syncs newer focus on reveal", async () => {
  const env = setupDom();
  try {
    let storageListeners = 0;
    const origAdd = env.win.addEventListener.bind(env.win);
    const origRemove = env.win.removeEventListener.bind(env.win);
    scope.addEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "storage") storageListeners += 1;
      return origAdd(type, fn, opts as AddEventListenerOptions);
    }) as typeof env.win.addEventListener;
    scope.removeEventListener = ((type: string, fn: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "storage") storageListeners -= 1;
      return origRemove(type, fn, opts as AddEventListenerOptions);
    }) as typeof env.win.removeEventListener;

    const [{ act }, { createRoot }, mod] = await importWithDom(() =>
      Promise.all([
        import("react"),
        import("react-dom/client"),
        import("../src/agent-session/acpmux/backgroundTasks/openBackgroundTasks"),
      ]),
    );

    let latest: ReturnType<typeof mod.useBackgroundFocus>;
    function Probe() {
      latest = mod.useBackgroundFocus("sess-5c");
      return <div />;
    }

    const rootEl = env.doc.getElementById("root")!;
    const root = createRoot(rootEl);
    await act(async () => {
      root.render(<Probe />);
    });
    expect(storageListeners).toBe(1);

    env.setHidden(true);
    expect(storageListeners).toBe(0);

    env.win.localStorage.setItem(
      "cmux.acpmux.backgroundFocus",
      JSON.stringify({ sessionId: "sess-5c", toolCallId: "tc-9", at: Date.now() + 50_000 }),
    );
    await act(async () => {
      env.setHidden(false);
    });
    expect(storageListeners).toBe(1);
    expect(latest?.toolCallId).toBe("tc-9");

    await act(async () => {
      root.unmount();
    });
    expect(storageListeners).toBe(0);
  } finally {
    await teardownDom(env.saved, { window: env.dom.window });
  }
}, 15_000);

test("cloudSetup waitForCloudSetUp hibernates 10m deadline timer while hidden and respects early-wake remaining delay", async () => {
  const env = setupDom();
  try {
    const mod = await importWithDom(() => import("../src/agent-session/acpmux/cloudSetup"));
    const timers = installFakeTimers(env.win);
    try {
      const calls: string[] = [];
      const wait = mod.waitForCloudSetUp(
        (method) => {
          calls.push(method);
          return new Promise(() => {});
        },
        "k1",
        "openSettings",
        { family: "claude", model: "opus", machine: "box-1" },
      );
      expect(calls).toEqual(["cloud.setUp"]);
      expect(timers.count()).toBe(1);

      env.setHidden(true);
      expect(timers.count()).toBe(0);

      // Advance half the deadline while hidden -> reveal re-arms remaining half, does not time out early.
      timers.advance(mod.CLOUD_SETUP_LIMIT_MS / 2);
      env.setHidden(false);
      expect(timers.count()).toBe(1);
      expect(calls).toEqual(["cloud.setUp"]);

      // Remaining half expires -> resolves with timedOut: true and cleans up.
      timers.advance(mod.CLOUD_SETUP_LIMIT_MS / 2);
      const answer = await wait.ended;
      expect(answer).toEqual({
        ok: false,
        code: mod.CLOUD_SETUP_REQUIRED,
        details: { family: "claude", model: "opus", machine: "box-1", timedOut: true },
      });
      expect(timers.count()).toBe(0);
      expect(calls).toEqual(["cloud.setUp", "cloud.signInCancel"]);
    } finally {
      timers.restore();
    }
  } finally {
    await teardownDom(env.saved, { window: env.dom.window });
  }
}, 15_000);

test("EditDiffFrame hibernates COPIED_MS reset timer while hidden and respects early-wake remaining delay", async () => {
  const env = setupDom();
  try {
    const origClipboard = env.win.navigator.clipboard;
    Object.defineProperty(env.win.navigator, "clipboard", {
      configurable: true,
      value: { writeText: async () => {} },
    });
    const [{ act }, { createRoot }, { EditDiffFrame }, { COPIED_MS }] = await importWithDom(() =>
      Promise.all([
        import("react"),
        import("react-dom/client"),
        import("../src/agent-session/acpmux/conversation/EditDiff"),
        import("../src/agent-session/acpmux/conversation/copyButtonModel"),
      ]),
    );
    const timers = installFakeTimers(env.win);
    try {
      const rootEl = env.doc.getElementById("root")!;
      const root = createRoot(rootEl);
      const file = {
        path: "/repo/foo.ts",
        displayPath: "foo.ts",
        additions: 1,
        deletions: 0,
        edits: [{ toolId: "t1", hunks: [{ header: "@@ -1 +1 @@", lines: [{ kind: "add" as const, text: "+x" }] }] }],
      };
      await act(async () => {
        root.render(<EditDiffFrame file={file as never} hunks={() => <div />} />);
      });
      const copyBtn = rootEl.querySelector<HTMLButtonElement>(".cv-edit-diff__copy")!;
      await act(async () => {
        copyBtn.click();
        await Promise.resolve();
        await Promise.resolve();
      });
      expect(copyBtn.hasAttribute("data-copied")).toBe(true);
      expect(timers.count()).toBe(1);

      env.setHidden(true);
      expect(timers.count()).toBe(0);

      timers.advance(COPIED_MS / 2);
      env.setHidden(false);
      expect(copyBtn.hasAttribute("data-copied")).toBe(true);
      expect(timers.count()).toBe(1);

      await act(async () => {
        timers.advance(COPIED_MS / 2);
      });
      expect(copyBtn.hasAttribute("data-copied")).toBe(false);
      expect(timers.count()).toBe(0);

      await act(async () => {
        root.unmount();
      });
    } finally {
      timers.restore();
      Object.defineProperty(env.win.navigator, "clipboard", { configurable: true, value: origClipboard });
    }
  } finally {
    await teardownDom(env.saved, { window: env.dom.window });
  }
}, 15_000);

test("hot-path spread and ??= cuts preserve exact outputs across cloudAgentPick, worktreeRecipe, cloudOptionsModel, sources, and nativePopup", async () => {
  const env = setupDom();
  try {
    const [cloudAgent, recipe, cloudOpts, sourcesMod, popupMod] = await importWithDom(() =>
      Promise.all([
        import("../src/agent-session/acpmux/cloudAgentPick"),
        import("../src/worktreeRecipe"),
        import("../src/agent-session/acpmux/cloudOptions/cloudOptionsModel"),
        import("../src/agent-session/acpmux/session-info/native/sources"),
        import("../src/ui/nativePopup"),
      ]),
    );

    // 1. cloudAgentPick
    cloudAgent.forgetCloudAgentPicksForTests();
    cloudAgent.holdCloudAgentPick({ harness: "claude", model: "opus", effort: "high", handed: true });
    expect(cloudAgent.cloudAgentPick()).toEqual({ harness: "claude", model: "opus", effort: "high", handed: true });
    cloudAgent.dropCloudAgentPickForAdoption();
    expect(cloudAgent.cloudAgentPick()).toEqual({ harness: "claude", model: "opus", effort: "high" });
    cloudAgent.holdCloudAgentEffort("claude", "medium");
    expect(cloudAgent.cloudAgentPick()).toEqual({ harness: "claude", model: "opus", effort: "medium" });
    cloudAgent.forgetCloudAgentPicksForTests();

    // 2. worktreeRecipe
    const reply = recipe.readSetupReply({
      value: {
        root: "/wt",
        main_root: "/main",
        recipe: {
          setup: "bun i",
          run: null,
          teardown: null,
          include: [".env", 42],
          repository: { setup: "bun i", include: [".env"] },
          saved: { setup: "bun i --frozen-lockfile" },
          files: [".cmux/worktree.toml"],
          problems: ["warn"],
          approval: { fingerprint: "abc", approved: true },
        },
        run: {
          state: "succeeded",
          port: 3000,
          setup: "bun i",
          exit_code: 0,
          include: { copied: 1, kept: 0, outside: [], problems: [] },
          started_ms: 100,
          finished_ms: 200,
          output: "ok",
          output_start: "0",
          output_end: "2",
        },
      },
    });
    expect(reply?.mainRoot).toBe("/main");
    expect(reply?.recipe?.approval).toEqual({ fingerprint: "abc", approved: true });
    expect(reply?.run.port).toBe(3000);
    expect(recipe.savedRecipe({ setup: "bun i", include: ["  .env  ", ""] })).toEqual({
      setup: "bun i",
      include: [".env"],
    });

    // 3. cloudOptionsModel
    const sendOpts = cloudOpts.cloudOptionsForSend(
      {
        team: "t2",
        size: "lg",
        snapshot: "snap-1",
        environment: "env-1",
        envVars: [
          { name: "API_KEY", scope: "dependency", value: "123" },
          { name: "SECRET", scope: "folder", secretRef: "folder:.env#SECRET", secret: true },
        ],
        mcpServers: ["s1", ""],
      },
      { state: "active", maxSize: "xl" } as never,
      [{ id: "t1", name: "Primary", active: true } as never, { id: "t2", name: "Secondary", active: false } as never],
    );
    expect(sendOpts).toEqual({
      team: "t2",
      size: "lg",
      snapshot: "snap-1",
      environment: "env-1",
      envVars: [
        { name: "API_KEY", scope: "dependency", value: "123" },
        { name: "SECRET", scope: "folder", secretRef: "folder:.env#SECRET", secret: true },
      ],
      mcpServers: ["s1"],
    });

    // 4. sourcesSection
    const actionMap = new Map<string, () => void>();
    const actions = {
      add: (id: string, fn: () => void) => {
        actionMap.set(id, fn);
        return id;
      },
    };
    const sec = sourcesMod.sourcesSection(
      {
        folders: ["/extra"],
        sources: [{ kind: "file", label: "a.ts" } as never],
        cwd: "/repo",
        onOpenFile: () => {},
        onRemoveFolder: () => {},
        expanded: false,
        onExpandedChange: () => {},
        open: true,
      },
      actions as never,
      ((k: string) => k) as never,
    );
    expect(sec?.rows).toHaveLength(2);
    expect(sec?.rows[0]?.buttons).toHaveLength(1);
    expect(sec?.rows[1]?.action).toBe("sources.openFile:/repo/a.ts");

    // 5. nativePopup exports remain intact
    expect(typeof popupMod.useNativePopup).toBe("function");
  } finally {
    await teardownDom(env.saved, { window: env.dom.window });
  }
}, 15_000);
