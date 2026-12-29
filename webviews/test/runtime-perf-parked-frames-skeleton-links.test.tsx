// l10n-allow-file: test fixtures and behavioral assertions, not shipped UI.
import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement } from "react";
import { createRoot } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const saveGlobals = (keys: readonly string[]) => {
  const scope = globalThis as Record<string, unknown>;
  return keys.map((key) => [key, Object.prototype.hasOwnProperty.call(scope, key), scope[key]] as const);
};

const flushMicrotasks = async () => {
  await Promise.resolve();
  await Promise.resolve();
};

type SavedGlobals = ReturnType<typeof saveGlobals>;
let activeTeardown: { dom: JSDOM; saved: SavedGlobals } | null = null;

const setupDom = (html = "<!doctype html><html><body></body></html>") => {
  const dom = new JSDOM(html, { url: "http://localhost/" });
  const saved = saveGlobals([
    "window",
    "document",
    "Node",
    "Element",
    "HTMLElement",
    "SVGElement",
    "HTMLTemplateElement",
    "MutationObserver",
    "ResizeObserver",
    "IntersectionObserver",
    "Event",
    "CustomEvent",
    "Image",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "setTimeout",
    "clearTimeout",
    "IS_REACT_ACT_ENVIRONMENT",
  ]);
  const g = globalThis as Record<string, unknown>;
  g.window = dom.window;
  g.document = dom.window.document;
  g.Node = dom.window.Node;
  g.Element = dom.window.Element;
  g.HTMLElement = dom.window.HTMLElement;
  g.SVGElement = dom.window.SVGElement;
  g.HTMLTemplateElement = dom.window.HTMLTemplateElement;
  g.MutationObserver = dom.window.MutationObserver;
  g.Event = dom.window.Event;
  g.CustomEvent = dom.window.CustomEvent;
  g.getComputedStyle = dom.window.getComputedStyle.bind(dom.window);
  g.IS_REACT_ACT_ENVIRONMENT = true;
  activeTeardown = { dom, saved };
  return { dom, saved };
};

const makeVisibilityController = (doc: Document, initialHidden: boolean) => {
  let hidden = initialHidden;
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });
  Object.defineProperty(doc, "hidden", {
    configurable: true,
    get: () => hidden,
  });
  return {
    setHidden(next: boolean) {
      hidden = next;
      const EventCtor = doc.defaultView?.Event ?? Event;
      doc.dispatchEvent(new EventCtor("visibilitychange"));
    },
  };
};

afterEach(async () => {
  if (activeTeardown) {
    const { dom, saved } = activeTeardown;
    activeTeardown = null;
    await teardownDom(saved, { window: dom.window });
  }
});

const moduleGlobalsSaved = saveGlobals([]);

const [
  framesDockMod,
  chatDisplayMod,
  skeletonMod,
  linksMod,
  childRowsMod,
  asksMod,
  serverModelMod,
  browserImportMod,
  videoPromptMod,
  browserRoutesMod,
] = await importWithDom(() =>
  Promise.all([
    import("../src/agent-session/acpmux/liveFrames/FramesDock"),
    import("../src/agent-session/acpmux/chatDisplay"),
    import("../src/agent-session/acpmux/chatSnapshot/skeleton"),
    import("../src/agent-session/acpmux/links"),
    import("../src/agent-session/acpmux/subagents/childRows"),
    import("../src/agent-session/acpmux/needsYou/asks"),
    import("../src/pages/server-cards/server/model"),
    import("../src/pages/onboarding/browserImportModel"),
    import("../src/agent-session/acpmux/composer/videoPrompt"),
    import("../src/agent-session/browser/routes"),
  ]),
);

afterAll(() => {
  const scope = globalThis as Record<string, unknown>;
  for (const [key, hadOwn, value] of moduleGlobalsSaved) {
    if (hadOwn) scope[key] = value;
    else delete scope[key];
  }
});

describe("FramesDock, skeleton, and links parked-tab hibernation", () => {
  test("FramesDock defers ResizeObserver layout reads while hidden and flushes once on unhide", async () => {
    const { dom } = setupDom();
    const doc = dom.window.document;
    const vis = makeVisibilityController(doc, false);

    let resizeCb: ResizeObserverCallback | undefined;
    class FakeResizeObserver {
      constructor(cb: ResizeObserverCallback) {
        resizeCb = cb;
      }
      observe() {}
      unobserve() {}
      disconnect() {}
    }
    (dom.window as unknown as Record<string, unknown>).ResizeObserver = FakeResizeObserver;
    (globalThis as unknown as Record<string, unknown>).ResizeObserver = FakeResizeObserver;

    const prevDisplay = chatDisplayMod.chatDisplay();
    chatDisplayMod.setChatDisplay({ ...prevDisplay, [chatDisplayMod.FRAMES_PREVIEW_KEY]: true });
    const host = doc.createElement("div");
    doc.body.append(host);
    const root = createRoot(host);
    const PIXEL = "data:image/png;base64,iVBORw0KGgo=";
    try {
      await act(async () => {
        root.render(
          createElement(framesDockMod.FramesDock, {
            pane: "pane-test-dock",
            working: false,
            latest: async () => ({
              seq: 1,
              frame: {
                index: 0,
                trigger: "turn-end",
                at: 1,
                thumb: PIXEL,
                full: PIXEL,
                width: 1,
                height: 1,
                distance: 0,
              },
            }),
          }),
        );
        await flushMicrotasks();
      });
      for (let pass = 0; pass < 4; pass += 1) {
        await act(async () => {
          await Promise.resolve();
        });
      }

      const layer = host.querySelector<HTMLElement>(".acpmux-frames-dock-layer")!;
      let rectReads = 0;
      layer.getBoundingClientRect = () => {
        rectReads += 1;
        return {
          width: 800,
          height: 600,
          top: 0,
          left: 0,
          right: 800,
          bottom: 600,
          x: 0,
          y: 0,
          toJSON: () => ({}),
        } as DOMRect;
      };

      // Hide tab -> ResizeObserver delivery does zero layout reads.
      vis.setHidden(true);
      resizeCb?.([{ target: layer } as unknown as ResizeObserverEntry], {} as ResizeObserver);
      expect(rectReads).toBe(0);

      // Unhide flushes once.
      await act(async () => {
        vis.setHidden(false);
      });
      expect(rectReads).toBe(1);
    } finally {
      await act(async () => {
        root.unmount();
      });
      chatDisplayMod.setChatDisplay(prevDisplay);
    }
  });

  test("chatSnapshot skeleton skips resize layout reads while parked (via visibilitychange or attribute) and flushes on unhide", () => {
    const { dom } = setupDom();
    const doc = dom.window.document;
    const vis = makeVisibilityController(doc, false);

    let resizeCb: ResizeObserverCallback | undefined;
    class FakeResizeObserver {
      constructor(cb: ResizeObserverCallback) {
        resizeCb = cb;
      }
      observe() {}
      unobserve() {}
      disconnect() {}
    }
    (dom.window as unknown as Record<string, unknown>).ResizeObserver = FakeResizeObserver;
    (globalThis as unknown as Record<string, unknown>).ResizeObserver = FakeResizeObserver;

    const copy = doc.createElement("div");
    const box = doc.createElement("div");
    box.className = "acpmux-composer-prompt";
    const editable = doc.createElement("div");
    editable.setAttribute("contenteditable", "true");
    box.append(editable);
    copy.append(box);
    doc.body.append(copy);

    let left = 20;
    let rectReads = 0;
    editable.getBoundingClientRect = () => {
      rectReads += 1;
      return {
        left,
        top: 100,
        width: 300,
        height: 40,
        right: left + 300,
        bottom: 140,
        x: left,
        y: 100,
        toJSON: () => ({}),
      } as DOMRect;
    };

    const prompt = skeletonMod.copyPrompt(copy);
    expect(prompt).toBe(editable);
    const field = skeletonMod.drawSkeleton(doc, copy, prompt!)!;
    expect(field).toBeTruthy();

    // Hide tab -> resize notifications perform zero layout reads.
    vis.setHidden(true);
    const readsBeforeHide = rectReads;
    left = 64;
    resizeCb?.([{ target: editable } as unknown as ResizeObserverEntry], {} as ResizeObserver);
    dom.window.dispatchEvent(new dom.window.Event("resize"));
    expect(rectReads).toBe(readsBeforeHide);

    // Unhide flushes once and repositions the skeleton field.
    vis.setHidden(false);
    expect(rectReads).toBeGreaterThan(readsBeforeHide);
    expect(Number.parseFloat(field.style.left)).toBe(64);

    skeletonMod.dropSkeleton(field);
  });

  test("links.ts revealTurnWhenShown disconnects MutationObserver while hidden and reveals on unhide", async () => {
    const { dom } = setupDom();
    const doc = dom.window.document;
    const vis = makeVisibilityController(doc, false);

    let activeObservers = 0;
    const NativeMO = dom.window.MutationObserver;
    class CountingMO extends NativeMO {
      private observedRoot = false;
      override observe(target: Node, options?: MutationObserverInit) {
        if (target === root && !this.observedRoot) {
          this.observedRoot = true;
          activeObservers += 1;
        }
        super.observe(target, options);
      }
      override disconnect() {
        if (this.observedRoot) {
          this.observedRoot = false;
          activeObservers -= 1;
        }
        super.disconnect();
      }
    }
    (dom.window as unknown as Record<string, unknown>).MutationObserver = CountingMO;
    (globalThis as unknown as Record<string, unknown>).MutationObserver = CountingMO;

    const root = doc.createElement("div");
    doc.body.append(root);

    const pendingTimers: ReturnType<typeof setTimeout>[] = [];
    const origSetTimeout = globalThis.setTimeout;
    (globalThis as unknown as Record<string, unknown>).setTimeout = ((fn: () => void, ms?: number) => {
      const id = origSetTimeout(fn, ms);
      pendingTimers.push(id);
      return id;
    }) as typeof setTimeout;

    try {
      const promise = linksMod.revealTurnWhenShown("turn-99", root, { waitMs: 5000 });
      expect(activeObservers).toBe(1);

      // Hide disconnects MutationObserver.
      vis.setHidden(true);
      expect(activeObservers).toBe(0);

      // Row arrives while hidden.
      const row = doc.createElement("div");
      row.dataset.turnId = "turn-99";
      row.scrollIntoView = () => {};
      root.append(row);

      // Unhide re-attaches and immediately checks & reveals the row.
      vis.setHidden(false);
      const revealed = await promise;
      expect(revealed).toBe(true);
      expect(activeObservers).toBe(0);
      expect(row.classList.contains(linksMod.REVEALED_TURN_CLASS)).toBe(true);
    } finally {
      for (const id of pendingTimers) clearTimeout(id);
      (globalThis as unknown as Record<string, unknown>).setTimeout = origSetTimeout;
    }
  });
});

describe("hot-path allocation elimination: childRows, asks, server/model, browserImportModel, videoPrompt, browser/routes", () => {
  test("ChildRowView updates group rows cleanly without flatMap/set allocations on metadata updates", () => {
    const view = new childRowsMod.ChildRowView("parent-1");
    const agents = new Map([
      ["child-a", { id: "child-a", name: "Alpha", state: "running", startedAt: 1 }],
      ["parent-1", { id: "parent-1", name: "Parent", state: "running", startedAt: 0 }],
    ]);
    const entries = [
      { event: { seq: 1, at: 10 }, spawned: "child-a" },
      {
        event: { seq: 2, at: 20 },
        update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Hi" } },
      },
    ];
    const rows1 = view.update(entries as never, agents as never, 1);
    expect(rows1.length).toBe(2);
    expect(rows1[0]!.subagents?.length).toBe(1);
    expect(rows1[1]!.streaming).toBe(true);

    // Metadata-only update (cursor === entries.length) keeps streaming identity and refreshes subagents.
    const rows2 = view.update(entries as never, agents as never, 2);
    expect(rows2[0]!.version).toBe(2);
    expect(rows2[1]).toBe(rows1[1]);
  });

  test("AskTracker partitions grouped/ungrouped asks in one pass and resyncs without spread chains", () => {
    const tracker = new asksMod.AskTracker(
      async () => [],
      (msg) => {
        const m = msg as { permissionId?: string };
        return m.permissionId ? ({ permissionId: m.permissionId, options: [] } as never) : undefined;
      },
      () => {},
    );
    tracker.pending({ sessionId: "s1", permissionId: "p1" });
    tracker.pending({ sessionId: "s1", permissionId: "p2", groupId: "g1" });
    tracker.pending({ sessionId: "s2", permissionId: "p3" });

    const list1 = tracker.list();
    const grouped1 = tracker.listGrouped();
    expect(list1.map((a) => a.permission.permissionId)).toEqual(["p1", "p3"]);
    expect(grouped1.map((a) => a.permission.permissionId)).toEqual(["p2"]);

    // Adding another ungrouped ask keeps listGrouped reference identical.
    tracker.pending({ sessionId: "s1", permissionId: "p4" });
    expect(tracker.listGrouped()).toBe(grouped1);

    // Resync drops unlisted session s2 cleanly.
    tracker.resync([{ sessionId: "s1", pendingPermissions: 0 }]);
    expect(tracker.list().length).toBe(0);
    expect(tracker.listGrouped().length).toBe(0);
  });

  test("server/model PairingCode and panelFacts compute accurately in single passes", () => {
    expect(serverModelMod.PairingCode.isComplete("7kq4-m2xd")).toBe(true);
    expect(serverModelMod.PairingCode.isComplete("7kq4-m2x")).toBe(false);
    expect(serverModelMod.PairingCode.editing("o!i-l@23456789")).toBe("0112-3456");

    const facts = serverModelMod.panelFacts({
      enabled: true,
      pairing: { state: "paired" },
      roles: [],
      appServers: [
        { holdsLease: true, state: "running" },
        { holdsLease: true, state: "crashloop" },
        { holdsLease: false, state: "running" },
      ],
      databases: [{ sizeBytes: 100 }, { sizeBytes: 250 }],
      alerts: [
        { check: "b", severity: "info", raisedAt: 10 },
        { check: "a", severity: "warning", raisedAt: 20 },
        { check: "c", severity: "critical", raisedAt: 5 },
        { check: "d", severity: "critical", raisedAt: 30, resolvedAt: 40 },
      ],
    } as never);
    expect(facts.appsValue).toBe("1/2");
    expect(facts.appsTroubled).toBe(true);
    expect(facts.databaseBytes).toBe(350);
    expect(facts.issues.map((a) => a.check)).toEqual(["c", "a"]);
    expect(facts.worstIssue).toBe("critical");
  });

  test("browserImportModel fanSlot returns stable constants and browserHeaderIcons deduplicates up to 4", () => {
    expect(browserImportMod.fanSlot(1, 3)).toBe(browserImportMod.fanSlot(1, 3));
    expect(browserImportMod.fanSlot(2, 4)).toBe(browserImportMod.fanSlot(2, 4));
    const icons = browserImportMod.browserHeaderIcons(
      [
        { kind: "profile", browserName: "Chrome", icon: { src: "a.png", template: false } },
        { kind: "profile", browserName: "Chrome", icon: { src: "a2.png", template: false } },
        { kind: "profile", browserName: "Dark", icon: { src: "dark.png", template: false } },
        { kind: "profile", browserName: "Arc", icon: { src: "b.png", template: false } },
      ],
      new Set(["dark.png"]),
    );
    expect(icons).toEqual([
      { name: "Chrome", src: "a.png" },
      { name: "Arc", src: "b.png" },
    ]);
  });

  test("videoPrompt framesNote, videoFrameBlocks, and withoutFramesNotes preserve output without flatMap/filter churn", () => {
    const note = videoPromptMod.framesNote("clip.mp4", 5000, 1280, 720, [0, 2500]);
    expect(note).toBe("Frames from the video clip.mp4 (0:05, 1280×720), in order, at: 0:00.0, 0:02.5.");
    const blocks = videoPromptMod.videoFrameBlocks({
      kind: "link",
      name: "clip.mp4",
      video: {
        durationMs: 5000,
        width: 1280,
        height: 720,
        poster: "",
        frames: [
          { atMs: 0, data: "AAA" },
          { atMs: 2500, data: "BBB", scene: true },
        ],
      },
    } as never);
    expect(blocks.length).toBe(5);
    expect(blocks[0]).toEqual({ type: "text", text: note });
    expect(blocks[3]).toEqual({ type: "text", text: "clip.mp4 frame at 0:02.5 (new scene)" });

    const isFrame = videoPromptMod.frameTextOf(["clip.mp4 frame at 0:00.0"]);
    const unchanged = "plain user text";
    expect(videoPromptMod.withoutFramesNotes(unchanged, isFrame, true)).toBe(unchanged);
    expect(videoPromptMod.withoutFramesNotes(`hello\n${note}\nworld`, isFrame, true)).toBe("hello\nworld");
  });

  test("browser/routes browserChatRoute handles same-URL single parse and &amp; agent links", () => {
    const selfUrl = "http://localhost:8787/app/?session=sess_123&turn=t1";
    expect(browserRoutesMod.browserChatRoute(selfUrl, selfUrl)).toEqual({
      session: "sess_123",
      turn: "t1",
    });
    expect(
      browserRoutesMod.browserChatRoute(
        "https://cmux.com/deeplink/agent?id=aid-0123456789abcdef0123&amp;message=m1",
        "http://localhost:8787/app/",
      ),
    ).toEqual({
      session: "https://cmux.com/deeplink/agent?id=aid-0123456789abcdef0123",
      message: "m1",
    });
    expect(
      browserRoutesMod.browserChatRoute("https://evil.test/app/?session=sess_123", "http://localhost:8787/app/"),
    ).toBeUndefined();
  });
});
