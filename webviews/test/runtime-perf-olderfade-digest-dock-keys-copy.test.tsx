// l10n-allow-file: test fixtures and behavioral assertions, not shipped UI.
import { afterAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement } from "react";
import { createRoot } from "react-dom/client";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import type { RowToolBinding } from "../src/agent-session/acpmux/header/nativeRowTools";
import type { TrayItem } from "../src/agent-session/acpmux/subagents/runningTray";
import type { ChangelogSnapshot, ChangelogStore } from "../src/pages/changelog/store";
import type { IssuesStore } from "../src/pages/github/issuesStore";
import type { KeysState } from "../src/pages/settings/ops";
import type { Strings } from "../src/pages/shared/i18n";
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
    "IntersectionObserver",
    "Event",
    "CustomEvent",
    "PointerEvent",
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

const installFakeIntersectionObserver = (win: Window & typeof globalThis) => {
  const observed = new Map<Element, Set<IntersectionObserverCallback>>();
  class FakeIO {
    private readonly cb: IntersectionObserverCallback;
    private readonly targets = new Set<Element>();
    constructor(cb: IntersectionObserverCallback) {
      this.cb = cb;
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
    }
  }
  (win as unknown as Record<string, unknown>).IntersectionObserver = FakeIO;
  (globalThis as unknown as Record<string, unknown>).IntersectionObserver = FakeIO;
  return {
    trigger(target: Element, isIntersecting: boolean) {
      const callbacks = observed.get(target);
      if (!callbacks) return;
      for (const cb of callbacks) {
        cb([{ target, isIntersecting } as IntersectionObserverEntry], {} as IntersectionObserver);
      }
    },
  };
};

const moduleGlobalsSaved = saveGlobals([]);

const [
  olderRowFadeMod,
  digestPageMod,
  draftStashMod,
  useDraftStashMod,
  sourceLinkMod,
  keysMod,
  githubIssuesMod,
  nativeFoldedMod,
  trayAttentionMod,
  userBubbleMod,
  turnCopyMod,
  trayMotionMod,
] = await importWithDom(async () =>
  Promise.all([
    import("../src/agent-session/acpmux/transcript/OlderRowFade"),
    import("../src/pages/changelog/DigestPage"),
    import("../src/agent-session/acpmux/composer/draftStash"),
    import("../src/agent-session/acpmux/composer/useDraftStash"),
    import("../src/pages/apps/sourceLinkTarget"),
    import("../src/pages/settings/keys"),
    import("../src/pages/github/GitHubIssues"),
    import("../src/agent-session/acpmux/header/nativeFoldedRows"),
    import("../src/agent-session/acpmux/subagents/trayAttention"),
    import("../src/agent-session/acpmux/conversation/userBubbleModel"),
    import("../src/agent-session/acpmux/conversation/turnCopy"),
    import("../src/agent-session/acpmux/subagents/trayMotionModel"),
  ]),
);

afterAll(async () => {
  await teardownDom(moduleGlobalsSaved);
});

describe("Wave 4A runtime perf — parked-tab observer/rAF hibernation & hot-path allocation cuts", () => {
  test("OlderRowFade defers settling while hidden, commits on visible, and cancels on unwatch", async () => {
    const { dom, saved } = setupDom();
    try {
      const io = installFakeIntersectionObserver(dom.window as unknown as Window & typeof globalThis);
      const doc = dom.window.document;
      setDocHidden(doc, true);

      const scroller = doc.createElement("div");
      const rowA = doc.createElement("div");
      const rowB = doc.createElement("div");
      scroller.append(rowA, rowB);
      doc.body.append(scroller);

      const fade = new olderRowFadeMod.OlderRowFade(() => scroller);
      let shownA = 0;
      let shownB = 0;
      const stopA = fade.watch(rowA, () => {
        shownA += 1;
      });
      const stopB = fade.watch(rowB, () => {
        shownB += 1;
      });

      io.trigger(rowA, true);
      io.trigger(rowB, true);
      stopB();
      expect(shownA).toBe(0);
      expect(rowA.dataset.olderShown).toBeUndefined();

      setDocHidden(doc, false);
      expect(shownA).toBe(1);
      expect(rowA.dataset.olderShown).toBe("true");
      expect(shownB).toBe(0);
      expect(rowB.dataset.olderShown).toBeUndefined();

      stopA();
      fade.disconnect();
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("DigestPage defers release note ensure() while hidden and renders first paragraph cleanly", async () => {
    const { dom, saved } = setupDom();
    try {
      const io = installFakeIntersectionObserver(dom.window as unknown as Window & typeof globalThis);
      const doc = dom.window.document;
      setDocHidden(doc, true);

      const ensured: string[] = [];
      const store = {
        ensure: async (build: string) => {
          ensured.push(build);
        },
        retry: async () => {},
        tryIt: async () => {},
      } as unknown as ChangelogStore;
      const strings = {
        language: "en-US",
        t: (k: string) => k,
        format: (k: string, v: string) => `${k}:${v}`,
      } as unknown as Strings;
      const snapshot = {
        builds: [{ build: "b-1", shortVersion: "1.0", date: "2026-12-28", highlights: 1 }],
        loaded: {},
        unavailable: {},
        inSpan: [],
      } as unknown as ChangelogSnapshot;

      const container = doc.createElement("div");
      doc.body.append(container);
      const root = createRoot(container);

      await act(async () => {
        root.render(createElement(digestPageMod.DigestPage, { store, strings, s: snapshot }));
      });
      const section = container.querySelector("section.cld-release")!;
      await act(async () => {
        io.trigger(section, true);
      });
      expect(ensured).toEqual([]);

      await act(async () => {
        setDocHidden(doc, false);
      });
      expect(ensured).toEqual(["b-1"]);

      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("useDraftStash cancels pending unstash rAF on unmount without dropping stashed draft", async () => {
    const { dom, saved } = setupDom();
    try {
      const doc = dom.window.document;
      const g = globalThis as unknown as Record<string, unknown>;
      let nextId = 1;
      const frames = new Map<number, FrameRequestCallback>();
      let cancelled = 0;
      g.requestAnimationFrame = (cb: FrameRequestCallback) => {
        const id = nextId++;
        frames.set(id, cb);
        return id;
      };
      g.cancelAnimationFrame = (id: number) => {
        if (frames.delete(id)) cancelled += 1;
      };

      const dropped: string[] = [];
      draftStashMod.resetStashForTests({
        list: async () => ({ drafts: [{ id: "d1", text: "saved draft", at: 1, attachments: [] }] }),
        push: async () => ({}),
        get: async () => ({ draft: { id: "d1", text: "saved draft", at: 1, attachments: [] } }),
        drop: async (_chat, id) => {
          dropped.push(id);
          return {};
        },
        move: async () => ({ ids: [] }),
      });

      const container = doc.createElement("div");
      doc.body.append(container);
      const root = createRoot(container);
      let api: ReturnType<typeof useDraftStashMod.useDraftStash>;
      let restored = "";

      function Probe() {
        api = useDraftStashMod.useDraftStash("chat-1", {
          held: () => ({ text: "", attachments: [] }),
          clear: () => {},
          loading: () => false,
          restore: (text) => {
            restored = text;
          },
          takeKeys: () => {},
        });
        return createElement("div");
      }

      await act(async () => {
        root.render(createElement(Probe));
      });
      await act(async () => {
        api!.unstash("d1");
        await Promise.resolve();
        await Promise.resolve();
      });
      expect(restored).toBe("saved draft");
      expect(frames.size).toBe(1);

      await act(async () => {
        root.unmount();
      });
      expect(frames.size).toBe(0);
      expect(cancelled).toBe(1);
      expect(dropped).toEqual([]);
      draftStashMod.resetStashForTests();
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("sourceLinkTarget, settings keys, and GitHubIssues preserve exact URL/date/place semantics", async () => {
    const commit = "abcdef1234567";
    expect(
      sourceLinkMod.sourceLink({ repository: "https://GitHub.com/acme/repo.git", commit, path: "apps/demo" }),
    ).toEqual({
      text: "GitHub.com/acme/repo/apps/demo @ abcdef1",
      href: "https://GitHub.com/acme/repo/tree/abcdef1234567/apps/demo",
    });
    expect(sourceLinkMod.sourceLink({ repository: "https://gitlab.com:443/acme/repo/", commit })).toEqual({
      text: "gitlab.com:443/acme/repo @ abcdef1",
      href: "https://gitlab.com:443/acme/repo/-/tree/abcdef1234567",
    });
    expect(sourceLinkMod.sourceLink({ repository: "https://xn--bcher-kva.example/acme/repo", commit })).toEqual({
      text: "xn--bcher-kva.example/acme/repo @ abcdef1",
      href: "https://xn--bcher-kva.example/acme/repo",
    });

    const now = Date.parse("2026-12-28T12:00:00Z");
    const keysState = {
      keys: [
        {
          id: "k1",
          name: "API_KEY",
          created_at: "2026-12-27T10:00:00Z",
          expires_at: "2026-12-28T10:00:00Z",
          stores: ["keychain", "keychain"],
          uses: [
            { target: "api.example.com", count: 2 },
            { target: "keychain", count: 1 },
          ],
        },
        {
          id: "k2",
          name: "LIVE_KEY",
          created_at: "2026-12-28T11:00:00Z",
          expires_at: "2027-01-01T00:00:00Z",
          stores: ["env"],
        },
      ],
    } as unknown as KeysState;
    const rows = keysMod.keyRows(keysState, now);
    expect(rows.map((r) => [r.id, r.state, r.places])).toEqual([
      ["k2", "live", ["env"]],
      ["k1", "expired", ["keychain", "api.example.com ×2"]],
    ]);

    const { dom, saved } = setupDom();
    try {
      let nowCalls = 0;
      const issueSnapshot = {
        loading: false,
        view: { kind: "list", repo: "acme/app" },
        issues: [
          { number: 1, title: "First", state: "open", labels: [], comments: 0, updated_at: "2026-12-28T11:50:00Z" },
          {
            number: 2,
            title: "Second",
            state: "closed",
            labels: [],
            comments: 1,
            updated_at: "2026-12-28T11:55:00Z",
          },
        ],
      };
      const issueStore = {
        subscribe: () => () => {},
        getSnapshot: () => issueSnapshot,
        openIssue: () => {},
        openOnGitHub: () => {},
        openList: () => {},
      } as unknown as IssuesStore;
      const strings = {
        language: "en-US",
        t: (k: string) => k,
        format: (k: string, v: string) => `${k}:${v}`,
      } as unknown as Strings;

      const container = dom.window.document.createElement("div");
      dom.window.document.body.append(container);
      const root = createRoot(container);
      await act(async () => {
        root.render(
          createElement(githubIssuesMod.GitHubIssues, {
            store: issueStore,
            strings,
            now: () => {
              nowCalls += 1;
              return now;
            },
          }),
        );
      });
      expect(nowCalls).toBe(1);
      expect(container.querySelectorAll(".gh-issue-row").length).toBe(2);
      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("nativeFoldedRows, trayAttention, userBubbleModel, and turnCopy preserve exact behavior", () => {
    const bindings: RowToolBinding[] = [
      {
        tool: {
          id: "needsYou",
          symbol: "tray",
          label: "Needs you",
          enabled: true,
          toggled: false,
          menu: [
            {
              id: "g1",
              label: "Ask 1",
              enabled: true,
              children: [{ id: "a1", label: "Allow", enabled: true }],
            },
            {
              id: "g2",
              label: "Ask 2",
              enabled: true,
              children: [{ id: "a2", label: "Deny", enabled: true }],
            },
          ],
        },
      },
      { tool: { id: "terminal", symbol: "terminal", label: "Terminal", enabled: true, toggled: false } },
      { tool: { id: "chat-menu", symbol: "ellipsis", label: "More", enabled: true, toggled: false } },
    ];
    const folded = nativeFoldedMod.nativeFoldedRows(["chat-menu", "needsYou", "terminal"], () => bindings);
    expect(folded.length).toBe(2);
    const needsRow = folded[0]!;
    expect(needsRow !== "separator" && needsRow.children?.map((c) => c.key)).toEqual([
      "folded-needsYou-g1-header",
      "folded-needsYou-a1",
      "folded-needsYou-g2-header",
      "folded-needsYou-a2",
    ]);

    const items = [
      { kind: "command", id: "c1", command: { id: "c1", command: "ls" } },
      { kind: "agent", id: "a1", depth: 0, agent: { id: "a1", state: "failed" } },
      { kind: "agent", id: "a2", depth: 1, agent: { id: "a2", state: "running" } },
    ] as unknown as TrayItem[];
    const ordered = trayAttentionMod.attentionFirst(items, [], new Set());
    expect(ordered.map((c) => c.item.id)).toEqual(["a1", "a2", "c1"]);

    const unchangedRow = {
      text: "Hello world",
      inlineParts: [{ kind: "text" as const, text: "Hello world" }],
    };
    expect(userBubbleMod.withoutFileNotes(unchangedRow)).toBe(unchangedRow);
    const files = userBubbleMod.recordedFiles([
      { kind: "file", name: "a.pdf", mimeType: "application/pdf", uri: "file:///tmp/a.pdf", size: 10 },
      { kind: "file", name: "b.mp4", mimeType: "video/mp4", uri: "file:///tmp/b.mp4", size: 20 },
    ]);
    expect(files?.map((f) => f.path)).toEqual(["/tmp/a.pdf"]);

    const turnRows = [
      {
        id: "r1",
        kind: "activity",
        items: [
          {
            kind: "tool",
            tool: { id: "t1", kind: "execute", title: "Run", command: "ls", status: "completed", output: "ok" },
          },
        ],
      },
    ] as unknown as AcpmuxRow[];
    const callParts = turnCopyMod.turnCallParts(turnRows);
    expect(turnCopyMod.turnCopySaid(callParts)).toBe(false);
    expect(callParts?.length).toBe(1);
    const copied = turnCopyMod.turnCopyText(
      ((k: string, p?: Record<string, string>) => `${k}:${p?.command ?? ""}`) as never,
      callParts!,
    );
    expect(copied).toContain("ok");
  });

  test("trayMotionModel.playTrayExit cancels first-frame rAF when page hides", async () => {
    const { dom, saved } = setupDom();
    try {
      const doc = dom.window.document;
      const win = dom.window as unknown as Window & typeof globalThis;
      let nextId = 1;
      const frames = new Map<number, FrameRequestCallback>();
      let cancelled = 0;
      win.requestAnimationFrame = (cb: FrameRequestCallback) => {
        const id = nextId++;
        frames.set(id, cb);
        return id;
      };
      win.cancelAnimationFrame = (id: number) => {
        if (frames.delete(id)) cancelled += 1;
      };
      const sampleWindow = 200 + 40;
      win.getComputedStyle = (() => ({
        animationName: "acpmux-tray-leave",
        animationDuration: `${sampleWindow}ms`,
        marginBottom: "0px",
        opacity: "1",
        translate: "none",
        scale: "none",
      })) as unknown as typeof win.getComputedStyle;
      (globalThis as Record<string, unknown>).getComputedStyle = win.getComputedStyle;

      const host = doc.createElement("div");
      const card = doc.createElement("div");
      const rect = {
        top: 0,
        left: 0,
        right: 200,
        bottom: 48,
        width: 200,
        height: 48,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
      host.getBoundingClientRect = () => rect;
      card.getBoundingClientRect = () => rect;
      card.className = "acpmux-running-tray";
      (card as unknown as { animate: () => unknown }).animate = () => ({});
      Object.defineProperty(card, "offsetParent", { configurable: true, value: host });
      Object.defineProperty(card, "offsetHeight", { configurable: true, value: 48 });
      const origClone = card.cloneNode.bind(card);
      card.cloneNode = (deep?: boolean) => {
        const clone = origClone(deep) as HTMLElement;
        (clone as unknown as { getAnimations: () => Animation[] }).getAnimations = () => [];
        return clone;
      };
      host.append(card);
      doc.body.append(host);

      // Visible page starts first-frame rAF, then hiding cancels it cleanly.
      trayMotionMod.playTrayExit(card);
      expect(frames.size).toBe(1);
      setDocHidden(doc, true);
      expect(frames.size).toBe(0);
      expect(cancelled).toBe(1);
      trayMotionMod.settleTrayExit(host);

      // Hidden page skips scheduling any rAF loop.
      trayMotionMod.playTrayExit(card);
      expect(frames.size).toBe(0);
      trayMotionMod.settleTrayExit(host);
    } finally {
      trayMotionMod.settleTrayExit();
      await teardownDom(saved, { window: dom.window });
    }
  });
});
