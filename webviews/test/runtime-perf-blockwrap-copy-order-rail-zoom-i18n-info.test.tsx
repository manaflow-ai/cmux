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
  "StorageEvent",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "__cmuxStrings",
  "__cmuxPaneStrings",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

type DomEnv = {
  dom: JSDOM;
  win: JSDOM["window"];
  doc: Document;
  saved: Array<readonly [string, boolean, unknown]>;
};

function setupDom(): DomEnv {
  const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "https://cmux.test/" });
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
  assign("StorageEvent", win.StorageEvent);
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

describe("Wave 5D parked-tab hibernation & hot-path allocation cuts", () => {
  test("blockWrap hibernates storage listener while hidden and catches up on reveal", async () => {
    const env = setupDom();
    try {
      const [{ act, createElement }, { createRoot }, blockWrap] = await importWithDom(() =>
        Promise.all([
          import("react"),
          import("react-dom/client"),
          import("../src/agent-session/acpmux/conversation/blockWrap"),
        ]),
      );
      const host = env.doc.createElement("div");
      env.doc.body.appendChild(host);
      const root = createRoot(host);
      let latest = false;
      let renders = 0;
      function Probe() {
        const [wrap] = blockWrap.useBlockWrap("code");
        latest = wrap;
        renders += 1;
        return createElement("span", null, String(wrap));
      }

      await act(async () => {
        root.render(createElement(Probe));
      });
      expect(latest).toBe(false);

      setHidden(env.doc, true);
      await new Promise<void>((r) => queueMicrotask(r));
      const rendersWhenHidden = renders;

      env.win.localStorage.setItem("cmux.agentPane.blockWrap", JSON.stringify({ code: true }));
      await act(async () => {
        env.win.dispatchEvent(new env.win.StorageEvent("storage", { key: "cmux.agentPane.blockWrap" }));
      });
      expect(renders).toBe(rendersWhenHidden);

      setHidden(env.doc, false);
      await act(async () => {
        await new Promise<void>((r) => queueMicrotask(r));
      });
      expect(latest).toBe(true);
      expect(renders).toBeGreaterThan(rendersWhenHidden);

      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("selectionCopy hibernates copy listener while hidden and preserves ordered list start & code lang", async () => {
    const env = setupDom();
    try {
      const selectionCopy = await importWithDom(() => import("../src/agent-session/acpmux/conversation/selectionCopy"));
      selectionCopy.installSelectionCopy();

      env.doc.body.innerHTML = `<div class="cv-md"><ol start="3"><li>first</li><li>second</li></ol><code class="language-ts">x</code></div>`;
      const items = env.doc.querySelectorAll("li");
      const range = env.doc.createRange();
      range.selectNode(items[1]!);
      const listHtml = selectionCopy.selectionHtml(range);
      expect(listHtml).toContain(`start="4"`);
      expect(listHtml).toContain("second");

      const codeRange = env.doc.createRange();
      codeRange.selectNode(env.doc.querySelector("code")!);
      expect(selectionCopy.selectionHtml(codeRange)).toContain(`class="language-ts"`);

      const sel = env.win.getSelection()!;
      sel.removeAllRanges();
      sel.addRange(range);

      const makeCopyEvent = () => {
        const store = new Map<string, string>();
        const event = new env.win.Event("copy", { cancelable: true }) as ClipboardEvent;
        Object.defineProperty(event, "clipboardData", {
          value: { setData: (k: string, v: string) => store.set(k, v) },
        });
        return { event, store };
      };

      setHidden(env.doc, true);
      await new Promise<void>((r) => queueMicrotask(r));
      const hiddenCopy = makeCopyEvent();
      env.doc.dispatchEvent(hiddenCopy.event);
      expect(hiddenCopy.event.defaultPrevented).toBe(false);
      expect(hiddenCopy.store.size).toBe(0);

      setHidden(env.doc, false);
      await new Promise<void>((r) => queueMicrotask(r));
      const visibleCopy = makeCopyEvent();
      env.doc.dispatchEvent(visibleCopy.event);
      expect(visibleCopy.event.defaultPrevented).toBe(true);
      expect(visibleCopy.store.get("text/html")).toContain("second");
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("modelPickerOrder hibernates storage listener while hidden and catches up on reveal", async () => {
    const env = setupDom();
    try {
      const [{ act, createElement }, { createRoot }, pickerOrder] = await importWithDom(() =>
        Promise.all([
          import("react"),
          import("react-dom/client"),
          import("../src/agent-session/acpmux/modelPickerOrder"),
        ]),
      );
      const host = env.doc.createElement("div");
      env.doc.body.appendChild(host);
      const root = createRoot(host);
      let latest: readonly string[] = [];
      let renders = 0;
      function Probe() {
        latest = pickerOrder.useModelPickerOrder();
        renders += 1;
        return createElement("span", null, latest.join(","));
      }

      await act(async () => {
        root.render(createElement(Probe));
      });

      setHidden(env.doc, true);
      await new Promise<void>((r) => queueMicrotask(r));
      const rendersHidden = renders;

      env.win.localStorage.setItem("cmux.acpmux.modelPickerOrder", JSON.stringify(["claude", "codex"]));
      await act(async () => {
        env.win.dispatchEvent(new env.win.StorageEvent("storage", { key: "cmux.acpmux.modelPickerOrder" }));
      });
      expect(renders).toBe(rendersHidden);

      setHidden(env.doc, false);
      await act(async () => {
        await new Promise<void>((r) => queueMicrotask(r));
      });
      expect(latest).toEqual(["claude", "codex"]);

      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("useRailPlacement hibernates CHAT_LAYOUT_EVENT listener while hidden and refreshes on reveal", async () => {
    const env = setupDom();
    try {
      const [{ act, createElement, useRef }, { createRoot }, chatWidth, railHook] = await importWithDom(() =>
        Promise.all([
          import("react"),
          import("react-dom/client"),
          import("../src/agent-session/acpmux/chatWidth"),
          import("../src/agent-session/acpmux/threadMinimap/useRailPlacement"),
        ]),
      );
      const shell = env.doc.createElement("div");
      shell.className = "acpmux-shell";
      const host = env.doc.createElement("div");
      shell.appendChild(host);
      env.doc.body.appendChild(shell);
      const root = createRoot(host);
      let latestGutter = 0;

      function Probe() {
        const ref = useRef<HTMLDivElement | null>(null);
        const placement = railHook.useRailPlacement(ref, 1200, 1200, "left");
        latestGutter = placement.gutter;
        return createElement("div", { ref });
      }

      await act(async () => {
        root.render(createElement(Probe));
      });
      const initialGutter = latestGutter;

      setHidden(env.doc, true);
      await new Promise<void>((r) => queueMicrotask(r));

      shell.dataset.sessionInfoChatPlacement = "push";
      shell.style.setProperty("--acpmux-session-info-room", "420");
      shell.style.setProperty("--acpmux-session-info-column", "600");
      await act(async () => {
        shell.dispatchEvent(new env.win.Event(chatWidth.CHAT_LAYOUT_EVENT));
      });
      expect(latestGutter).toBe(initialGutter);

      setHidden(env.doc, false);
      await act(async () => {
        await new Promise<void>((r) => queueMicrotask(r));
      });
      expect(latestGutter).not.toBe(initialGutter);

      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("diffPageFontZoom hibernates cmux-ui-scale-change while hidden and refreshes on reveal", async () => {
    const env = setupDom();
    try {
      const fontZoom = await importWithDom(() => import("../src/diff-viewer/fontZoom"));
      env.doc.documentElement.style.setProperty("--cmux-chat-text-scale", "1");
      const zoom = fontZoom.diffPageFontZoom();
      expect(zoom.fontSize).toBe(12);

      let notifications = 0;
      const stop = zoom.subscribe(() => {
        notifications += 1;
      });

      setHidden(env.doc, true);
      await new Promise<void>((r) => queueMicrotask(r));
      env.doc.documentElement.style.setProperty("--cmux-chat-text-scale", "1.5");
      env.win.dispatchEvent(new env.win.Event("cmux-ui-scale-change"));
      expect(notifications).toBe(0);
      expect(env.doc.documentElement.style.getPropertyValue("--cmux-diff-code-size")).toBe("12px");

      setHidden(env.doc, false);
      await new Promise<void>((r) => queueMicrotask(r));
      expect(notifications).toBe(1);
      expect(env.doc.documentElement.style.getPropertyValue("--cmux-diff-code-size")).toBe("18px");

      stop();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("settings/strings and acpmux/i18n hibernate languagechange while hidden and sync on reveal", async () => {
    const env = setupDom();
    try {
      const [settingsStrings, acpmuxI18n] = await importWithDom(() =>
        Promise.all([import("../src/pages/settings/strings"), import("../src/agent-session/acpmux/i18n")]),
      );

      let navLangs = ["en"];
      Object.defineProperty(env.win.navigator, "languages", {
        configurable: true,
        get: () => navLangs,
      });

      settingsStrings.installCatalog({
        en: { greet: "Hello %1$@ %2$@" },
        de: { greet: "Hallo %2$@ %1$@" },
      });
      settingsStrings.setLocale("en");
      expect(settingsStrings.t("greet", "A", "B")).toBe("Hello A B");

      let settingsCalls = 0;
      const stopSettings = settingsStrings.subscribeLocale(() => {
        settingsCalls += 1;
      });
      let settingsCalls2 = 0;
      const stopSettings2 = settingsStrings.subscribeLocale(() => {
        settingsCalls2 += 1;
      });

      (globalThis as Record<string, unknown>).__cmuxPaneStrings = {
        en: { "rail.context": "Context", "context.percent": "{percent}% used" },
        de: { "rail.context": "Kontext", "context.percent": "{percent}% genutzt" },
      };
      acpmuxI18n.setPaneLanguage("en");
      let paneCalls = 0;
      const stopPane = acpmuxI18n.subscribeLanguage(() => {
        paneCalls += 1;
      });

      setHidden(env.doc, true);
      await new Promise<void>((r) => queueMicrotask(r));

      navLangs = ["de"];
      env.win.dispatchEvent(new env.win.Event("languagechange"));
      expect(settingsCalls).toBe(0);
      expect(settingsCalls2).toBe(0);
      expect(paneCalls).toBe(0);
      expect(settingsStrings.locale()).toBe("en");
      expect(acpmuxI18n.currentLanguage()).toBe("en");

      setHidden(env.doc, false);
      await new Promise<void>((r) => queueMicrotask(r));
      expect(settingsCalls).toBe(1);
      expect(settingsCalls2).toBe(1);
      expect(paneCalls).toBe(1);
      expect(settingsStrings.locale()).toBe("de");
      expect(settingsStrings.t("greet", "A", "B")).toBe("Hallo B A");
      expect(acpmuxI18n.currentLanguage()).toBe("de");
      expect(acpmuxI18n.translate("rail.context")).toBe("Kontext");
      expect(acpmuxI18n.translate("context.percent", { percent: 42 })).toBe("42% genutzt");

      stopSettings();
      stopSettings2();
      stopPane();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("hot-path spread-free builders preserve exact output shapes across 7 modules", async () => {
    const env = setupDom();
    try {
      const [nativeModel, contextMod, changesMod, folderMod, sendHost, pickRule, peerLinkMod, threadsMod] =
        await importWithDom(() =>
          Promise.all([
            import("../src/agent-session/acpmux/session-info/native/model"),
            import("../src/agent-session/acpmux/session-info/native/context"),
            import("../src/agent-session/acpmux/session-info/native/changes"),
            import("../src/agent-session/acpmux/startFolderModel"),
            import("../src/agent-session/acpmux/pane/sendHost"),
            import("../src/agent-session/acpmux/pickRule"),
            import("../src/agent-session/acpmux/peerLink"),
            import("../src/pages/home-channels/threads"),
          ]),
        );

      const actions = new nativeModel.NativeInfoActions();
      const t = ((key: string, vals?: Record<string, string | number>) =>
        vals ? `${key}:${JSON.stringify(vals)}` : key) as Parameters<typeof contextMod.contextSection>[2];

      const ctx = contextMod.contextSection(
        {
          usage: { used: 50_000, size: 100_000 },
          language: "en",
          open: true,
          onCompact: () => {},
        },
        actions,
        t,
      );
      expect(ctx?.rows[0]?.buttons?.length).toBe(1);
      expect(ctx?.rows.length).toBe(3);

      const ch = changesMod.changesSection(
        {
          pullRequests: [
            {
              url: "https://github.com/org/repo/pull/7",
              repo: "org/repo",
              number: 7,
              title: "Fix perf",
              state: "open",
              opened: true,
            },
          ],
          statuses: {
            "https://github.com/org/repo/pull/7": {
              owner: "alice",
              additions: 10,
              deletions: 2,
              checks: "passing",
              breakdown: { code: { additions: 10, deletions: 2 } },
            },
          },
          open: true,
          onCopyText: () => {},
          onDismiss: () => {},
        },
        actions,
        t,
      );
      expect(ch?.rows[0]?.subtitle).toContain("repo #7");
      expect(ch?.rows[0]?.detail).toBe("alice");
      expect(ch?.rows[0]?.hover?.detail).toContain("+10 -2");
      expect(ch?.rows[0]?.menu?.length).toBeGreaterThanOrEqual(4);

      const ask = await folderMod.pickFolder(
        async () => ({ status: "confirm", reason: "root", cwd: "/tmp/x" }),
        "/tmp/x",
        () => {},
      );
      expect(ask).toEqual({ cwd: "/tmp/x", reason: "root", confirmable: true });

      expect(sendHost.heldPromptParams({ promptId: "p1", ticket: "tk" })).toEqual({ promptId: "p1", ticket: "tk" });
      expect(sendHost.heldPromptParams({ promptId: "p2" })).toEqual({ promptId: "p2" });

      const offers = pickRule.pickOffers(
        [
          {
            id: "claude",
            family: "anthropic",
            models: [
              { id: "m1", efforts: ["high"], defaultEffort: "high" },
              { id: "m2", unavailable: true },
            ],
          } as never,
        ],
        { claude: { verdict: "ready" } as never },
      );
      expect(offers).toEqual([
        {
          harness: "claude",
          place: "this-mac",
          family: "anthropic",
          models: [{ id: "m1", family: "anthropic", efforts: ["high"], defaultEffort: "high" }],
          verdict: "ready",
        },
      ]);

      const link = peerLinkMod.peerLink({
        summary: { peer: "box1" },
        peerLinks: { box1: { link: "reconnecting", cause: "localNetwork", since: 1234 } },
      });
      expect(link).toEqual({
        machine: "box1",
        link: "connecting",
        reconnecting: true,
        why: "localNetwork",
        since: 1234,
      });

      const thread = threadsMod.threadObject(
        { id: "r1", seq: 1, text: "Hello", sender: "u1" } as never,
        {
          title: "Topic",
          owner: "alice",
          status: "resolved",
          lastReplySeq: 5,
          resolvedBy: "bob",
          resolvedAt: 99,
        } as never,
        undefined,
      );
      expect(thread).toEqual({ root: "r1", title: "Topic", status: "resolved", owner: "alice" });
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
