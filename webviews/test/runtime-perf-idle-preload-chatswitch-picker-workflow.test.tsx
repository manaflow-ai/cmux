import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import React, { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

type SavedGlobals = Array<readonly [key: string, had: boolean, value: unknown]>;
type PendingTimer = { id: number; at: number; fn: () => void };

const DOM_GLOBALS = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "Element",
  "Node",
  "Event",
  "CustomEvent",
  "MouseEvent",
  "KeyboardEvent",
  "MutationObserver",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

function saveGlobals(): SavedGlobals {
  const saved: SavedGlobals = [];
  const g = globalThis as Record<string, unknown>;
  for (const key of DOM_GLOBALS) saved.push([key, key in g, g[key]]);
  return saved;
}

function createDom(html = "<!doctype html><html><body><div id='root'></div></body></html>") {
  const dom = new JSDOM(html, { url: "https://cmux.test/" });
  const g = globalThis as Record<string, unknown>;
  g.window = dom.window;
  g.document = dom.window.document;
  g.navigator = dom.window.navigator;
  g.HTMLElement = dom.window.HTMLElement;
  g.Element = dom.window.Element;
  g.Node = dom.window.Node;
  g.Event = dom.window.Event;
  g.CustomEvent = dom.window.CustomEvent;
  g.MouseEvent = dom.window.MouseEvent;
  g.KeyboardEvent = dom.window.KeyboardEvent;
  g.MutationObserver = dom.window.MutationObserver;
  g.IS_REACT_ACT_ENVIRONMENT = true;
  return dom;
}

function setDocumentHidden(doc: Document, hidden: boolean): void {
  if (hidden) {
    doc.documentElement.setAttribute("data-cmux-page-hidden", "true");
  } else {
    doc.documentElement.removeAttribute("data-cmux-page-hidden");
  }
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    value: hidden ? "hidden" : "visible",
  });
  Object.defineProperty(doc, "hidden", {
    configurable: true,
    value: hidden,
  });
  doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
}

async function flushMicrotasks(turns = 6): Promise<void> {
  for (let i = 0; i < turns; i += 1) {
    await Promise.resolve();
  }
}

let activeDom: JSDOM | undefined;
let activeSaved: SavedGlobals | undefined;
let activeRoot: Root | undefined;
const cleanups: Array<() => void> = [];

afterEach(async () => {
  while (cleanups.length > 0) {
    cleanups.pop()!();
  }
  if (activeRoot) {
    act(() => {
      activeRoot!.unmount();
    });
    activeRoot = undefined;
  }
  if (activeDom && activeSaved) {
    const dom = activeDom;
    const saved = activeSaved;
    activeDom = undefined;
    activeSaved = undefined;
    await teardownDom(saved, { window: dom.window });
  }
});

describe("Wave 4H: parked-tab idle preload & retry hibernation", () => {
  test("preloadSheets detaches visibility listener on hidden unmount and re-arms cleanly on a new document", async () => {
    activeSaved = saveGlobals();
    activeDom = createDom();
    const doc = activeDom.window.document;
    setDocumentHidden(doc, true);

    let visAdds = 0;
    let visRemoves = 0;
    const origAdd = doc.addEventListener.bind(doc);
    const origRemove = doc.removeEventListener.bind(doc);
    doc.addEventListener = ((
      type: string,
      listener: EventListenerOrEventListenerObject,
      opts?: boolean | AddEventListenerOptions,
    ) => {
      if (type === "visibilitychange") visAdds += 1;
      return origAdd(type, listener, opts);
    }) as typeof doc.addEventListener;
    doc.removeEventListener = ((
      type: string,
      listener: EventListenerOrEventListenerObject,
      opts?: boolean | AddEventListenerOptions,
    ) => {
      if (type === "visibilitychange") visRemoves += 1;
      return origRemove(type, listener, opts);
    }) as typeof doc.removeEventListener;

    const freshPath = "../src/pages/home-channels/lazySheets.tsx?w4h-unmount-cleanup";
    const mod = await importWithDom(
      () => import(freshPath) as Promise<typeof import("../src/pages/home-channels/lazySheets")>,
    );

    const stop = mod.preloadSheets();
    expect(typeof stop).toBe("function");
    expect(visAdds).toBeGreaterThan(0);
    stop?.();
    expect(visRemoves).toBe(visAdds);

    // Calling again after hidden unmount re-arms cleanly (not locked out).
    const stop2 = mod.preloadSheets();
    expect(typeof stop2).toBe("function");
    expect(visAdds).toBeGreaterThan(visRemoves);
    stop2?.();
    expect(visRemoves).toBe(visAdds);
  });

  test("sessionRefs.whenIdle pauses while hidden, cancels on hide, and resumes on reveal", async () => {
    activeSaved = saveGlobals();
    activeDom = createDom();
    const doc = activeDom.window.document;
    setDocumentHidden(doc, true);

    const g = globalThis as Record<string, unknown>;
    const origRic = g.requestIdleCallback;
    const origCancel = g.cancelIdleCallback;
    const idleQueue = new Map<number, () => void>();
    let nextIdle = 1;
    let cancelCount = 0;
    g.requestIdleCallback = (cb: () => void) => {
      const id = nextIdle++;
      idleQueue.set(id, cb);
      return id;
    };
    g.cancelIdleCallback = (id: number) => {
      cancelCount += 1;
      idleQueue.delete(id);
    };
    cleanups.push(() => {
      if (origRic === undefined) delete g.requestIdleCallback;
      else g.requestIdleCallback = origRic;
      if (origCancel === undefined) delete g.cancelIdleCallback;
      else g.cancelIdleCallback = origCancel;
    });

    const mod = await importWithDom(() => import("../src/agent-session/acpmux/conversation/sessionRefs"));

    let ran = 0;
    const cancel = mod.whenIdle(() => {
      ran += 1;
    });
    expect(idleQueue.size).toBe(0);

    // Reveal arms idle callback.
    setDocumentHidden(doc, false);
    expect(idleQueue.size).toBe(1);

    // Hide before idle fires cancels it.
    setDocumentHidden(doc, true);
    expect(idleQueue.size).toBe(0);
    expect(cancelCount).toBe(1);

    // Reveal again re-arms and firing runs once.
    setDocumentHidden(doc, false);
    expect(idleQueue.size).toBe(1);
    const cb = idleQueue.values().next().value!;
    idleQueue.clear();
    cb();
    expect(ran).toBe(1);
    cancel();
  });

  test("newTabLoader defers idle preload and pauses retry backoff timers while hidden", async () => {
    activeSaved = saveGlobals();
    activeDom = createDom();
    const doc = activeDom.window.document;
    const win = activeDom.window;
    setDocumentHidden(doc, true);

    let now = 100_000;
    const origNow = Date.now;
    const origSetTimeout = globalThis.setTimeout;
    const origClearTimeout = globalThis.clearTimeout;
    const timers = new Map<number, PendingTimer>();
    let nextTimerId = 1;
    const idleQueue = new Map<number, () => void>();
    let nextIdle = 1;

    Date.now = () => now;
    (globalThis as unknown as Record<string, unknown>).setTimeout = (fn: () => void, ms = 0) => {
      const id = nextTimerId++;
      timers.set(id, { id, at: now + ms, fn });
      return id;
    };
    (globalThis as unknown as Record<string, unknown>).clearTimeout = (id?: number) => {
      if (id !== undefined) timers.delete(id);
    };
    (win as unknown as Record<string, unknown>).requestIdleCallback = (cb: () => void) => {
      const id = nextIdle++;
      idleQueue.set(id, cb);
      return id;
    };
    (win as unknown as Record<string, unknown>).cancelIdleCallback = (id: number) => {
      idleQueue.delete(id);
    };

    const mod = await importWithDom(() => import("../src/agent-session/acpmux/newtab/newTabLoader"));
    let attempts = 0;
    const fakeModules = { screen: {} as never, page: {} as never };
    mod.resetNewTabForTests(async () => {
      attempts += 1;
      if (attempts === 1) throw new Error("transient");
      return fakeModules;
    });
    cleanups.push(() => {
      mod.resetNewTabForTests();
      Date.now = origNow;
      globalThis.setTimeout = origSetTimeout;
      globalThis.clearTimeout = origClearTimeout;
    });

    // Idle preload defers while hidden and schedules when revealed.
    mod.preloadNewTabWhenIdle();
    expect(idleQueue.size).toBe(0);
    setDocumentHidden(doc, false);
    expect(idleQueue.size).toBe(1);
    setDocumentHidden(doc, true);
    expect(idleQueue.size).toBe(0);

    // Mounted useNewTabModules pauses retry timer on hide and flushes elapsed deadline on reveal.
    setDocumentHidden(doc, false);
    function Harness() {
      const loaded = mod.useNewTabModules();
      return <div data-loaded={loaded ? "yes" : "no"} />;
    }
    const container = doc.getElementById("root")!;
    activeRoot = createRoot(container);
    act(() => {
      activeRoot!.render(<Harness />);
    });
    await act(async () => {
      await flushMicrotasks();
    });
    expect(attempts).toBe(1);
    expect(timers.size).toBe(1);

    act(() => {
      setDocumentHidden(doc, true);
    });
    expect(timers.size).toBe(0);

    now += mod.NEW_TAB_RETRY_MS[0] + 100;
    await act(async () => {
      setDocumentHidden(doc, false);
      await flushMicrotasks();
    });
    expect(attempts).toBe(2);
    expect(container.querySelector('[data-loaded="yes"]')).not.toBeNull();
  });

  test("lazySheets.preloadSheets and useEmojiCompletion.request defer idle work while hidden", async () => {
    activeSaved = saveGlobals();
    activeDom = createDom();
    const doc = activeDom.window.document;
    setDocumentHidden(doc, true);

    const g = globalThis as Record<string, unknown>;
    const origRic = g.requestIdleCallback;
    const origCancel = g.cancelIdleCallback;
    const idleQueue = new Map<number, () => void>();
    let nextIdle = 1;
    g.requestIdleCallback = (cb: () => void) => {
      const id = nextIdle++;
      idleQueue.set(id, cb);
      return id;
    };
    g.cancelIdleCallback = (id: number) => {
      idleQueue.delete(id);
    };
    cleanups.push(() => {
      if (origRic === undefined) delete g.requestIdleCallback;
      else g.requestIdleCallback = origRic;
      if (origCancel === undefined) delete g.cancelIdleCallback;
      else g.cancelIdleCallback = origCancel;
    });

    const lazyMod = await importWithDom(() => import("../src/pages/home-channels/lazySheets"));
    lazyMod.preloadSheets();
    expect(idleQueue.size).toBe(0);

    const emojiMod = await importWithDom(() => import("../src/agent-session/acpmux/composer/useEmojiCompletion"));
    let requestFn: (() => void) | undefined;
    function EmojiHarness() {
      const ref = React.useRef(null);
      const completion = emojiMod.useEmojiCompletion({ field: ref });
      requestFn = completion.request;
      return <div />;
    }
    const container = doc.getElementById("root")!;
    activeRoot = createRoot(container);
    act(() => {
      activeRoot!.render(<EmojiHarness />);
    });
    act(() => {
      requestFn?.();
    });
    expect(idleQueue.size).toBe(0);

    // Reveal schedules both deferred idle callbacks; hide cancels them before they run.
    act(() => {
      setDocumentHidden(doc, false);
    });
    expect(idleQueue.size).toBe(2);

    act(() => {
      setDocumentHidden(doc, true);
    });
    expect(idleQueue.size).toBe(0);
  });

  test("usePreparedSearch pauses slice scheduling while hidden and finishes on reveal", async () => {
    activeSaved = saveGlobals();
    activeDom = createDom();
    const doc = activeDom.window.document;
    const win = activeDom.window;
    setDocumentHidden(doc, true);

    const idleQueue = new Map<number, (deadline: IdleDeadline) => void>();
    let nextIdle = 1;
    (win as unknown as Record<string, unknown>).requestIdleCallback = (cb: (deadline: IdleDeadline) => void) => {
      const id = nextIdle++;
      idleQueue.set(id, cb);
      return id;
    };
    (win as unknown as Record<string, unknown>).cancelIdleCallback = (id: number) => {
      idleQueue.delete(id);
    };

    const mod = await importWithDom(() => import("../src/pages/settings/preparedSearch"));
    const prevRest = mod.preparedSearchOptions.restMs;
    mod.preparedSearchOptions.restMs = 0;
    cleanups.push(() => {
      mod.preparedSearchOptions.restMs = prevRest;
    });

    const store = {
      getSnapshot: () => ({ loaded: true, rows: new Map(), revision: 1 }),
      subscribe: () => () => {},
    } as never;

    let preparedCount = 0;
    function SearchHarness() {
      const ready = mod.usePreparedSearch(store, false, () => {
        preparedCount += 1;
      });
      return <div data-ready={ready ? "yes" : "no"} />;
    }
    const container = doc.getElementById("root")!;
    activeRoot = createRoot(container);
    act(() => {
      activeRoot!.render(<SearchHarness />);
    });
    // Mounted while hidden: zero idle callbacks scheduled.
    expect(idleQueue.size).toBe(0);
    expect(preparedCount).toBe(0);

    // Reveal schedules the pass; draining idle callbacks finishes it.
    act(() => {
      setDocumentHidden(doc, false);
    });
    expect(idleQueue.size).toBe(1);

    act(() => {
      let guard = 0;
      while (idleQueue.size > 0 && guard < 200) {
        guard += 1;
        const [id, cb] = idleQueue.entries().next().value!;
        idleQueue.delete(id);
        cb({ didTimeout: false, timeRemaining: () => 50 });
      }
    });
    expect(preparedCount).toBe(1);
    expect(container.querySelector('[data-ready="yes"]')).not.toBeNull();
  });

  test("useListKeptLayouts pauses look-ahead idle measurement while hidden", async () => {
    activeSaved = saveGlobals();
    activeDom = createDom();
    const doc = activeDom.window.document;
    setDocumentHidden(doc, true);

    const g = globalThis as Record<string, unknown>;
    const origRic = g.requestIdleCallback;
    const origCancel = g.cancelIdleCallback;
    const idleQueue = new Map<number, () => void>();
    let nextIdle = 1;
    g.requestIdleCallback = (cb: () => void) => {
      const id = nextIdle++;
      idleQueue.set(id, cb);
      return id;
    };
    g.cancelIdleCallback = (id: number) => {
      idleQueue.delete(id);
    };
    cleanups.push(() => {
      if (origRic === undefined) delete g.requestIdleCallback;
      else g.requestIdleCallback = origRic;
      if (origCancel === undefined) delete g.cancelIdleCallback;
      else g.cancelIdleCallback = origCancel;
    });

    const mod = await importWithDom(() => import("../src/agent-session/acpmux/list/useListKeptLayouts"));
    const estimator = {
      isPartial: () => false,
      record: () => {},
      persistHeights: () => {},
    } as never;
    const view = {
      rows: [],
      width: 400,
      estimate: { total: 0, offsets: [], heights: [] },
      sessionId: "s-1",
      look: "default",
      attachments: "inline",
      registry: {},
      view: "chat",
    } as never;

    function LayoutsHarness() {
      mod.useListKeptLayouts(estimator, view);
      return null;
    }
    const container = doc.getElementById("root")!;
    activeRoot = createRoot(container);
    act(() => {
      activeRoot!.render(<LayoutsHarness />);
    });
    expect(idleQueue.size).toBe(0);

    act(() => {
      setDocumentHidden(doc, false);
    });
    expect(idleQueue.size).toBe(1);

    act(() => {
      setDocumentHidden(doc, true);
    });
    expect(idleQueue.size).toBe(0);
  });
});

describe("Wave 4H: hot-path layout, allocation, and parity regressions", () => {
  test("chatSwitchParts reads each row rect once and sorts bottom-first", async () => {
    activeSaved = saveGlobals();
    activeDom = createDom();
    const doc = activeDom.window.document;
    const scroller = doc.createElement("div");
    scroller.getBoundingClientRect = () =>
      ({
        top: 0,
        bottom: 500,
        height: 500,
        left: 0,
        right: 400,
        width: 400,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      }) as DOMRect;
    let rectReads = 0;
    const tops = [40, 240, 120, 360];
    for (let i = 0; i < tops.length; i += 1) {
      const row = doc.createElement("div");
      row.className = "acpmux-row";
      row.dataset.id = `r${i}`;
      const top = tops[i]!;
      row.getBoundingClientRect = () => {
        rectReads += 1;
        return {
          top,
          bottom: top + 50,
          height: 50,
          left: 0,
          right: 400,
          width: 400,
          x: 0,
          y: top,
          toJSON: () => ({}),
        } as DOMRect;
      };
      scroller.appendChild(row);
    }
    doc.body.appendChild(scroller);

    const mod = await importWithDom(() => import("../src/agent-session/acpmux/chatSwitch"));
    const parts = mod.chatSwitchParts(scroller, "stagger", false);
    expect(rectReads).toBe(tops.length);
    expect(parts.map((p) => (p.element as HTMLElement).dataset.id)).toEqual(["r3", "r1", "r2", "r0"]);
    scroller.remove();
  });

  test("modelPickerModel preserves pickerFaceHarness, multi-source model merges, and withoutVendor", async () => {
    const mod = await import("../src/agent-session/acpmux/modelPickerModel");
    const catalog = [
      { id: "missing", name: "Missing", notInstalled: true as const, models: [{ id: "m0" }] },
      {
        id: "claude-a",
        name: "Claude",
        family: "claude",
        models: [{ id: "opus", name: "Claude Opus" }],
      },
      {
        id: "claude-b",
        name: "Claude",
        family: "claude",
        models: [
          { id: "opus", name: "Claude Opus", efforts: ["low", "high"], defaultEffort: "high" },
          { id: "sonnet", name: "Claude Sonnet" },
        ],
      },
      { id: "folder-prof", name: "Folder", folder: { path: "/tmp", label: "tmp" }, models: [] },
    ] as never;

    expect(mod.pickerFaceHarness(catalog)).toBe("claude-a");
    const choices = mod.uniqueHarnesses(catalog);
    expect(choices[0]!.id).toBe("claude-a");
    expect(choices[0]!.ids).toEqual(["claude-a", "claude-b"]);
    expect(choices[0]!.models.map((m) => m.id)).toEqual(["opus", "sonnet"]);
    expect(choices[0]!.models[0]!.efforts).toEqual(["low", "high"]);
    expect(choices[choices.length - 1]!.id).toBe("folder-prof");
    expect(mod.withoutVendor("Claude Opus 5.5", "claude")).toBe("Opus 5.5");
    expect(mod.withoutVendor("Claude Opus 5.5", "openai")).toBe("Claude Opus 5.5");
  });

  test("pendingMessages, subagentScope, toolRunSummary, foldWorkflows, and RunCard preserve exact behavior", async () => {
    const pendingMod = await import("../src/agent-session/acpmux/conversation/pendingMessages");
    const r1 = { id: "q1", kind: "queuedMessage", at: 10, text: "first", queuedMessage: { promptId: "p1" } } as never;
    const r1Dup = {
      id: "q2",
      kind: "queuedMessage",
      at: 11,
      text: "first",
      queuedMessage: { promptId: "p1" },
    } as never;
    const r2 = { id: "q3", kind: "queuedMessage", at: 12, text: "second", queuedMessage: { promptId: "p2" } } as never;
    const grouped = pendingMod.pendingMessagesRow([], [r1, r1Dup, r2]);
    expect(grouped?.text).toBe("first\n\nsecond");
    expect(grouped?.joined).toEqual(["q1", "q3", "q1", "q3"]);
    expect(pendingMod.pendingMessagesRow([], [r1, r1Dup, r2], grouped)).toBe(grouped);

    const scopeMod = await import("../src/agent-session/acpmux/session-info/subagentScope");
    expect(
      scopeMod.worktreeOfRows([
        {
          id: "a1",
          kind: "activity",
          items: [{ tool: { id: "t1", locations: [{ path: "/repo/.claude/worktrees/wt-1/src/a.ts" }] } }],
        } as never,
      ]),
    ).toBe("/repo/.claude/worktrees/wt-1");
    const agents = [
      { id: "root", parent: null },
      { id: "child", parent: "root" },
      { id: "grand", parent: "child" },
      { id: "cycA", parent: "cycB" },
      { id: "cycB", parent: "cycA" },
    ] as never;
    expect(scopeMod.descendants(agents, "root").map((a) => a.id)).toEqual(["child", "grand"]);
    const tasks = [{ id: "t1", state: "running" as const }] as never;
    expect(scopeMod.withChatEnds(tasks, [])).toBe(tasks);
    expect(
      scopeMod.withChatEnds(tasks, [
        { id: "b1", backgroundTask: { toolCallId: "t1", state: "completed" } } as never,
      ])[0]!.state,
    ).toBe("completed");

    const runMod = await import("../src/agent-session/acpmux/conversation/toolRunSummary");
    const t = ((key: string, vars?: Record<string, string | number>) => {
      if (key === "toolRun.and") return " and ";
      if (key === "toolRun.separator") return ", ";
      if (key === "toolRun.serialAnd") return ", and ";
      return vars ? `${key}:${String(vars.n)}` : key;
    }) as never;
    const actItems = [
      { tool: { id: "1", title: "Edit", kind: "edit", diffs: [{ path: "a.ts" }], locations: [{ path: "b.ts" }] } },
      { tool: { id: "2", title: "Bash", kind: "execute", background: { state: "completed" } } },
      { tool: { id: "3", title: "Read", kind: "read", locations: [{ path: "c.ts" }] } },
    ] as never;
    expect(runMod.isFoldedRun(actItems)).toBe(true);
    const summary = runMod.toolRunSummary(t, actItems);
    expect(summary).toContain("toolRun.edited.other:2");
    expect(summary).toContain("toolRun.ran.one");

    const wfMod = await import("../src/agent-session/acpmux/summary/foldWorkflows");
    expect(wfMod.modelName("claude-opus-5-5-20260101")).toBe("Opus 5.5");
    const sig = wfMod.workflowSignals([], 100_000, {
      daemonId: "d1",
      errors: [
        { daemonId: "d1", agentId: "a1", at: 90_000, reason: "HTTP 429 rate limited" },
        { daemonId: "d1", agentId: "a2", at: 95_000, reason: "capacity exhausted" },
      ],
    });
    expect(sig.capacity).toBe(true);

    const cardMod = await import("../src/pages/home-channels/RunCard");
    expect(cardMod.participantNames(new Map()).size).toBe(0);
    const names = cardMod.participantNames(new Map([["u1", { id: "u1", name: "Ada", kind: "human", chief: false }]]));
    expect(names.get("u1")).toBe("Ada");
  });
});
