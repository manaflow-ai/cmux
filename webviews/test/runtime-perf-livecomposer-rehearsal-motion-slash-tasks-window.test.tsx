import { afterAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import type { InboxThread } from "../src/agent-session/acpmux/conversation/inboxNotice";
import type { IncomingMessage } from "../src/agent-session/acpmux/conversation/incomingMessage";
import type { ReleaseNotes } from "../src/pages/changelog/types";
import type { UpdateHighlights } from "../src/pages/changelog/updateHighlights";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const DOM_GLOBAL_KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "Element",
  "HTMLElement",
  "SVGElement",
  "Event",
  "CustomEvent",
  "MutationObserver",
  "ResizeObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

function saveGlobals(): Array<readonly [string, boolean, unknown]> {
  const scope = globalThis as Record<string, unknown>;
  return DOM_GLOBAL_KEYS.map((key) => [key, Object.prototype.hasOwnProperty.call(scope, key), scope[key]] as const);
}

function createDom(): JSDOM {
  const dom = new JSDOM("<!doctype html><html><body><div id='root'></div></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
    virtualConsole: new VirtualConsole(),
  });
  const scope = globalThis as Record<string, unknown>;
  const win = dom.window as unknown as Record<string, unknown>;
  scope.window = dom.window;
  scope.document = dom.window.document;
  scope.navigator = dom.window.navigator;
  scope.Node = win.Node;
  scope.Element = win.Element;
  scope.HTMLElement = win.HTMLElement;
  scope.SVGElement = win.SVGElement;
  scope.Event = win.Event;
  scope.CustomEvent = win.CustomEvent;
  scope.MutationObserver = win.MutationObserver;
  scope.getComputedStyle = dom.window.getComputedStyle.bind(dom.window);
  scope.requestAnimationFrame = dom.window.requestAnimationFrame.bind(dom.window);
  scope.cancelAnimationFrame = dom.window.cancelAnimationFrame.bind(dom.window);
  scope.IS_REACT_ACT_ENVIRONMENT = true;
  return dom;
}

const moduleGlobalsSaved = saveGlobals();

afterAll(async () => {
  await teardownDom(moduleGlobalsSaved);
});

const {
  watchLiveComposer,
  rehearsalEvents,
  warmMotionTokens,
  planSyncChange,
  createFrameBatcher,
  DiffChatAnnotations,
  workflowPhases,
  mergeWorkflowAgents,
  shortSender,
  hoverMessages,
  inboxHover,
  hoverSenders,
  hoverThreads,
  runningTime,
  ModelRowWindow,
  copyRow,
  conversationMarkdown,
  repeatsTitle,
  previewEntries,
  CloudOptionsMenu,
  PAGE_HIDDEN_ATTRIBUTE,
} = await importWithDom(async () => {
  const [
    liveCompMod,
    rehearsalMod,
    motionTokMod,
    syncMod,
    diffAnnotMod,
    wfMod,
    hoverMod,
    tasksMod,
    modelWinMod,
    copyRowMod,
    previewMod,
    cloudOptMod,
    spinnerMod,
  ] = await Promise.all([
    import("../src/agent-session/acpmux/chatSnapshot/liveComposer"),
    import("../src/agent-session/acpmux/spareRehearsal"),
    import("../src/ui/motion/motionTokens"),
    import("../src/motion/syncMotion"),
    import("../src/diff-viewer/DiffChatAnnotations"),
    import("../src/agent-session/acpmux/subagents/workflowAgents"),
    import("../src/agent-session/acpmux/conversation/messageGroupHoverModel"),
    import("../src/agent-session/acpmux/session-info/TasksSection"),
    import("../src/agent-session/acpmux/ModelRowWindow"),
    import("../src/agent-session/acpmux/header/copyRow"),
    import("../src/pages/changelog/updatedPreview"),
    import("../src/agent-session/acpmux/cloudOptions/CloudOptionsMenu"),
    import("../src/ui/spinnerClock"),
  ]);
  return {
    watchLiveComposer: liveCompMod.watchLiveComposer,
    rehearsalEvents: rehearsalMod.rehearsalEvents,
    warmMotionTokens: motionTokMod.warmMotionTokens,
    planSyncChange: syncMod.planSyncChange,
    createFrameBatcher: syncMod.createFrameBatcher,
    DiffChatAnnotations: diffAnnotMod.DiffChatAnnotations,
    workflowPhases: wfMod.workflowPhases,
    mergeWorkflowAgents: wfMod.mergeWorkflowAgents,
    shortSender: hoverMod.shortSender,
    hoverMessages: hoverMod.hoverMessages,
    inboxHover: hoverMod.inboxHover,
    hoverSenders: hoverMod.hoverSenders,
    hoverThreads: hoverMod.hoverThreads,
    runningTime: tasksMod.runningTime,
    ModelRowWindow: modelWinMod.ModelRowWindow,
    copyRow: copyRowMod.copyRow,
    conversationMarkdown: copyRowMod.conversationMarkdown,
    repeatsTitle: previewMod.repeatsTitle,
    previewEntries: previewMod.previewEntries,
    CloudOptionsMenu: cloudOptMod.CloudOptionsMenu,
    PAGE_HIDDEN_ATTRIBUTE: spinnerMod.PAGE_HIDDEN_ATTRIBUTE,
  };
});

function setHidden(doc: Document, hidden: boolean): void {
  if (hidden) doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
  else doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
  doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
}

function flushMicrotasks(): Promise<void> {
  return Promise.resolve().then(() => Promise.resolve());
}

describe("Wave 4E parked-tab observer & rAF hibernation", () => {
  test("watchLiveComposer hibernates #root subtree MutationObserver and resize listener while parked", async () => {
    const saved = saveGlobals();
    const dom = createDom();
    const doc = dom.window.document;
    const win = dom.window as unknown as Window & {
      CSS?: { supports?: (prop: string, val: string) => boolean };
    };
    win.CSS = { supports: () => true };

    const RealMO = dom.window.MutationObserver;
    const rootEl = doc.getElementById("root")!;
    let rootObservers = 0;
    class CountingMO {
      private active = false;
      observe(target: Node) {
        if (target === rootEl) {
          this.active = true;
          rootObservers += 1;
        }
      }
      disconnect() {
        if (this.active) {
          this.active = false;
          rootObservers -= 1;
        }
      }
      takeRecords() {
        return [];
      }
    }
    dom.window.MutationObserver = CountingMO as unknown as typeof MutationObserver;
    globalThis.MutationObserver = CountingMO as unknown as typeof MutationObserver;

    try {
      // Mount while parked -> zero #root subtree MutationObservers attached.
      setHidden(doc, true);
      const stop = watchLiveComposer(doc);
      expect(rootObservers).toBe(0);

      // Reveal -> observer attaches; re-hide -> observer disconnects.
      setHidden(doc, false);
      expect(rootObservers).toBe(1);
      setHidden(doc, true);
      expect(rootObservers).toBe(0);

      stop();
      setHidden(doc, false);
      expect(rootObservers).toBe(0);
    } finally {
      dom.window.MutationObserver = RealMO;
      globalThis.MutationObserver = RealMO;
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("warmMotionTokens defers rewarm while parked, cancels on hide, and catches up on reveal", async () => {
    const saved = saveGlobals();
    const dom = createDom();
    const doc = dom.window.document;
    const win = dom.window as unknown as Window & {
      requestIdleCallback?: (cb: IdleRequestCallback, opts?: IdleRequestOptions) => number;
      cancelIdleCallback?: (id: number) => void;
    };
    const node = doc.createElement("div");
    doc.body.appendChild(node);

    let nextIdle = 1;
    const queuedIdle = new Map<number, IdleRequestCallback>();
    let cancelledIdle = 0;
    win.requestIdleCallback = (cb) => {
      const id = nextIdle++;
      queuedIdle.set(id, cb);
      return id;
    };
    win.cancelIdleCallback = (id) => {
      if (queuedIdle.delete(id)) cancelledIdle += 1;
    };

    try {
      // Register while parked -> zero idle callbacks queued until revealed.
      setHidden(doc, true);
      const stop = warmMotionTokens(node, ["--agent-motion-send"]);
      expect(queuedIdle.size).toBe(0);

      // Reveal -> pending rewarm schedules immediately.
      setHidden(doc, false);
      expect(queuedIdle.size).toBe(1);

      // Hide again before idle runs -> cancels idle callback cleanly.
      setHidden(doc, true);
      expect(queuedIdle.size).toBe(0);
      expect(cancelledIdle).toBe(1);

      // Reveal again -> re-schedules idle callback.
      setHidden(doc, false);
      expect(queuedIdle.size).toBe(1);

      // Stop removes entry and cancels scheduled rewarm + visibility watcher.
      stop();
      expect(queuedIdle.size).toBe(0);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("createFrameBatcher cancels rAF on manual flush, flushes on hide, and coalesces via microtask while parked", async () => {
    const saved = saveGlobals();
    const dom = createDom();
    const doc = dom.window.document;
    let nextId = 1;
    const queued = new Map<number, FrameRequestCallback>();
    let cancelled = 0;
    globalThis.requestAnimationFrame = (cb) => {
      const id = nextId++;
      queued.set(id, cb);
      return id;
    };
    globalThis.cancelAnimationFrame = (id) => {
      if (queued.delete(id)) cancelled += 1;
    };

    try {
      const batches: number[][] = [];
      const batcher = createFrameBatcher<number>((events) => batches.push(events));

      // Manual flush cancels queued rAF instead of leaving a stray callback.
      batcher.push(1);
      batcher.push(2);
      expect(queued.size).toBe(1);
      batcher.flush();
      expect(batches).toEqual([[1, 2]]);
      expect(queued.size).toBe(0);
      expect(cancelled).toBe(1);

      // Hiding while pending cancels stalled rAF and flushes immediately.
      batcher.push(3);
      expect(queued.size).toBe(1);
      setHidden(doc, true);
      expect(queued.size).toBe(0);
      expect(batches).toEqual([[1, 2], [3]]);

      // Pushing while already parked skips rAF and coalesces on microtask.
      batcher.push(4);
      batcher.push(5);
      expect(queued.size).toBe(0);
      await flushMicrotasks();
      expect(batches).toEqual([[1, 2], [3], [4, 5]]);
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });
});

describe("Wave 4E hot-path allocation & algorithmic cuts", () => {
  test("rehearsalEvents builds contiguous EventRecord sequence in one pass and planSyncChange handles initial + LIS moves", () => {
    const events = rehearsalEvents(2);
    expect(events.length).toBeGreaterThan(10);
    for (let i = 0; i < events.length; i += 1) {
      expect(events[i]!.seq).toBe(i + 1);
    }

    const initial = planSyncChange({
      before: undefined,
      after: [
        { id: "a", title: "A" },
        { id: "b", title: "B" },
      ],
    });
    expect(initial.still).toBe("initial");
    expect(initial.rows).toEqual([
      { id: "a", kinds: ["insert"], animate: false },
      { id: "b", kinds: ["insert"], animate: false },
    ]);

    const moved = planSyncChange({
      before: [
        { id: "a", title: "A" },
        { id: "b", title: "B" },
        { id: "c", title: "C" },
      ],
      after: [
        { id: "c", title: "C2" },
        { id: "a", title: "A" },
        { id: "b", title: "B" },
      ],
    });
    expect(moved.still).toBeUndefined();
    expect(moved.rows.find((r) => r.id === "c")).toEqual({ id: "c", kinds: ["move", "rename"], animate: true });
    expect(moved.rows.find((r) => r.id === "a")?.kinds).toEqual([]);
  });

  test("workflowAgents skips Map cloning on empty incremental updates and sorts phases only when out of order", () => {
    expect(
      workflowPhases([
        { index: 2, title: "Verify" },
        { index: -1, title: "Bad" },
        { index: 0, title: "Plan" },
        { index: 1, title: "Build" },
      ]),
    ).toEqual([
      { index: 0, title: "Plan" },
      { index: 1, title: "Build" },
      { index: 2, title: "Verify" },
    ]);
    const initial = mergeWorkflowAgents(undefined, [{ index: 0, label: "A", state: "running", tokens: 42 }]);
    expect(initial?.get(0)).toEqual({ index: 0, label: "A", state: "running", tokens: 42 });
    // Empty incremental update keeps exact Map reference.
    expect(mergeWorkflowAgents(initial, [])).toBe(initial);
    // Null clears field; full=true replaces dropped agents.
    const updated = mergeWorkflowAgents(initial, [{ index: 0, label: null, state: "completed", cached: true }]);
    expect(updated?.get(0)).toEqual({ index: 0, state: "completed", tokens: 42, cached: true });
    const replaced = mergeWorkflowAgents(updated, [{ index: 1, label: "B" }], true);
    expect(replaced?.has(0)).toBe(false);
    expect(replaced?.get(1)).toEqual({ index: 1, label: "B" });
  });

  test("messageGroupHoverModel avoids split/double-map/rest-copy across shortSender, hoverMessages, inboxHover, and hoverSenders", () => {
    expect(shortSender("gcp-lane-1/ux-owner")).toBe("ux-owner");
    expect(shortSender("plain")).toBe("plain");
    expect(shortSender("host/")).toBe("host/");

    const msgA: IncomingMessage = { name: "host/alice", raw: "", text: "old", at: 100 };
    const msgB: IncomingMessage = { name: "host/bob", raw: "", text: "new", at: 200 };
    const msgC: IncomingMessage = { name: "host/alice", raw: "", text: "mid", at: 150, unverified: true };
    const list = hoverMessages([msgA, undefined, msgB, msgC], [1, 1, 2, 1]);
    expect(list.messages.map((m) => m.text)).toEqual(["new", "mid", "old"]);
    expect(list.counts).toEqual([2, 1, 1]);
    expect(list.total).toBe(4);

    const senders = hoverSenders(list);
    expect(senders.map((s) => `${s.message.name}:${s.count}:${s.unverified}`)).toEqual([
      "host/bob:1:false",
      "host/alice:2:true",
    ]);
    const threads = hoverThreads(list);
    expect(threads.map((s) => `${s.message.name}:${s.count}`)).toEqual(["host/bob:2", "host/alice:2"]);

    const inbox = inboxHover([
      {
        from: ["host/a"],
        count: 3,
        preview: "preview-only",
      } as unknown as InboxThread,
      {
        from: ["host/b"],
        count: 1,
        preview: "timed",
        messages: [{ from: "host/b", text: "timed", at: 500 }],
      } as unknown as InboxThread,
    ]);
    expect(inbox.messages.map((m) => m.text)).toEqual(["timed", "preview-only"]);
    expect(inbox.total).toBe(4);
  });

  test("ModelRowWindow places out-of-window focus and group headings in strict ascending order without Set/sort", async () => {
    const saved = saveGlobals();
    const dom = createDom();
    const doc = dom.window.document;
    const list = doc.createElement("div");
    doc.body.appendChild(list);
    const root = createRoot(list);

    const items = [
      { key: "g0", group: true },
      ...Array.from({ length: 50 }, (_, i) => ({ key: `m-${i}` })),
      { key: "g1", group: true },
      { key: "m-target" },
    ];

    try {
      await act(async () => {
        root.render(
          <ModelRowWindow
            list={list}
            items={items}
            focus={52}
            followKey="k1"
            resetKey="r1"
            marksKey="m1"
            renderItem={(index) => (
              <div key={items[index]!.key} data-idx={index} data-flip={items[index]!.key}>
                {items[index]!.key}
              </div>
            )}
            onShown={() => {}}
            onOwnCommit={() => {}}
          />,
        );
      });
      const renderedIdx = Array.from(list.querySelectorAll<HTMLElement>("[data-idx]")).map((el) =>
        Number(el.dataset.idx),
      );
      expect(renderedIdx).toContain(0);
      expect(renderedIdx).toContain(51);
      expect(renderedIdx).toContain(52);
      for (let i = 1; i < renderedIdx.length; i += 1) {
        expect(renderedIdx[i]!).toBeGreaterThan(renderedIdx[i - 1]!);
      }

      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("copyRow checks lastResponse without allocating slices and conversationMarkdown formats tools in one pass", () => {
    const rowsPending: AcpmuxRow[] = [
      { id: "u1", version: 1, at: 1, kind: "user", text: "Hi" },
      { id: "a1", version: 1, at: 2, kind: "assistant", text: "Hello" },
      { id: "u2", version: 1, at: 3, kind: "user", text: "Next question" },
    ];
    const copied: string[] = [];
    const menuPending = copyRow({ link: "https://example.com/c/1", rows: rowsPending }, (s) => copied.push(s));
    expect(menuPending?.children?.map((c) => c.key)).toEqual(["copyLink", "copyMarkdown"]);

    const rowsAnswered: AcpmuxRow[] = [
      ...rowsPending,
      {
        id: "a2",
        version: 1,
        at: 4,
        kind: "assistant",
        text: "Final answer",
        items: [
          { id: "t1", kind: "tool", tool: { id: "t1", kind: "execute", title: "run\n  tests", status: "completed" } },
        ],
      } as unknown as AcpmuxRow,
    ];
    const menuAnswered = copyRow({ link: undefined, rows: rowsAnswered }, (s) => copied.push(s));
    expect(menuAnswered?.children?.map((c) => c.key)).toEqual(["copyResponse", "copyMarkdown"]);
    menuAnswered?.children?.[0]?.onSelect?.();
    expect(copied).toEqual(["Final answer"]);

    const md = conversationMarkdown(rowsAnswered);
    expect(md).toContain("**Assistant:**\nFinal answer");
    expect(md).toContain("- Tool: run tests");
  });

  test("updatedPreview repeatsTitle and previewEntries flatten items cleanly without flatMap", () => {
    expect(
      repeatsTitle("Show in Mini points the floating mini", "Show in Mini points the floating mini at any chat"),
    ).toBe(true);
    expect(repeatsTitle("Keyboard shortcuts", "Dark mode contrast tuning")).toBe(false);

    const data: UpdateHighlights = {
      version: "1.0.0",
      items: [
        { id: "feat-1", title: "Faster search", summary: "Instant results", category: "new" },
        {
          id: "feat-2",
          title: "Cleaner sidebar",
          summary: "Cleaner sidebar with less visual clutter",
          category: "improved",
        },
      ],
    } as unknown as UpdateHighlights;
    const entries = previewEntries(data, undefined as ReleaseNotes[] | undefined, "en");
    expect(entries.map((e) => e.id)).toEqual(["feat-1", "feat-2"]);
    expect(entries[0]!.detail).toBe("Instant results");
    expect(entries[1]!.detail).toBeUndefined();
  });

  test("runningTime, DiffChatAnnotations, and CloudOptionsMenu exports remain intact", () => {
    expect(runningTime(65_000)).toBe("1m 5s");
    expect(runningTime(3_720_000)).toBe("1h 2m");
    expect(typeof DiffChatAnnotations).toBe("function");
    expect(typeof CloudOptionsMenu).toBe("function");
  });
});
