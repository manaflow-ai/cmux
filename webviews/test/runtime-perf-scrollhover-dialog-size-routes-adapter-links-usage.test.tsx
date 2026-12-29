import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const PAGE_HIDDEN_ATTRIBUTE = "data-cmux-page-hidden";

const DOM_GLOBALS = [
  "window",
  "document",
  "navigator",
  "localStorage",
  "sessionStorage",
  "HTMLElement",
  "Element",
  "Node",
  "MutationObserver",
  "Event",
  "CustomEvent",
  "KeyboardEvent",
  "MouseEvent",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

type DomEnv = {
  dom: JSDOM;
  win: JSDOM["window"];
  doc: Document;
  saved: Array<readonly [string, boolean, unknown]>;
};

function setupDom(url = "https://cmux.test/app/?session=s1"): DomEnv {
  const dom = new JSDOM("<!doctype html><html><body></body></html>", { url });
  const win = dom.window;
  const scope = globalThis as Record<string, unknown>;
  const saved = DOM_GLOBALS.map((key) => [key, key in scope, scope[key]] as const);
  const assign = (key: string, value: unknown) => {
    Object.defineProperty(scope, key, { value, configurable: true, writable: true });
  };
  assign("window", win);
  assign("document", win.document);
  assign("navigator", win.navigator);
  assign("localStorage", win.localStorage);
  assign("sessionStorage", win.sessionStorage);
  assign("HTMLElement", win.HTMLElement);
  assign("Element", win.Element);
  assign("Node", win.Node);
  assign("MutationObserver", win.MutationObserver);
  assign("Event", win.Event);
  assign("CustomEvent", win.CustomEvent);
  assign("KeyboardEvent", win.KeyboardEvent);
  assign("MouseEvent", win.MouseEvent);
  assign("getComputedStyle", win.getComputedStyle.bind(win));
  assign("requestAnimationFrame", (cb: FrameRequestCallback) => {
    cb(0);
    return 1;
  });
  assign("cancelAnimationFrame", () => {});
  assign("IS_REACT_ACT_ENVIRONMENT", true);
  return { dom, win, doc: win.document, saved };
}

function setHidden(doc: Document, hidden: boolean) {
  if (hidden) doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
  else doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
}

const flushMicrotasks = () => new Promise<void>((r) => queueMicrotask(r));

describe("Wave 5E parked-tab hibernation & hot-path spread cuts", () => {
  test("scrollHover hibernates pointermove and wheel listeners while hidden and resumes on reveal", async () => {
    const env = setupDom();
    try {
      const scrollHover = await importWithDom(() => import("../src/ui/scrollHover"));
      scrollHover.resetPointerRestForTests();
      let wheels = 0;
      const stopWheel = scrollHover.onWheel(() => {
        wheels += 1;
      });

      const move = (x: number, y: number) => {
        const ev = new env.win.Event("pointermove");
        Object.defineProperties(ev, {
          clientX: { value: x },
          clientY: { value: y },
          pointerType: { value: "mouse" },
        });
        env.doc.dispatchEvent(ev);
      };

      move(10, 20);
      expect(scrollHover.pointerPlace()).toEqual({ x: 10, y: 20 });
      env.doc.dispatchEvent(new env.win.Event("wheel"));
      expect(wheels).toBe(1);

      setHidden(env.doc, true);
      await flushMicrotasks();
      expect(scrollHover.pointerPlace()).toBeUndefined();
      move(30, 40);
      expect(scrollHover.pointerPlace()).toBeUndefined();
      env.doc.dispatchEvent(new env.win.Event("wheel"));
      expect(wheels).toBe(1);

      setHidden(env.doc, false);
      await flushMicrotasks();
      move(50, 60);
      expect(scrollHover.pointerPlace()).toEqual({ x: 50, y: 60 });
      env.doc.dispatchEvent(new env.win.Event("wheel"));
      expect(wheels).toBe(2);

      stopWheel();
      scrollHover.resetPointerRestForTests();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("shared/i18n resolves zh tags without split and follows dynamic split-table locales", async () => {
    const env = setupDom();
    try {
      const i18nMod = await importWithDom(() => import("../src/pages/shared/i18n"));
      expect(i18nMod.resolveLanguage(["zh_TW"], ["en", "zh-Hans", "zh-Hant"])).toBe("zh-Hant");
      expect(i18nMod.resolveLanguage(["zh-CN"], ["en", "zh-Hans", "zh-Hant"])).toBe("zh-Hans");
      expect(i18nMod.resolveLanguage(["zh-Hant-HK"], ["en", "zh-Hans", "zh-Hant"])).toBe("zh-Hant");
      expect(i18nMod.resolveLanguage(["fr-CA"], ["en", "fr"])).toBe("fr");
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("DialogButton hibernates Meta+key capture listener while hidden and re-attaches on reveal", async () => {
    const env = setupDom();
    try {
      const [{ act }, { createRoot }, { DialogButton }] = await importWithDom(() =>
        Promise.all([import("react"), import("react-dom/client"), import("../src/ui/DialogButton")]),
      );
      const host = env.doc.createElement("div");
      env.doc.body.appendChild(host);
      const root = createRoot(host);
      let clicks = 0;

      await act(async () => {
        root.render(
          <DialogButton
            dialogKey={{ command: "d" }}
            onClick={() => {
              clicks += 1;
            }}
          >
            Delete
          </DialogButton>,
        );
      });

      const sendKey = () =>
        env.doc.dispatchEvent(
          new env.win.KeyboardEvent("keydown", { key: "d", metaKey: true, cancelable: true, bubbles: true }),
        );

      sendKey();
      expect(clicks).toBe(1);

      setHidden(env.doc, true);
      await flushMicrotasks();
      sendKey();
      expect(clicks).toBe(1);

      setHidden(env.doc, false);
      await flushMicrotasks();
      sendKey();
      expect(clicks).toBe(2);

      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("DefaultMachineSizeEditor skips focus cloudPlan RPC while hidden and refetches on reveal", async () => {
    const env = setupDom();
    try {
      const [{ act, createElement }, { createRoot }, { SettingsContext }, editorMod] = await importWithDom(() =>
        Promise.all([
          import("react"),
          import("react-dom/client"),
          import("../src/pages/settings/context"),
          import("../src/pages/settings/editors/DefaultMachineSizeEditor"),
        ]),
      );
      const host = env.doc.createElement("div");
      env.doc.body.appendChild(host);
      const root = createRoot(host);
      let planCalls = 0;
      const store = {
        cloudPlan: async () => {
          planCalls += 1;
          return { tier: "pro", sizes: ["small", "medium"] };
        },
        set: async () => {},
        reset: async () => {},
      };

      await act(async () => {
        root.render(
          createElement(
            SettingsContext.Provider,
            { value: { store: store as never, router: {} as never } },
            createElement(editorMod.DefaultMachineSizeEditor, {
              row: { key: editorMod.DEFAULT_MACHINE_SIZE_KEY } as never,
              value: "auto",
              disabled: false,
              labelId: "lbl",
            }),
          ),
        );
      });
      expect(planCalls).toBe(1);

      setHidden(env.doc, true);
      await flushMicrotasks();
      env.win.dispatchEvent(new env.win.Event("focus"));
      await flushMicrotasks();
      expect(planCalls).toBe(1);

      setHidden(env.doc, false);
      await act(async () => {
        await flushMicrotasks();
      });
      expect(planCalls).toBe(2);

      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("browser/routes and restoredTail hibernate window/document listeners while hidden", async () => {
    const env = setupDom("https://cmux.test/app/?session=s1");
    try {
      const [routes, restoredTail] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/browser/routes"),
          import("../src/agent-session/acpmux/restoredTail"),
        ]),
      );

      const seen: Array<string | undefined> = [];
      const nav = routes.installBrowserNavigation((r) => seen.push(r?.session), env.win as unknown as Window);
      expect(seen).toEqual(["s1"]);

      setHidden(env.doc, true);
      await flushMicrotasks();
      env.win.history.pushState(null, "", "/app/?session=s2");
      env.win.dispatchEvent(new env.win.Event("popstate"));
      expect(seen).toEqual(["s1"]);

      setHidden(env.doc, false);
      await flushMicrotasks();
      expect(seen).toEqual(["s1", "s2"]);
      nav.dispose();

      setHidden(env.doc, true);
      await flushMicrotasks();
      let drawn = 0;
      const stopTail = restoredTail.watchRestoredTail(() => {
        drawn += 1;
      });
      (env.win as unknown as Record<string, unknown>).__cmuxRestoredChat = "chat-restored";
      (env.win as unknown as Record<string, unknown>).__cmuxRestoredTail = {
        events: [{ seq: 1, at: 100, dir: "mux", kind: "user_message", msg: { text: "hello" } }],
        summary: { status: "idle" },
      };
      env.win.dispatchEvent(new env.win.Event("cmux-restored-chat"));
      expect(drawn).toBe(0);

      setHidden(env.doc, false);
      await flushMicrotasks();
      expect(drawn).toBe(1);
      stopTail();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("hot-path spread-free builders preserve exact output across 7 modules", async () => {
    const env = setupDom();
    try {
      const [adapterMod, linkMod, bgTaskMod, pickerMod, nativeModel, usageMod, mcpSendsMod, recordsMod] =
        await importWithDom(() =>
          Promise.all([
            import("../src/agent-session/acpmux/rows/adapter"),
            import("../src/agent-session/acpmux/chips/cmuxLinkResolve"),
            import("../src/agent-session/acpmux/conversation/backgroundTurnTask"),
            import("../src/agent-session/acpmux/modelPickerModel"),
            import("../src/agent-session/acpmux/session-info/native/model"),
            import("../src/agent-session/acpmux/session-info/native/usage"),
            import("../src/agent-session/acpmux/conversation/acpmuxMcpSends"),
            import("../src/agent-session/acpmux/direct/records"),
          ]),
        );

      const groupRow = {
        id: 1,
        rev: 1,
        at: 10,
        kind: "group",
        open: false,
        body: { startMs: 1234, ms: 500, calls: 2 },
      };
      const held = new Map([[1, groupRow as never]]);
      const adaptedText = adapterMod.adaptRow(
        {
          id: 2,
          rev: 1,
          est: 40,
          row: { id: 2, rev: 1, at: 11, kind: "text", group: 1, open: false, body: { text: "ok" } } as never,
        },
        held,
        { sessionId: "s1" },
      );
      expect(adaptedText[0]?.turnStartedAtMs).toBe(1234);

      const adaptedSummary = adapterMod.adaptRow(
        {
          id: 3,
          rev: 1,
          est: 40,
          row: {
            id: 3,
            rev: 1,
            at: 12,
            kind: "notice",
            group: 1,
            turn: 9,
            open: false,
            body: { notice: "turn_result", status: "completed", seq: 4, continued: true },
          } as never,
        },
        held,
        { sessionId: "s1" },
      );
      expect(adaptedSummary[0]?.durationMs).toBe(500);
      expect(adaptedSummary[0]?.toolCount).toBe(2);
      expect(adaptedSummary[0]?.turnId).toBe("9");

      const info = linkMod.cmuxLinkInfoFrom({ kind: "workspace", id: "w1" } as never, {
        place: { id: "w1", kind: "workspace", title: "Work", host: "box1" },
      });
      expect(info).toEqual({ kind: "workspace", title: "Work", host: "box1" });

      const task = bgTaskMod.taskFromBgOutput({
        command: "ls",
        state: "exited",
        exitCode: 0,
        text: "line1\n",
        startedAt: 10,
        endedAt: 50,
      });
      expect(task).toEqual({
        command: "ls",
        state: "exited",
        exitCode: 0,
        output: "line1\n",
        cut: false,
        tookMs: 40,
      });
      expect(bgTaskMod.backgroundTurnTaskCard(task)).toEqual({
        command: "ls",
        output: "line1",
        cut: false,
        exitCode: 0,
        ended: "completed",
      });

      const harnesses = pickerMod.uniqueHarnesses([
        { id: "claude", name: "Claude", family: "anthropic", models: [{ id: "m1" }], pickable: true } as never,
        {
          id: "claude",
          name: "Claude",
          family: "anthropic",
          models: [{ id: "m1", efforts: ["high"], defaultEffort: "high" }],
          pickable: true,
        } as never,
      ]);
      expect(harnesses[0]?.models[0]?.efforts).toEqual(["high"]);
      expect(harnesses[0]?.models[0]?.defaultEffort).toBe("high");

      const actions = new nativeModel.NativeInfoActions();
      const t = ((k: string) => k) as Parameters<typeof usageMod.usageSection>[2];
      const shownTurns: string[] = [];
      const usage = usageMod.usageSection(
        {
          own: { costUsd24h: 1.5, tokens24h: 1000, autocompact: "none", updatedAt: 1 },
          sessions: [],
          open: true,
          onCompact: () => {},
          onShowTurn: (turnId) => shownTurns.push(turnId),
          timeBreakdown: {
            totalMs: 3000,
            tokensComplete: true,
            categories: [
              { id: "model", wallMs: 2000 },
              { id: "run", wallMs: 1000 },
            ],
            spans: [
              { category: "model", startAt: 0, endAt: 1000, turnSeq: 1 },
              { category: "model", startAt: 1000, endAt: 2000, turnSeq: 2, turnId: "later-turn" },
              { category: "run", startAt: 2000, endAt: 3000, turnSeq: 3, turnId: "run-turn" },
            ],
          } as never,
        },
        actions,
        t,
      );
      expect(usage?.rows.find((r) => r.id === "own:context")?.buttons?.length).toBe(1);
      expect(usage?.rows.find((r) => r.id === "own:cap")?.help).toBe("sessionInfo.usage.restartWithCapSoon");
      // First model span has no turnId: must match spans.find(...)?.turnId parity (no action bound)
      expect(usage?.rows.find((r) => r.id === "time:model")?.action).toBeUndefined();
      expect(usage?.rows.find((r) => r.id === "time:run")?.action).toBeDefined();
      expect(shownTurns).toEqual([]);

      const sends = mcpSendsMod.acpmuxMcpSends({
        id: "t1",
        title: "cmux.acpmux_send",
        status: "completed",
        inputSummary: JSON.stringify({ tag: "team", text: "ping" }),
        output: JSON.stringify({ results: [{ to: "s1", ok: true, delivery: "queued", index: 0 }] }),
      } as never);
      expect(sends).toEqual([
        { noWait: true, index: 0, count: 1, target: "s1", state: "sent", text: "ping", delivery: "queued" },
      ]);

      const retry = recordsMod.readTurnRetry({
        attempt: 2,
        maxRetries: 5,
        errorStatus: 503,
        error: " overloaded ",
        cause: "timeout",
        host: "api.example.com",
        retryAt: 9999,
        line: "busy",
        showAfterMs: 250,
      });
      expect(retry).toEqual({
        attempt: 2,
        maxRetries: 5,
        errorStatus: 503,
        error: "overloaded",
        cause: "timeout",
        host: "api.example.com",
        retryAt: 9999,
        line: "busy",
        showAfterMs: 250,
      });
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("useProjectPaletteHost delivers host closed event even when tab hides while open", async () => {
    const env = setupDom();
    let clearHost: (() => void) | undefined;
    try {
      const [{ act, createElement }, { createRoot }, nativeMod, paletteMod] = await importWithDom(() =>
        Promise.all([
          import("react"),
          import("react-dom/client"),
          import("../src/agent-session/acpmux/native"),
          import("../src/agent-session/acpmux/projectPaletteHost"),
        ]),
      );
      let shownSession = "";
      nativeMod.setNativeHost(async (method, params) => {
        if (method === "projectPalette.show") {
          shownSession = String(params.id ?? "");
          return { shown: true };
        }
        return {};
      });
      clearHost = () => nativeMod.setNativeHost(undefined);
      const received: string[] = [];
      function Harness() {
        paletteMod.useProjectPaletteHost(true, {
          model: { page: "add", title: "Add", placeholder: "Search", query: "", rows: [] },
          onEvent(event) {
            received.push(event.type);
          },
        });
        return null;
      }
      const host = env.doc.createElement("div");
      env.doc.body.appendChild(host);
      const root = createRoot(host);
      await act(async () => {
        root.render(createElement(Harness));
      });
      await flushMicrotasks();
      expect(shownSession.length).toBeGreaterThan(0);

      setHidden(env.doc, true);
      await flushMicrotasks();
      env.win.dispatchEvent(
        new env.win.CustomEvent(paletteMod.PROJECT_PALETTE_EVENT, {
          detail: { session: shownSession, type: "closed" },
        }),
      );
      expect(received).toEqual(["closed"]);

      await act(async () => {
        root.unmount();
      });
    } finally {
      clearHost?.();
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
