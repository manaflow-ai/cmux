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

function createFakeTimers(win: Record<string, unknown>, startNow = 10_000) {
  let now = startNow;
  let nextId = 1;
  const active = new Map<number, { fn: () => void; at: number; delay: number }>();
  const origSetTimeout = globalThis.setTimeout;
  const origClearTimeout = globalThis.clearTimeout;
  const origWinSetTimeout = win.setTimeout;
  const origWinClearTimeout = win.clearTimeout;
  const origDateNow = Date.now;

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
  win.setTimeout = fakeSet;
  win.clearTimeout = fakeClear;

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
      win.setTimeout = origWinSetTimeout;
      win.clearTimeout = origWinClearTimeout;
      Date.now = origDateNow;
    },
  };
}

describe("Webviews Runtime Perf Wave 4Z-2 — parked-tab timer hibernation", () => {
  test(
    "chatRowsTakenRetry.schedule hibernates ack retry backoff while hidden and detaches on fire",
    async () => {
      const env = createDomEnv(true);
      const timers = createFakeTimers(env.dom.window as unknown as Record<string, unknown>, 10_000);
      try {
        const { chatRowsTakenRetry } = await importWithDom(() => import("../src/agent-session/acpmux/rows/receiver"));
        let ran = 0;
        chatRowsTakenRetry.schedule(() => {
          ran += 1;
        }, 500);

        expect(ran).toBe(0);
        expect(timers.active.size).toBe(0);
        expect(env.visibilityListenerCount()).toBe(1);

        timers.advance(200);
        env.setHidden(false);
        expect(timers.active.size).toBe(1);
        expect([...timers.active.values()][0]!.delay).toBe(300);

        timers.advance(300);
        expect(ran).toBe(1);
        expect(env.visibilityListenerCount()).toBe(0);
      } finally {
        timers.restore();
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "readFolderTrust hibernates timeout while hidden, cleans up listener when source resolves first, and cuts allocations",
    async () => {
      const env = createDomEnv(true);
      const timers = createFakeTimers(env.dom.window as unknown as Record<string, unknown>, 30_000);
      try {
        const { readFolderTrust, readTrust, stricterTrust, keptAnswerDrawsCard } = await importWithDom(
          () => import("../src/agent-session/acpmux/folderTrust"),
        );

        const pendingTimeout = readFolderTrust(
          { get: () => new Promise(() => {}), set: async () => {} },
          "/tmp/demo",
          1_500,
        );
        expect(timers.active.size).toBe(0);
        expect(env.visibilityListenerCount()).toBe(1);

        timers.advance(500);
        env.setHidden(false);
        expect(timers.active.size).toBe(1);
        expect([...timers.active.values()][0]!.delay).toBe(1_000);

        timers.advance(1_000);
        expect(await pendingTimeout).toBeUndefined();
        expect(env.visibilityListenerCount()).toBe(0);

        env.setHidden(true);
        const fast = await readFolderTrust(
          {
            get: async () => ({ cwd: "/tmp/demo", level: "trusted", harnesses: { claude: "trusted" }, decided: true }),
            set: async () => {},
          },
          "/tmp/demo",
          1_500,
        );
        expect(fast?.level).toBe("trusted");
        expect(env.visibilityListenerCount()).toBe(0);

        expect(stricterTrust("trusted", "unknown")).toBe("unknown");
        expect(stricterTrust("untrusted", "trusted")).toBe("untrusted");
        expect(readTrust({ cwd: "/a", level: "trusted", harnesses: { claude: "trusted", codex: "unknown" } })).toEqual({
          cwd: "/a",
          level: "trusted",
          harnesses: { claude: "trusted", codex: "unknown" },
        });
        expect(
          keptAnswerDrawsCard(
            JSON.stringify([
              { cwd: "/a", level: "trusted", decided: false, harnesses: { claude: "trusted", codex: "unknown" } },
            ]),
            "/a",
          ),
        ).toBe(true);
      } finally {
        timers.restore();
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});

describe("Webviews Runtime Perf Wave 4Z-2 — hot-path allocation & GC cuts", () => {
  test("AgentProgressStore notifies listeners directly and builds takeChangedProgress cleanly", async () => {
    const { AgentProgressStore } = await import("../src/agent-session/acpmux/subagents/agentProgressSource");
    const store = new AgentProgressStore();
    expect(store.takeChangedProgress()).toEqual({});
    let hits = 0;
    const stop = store.subscribe("a1", () => {
      hits += 1;
    });
    store.updateAgent({ id: "a1", state: "running", tokens: 42, toolUses: 2 } as never);
    expect(hits).toBe(1);
    expect(store.takeChangedProgress()).toEqual({ a1: { tokens: 42, toolUses: 2, agents: undefined } });
    expect(store.takeChangedProgress()).toEqual({});
    stop();
  });

  test("settings schema indexes rowsByKey, hostRowsByKey, isSection, and returns fresh rowsInSection copies", async () => {
    const { schema, sections, rowsByKey, hostRowsByKey, rowsInSection, isSection } =
      await import("../src/pages/settings/schema");
    expect(rowsByKey.size).toBe(schema.rows.length);
    expect(hostRowsByKey.size).toBeGreaterThanOrEqual(rowsByKey.size);
    const firstSection = sections[0]!.id;
    expect(isSection(firstSection)).toBe(true);
    expect(isSection("nonexistent-section-xyz")).toBe(false);
    const a = rowsInSection(firstSection);
    const b = rowsInSection(firstSection);
    expect(a).not.toBe(b);
    expect(a.length).toBe(b.length);
  });

  test("labels diffViewerLabelsFor, diffGitStrings, and DiffLabelCatalog.strings cache cleanly", async () => {
    const { diffViewerLabelsFor, diffGitStrings } = await import("../src/labels");
    const { DiffLabelCatalog } = await import("../src/diff/labelCatalog");
    const labels = diffViewerLabelsFor("en");
    expect(Object.keys(labels).length).toBeGreaterThan(0);
    const g1 = diffGitStrings("en");
    const g2 = diffGitStrings("en");
    expect(g1.en).not.toBe(g2.en);
    expect(Object.keys(g1.en!).every((k) => !k.startsWith("diffViewer."))).toBe(true);

    const cat = new DiffLabelCatalog({});
    expect(cat.strings("en")).toBe(cat.strings("en"));
  });

  test("parseSettingsSearch fast-paths empty search strings and parses key-value pairs", async () => {
    const { parseSettingsSearch } = await import("../src/pages/settings/router");
    expect(parseSettingsSearch("")).toEqual({});
    expect(parseSettingsSearch("?")).toEqual({});
    expect(parseSettingsSearch("?focus=appearance.theme&q=dark")).toEqual({
      focus: "appearance.theme",
      q: "dark",
    });
  });
});
