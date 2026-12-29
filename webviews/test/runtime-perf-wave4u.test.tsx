// l10n-allow-file: unit test fixtures, not shipped UI.
import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, isValidElement } from "react";
import { createRoot } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const DOM_KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "Event",
  "CustomEvent",
  "KeyboardEvent",
  "MutationObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
  "__cmuxPaneStrings",
];

function saveGlobals(keys: readonly string[]): Array<[string, boolean, unknown]> {
  const scope = globalThis as Record<string, unknown>;
  return keys.map((key) => [key, key in scope, scope[key]]);
}

function createDomEnv(initialHidden: boolean) {
  const saved = saveGlobals(DOM_KEYS);
  const dom = new JSDOM("<!doctype html><html><body><div id=root></div></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  let hidden = initialHidden;
  Object.defineProperty(dom.window.document, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });
  Object.defineProperty(dom.window.document, "hidden", {
    configurable: true,
    get: () => hidden,
  });
  let visibilityListeners = 0;
  const origAdd = dom.window.document.addEventListener.bind(dom.window.document);
  const origRemove = dom.window.document.removeEventListener.bind(dom.window.document);
  dom.window.document.addEventListener = ((
    type: string,
    listener: EventListenerOrEventListenerObject,
    opts?: unknown,
  ) => {
    if (type === "visibilitychange") visibilityListeners += 1;
    return origAdd(type, listener, opts as AddEventListenerOptions);
  }) as typeof dom.window.document.addEventListener;
  dom.window.document.removeEventListener = ((
    type: string,
    listener: EventListenerOrEventListenerObject,
    opts?: unknown,
  ) => {
    if (type === "visibilitychange") visibilityListeners = Math.max(0, visibilityListeners - 1);
    return origRemove(type, listener, opts as EventListenerOptions);
  }) as typeof dom.window.document.removeEventListener;

  const w = dom.window as unknown as Record<string, unknown>;
  Object.assign(globalThis, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    MutationObserver: dom.window.MutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: w.requestAnimationFrame,
    cancelAnimationFrame: w.cancelAnimationFrame,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  const setHidden = (next: boolean) => {
    hidden = next;
    dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  };
  return {
    dom,
    saved,
    container: dom.window.document.getElementById("root")!,
    setHidden,
    visibilityListenerCount: () => visibilityListeners,
  };
}

function createFakeTimers(startNow = 10_000, win?: Window) {
  let now = startNow;
  let nextId = 1;
  const active = new Map<number, { fn: () => void; at: number; delay: number }>();
  const origSetTimeout = globalThis.setTimeout;
  const origClearTimeout = globalThis.clearTimeout;
  const origDateNow = Date.now;
  const origWinSet = win?.setTimeout;
  const origWinClear = win?.clearTimeout;

  Date.now = () => now;
  const fakeSet = ((fn: () => void, ms = 0) => {
    const id = nextId++;
    active.set(id, { fn, at: now + Math.max(0, ms), delay: ms });
    return id as unknown as ReturnType<typeof setTimeout>;
  }) as typeof globalThis.setTimeout;
  const fakeClear = ((id?: ReturnType<typeof setTimeout>) => {
    if (id !== undefined) active.delete(id as unknown as number);
  }) as typeof globalThis.clearTimeout;

  globalThis.setTimeout = fakeSet;
  globalThis.clearTimeout = fakeClear;
  if (win) {
    win.setTimeout = fakeSet as unknown as typeof win.setTimeout;
    win.clearTimeout = fakeClear as unknown as typeof win.clearTimeout;
  }

  const advance = (ms: number) => {
    const target = now + ms;
    while (true) {
      let nextEntry: [number, { fn: () => void; at: number; delay: number }] | undefined;
      for (const entry of active.entries()) {
        if (entry[1].at <= target && (!nextEntry || entry[1].at < nextEntry[1].at)) {
          nextEntry = entry;
        }
      }
      if (!nextEntry) break;
      now = nextEntry[1].at;
      active.delete(nextEntry[0]);
      nextEntry[1].fn();
    }
    now = target;
  };

  return {
    active,
    advance,
    restore: () => {
      globalThis.setTimeout = origSetTimeout;
      globalThis.clearTimeout = origClearTimeout;
      Date.now = origDateNow;
      if (win && origWinSet && origWinClear) {
        win.setTimeout = origWinSet;
        win.clearTimeout = origWinClear;
      }
    },
  };
}

describe("Webviews Runtime Perf Wave 4U — parked-tab timer hibernation", () => {
  test(
    "SourcesSection FolderRow hibernates 4s failure-clear timer while hidden and detaches on expire",
    async () => {
      const env = createDomEnv(true);
      const timers = createFakeTimers(60_000);
      const root = createRoot(env.container);
      try {
        const { SourcesSection } = await importWithDom(
          () => import("../src/agent-session/acpmux/session-info/SourcesSection"),
        );
        await act(async () => {
          root.render(
            <SourcesSection
              sources={[]}
              folders={["/Users/demo/example"]}
              expanded={true}
              onExpandedChange={() => {}}
              onRemoveFolder={async () => {
                throw new Error("remove failed");
              }}
            />,
          );
        });
        const removeBtn = env.container.querySelector<HTMLButtonElement>(".acpmux-session-info-source__more")!;
        await act(async () => {
          removeBtn.click();
          await Promise.resolve();
          await Promise.resolve();
        });
        expect(env.container.querySelector('[role="alert"]')?.textContent).toBe("remove failed");
        expect(timers.active.size).toBe(0);
        expect(env.visibilityListenerCount()).toBe(1);

        timers.advance(1_000);
        await act(async () => {
          env.setHidden(false);
        });
        expect(timers.active.size).toBe(1);
        expect([...timers.active.values()][0]!.delay).toBe(3_000);

        await act(async () => {
          timers.advance(3_000);
        });
        expect(env.container.querySelector('[role="alert"]')).toBeNull();
        expect(env.visibilityListenerCount()).toBe(0);

        await act(async () => {
          root.unmount();
        });
      } finally {
        timers.restore();
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});

describe("Webviews Runtime Perf Wave 4U — hot-path allocation & GC cuts", () => {
  test("proseText handles claims, skills, and plain text segments without flatMap churn", async () => {
    const { proseText } = await import("../src/agent-session/acpmux/conversation/proseText");
    const plain = proseText("hello world", "k1", {});
    expect(plain).toEqual(["hello world"]);

    const withSkills = proseText("run /deploy now", "k2", { skills: new Map([["deploy", "Deploy"]]) });
    expect(withSkills.length).toBe(3);
    expect(withSkills[0]).toBe("run ");
    expect(isValidElement(withSkills[1])).toBe(true);
    expect(withSkills[2]).toBe(" now");
  });

  test("editPrompt tracks editableTurns, promptTurns, and editableKey accurately", async () => {
    const { trackEditableTurns, trackPromptTurns, editableKey } =
      await import("../src/agent-session/acpmux/conversation/editPrompt");
    const rows = [
      { kind: "user", id: "u1", text: "first" },
      { kind: "turnSummary", id: "t1", seq: 1 },
      { kind: "user", id: "u2", text: "second" },
      { kind: "turnSummary", id: "t2", seq: 2 },
    ] as never;
    const et1 = trackEditableTurns(rows, "claude");
    expect([...et1.seqs.entries()]).toEqual([["u2", 1]]);
    expect(editableKey(et1.seqs)).toBe("u2:1");
    expect(editableKey(new Map())).toBe("");

    const rows2 = [...(rows as unknown[]), { kind: "user", id: "u3", text: "third" }] as never;
    const et2 = trackEditableTurns(rows2, "claude", et1);
    expect(et2.seqs).toBe(et1.seqs);

    const pt1 = trackPromptTurns(rows);
    expect([...pt1.seqs.entries()]).toEqual([
      ["u1", 1],
      ["u2", 2],
    ]);
    const pt2 = trackPromptTurns(rows2, pt1);
    expect(pt2.seqs).toBe(pt1.seqs);
  });

  test("orderedSubagents orders trees without fallback sort and still handles parent cycles", async () => {
    const { orderedSubagents } = await import("../src/agent-session/acpmux/summary/subagentOrder");
    const tree = orderedSubagents(
      [
        { id: "child", parent: "root", startedAt: 20 },
        { id: "root", parent: null, startedAt: 10 },
      ],
      () => 0,
    );
    expect(tree.map((e) => [e.agent.id, e.depth])).toEqual([
      ["root", 0],
      ["child", 1],
    ]);

    const cyclic = orderedSubagents(
      [
        { id: "a", parent: "b", startedAt: 10 },
        { id: "b", parent: "a", startedAt: 30 },
      ],
      () => 0,
    );
    expect(cyclic.map((e) => [e.agent.id, e.depth])).toEqual([
      ["b", 0],
      ["a", 1],
    ]);
  });

  test("sourcePickerModel matchesSourceQuery and cloudSourceFolders match exact behavior", async () => {
    const { matchesSourceQuery, cloudSourceFolders } = await import("../src/agent-session/acpmux/sourcePickerModel");
    expect(matchesSourceQuery("example/app-web", "  APP   exam  ")).toBe(true);
    expect(matchesSourceQuery("example/app-web", "   ")).toBe(true);
    expect(matchesSourceQuery("example/app-web", "app missing")).toBe(false);

    const folders = cloudSourceFolders(
      [
        { peer: "p1", where: "cloud", cwd: "/work/alpha/", activityAt: 100 },
        { peer: "p1", where: "cloud", cwd: "/work/alpha", activityAt: 250 },
        { peer: "p1", where: "cloud", cwd: "/work/beta", activityAt: 50 },
        { peer: "p2", where: "device", cwd: "/work/local", activityAt: 300 },
      ],
      [{ id: "p1", label: "Remote Box", kind: "cloud", detail: "running" }],
      { p1: "cloud", p2: "device" },
    );
    expect(folders).toHaveLength(2);
    expect(folders[0]).toMatchObject({ id: "/work/alpha", peer: "p1", machine: "Remote Box", at: 250 });
    expect(folders[1]).toMatchObject({ id: "/work/beta", peer: "p1", machine: "Remote Box", at: 50 });
  });

  test("RunCard participantNames and shownPeople preserve exact ordering and filtering", async () => {
    const { participantNames } = await import("../src/pages/home-channels/RunCard");
    const { shownPeople } = await import("../src/pages/home-channels/peoplePickerFilter");

    expect(participantNames(undefined).size).toBe(0);
    const p1 = { id: "u1", name: "Alice", kind: "human" } as never;
    const p2 = { id: "u2", name: "Bob", kind: "human" } as never;
    const p3 = { id: "u3", name: "Carol", kind: "agent" } as never;
    const map = new Map<string, never>([
      ["u1", p1],
      ["u2", p2],
      ["u3", p3],
    ]);
    expect([...participantNames(map).entries()]).toEqual([
      ["u1", "Alice"],
      ["u2", "Bob"],
      ["u3", "Carol"],
    ]);

    const shown = shownPeople([p1, p2, p3], new Set(["u2"]), ["u2", "missing"], "ca");
    expect(shown.map((p) => p.id)).toEqual(["u2", "u3"]);
  });
});
