// l10n-allow-file: test fixtures and behavioral assertions, not shipped UI.
import { afterAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement, useRef } from "react";
import { createRoot } from "react-dom/client";
import type { ConversationEntry } from "../src/pages/github/types";
import type { IndexEntry } from "../src/pages/changelog/types";
import type { ChangelogSnapshot } from "../src/pages/changelog/store";
import type { TrayHeadPart } from "../src/agent-session/acpmux/subagents/trayHeadKinds";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const saveGlobals = (keys: readonly string[]) => {
  const scope = globalThis as Record<string, unknown>;
  return keys.map((key) => [key, Object.prototype.hasOwnProperty.call(scope, key), scope[key]] as const);
};

const setupDom = (html = "<!doctype html><html><body></body></html>") => {
  const dom = new JSDOM(html, { url: "http://localhost/" });
  const saved = saveGlobals([
    "window",
    "document",
    "Node",
    "Element",
    "HTMLElement",
    "MutationObserver",
    "ResizeObserver",
    "Event",
    "CustomEvent",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "IS_REACT_ACT_ENVIRONMENT",
  ]);
  const g = globalThis as Record<string, unknown>;
  g.window = dom.window;
  g.document = dom.window.document;
  g.Node = dom.window.Node;
  g.Element = dom.window.Element;
  g.HTMLElement = dom.window.HTMLElement;
  g.MutationObserver = dom.window.MutationObserver;
  g.Event = dom.window.Event;
  g.CustomEvent = dom.window.CustomEvent;
  g.getComputedStyle = dom.window.getComputedStyle.bind(dom.window);
  g.IS_REACT_ACT_ENVIRONMENT = true;
  return { dom, saved };
};

const setDocHidden = (doc: Document, hidden: boolean) => {
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    value: hidden ? "hidden" : "visible",
  });
  Object.defineProperty(doc, "hidden", {
    configurable: true,
    value: hidden,
  });
  doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
};

const makeRect = (width: number, height: number, left = 0, top = 0): DOMRect =>
  ({
    x: left,
    y: top,
    left,
    top,
    right: left + width,
    bottom: top + height,
    width,
    height,
    toJSON: () => ({}),
  }) as DOMRect;

const installFakeResizeObserver = (win: Window & typeof globalThis) => {
  const observed = new Map<Element, Set<ResizeObserverCallback>>();
  const instances = new Set<FakeRO>();
  class FakeRO {
    private readonly cb: ResizeObserverCallback;
    private readonly targets = new Set<Element>();
    constructor(cb: ResizeObserverCallback) {
      this.cb = cb;
      instances.add(this);
    }
    observe(target: Element) {
      this.targets.add(target);
      let set = observed.get(target);
      if (!set) observed.set(target, (set = new Set()));
      set.add(this.cb);
    }
    unobserve(target: Element) {
      this.targets.delete(target);
      observed.get(target)?.delete(this.cb);
    }
    disconnect() {
      for (const target of this.targets) observed.get(target)?.delete(this.cb);
      this.targets.clear();
      instances.delete(this);
    }
  }
  (win as unknown as Record<string, unknown>).ResizeObserver = FakeRO;
  (globalThis as unknown as Record<string, unknown>).ResizeObserver = FakeRO;
  return {
    trigger(target: Element, rect: DOMRect) {
      const callbacks = observed.get(target);
      if (!callbacks) return;
      for (const cb of callbacks) {
        cb([{ target, contentRect: rect } as ResizeObserverEntry], {} as ResizeObserver);
      }
    },
  };
};

const moduleGlobalsSaved = saveGlobals([]);

const [
  revealCoverMod,
  useListViewMod,
  textPreviewMod,
  headSummaryMod,
  journalDaysMod,
  motionTxMod,
  headerQuickToolsMod,
  previewUrlMod,
  browserPickMod,
  conversationFilterMod,
] = await importWithDom(async () =>
  Promise.all([
    import("../src/ui/revealCover"),
    import("../src/agent-session/acpmux/list/useListView"),
    import("../src/pages/artifacts/TextPreview"),
    import("../src/agent-session/acpmux/subagents/HeadSummary"),
    import("../src/pages/changelog/journalDays"),
    import("../src/agent-session/acpmux/conversation/motionTransaction"),
    import("../src/agent-session/acpmux/header/headerQuickTools"),
    import("../src/agent-session/acpmux/conversation/previewUrl"),
    import("../src/agent-session/acpmux/composer/browserPickModel"),
    import("../src/pages/github/conversationFilter"),
  ]),
);

afterAll(async () => {
  await teardownDom(moduleGlobalsSaved);
});

describe("PR #2bn runtime perf — parked-tab hibernation & hot-path allocation cuts", () => {
  test("revealCover defers hidden-tab measurements until visibility restores and cancels on unmount", async () => {
    const { dom, saved } = setupDom();
    try {
      const ro = installFakeResizeObserver(dom.window as unknown as Window & typeof globalThis);
      const doc = dom.window.document;
      setDocHidden(doc, true);

      const host = doc.createElement("div");
      host.className = "ui-reveal-host";
      const controls = doc.createElement("div");
      let rectReads = 0;
      controls.getBoundingClientRect = () => {
        rectReads += 1;
        return makeRect(48, 20);
      };
      host.append(controls);
      doc.body.append(host);

      const stop = revealCoverMod.revealControls(controls);
      expect(rectReads).toBe(0);
      expect(host.style.getPropertyValue("--ui-reveal-controls-w")).toBe("");

      ro.trigger(controls, makeRect(64, 20));
      expect(rectReads).toBe(0);

      setDocHidden(doc, false);
      expect(rectReads).toBe(1);
      expect(host.style.getPropertyValue("--ui-reveal-controls-w")).toBe("48px");

      // Unmounting while hidden drops pending deferred flush cleanly.
      setDocHidden(doc, true);
      ro.trigger(controls, makeRect(80, 20));
      stop?.();
      setDocHidden(doc, false);
      expect(rectReads).toBe(1);
      expect(host.style.getPropertyValue("--ui-reveal-controls-w")).toBe("");
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("useListBox and useClearTop hibernate while hidden, resume on visibility, and useQueued deduplicates", async () => {
    const { dom, saved } = setupDom();
    try {
      const ro = installFakeResizeObserver(dom.window as unknown as Window & typeof globalThis);
      const doc = dom.window.document;
      setDocHidden(doc, true);

      const container = doc.createElement("div");
      doc.body.append(container);
      const root = createRoot(container);

      let widthVal = 520;
      let heightVal = 400;
      let latestBox = { height: 0, width: 0, lane: 0, paneWidth: 0 };
      let latestClear = -1;
      let queuedResult: readonly string[] = [];
      let scrollerEl: HTMLDivElement | null = null;

      function Probe({ drawn, listed }: { drawn: string; listed?: readonly string[] }) {
        const ref = useRef<HTMLDivElement | null>(null);
        latestBox = useListViewMod.useListBox(ref);
        latestClear = useListViewMod.useClearTop(ref, true, 12);
        queuedResult = useListViewMod.useQueued({ queued: drawn, chat: "c1" }, "c1", listed);
        return createElement("div", {
          ref: (node: HTMLDivElement | null) => {
            ref.current = node;
            scrollerEl = node;
            if (node) {
              Object.defineProperty(node, "clientHeight", { configurable: true, get: () => heightVal });
              Object.defineProperty(node, "clientWidth", { configurable: true, get: () => widthVal });
              Object.defineProperty(node, "offsetWidth", { configurable: true, get: () => widthVal });
              Object.defineProperty(node, "offsetTop", { configurable: true, get: () => 30 });
            }
          },
        });
      }

      await act(async () => {
        root.render(createElement(Probe, { drawn: "", listed: [] }));
      });
      const emptyRef = queuedResult;
      expect(emptyRef).toEqual([]);
      // Hidden mount did not read layout for clearTop yet.
      expect(latestClear).toBe(12);

      // Resize while hidden is deferred.
      widthVal = 640;
      heightVal = 480;
      await act(async () => {
        ro.trigger(scrollerEl!, makeRect(640, 480));
      });
      expect(latestClear).toBe(12);

      // Visibility restore catches up cleanly.
      await act(async () => {
        setDocHidden(doc, false);
      });
      expect(latestBox.width).toBe(640);
      expect(latestBox.height).toBe(480);
      expect(latestClear).toBe(42);

      // useQueued deduplicates space-separated drawn ids and listed ids.
      await act(async () => {
        root.render(createElement(Probe, { drawn: "p1  p2 p1", listed: ["p2", "p3"] }));
      });
      expect(queuedResult).toEqual(["p1", "p2", "p3"]);

      await act(async () => {
        root.render(createElement(Probe, { drawn: "", listed: [] }));
      });
      expect(queuedResult).toBe(emptyRef);

      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("TextPreview defers resize & selectionchange work while hidden and resumes on visibility", async () => {
    const { dom, saved } = setupDom();
    try {
      const ro = installFakeResizeObserver(dom.window as unknown as Window & typeof globalThis);
      const doc = dom.window.document;
      setDocHidden(doc, true);

      const container = doc.createElement("div");
      doc.body.append(container);
      const root = createRoot(container);

      const lines = Array.from({ length: 100 }, (_, i) => `line-${i}`);
      await act(async () => {
        root.render(createElement(textPreviewMod.TextPreview, { lines, trailingNewline: true }));
      });

      const scroller = container.querySelector<HTMLElement>(".artifacts-preview")!;
      Object.defineProperty(scroller, "clientHeight", { configurable: true, get: () => 540 });
      let selectionReads = 0;
      const origGetSelection = doc.getSelection.bind(doc);
      doc.getSelection = () => {
        selectionReads += 1;
        return origGetSelection();
      };

      await act(async () => {
        ro.trigger(scroller, makeRect(400, 540));
        doc.dispatchEvent(new doc.defaultView!.Event("selectionchange"));
      });
      // Hidden selectionchange was deferred, and viewportHeight stayed 0 (overscan remained MIN_OVERSCAN=12).
      expect(selectionReads).toBe(0);
      const countWhileHidden = container.querySelectorAll("[data-text-line]").length;

      await act(async () => {
        setDocHidden(doc, false);
      });
      // Visibility restore flushes deferred selectionchange and updates viewportHeight -> larger overscan.
      expect(selectionReads).toBeGreaterThanOrEqual(1);
      expect(container.querySelectorAll("[data-text-line]").length).toBeGreaterThan(countWhileHidden);

      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("HeadSummary defers probe measurements while hidden and measures cleanly on visibility restore", async () => {
    const { dom, saved } = setupDom();
    try {
      installFakeResizeObserver(dom.window as unknown as Window & typeof globalThis);
      const doc = dom.window.document;
      setDocHidden(doc, true);

      const container = doc.createElement("div");
      doc.body.append(container);
      const root = createRoot(container);

      const parts = [
        {
          key: "subagent:claude",
          icon: "agent",
          text: "1 subagent",
          harness: "claude",
          items: [{ kind: "agent", id: "s1" }],
        },
        {
          key: "command",
          icon: "terminal",
          text: "1 command",
          items: [{ kind: "command", id: "c1" }],
        },
      ] as unknown as TrayHeadPart[];
      const t = ((key: string, params?: Record<string, unknown>) =>
        params ? `${key}:${JSON.stringify(params)}` : key) as never;

      let probeRectReads = 0;
      const origRect = dom.window.Element.prototype.getBoundingClientRect;
      dom.window.Element.prototype.getBoundingClientRect = function (this: Element) {
        if (this.hasAttribute("data-form") || this.hasAttribute("data-probe")) {
          probeRectReads += 1;
          return makeRect(40, 16);
        }
        return origRect.call(this);
      };

      await act(async () => {
        root.render(
          createElement(headSummaryMod.HeadSummary, {
            t,
            parts,
            separator: "·",
            markSize: 14,
            mark: () => createElement("span"),
            nameOf: (item) => item.id,
          }),
        );
      });
      expect(probeRectReads).toBe(0);

      await act(async () => {
        setDocHidden(doc, false);
      });
      expect(probeRectReads).toBeGreaterThan(0);

      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("journalDays useDayWindow hibernates resize reads while hidden and sameDay compares accurately", async () => {
    const { dom, saved } = setupDom();
    try {
      const ro = installFakeResizeObserver(dom.window as unknown as Window & typeof globalThis);
      const doc = dom.window.document;
      setDocHidden(doc, true);

      const days = Array.from({ length: journalDaysMod.WINDOW_DAYS + 2 }, (_, i) => ({
        day: `2026-12-${String((i % 28) + 1).padStart(2, "0")}`,
        builds: [{ build: `b-${i}`, shortVersion: "1.0", date: "2026-12-01", highlights: 1 } as IndexEntry],
      }));

      const s1 = { current: "b-0", loaded: { "b-0": { notes: [] } }, unavailable: {} } as unknown as ChangelogSnapshot;
      const s2 = {
        current: "b-0",
        loaded: { "b-0": s1.loaded["b-0"] },
        unavailable: {},
      } as unknown as ChangelogSnapshot;
      const s3 = { current: "b-0", loaded: { "b-0": { notes: [] } }, unavailable: {} } as unknown as ChangelogSnapshot;
      expect(journalDaysMod.sameDay({ s: s1, builds: days[0]!.builds }, { s: s2, builds: days[0]!.builds })).toBe(true);
      expect(journalDaysMod.sameDay({ s: s1, builds: days[0]!.builds }, { s: s3, builds: days[0]!.builds })).toBe(
        false,
      );

      const container = doc.createElement("div");
      doc.body.append(container);
      const root = createRoot(container);
      let listEl: HTMLDivElement | null = null;
      let rectReads = 0;

      function ListProbe() {
        const ref = useRef<HTMLDivElement | null>(null);
        journalDaysMod.useDayWindow(ref, days, 200);
        return createElement("div", {
          ref: (node: HTMLDivElement | null) => {
            ref.current = node;
            listEl = node;
            if (node) {
              node.getBoundingClientRect = () => {
                rectReads += 1;
                return makeRect(500, 800, 0, 120);
              };
            }
          },
        });
      }

      await act(async () => {
        root.render(createElement(ListProbe));
      });
      expect(rectReads).toBe(0);

      await act(async () => {
        ro.trigger(listEl!, makeRect(500, 800, 0, 120));
      });
      expect(rectReads).toBe(0);

      await act(async () => {
        setDocHidden(doc, false);
      });
      expect(rectReads).toBeGreaterThanOrEqual(1);

      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("motionTransaction cancels rAF on cancel() and hidden visibility, resuming cleanly on visible", async () => {
    const { dom, saved } = setupDom();
    try {
      const doc = dom.window.document;
      const win = dom.window as unknown as Window & typeof globalThis;
      let nextFrameId = 1;
      const pendingFrames = new Map<number, FrameRequestCallback>();
      let cancelledCount = 0;
      win.requestAnimationFrame = (cb: FrameRequestCallback) => {
        const id = nextFrameId++;
        pendingFrames.set(id, cb);
        return id;
      };
      win.cancelAnimationFrame = (id: number) => {
        if (pendingFrames.delete(id)) cancelledCount += 1;
      };

      const thread = doc.createElement("div");
      thread.getBoundingClientRect = () => makeRect(400, 300, 0, 50);
      thread.animate = (() => ({
        playState: "paused",
        currentTime: 0,
        effect: { getComputedTiming: () => ({ progress: 0 }) },
        pause() {},
        cancel() {},
        finish() {},
        play() {},
      })) as unknown as HTMLElement["animate"];
      doc.body.append(thread);

      const tx = motionTxMod.threadTransaction(thread);
      tx.expect("send", 5000);
      expect(pendingFrames.size).toBe(1);

      // Hiding cancels the rAF loop immediately.
      setDocHidden(doc, true);
      expect(pendingFrames.size).toBe(0);
      expect(cancelledCount).toBe(1);

      // Showing resumes the rAF loop while the hold is still open.
      setDocHidden(doc, false);
      expect(pendingFrames.size).toBe(1);

      // cancel() cancels the queued rAF cleanly.
      tx.cancel();
      expect(pendingFrames.size).toBe(0);
      expect(cancelledCount).toBe(2);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("headerQuickTools & previewUrl fast paths match WHATWG URL normalization including Punycode & dot-segments", () => {
    const t = ((key: string, params?: Record<string, string>) =>
      params?.address ? `${key}:${params.address}` : key) as never;

    const previewCases = [
      ["http://localhost:5173/", "localhost:5173"],
      ["http://127.0.0.1:3000/admin?tab=1#top", "127.0.0.1:3000/admin?tab=1"],
      ["http://LOCALHOST:80/app", "localhost/app"],
      ["https://example.com:443/docs?q=2", "example.com/docs?q=2"],
      ["https://xn--bcher-kva.example/path", "xn--bcher-kva.example/path"],
      ["http://localhost:5173/a/../b", "localhost:5173/b"],
    ] as const;

    for (const [previewUrl, expectedAddr] of previewCases) {
      const tools = headerQuickToolsMod.headerQuickTools({
        actions: [
          { id: "preview", mode: "open" },
          { id: "terminal", mode: "open" },
        ],
        tabTools: true,
        sideTabs: false,
        lit: [],
        hasChanges: false,
        previewUrl,
        onTerminal: () => {},
        onBrowser: () => {},
        onPreview: () => {},
        t,
      });
      expect(tools.length).toBe(2);
      expect(tools[0]!.title).toBe(`header.previewAddress:${expectedAddr}`);
    }

    expect(previewUrlMod.latestLocalUrl(["Local: http://0.0.0.0:5173"])).toBe("http://localhost:5173/");
    expect(previewUrlMod.latestLocalUrl(["Ready http://LOCALHOST:80/dashboard?x=1#s"])).toBe(
      "http://localhost/dashboard?x=1#s",
    );
    expect(previewUrlMod.latestLocalUrl(["https://127.0.0.1:443/app"])).toBe("https://127.0.0.1/app");
    expect(previewUrlMod.latestLocalUrl(["http://localhost:3000/api/health"])).toBeUndefined();
    expect(previewUrlMod.latestLocalUrl(["http://localhost:70000/app"])).toBeUndefined();
    expect(previewUrlMod.latestLocalUrl(["http://localhost:3000/a/../b"])).toBe("http://localhost:3000/b");
  });

  test("browserPickModel single-pass parser and conversationFilter cached Date.parse preserve exact semantics", () => {
    const card = [
      browserPickMod.BROWSER_PICK_HEADER,
      "Pick: 3",
      "Comment: Fix spacing",
      "second line",
      "Element: <button>",
      "Page: https://app.example.com/dashboard?x=1",
      "Text: Save   changes\tnow",
    ].join("\r\n");

    expect(browserPickMod.isBrowserPick({ text: card })).toBe(true);
    expect(browserPickMod.parseBrowserPick(card)).toEqual({
      number: 3,
      comment: "Fix spacing\nsecond line",
      tag: "button",
      host: "app.example.com",
      text: "Save changes now",
    });

    const entries: ConversationEntry[] = [
      {
        kind: "review",
        author: "Alice",
        body: "e1",
        at: "2026-12-20T10:00:00Z",
        url: null,
        state: "commented",
        comments: [
          { author: "Alice", body: "c1", at: "2026-12-20T10:00:00Z", path: "a.ts", line: 1, resolved: true },
          { author: "Alice", body: "c2", at: "2026-12-20T10:01:00Z", path: "a.ts", line: 2, resolved: false },
        ] as unknown as ConversationEntry["comments"],
      },
      {
        kind: "comment",
        author: "bob",
        body: "e2",
        at: "2026-12-21T12:00:00Z",
        url: null,
        state: null,
        comments: [
          { author: "bob", body: "c3", at: "2026-12-21T12:00:00Z", path: "b.ts", line: 3, resolved: true },
        ] as unknown as ConversationEntry["comments"],
      },
      {
        kind: "comment",
        author: "alice",
        body: "e3",
        at: "2026-12-20T10:00:00Z",
        url: null,
        state: null,
        comments: [],
      },
    ];

    expect(conversationFilterMod.filterCounts(entries, "ALICE")).toEqual({ all: 3, unresolved: 1, mine: 2 });
    const newest = conversationFilterMod.filterConversation(entries, "all", "newest", "alice");
    expect(newest.map((e) => e.body)).toEqual(["e2", "e1", "e3"]);
    const oldest = conversationFilterMod.filterConversation(entries, "all", "oldest", "alice");
    expect(oldest.map((e) => e.body)).toEqual(["e1", "e3", "e2"]);
    const unresolved = conversationFilterMod.filterConversation(entries, "unresolved", "newest", "alice");
    expect(unresolved.length).toBe(1);
    expect(unresolved[0]!.comments.length).toBe(1);
  });

  test("formatPreviewAddress matches WHATWG new URL() on empty queries and single quotes", () => {
    const t = ((key: string, params?: Record<string, string>) =>
      params?.address ? `${key}:${params.address}` : key) as never;
    const samples = [
      "http://localhost:3000/?",
      "http://localhost:3000/app?",
      "http://localhost:3000/?#",
      "http://localhost:3000?",
      "http://localhost:3000/?a='b'",
      "https://example.com/view?q='hello'&x=1",
    ];
    for (const previewUrl of samples) {
      const parsed = new URL(previewUrl);
      const expected = `${parsed.host}${parsed.pathname === "/" ? "" : parsed.pathname}${parsed.search}`;
      const [tool] = headerQuickToolsMod.headerQuickTools({
        actions: [{ id: "preview", mode: "open" }],
        tabTools: true,
        sideTabs: false,
        lit: [],
        hasChanges: false,
        previewUrl,
        onTerminal: () => {},
        onBrowser: () => {},
        onPreview: () => {},
        t,
      });
      expect(tool?.title).toBe(`header.previewAddress:${expected}`);
    }
  });
});
