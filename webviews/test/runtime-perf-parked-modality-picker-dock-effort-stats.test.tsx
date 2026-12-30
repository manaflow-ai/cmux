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
    "MouseEvent",
    "PointerEvent",
    "KeyboardEvent",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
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
  g.MouseEvent = dom.window.MouseEvent;
  g.KeyboardEvent = dom.window.KeyboardEvent;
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

const installFakeIntersectionObserver = (win: Window) => {
  const observed = new Set<Element>();
  const byElement = new Map<Element, IntersectionObserverCallback>();
  let disconnectCount = 0;
  class FakeIntersectionObserver {
    private readonly cb: IntersectionObserverCallback;
    private readonly mine = new Set<Element>();
    constructor(cb: IntersectionObserverCallback, _opts?: IntersectionObserverInit) {
      this.cb = cb;
    }
    observe(el: Element) {
      this.mine.add(el);
      observed.add(el);
      byElement.set(el, this.cb);
    }
    unobserve(el: Element) {
      this.mine.delete(el);
      observed.delete(el);
      if (byElement.get(el) === this.cb) byElement.delete(el);
    }
    disconnect() {
      disconnectCount += 1;
      for (const el of this.mine) {
        observed.delete(el);
        if (byElement.get(el) === this.cb) byElement.delete(el);
      }
      this.mine.clear();
    }
  }
  (win as unknown as Record<string, unknown>).IntersectionObserver = FakeIntersectionObserver;
  (globalThis as unknown as Record<string, unknown>).IntersectionObserver = FakeIntersectionObserver;
  return {
    observed,
    get disconnectCount() {
      return disconnectCount;
    },
    emit(el: Element, isIntersecting: boolean) {
      byElement.get(el)?.(
        [{ target: el, isIntersecting } as unknown as IntersectionObserverEntry],
        {} as IntersectionObserver,
      );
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
  focusModalityMod,
  olderMarkMod,
  uiPickerMod,
  worktreeSetupMod,
  terminalHistoryMod,
  viewerDockMod,
  effortPickerMod,
  pickerOpenersMod,
  nativeSubagentsMod,
  fileTreeStatsMod,
  sourcePickerMod,
  replyMediaMod,
] = await importWithDom(() =>
  Promise.all([
    import("../src/ui/focusModality"),
    import("../src/agent-session/acpmux/transcript/OlderLoadingMark"),
    import("../src/agent-session/acpmux/uiPointer/picker"),
    import("../src/agent-session/acpmux/worktreeSetup"),
    import("../src/pages/terminal-history/TerminalHistoryPage"),
    import("../src/annotations/ViewerSendDock"),
    import("../src/agent-session/acpmux/EffortPicker"),
    import("../src/agent-session/acpmux/pickerOpeners"),
    import("../src/agent-session/acpmux/session-info/native/subagents"),
    import("../src/file-tree-stats"),
    import("../src/agent-session/acpmux/sourcePickerModel"),
    import("../src/agent-session/acpmux/chips/replyMediaModel"),
  ]),
);

afterAll(() => {
  const scope = globalThis as Record<string, unknown>;
  for (const [key, hadOwn, value] of moduleGlobalsSaved) {
    if (hadOwn) scope[key] = value;
    else delete scope[key];
  }
});

describe("focusModality and uiPointer parked-tab rAF cancellation", () => {
  test("installFocusModality cancels active navigation-key rAF on hide and skips rAF when already hidden", () => {
    const { dom } = setupDom();
    const doc = dom.window.document;
    const win = dom.window as unknown as Window & typeof globalThis;
    const vis = makeVisibilityController(doc, false);

    let nextId = 1;
    const queued = new Map<number, FrameRequestCallback>();
    const cancelled: number[] = [];
    win.requestAnimationFrame = (cb) => {
      const id = nextId++;
      queued.set(id, cb);
      return id;
    };
    win.cancelAnimationFrame = (id) => {
      cancelled.push(id);
      queued.delete(id);
    };

    const stop = focusModalityMod.installFocusModality(doc);
    win.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Tab" }));
    expect(queued.size).toBe(1);

    vis.setHidden(true);
    expect(cancelled.length).toBe(1);
    expect(queued.size).toBe(0);
    expect(focusModalityMod.focusModality(doc)).toBe("pointer");

    win.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Tab" }));
    expect(queued.size).toBe(0);

    stop();
  });

  test("installUiPointer cancels move rAF on hide, skips rAF while hidden, and ignores prototype keys", () => {
    const { dom } = setupDom();
    const doc = dom.window.document;
    const win = dom.window as unknown as Window & typeof globalThis;
    const vis = makeVisibilityController(doc, false);

    let nextId = 1;
    const queued = new Map<number, FrameRequestCallback>();
    const cancelled: number[] = [];
    win.requestAnimationFrame = (cb) => {
      const id = nextId++;
      queued.set(id, cb);
      return id;
    };
    win.cancelAnimationFrame = (id) => {
      cancelled.push(id);
      queued.delete(id);
    };
    (doc as unknown as Record<string, unknown>).elementFromPoint = () => doc.body;

    const picker = uiPickerMod.installUiPointer(doc, { post: () => {} });
    picker.start();

    doc.dispatchEvent(new dom.window.MouseEvent("mousemove", { clientX: 20, clientY: 30 }));
    expect(queued.size).toBe(1);

    vis.setHidden(true);
    expect(cancelled.length).toBe(1);
    expect(queued.size).toBe(0);

    doc.dispatchEvent(new dom.window.MouseEvent("mousemove", { clientX: 25, clientY: 35 }));
    expect(queued.size).toBe(0);

    const protoKey = new dom.window.KeyboardEvent("keydown", { key: "toString", cancelable: true });
    win.dispatchEvent(protoKey);
    expect(protoKey.defaultPrevented).toBe(false);

    picker.stop();
  });
});

describe("OlderLoadingMark, ViewerSendDock, EffortPicker, worktreeSetup, and TerminalHistoryPage hibernation", () => {
  test("OlderLoadingMark unmounts Spinner and disconnects observer while hidden, re-attaches on unhide", async () => {
    const { dom } = setupDom();
    const doc = dom.window.document;
    const vis = makeVisibilityController(doc, false);
    const io = installFakeIntersectionObserver(dom.window as unknown as Window);

    const host = doc.createElement("div");
    doc.body.append(host);
    const root = createRoot(host);
    await act(async () => {
      root.render(createElement(olderMarkMod.OlderLoadingMark, { label: "Loading older", style: {} }));
    });
    const output = host.querySelector("output")!;
    expect(io.observed.has(output)).toBe(true);

    await act(async () => {
      io.emit(output, true);
    });
    expect(host.querySelector("svg.cv-spinner")).not.toBeNull();

    await act(async () => {
      vis.setHidden(true);
    });
    expect(io.observed.size).toBe(0);
    expect(host.querySelector("svg.cv-spinner")).toBeNull();

    await act(async () => {
      vis.setHidden(false);
    });
    expect(io.observed.has(output)).toBe(true);

    await act(async () => {
      root.unmount();
    });
  });

  test("ViewerSendDock cancels drag rAF on hide and renders hoisted grip dots", async () => {
    const { dom } = setupDom();
    const doc = dom.window.document;
    const vis = makeVisibilityController(doc, false);

    let nextId = 1;
    const queued = new Map<number, FrameRequestCallback>();
    const cancelled: number[] = [];
    (globalThis as unknown as Record<string, unknown>).requestAnimationFrame = (cb: FrameRequestCallback) => {
      const id = nextId++;
      queued.set(id, cb);
      return id;
    };
    (globalThis as unknown as Record<string, unknown>).cancelAnimationFrame = (id: number) => {
      cancelled.push(id);
      queued.delete(id);
    };

    const host = doc.createElement("div");
    doc.body.append(host);
    const root = createRoot(host);
    await act(async () => {
      root.render(
        createElement(viewerDockMod.ViewerSendDock, {
          count: 2,
          labels: {
            send: "Send",
            sendTo: "Send to",
            count: (n: number) => `${n} items`,
            move: "Move",
            failed: "Failed",
          },
          loadTargets: async () => null,
          send: async () => true,
        }),
      );
    });

    const grip = host.querySelector<HTMLButtonElement>(".cv-send-dock__grip")!;
    expect(grip.querySelectorAll("circle").length).toBe(6);
    grip.setPointerCapture = () => {};
    const dockEl = host.querySelector<HTMLElement>(".cv-send-dock")!;
    dockEl.getBoundingClientRect = () =>
      ({
        left: 100,
        top: 100,
        width: 120,
        height: 32,
        right: 220,
        bottom: 132,
        x: 100,
        y: 100,
        toJSON: () => ({}),
      }) as DOMRect;

    const downEvent = new dom.window.MouseEvent("pointerdown", {
      bubbles: true,
      button: 0,
      clientX: 110,
      clientY: 110,
    });
    Object.defineProperty(downEvent, "pointerId", { value: 1 });
    await act(async () => {
      grip.dispatchEvent(downEvent);
    });

    const moveEvent = new dom.window.MouseEvent("pointermove", { bubbles: true, clientX: 140, clientY: 120 });
    grip.dispatchEvent(moveEvent);
    expect(queued.size).toBe(1);

    // Hiding cancels the active drag rAF immediately.
    vis.setHidden(true);
    expect(cancelled.length).toBe(1);
    expect(queued.size).toBe(0);

    await act(async () => {
      root.unmount();
    });
  });

  test("EffortPicker defers menu focus rAF while hidden and arms on unhide", async () => {
    const { dom } = setupDom();
    const doc = dom.window.document;
    const vis = makeVisibilityController(doc, true);

    let nextId = 1;
    const queued = new Map<number, FrameRequestCallback>();
    const cancelled: number[] = [];
    (globalThis as unknown as Record<string, unknown>).requestAnimationFrame = (cb: FrameRequestCallback) => {
      const id = nextId++;
      queued.set(id, cb);
      return id;
    };
    (globalThis as unknown as Record<string, unknown>).cancelAnimationFrame = (id: number) => {
      cancelled.push(id);
      queued.delete(id);
    };

    const host = doc.createElement("div");
    doc.body.append(host);
    const root = createRoot(host);
    await act(async () => {
      root.render(
        createElement(effortPickerMod.EffortPicker, {
          label: "effort-test",
          efforts: [
            { id: "low", name: "Low" },
            { id: "high", name: "High" },
          ],
          current: "high",
          onPick: () => {},
        }),
      );
    });

    // Open menu while hidden -> EffortPicker itself queues no focus rAF yet (Base UI may queue menu layout frames).
    await act(async () => {
      pickerOpenersMod.openPicker("effort-test");
    });
    const idsBeforeUnhide = new Set(queued.keys());

    // Unhide -> EffortPicker queues its focus frame; hiding again before it fires cancels that exact frame.
    vis.setHidden(false);
    const addedIds = [...queued.keys()].filter((id) => !idsBeforeUnhide.has(id));
    expect(addedIds.length).toBe(1);
    const focusFrameId = addedIds[0]!;
    vis.setHidden(true);
    expect(cancelled).toContain(focusFrameId);
    expect(queued.has(focusFrameId)).toBe(false);

    await act(async () => {
      root.unmount();
    });
  });

  test("SetupDetails cancels scroll rAF on hide, skips rAF while hidden, and flushes pinned state on unhide", async () => {
    const { dom } = setupDom();
    const doc = dom.window.document;
    const win = dom.window as unknown as Window & typeof globalThis;
    const vis = makeVisibilityController(doc, false);

    let nextId = 1;
    const queued = new Map<number, FrameRequestCallback>();
    const cancelled: number[] = [];
    win.requestAnimationFrame = (cb) => {
      const id = nextId++;
      queued.set(id, cb);
      return id;
    };
    win.cancelAnimationFrame = (id) => {
      cancelled.push(id);
      queued.delete(id);
    };

    const host = doc.createElement("div");
    doc.body.append(host);
    const root = createRoot(host);
    const view = {
      run: { state: "running" as const, startedMs: 0 },
      output: "line 1\nline 2\n",
      read: true,
    };
    await act(async () => {
      root.render(createElement(worktreeSetupMod.SetupDetails, { view: view as never, now: 1000, hasScript: true }));
    });

    const pre = host.querySelector("pre")!;
    pre.dispatchEvent(new dom.window.Event("scroll"));
    expect(queued.size).toBe(1);

    vis.setHidden(true);
    expect(cancelled.length).toBe(1);
    expect(queued.size).toBe(0);

    pre.dispatchEvent(new dom.window.Event("scroll"));
    expect(queued.size).toBe(0);

    vis.setHidden(false);
    expect(queued.size).toBe(0);

    await act(async () => {
      root.unmount();
    });
  });

  test("TerminalHistoryPage skips parked scroll rAFs and defers loadOlder anchor frame until unhide", async () => {
    const { dom } = setupDom();
    const doc = dom.window.document;
    const win = dom.window as unknown as Window & typeof globalThis;
    const vis = makeVisibilityController(doc, false);

    let nextId = 1;
    const queued = new Map<number, FrameRequestCallback>();
    const cancelled: number[] = [];
    win.requestAnimationFrame = (cb) => {
      const id = nextId++;
      queued.set(id, cb);
      return id;
    };
    win.cancelAnimationFrame = (id) => {
      cancelled.push(id);
      queued.delete(id);
    };

    let snap = {
      title: "History",
      turns: [{ pageEnd: 10, turnIndex: 0, prompt: "hello", answer: "world", tools: [] }],
      before: 10 as number | null,
      hasNewer: false,
      loading: false,
      loadingOlder: false,
      query: "",
      hits: [{ pageEnd: 10, turn: 0, snippet: "hello", role: "user" as const }],
      searching: false,
      searchComplete: true,
      error: undefined as string | undefined,
    };
    const listeners = new Set<() => void>();
    let resolveLoadOlder: (() => void) | undefined;
    const store = {
      subscribe: (fn: () => void) => {
        listeners.add(fn);
        return () => listeners.delete(fn);
      },
      getSnapshot: () => snap,
      loadOlder: () =>
        new Promise<void>((resolve) => {
          resolveLoadOlder = () => {
            snap = { ...snap, before: 5 };
            for (const fn of listeners) fn();
            resolve();
          };
        }),
      jumpToHit: async () => true,
      find: async () => {},
      continueFind: async () => {},
      returnToLatest: async () => {},
      loadMore: async () => {},
    };
    const strings = { t: (k: string) => k };

    const host = doc.createElement("div");
    doc.body.append(host);
    const root = createRoot(host);
    await act(async () => {
      root.render(
        createElement(terminalHistoryMod.TerminalHistoryPage, {
          store: store as never,
          strings: strings as never,
        }),
      );
    });

    const scroller = host.querySelector<HTMLElement>(".terminal-history-scroll")!;
    const article = host.querySelector<HTMLElement>("article")!;
    expect(article.classList.contains("is-highlighted")).toBe(true);

    vis.setHidden(true);
    scroller.dispatchEvent(new dom.window.Event("scroll"));
    expect(queued.size).toBe(0);

    vis.setHidden(false);
    let articleTop = 100;
    scroller.getBoundingClientRect = () =>
      ({
        top: 0,
        bottom: 500,
        left: 0,
        right: 500,
        width: 500,
        height: 500,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      }) as DOMRect;
    article.getBoundingClientRect = () =>
      ({
        top: articleTop,
        bottom: articleTop + 40,
        left: 0,
        right: 500,
        width: 500,
        height: 40,
        x: 0,
        y: articleTop,
        toJSON: () => ({}),
      }) as DOMRect;

    const loadBtn = host.querySelector<HTMLButtonElement>(".terminal-history-older")!;
    loadBtn.click();
    await flushMicrotasks();
    vis.setHidden(true);
    articleTop = 180;
    await act(async () => {
      resolveLoadOlder?.();
      await flushMicrotasks();
    });
    expect(queued.size).toBe(0);
    expect(scroller.scrollTop).toBe(0);

    vis.setHidden(false);
    expect(scroller.scrollTop).toBe(80);

    await act(async () => {
      root.unmount();
    });
  });
});

describe("hot-path optimizations: native/subagents, file-tree-stats, sourcePickerModel, replyMediaModel", () => {
  test("native/subagents builds trailing/help strings and filters workflows without per-row filter arrays", () => {
    const t = ((key: string, params?: Record<string, unknown>) =>
      params?.n !== undefined ? `${key}:${String(params.n)}` : key) as never;
    const actions = { add: (id: string) => id };
    const section = nativeSubagentsMod.subagentsSection(
      {
        open: true,
        agents: [
          {
            id: "wf-1",
            name: "Workflow",
            status: "running",
            startedAt: 1000,
          },
          {
            id: "a-1",
            name: "Researcher",
            kind: "explore",
            task: "Audit files",
            status: "running",
            startedAt: 1000,
          },
          {
            id: "a-2",
            name: "Builder",
            status: "completed",
            startedAt: 1000,
            endedAt: 5000,
          },
        ] as never,
        workflows: [{ id: "wf-1" }],
        waiting: new Set<string>(),
        sessions: [],
        now: 6000,
        connectionQuiet: () => false,
        endedOpen: true,
      },
      actions as never,
      t,
    );
    expect(section).toBeDefined();
    expect(section!.rows.some((r) => r.id === "agent:wf-1")).toBe(false);
    const researcher = section!.rows.find((r) => r.id === "agent:a-1")!;
    expect(researcher.help).toBe("explore\nAudit files");
    expect(researcher.trailing).toContain(" · ");
    expect(section!.rows.some((r) => r.id === "agent:a-2")).toBe(true);
  });

  test("file-tree-stats builds deduplicated sprite sheets and change titles without intermediate arrays", () => {
    const measure = (text: string) => text.length * 7;
    const sheet = fileTreeStatsMod.diffStatSpriteSheet(
      [
        { added: 12, deleted: 3 },
        { added: 12, deleted: 3 },
        { added: 5, deleted: 0 },
        { added: 0, deleted: 0 },
      ],
      measure,
    );
    expect(sheet.match(/<symbol /g)?.length).toBe(2);
    expect(sheet).toContain("+12");
    expect(sheet).toContain("-3");

    const deco = fileTreeStatsMod.fileTreeChangeDecoration(
      "modified",
      { added: 4, deleted: 2 },
      { change: "Modified", additions: "Added", deletions: "Deleted" },
      measure,
    );
    expect(deco.title).toBe("Modified, Added 4, Deleted 2");

    const changeSheet = fileTreeStatsMod.diffChangeSpriteSheet(
      [
        { change: "added", stats: { added: 4, deleted: 0 } },
        { change: "added", stats: { added: 4, deleted: 0 } },
        { change: "deleted", stats: undefined },
      ],
      measure,
    );
    expect(changeSheet.match(/<symbol /g)?.length).toBe(2);
  });

  test("sourcePickerModel matchesSourceQuery, cloudSourceFolders, and gitURLValidation", () => {
    expect(sourcePickerMod.matchesSourceQuery("manaflow-ai/cmux-next", "  cmux\u00a0next  ")).toBe(true);
    expect(sourcePickerMod.matchesSourceQuery("manaflow-ai/cmux-next", "   ")).toBe(true);
    expect(sourcePickerMod.matchesSourceQuery("manaflow-ai/cmux-next", "cmux nope")).toBe(false);

    const folders = sourcePickerMod.cloudSourceFolders(
      [
        { peer: "toString", cwd: "/work/proto", activityAt: 10 },
        { peer: "m1", cwd: "/work/app/", activityAt: 10 },
        { peer: "m1", cwd: "/work/app", activityAt: 50 },
      ],
      [{ id: "m1", label: "Box 1", kind: "cloud" }],
      { m1: "cloud" },
    );
    expect(folders.length).toBe(1);
    expect(folders[0]!.id).toBe("/work/app");
    expect(folders[0]!.at).toBe(50);

    expect(sourcePickerMod.gitURLValidation("https://github.com/manaflow-ai/cmux")).toBeUndefined();
    expect(sourcePickerMod.gitURLValidation("https://github.com/only-owner")).toBe("source.url.invalid");
    expect(sourcePickerMod.gitURLValidation("https://user:pass@github.com/a/b")).toBe("source.url.credentials");
    expect(sourcePickerMod.gitURLValidation("https://github.com/a/b?token=1")).toBe("source.url.credentials");
    expect(sourcePickerMod.gitURLValidation("https://github.com/a/..")).toBe("source.url.invalid");
  });

  test("replyMediaModel mediaOpenRequest fast path and watchPlaybackStall parked-tab timer hibernation", () => {
    const { dom } = setupDom();
    const doc = dom.window.document;
    const win = dom.window as unknown as Window & typeof globalThis;
    const vis = makeVisibilityController(doc, false);

    expect(replyMediaMod.mediaOpenRequest("https://cdn.example.com/clip.mp4")).toEqual({
      method: "browser.openIn",
      params: { url: "https://cdn.example.com/clip.mp4", browserId: "cmux" },
    });
    expect(replyMediaMod.mediaOpenRequest("https://user:pass@cdn.example.com/clip.mp4")).toBeUndefined();

    let nextTimer = 1;
    const timers = new Map<number, () => void>();
    const cleared: number[] = [];
    (win as unknown as Record<string, unknown>).setTimeout = (fn: () => void) => {
      const id = nextTimer++;
      timers.set(id, fn);
      return id;
    };
    (globalThis as unknown as Record<string, unknown>).clearTimeout = (id: number) => {
      cleared.push(id);
      timers.delete(id);
    };

    const video = doc.createElement("video");
    Object.defineProperty(video, "paused", { configurable: true, value: false });
    Object.defineProperty(video, "readyState", { configurable: true, value: 1 });
    doc.body.append(video);

    let stalledCount = 0;
    const stop = replyMediaMod.watchPlaybackStall(video, () => {
      stalledCount += 1;
    });
    expect(timers.size).toBe(1);

    vis.setHidden(true);
    expect(cleared.length).toBe(1);
    expect(timers.size).toBe(0);

    video.dispatchEvent(new dom.window.Event("waiting"));
    expect(timers.size).toBe(0);

    vis.setHidden(false);
    expect(timers.size).toBe(1);
    const [, cb] = [...timers.entries()][0]!;
    timers.clear();
    cb();
    expect(stalledCount).toBe(1);

    stop();
  });
});
