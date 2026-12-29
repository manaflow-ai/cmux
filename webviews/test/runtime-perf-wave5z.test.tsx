// l10n-allow-file: unit test fixtures, not shipped UI.
import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const DOM_KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "NodeFilter",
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
    return origRemove(type, listener, opts as AddEventListenerOptions);
  }) as typeof dom.window.document.removeEventListener;

  const w = dom.window as unknown as Record<string, unknown>;
  Object.assign(globalThis, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    NodeFilter: dom.window.NodeFilter,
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

function createFakeTimers(startNow = 10_000) {
  let now = startNow;
  let nextId = 1;
  const active = new Map<number, { fn: () => void; at: number; delay: number }>();
  const origSetTimeout = globalThis.setTimeout;
  const origClearTimeout = globalThis.clearTimeout;
  const origDateNow = Date.now;

  Date.now = () => now;
  globalThis.setTimeout = ((fn: () => void, ms = 0) => {
    const id = nextId++;
    active.set(id, { fn, at: now + Math.max(0, ms), delay: ms });
    return id as unknown as ReturnType<typeof setTimeout>;
  }) as typeof globalThis.setTimeout;
  globalThis.clearTimeout = ((id?: ReturnType<typeof setTimeout>) => {
    if (id !== undefined) active.delete(id as unknown as number);
  }) as typeof globalThis.clearTimeout;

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
    },
  };
}

describe("Webviews Runtime Perf Wave 5Z — parked-tab timer hibernation", () => {
  test(
    "createStopWaiter hibernates wait timeout while hidden and detaches on stop or expiry",
    async () => {
      const env = createDomEnv(true);
      const timers = createFakeTimers(10_000);
      try {
        const { createStopWaiter } = await importWithDom(() => import("../src/agent-session/acpmux/cloudMachineMenu"));
        const waiter = createStopWaiter();
        let running = true;

        const p1 = waiter.wait(() => running, 2_000);
        expect(timers.active.size).toBe(0);
        expect(env.visibilityListenerCount()).toBe(1);

        timers.advance(800);
        env.setHidden(false);
        expect(timers.active.size).toBe(1);
        expect([...timers.active.values()][0]!.delay).toBe(1_200);

        timers.advance(1_200);
        expect(await p1).toBe(false);
        expect(env.visibilityListenerCount()).toBe(0);

        // Resolving via changed() while hidden detaches listener immediately.
        env.setHidden(true);
        const p2 = waiter.wait(() => running, 2_000);
        expect(env.visibilityListenerCount()).toBe(1);
        running = false;
        waiter.changed();
        expect(await p2).toBe(true);
        expect(env.visibilityListenerCount()).toBe(0);
      } finally {
        timers.restore();
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "untilHostAnswers hibernates default backoff sleep while hidden and resumes on reveal",
    async () => {
      const env = createDomEnv(true);
      const timers = createFakeTimers(20_000);
      try {
        const { untilHostAnswers, SEND_RETRY_FIRST_MS } = await importWithDom(
          () => import("../src/agent-session/acpmux/sendWhenReady"),
        );
        let tries = 0;
        const pending = untilHostAnswers(async () => {
          tries += 1;
          if (tries === 1) {
            throw Object.assign(new Error("reconnecting"), {
              code: "native.not_connected",
              details: { reconnecting: true },
            });
          }
          return "ok";
        });

        await Promise.resolve();
        await Promise.resolve();
        expect(tries).toBe(1);
        expect(timers.active.size).toBe(0);
        expect(env.visibilityListenerCount()).toBe(1);

        timers.advance(100);
        env.setHidden(false);
        expect(timers.active.size).toBe(1);
        expect([...timers.active.values()][0]!.delay).toBe(SEND_RETRY_FIRST_MS - 100);

        timers.advance(SEND_RETRY_FIRST_MS - 100);
        expect(await pending).toBe("ok");
        expect(tries).toBe(2);
        expect(env.visibilityListenerCount()).toBe(0);
      } finally {
        timers.restore();
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "usePresence hibernates leaving fallback timer while hidden and unmounts after reveal",
    async () => {
      const env = createDomEnv(true);
      const timers = createFakeTimers(30_000);
      let root: { unmount: () => void } | undefined;
      try {
        const React = await import("react");
        const { act } = React;
        const { createRoot } = await import("react-dom/client");
        const { usePresence } = await importWithDom(() => import("../src/ui/presence"));

        const origGetComputedStyle = globalThis.getComputedStyle;
        globalThis.getComputedStyle = (() => ({
          transitionDuration: "0.2s",
          transitionDelay: "0s",
          opacity: "1",
        })) as unknown as typeof globalThis.getComputedStyle;

        let latestPresent = true;
        function Probe({ shown }: { shown: boolean }) {
          const presence = usePresence(shown, "top");
          latestPresent = presence.present;
          return presence.present ? React.createElement("div", presence.props, "panel") : null;
        }

        const r = createRoot(env.container);
        root = r;
        await act(async () => {
          r.render(React.createElement(Probe, { shown: true }));
        });
        expect(latestPresent).toBe(true);

        await act(async () => {
          r.render(React.createElement(Probe, { shown: false }));
        });
        // Hidden tab: 0 fallback timers armed, 1 visibility listener.
        expect(latestPresent).toBe(true);
        expect(timers.active.size).toBe(0);
        expect(env.visibilityListenerCount()).toBe(1);

        timers.advance(100);
        await act(async () => {
          env.setHidden(false);
        });
        expect(timers.active.size).toBe(1);
        expect([...timers.active.values()][0]!.delay).toBe(150);

        await act(async () => {
          timers.advance(150);
        });
        expect(latestPresent).toBe(false);
        expect(env.visibilityListenerCount()).toBe(0);
        globalThis.getComputedStyle = origGetComputedStyle;
      } finally {
        if (root) {
          const { act } = await import("react");
          await act(async () => {
            root!.unmount();
          });
        }
        timers.restore();
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});

describe("Webviews Runtime Perf Wave 5Z — hot-path allocation & GC cuts", () => {
  test("orderedChoiceValues preserves stored order, deduplicates, and appends missing choices in O(N)", async () => {
    const { orderedChoiceValues } = await import("../src/pages/settings/editors/OrderedChoicesEditor");
    expect(orderedChoiceValues(["a", "b", "c"], ["c", "unknown", "c", "a", 42])).toEqual(["c", "a", "b"]);
    expect(orderedChoiceValues(["a", "b"], null)).toEqual(["a", "b"]);
    expect(orderedChoiceValues([], ["a"])).toEqual([]);
  });

  test("readShortcuts filters non-empty string entries without Object.entries/fromEntries churn", async () => {
    const { readShortcuts } = await import("../src/agent-session/acpmux/shortcuts");
    expect(readShortcuts(null)).toEqual({});
    expect(readShortcuts(["a"])).toEqual({});
    expect(readShortcuts({ a: "⌘K", b: "", c: 123, d: "⇧⌘I" })).toEqual({ a: "⌘K", d: "⇧⌘I" });
  });

  test("nestAgents handles empty, single, nested, and cyclic parent chains cleanly", async () => {
    const { nestAgents } = await import("../src/agent-session/acpmux/subagents/agentsPillModel");
    expect(nestAgents([])).toEqual([]);
    const one = { id: "a", parent: null } as never;
    expect(nestAgents([one])).toEqual([{ agent: one, depth: 0 }]);
    const tree = nestAgents([
      { id: "child", parent: "root" } as never,
      { id: "root", parent: null } as never,
      { id: "grand", parent: "child" } as never,
      { id: "loopA", parent: "loopB" } as never,
      { id: "loopB", parent: "loopA" } as never,
    ]);
    expect(tree.map((r) => [r.agent.id, r.depth])).toEqual([
      ["root", 0],
      ["child", 1],
      ["grand", 2],
      ["loopA", 0],
      ["loopB", 0],
    ]);
  });

  test("artifactVersionsForSession fast-paths empty liveVersions and verifies pinned snapshot codes", async () => {
    const { artifactVersionsForSession } = await import("../src/agent-session/acpmux/conversation/artifactPin");
    const snap = [{ code: "v1" }, { code: "v2" }] as never;
    const opened = { code: "v2", sessionId: "s1", opened: 1, pinned: true, pinVersions: snap } as never;
    expect(artifactVersionsForSession(opened, "s1", [])).toBe(snap);
    expect(artifactVersionsForSession(opened, "s1", [{ code: "v1" }] as never)).toBe(snap);
    const full = [{ code: "v1" }, { code: "v2" }, { code: "v3" }] as never;
    expect(artifactVersionsForSession(opened, "s1", full)).toBe(full);
  });

  test(
    "applyAgentTheme sets theme, motion, and ANSI variables using precomputed tables",
    async () => {
      const env = createDomEnv(false);
      try {
        const { applyAgentTheme } = await importWithDom(() => import("../src/agent-session/shared/theme"));
        applyAgentTheme({
          isDark: true,
          motion: { hover: 0, hoverOut: 0, focus: 0, fadeIn: 0, fadeOut: 0, move: 0 },
          palette: ["#111111", "#222222"],
        } as never);
        const root = env.dom.window.document.documentElement;
        expect(root.dataset.theme).toBe("dark");
        expect(root.dataset.agentMotion).toBe("off");
        expect(root.dataset.agentMove).toBe("instant");
        expect(root.style.getPropertyValue("--agent-ansi-0")).toBe("#111111");
        expect(root.style.getPropertyValue("--agent-ansi-1")).toBe("#222222");
        expect(root.style.getPropertyValue("--agent-ansi-2")).toBe("");
      } finally {
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});
