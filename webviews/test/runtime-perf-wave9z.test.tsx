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
    setHidden,
    visibilityListeners: () => visibilityListeners,
  };
}

function spyActiveTimers() {
  const origSet = globalThis.setTimeout;
  const origClear = globalThis.clearTimeout;
  const active = new Map<ReturnType<typeof setTimeout>, number>();
  globalThis.setTimeout = ((fn: (...args: unknown[]) => void, delay?: number, ...args: unknown[]) => {
    const ms = Number(delay ?? 0);
    let handle: ReturnType<typeof setTimeout>;
    handle = origSet(
      (...cbArgs: unknown[]) => {
        active.delete(handle);
        fn(...cbArgs);
      },
      delay,
      ...args,
    );
    active.set(handle, ms);
    return handle;
  }) as typeof setTimeout;
  globalThis.clearTimeout = ((id?: ReturnType<typeof setTimeout>) => {
    if (id !== undefined) active.delete(id);
    return origClear(id);
  }) as typeof clearTimeout;
  return {
    activeDelays: () => [...active.values()],
    restore() {
      globalThis.setTimeout = origSet;
      globalThis.clearTimeout = origClear;
    },
  };
}

describe("Webviews Runtime Perf Wave 9Z", () => {
  test(
    "PresenceClient hibernates typing idle and stopRetry timers while hidden and resumes cleanly on visibility restore",
    async () => {
      const env = createDomEnv(true);
      const origDateNow = Date.now;
      let fakeNow = 10_000;
      Date.now = () => fakeNow;
      const timers = spyActiveTimers();
      try {
        const { PresenceClient, STOP_RETRY_MS, TYPING_IDLE_MS } = await importWithDom(
          () => import("../src/agent-session/acpmux/multiplayer/presenceClient"),
        );

        const sent: Array<{ sessionId: string; on: boolean }> = [];
        let rejectNextStop = false;
        const presence = new PresenceClient(
          (_method, params) => {
            sent.push(params);
            if (!params.on && rejectNextStop) {
              rejectNextStop = false;
              return Promise.reject({ reason: "typing.rate_limited" });
            }
            return Promise.resolve();
          },
          () => {},
          () => "owner",
          () => fakeNow,
        );
        presence.attached("s1", { presence: { sessionId: "s1", participants: [] } });
        presence.typed("hello");
        expect(sent).toEqual([{ sessionId: "s1", on: true }]);
        expect(env.visibilityListeners()).toBeGreaterThan(0);

        // Advancing wall clock past idle deadline while hidden arms no timer and does not fire stopTyping
        fakeNow += TYPING_IDLE_MS + 500;
        await Promise.resolve();
        await Promise.resolve();
        expect(timers.activeDelays()).toEqual([]);
        expect(sent).toEqual([{ sessionId: "s1", on: true }]);

        // Visibility restore immediately fires overdue idle stopTyping and unsubscribes
        env.setHidden(false);
        expect(sent).toEqual([
          { sessionId: "s1", on: true },
          { sessionId: "s1", on: false },
        ]);
        expect(env.visibilityListeners()).toBe(0);

        // Rate-limited stopTyping parks stopRetry while hidden, catches up on restore, and detaches listener
        env.setHidden(true);
        rejectNextStop = true;
        presence.typed("again");
        presence.stopTyping();
        await Promise.resolve();
        await Promise.resolve();
        expect(timers.activeDelays()).toEqual([]);
        expect(env.visibilityListeners()).toBeGreaterThan(0);
        const beforeRestore = sent.length;
        fakeNow += STOP_RETRY_MS + 100;
        expect(sent.length).toBe(beforeRestore);

        env.setHidden(false);
        await Promise.resolve();
        await Promise.resolve();
        expect(sent.length).toBe(beforeRestore + 1);
        expect(sent.at(-1)).toEqual({ sessionId: "s1", on: false });
        expect(env.visibilityListeners()).toBe(0);

        // Direct attached() chat switch while a rate-limited stopRetry is parked hidden detaches immediately
        env.setHidden(true);
        rejectNextStop = true;
        presence.typed("switching");
        presence.stopTyping();
        await Promise.resolve();
        await Promise.resolve();
        expect(timers.activeDelays()).toEqual([]);
        expect(env.visibilityListeners()).toBeGreaterThan(0);
        const beforeSwitch = sent.length;

        presence.attached("s2", { presence: { sessionId: "s2", participants: [] } });
        expect(env.visibilityListeners()).toBe(0);
        fakeNow += STOP_RETRY_MS + 100;
        env.setHidden(false);
        await Promise.resolve();
        await Promise.resolve();
        expect(sent.length).toBe(beforeSwitch);

        presence.detached();
        expect(env.visibilityListeners()).toBe(0);
      } finally {
        timers.restore();
        Date.now = origDateNow;
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "readFolderTrust hibernates timeout while hidden and resolves undefined once visible past deadline",
    async () => {
      const env = createDomEnv(true);
      const origDateNow = Date.now;
      let fakeNow = 30_000;
      Date.now = () => fakeNow;
      const timers = spyActiveTimers();
      try {
        const { readFolderTrust, readTrust, stricterTrust, keptAnswerDrawsCard } = await importWithDom(
          () => import("../src/agent-session/acpmux/folderTrust"),
        );

        expect(stricterTrust("trusted", "untrusted")).toBe("untrusted");
        expect(stricterTrust("unknown", "trusted")).toBe("unknown");
        expect(readTrust({ cwd: "/repo", level: "trusted", harnesses: { claude: "trusted" } })?.harnesses).toEqual({
          claude: "trusted",
        });
        expect(
          keptAnswerDrawsCard(
            JSON.stringify([{ cwd: "/repo", level: "trusted", decided: false, harnesses: { codex: "unknown" } }]),
            "/repo",
          ),
        ).toBe(true);

        let settled = false;
        const pending = readFolderTrust(
          {
            get: () => new Promise(() => {}),
            set: async () => undefined,
          },
          "/repo",
          100,
        ).then((val) => {
          settled = true;
          return val;
        });

        await Promise.resolve();
        await Promise.resolve();
        expect(timers.activeDelays()).toEqual([]);
        expect(settled).toBe(false);

        fakeNow += 500;
        env.setHidden(false);
        const result = await pending;
        expect(settled).toBe(true);
        expect(result).toBeUndefined();
        expect(env.visibilityListeners()).toBe(0);
      } finally {
        timers.restore();
        Date.now = origDateNow;
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "chatRowsTakenRetry default schedule hibernates while hidden and fires on visibility restore",
    async () => {
      const env = createDomEnv(true);
      const origDateNow = Date.now;
      let fakeNow = 40_000;
      Date.now = () => fakeNow;
      const timers = spyActiveTimers();
      try {
        const { chatRowsTakenRetry, resetChatRowsReceiver } = await importWithDom(
          () => import("../src/agent-session/acpmux/rows/receiver"),
        );
        let ran = 0;
        chatRowsTakenRetry.schedule(() => {
          ran += 1;
        }, 100);
        expect(env.visibilityListeners()).toBeGreaterThan(0);

        await Promise.resolve();
        await Promise.resolve();
        expect(timers.activeDelays()).toEqual([]);
        expect(ran).toBe(0);

        fakeNow += 250;
        env.setHidden(false);
        expect(ran).toBe(1);
        expect(env.visibilityListeners()).toBe(0);

        resetChatRowsReceiver();
      } finally {
        timers.restore();
        Date.now = origDateNow;
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "usageStats, switches, offerChoice, settings schema, and FeaturesView featureGroups preserve exact behavior",
    async () => {
      const env = createDomEnv(false);
      try {
        const { usageStatsOf, sameUsageStats, usageCost, usageShare, usageCallCost, usageTokens, byUsage } =
          await importWithDom(() => import("../src/agent-session/acpmux/usageStats"));
        const { setExperimentSwitches, experimentSwitchOn, experimentSwitchOff, subscribeExperimentSwitches } =
          await importWithDom(() => import("../src/experiments/switches"));
        const { offerDefaults, folderParts, offerPicks } = await importWithDom(
          () => import("../src/agent-session/acpmux/offer/offerChoice"),
        );
        const { schema, sections, rowsByKey, hostRowsByKey, rowsInSection, isSection } = await importWithDom(
          () => import("../src/pages/settings/schema"),
        );
        const { featureGroups } = await importWithDom(() => import("../src/pages/apps/FeaturesView"));

        // usageStats
        const raw = {
          launcher: "agent-cli",
          autocompact: "capped",
          autocompactCap: 200_000,
          contextTokens: 50_000,
          costUsd24h: 1.5,
          cacheReadShare24h: 0.9,
          updatedAt: 1234,
        };
        const first = usageStatsOf(raw)!;
        expect(sameUsageStats(raw, first)).toBe(first);
        expect(sameUsageStats({ ...raw, costUsd24h: 2.0 }, first)).not.toBe(first);
        expect(usageCost(125, "en-US")).toContain("125");
        expect(usageCost(1.5, "en-US")).toContain("1.50");
        expect(usageShare(0.5, "en-US")).toContain("50.0");
        expect(usageCallCost(0.004, "en-US")).toContain("0.004");
        expect(usageTokens(1200, "en-US")).toContain("1.2");
        expect(
          byUsage(
            [
              { sessionId: "b", usageStats: { autocompact: "unknown", costUsd24h: 1, updatedAt: 1 } },
              { sessionId: "a", usageStats: { autocompact: "unknown", costUsd24h: 2, updatedAt: 1 } },
              { sessionId: "c" },
            ],
            "cost",
          ).map((e) => e.sessionId),
        ).toEqual(["a", "b"]);

        // switches
        let switchEvents = 0;
        const unsub = subscribeExperimentSwitches(() => {
          switchEvents += 1;
        });
        setExperimentSwitches({ alpha: true, beta: false });
        expect(switchEvents).toBe(1);
        expect(experimentSwitchOn("alpha")).toBe(true);
        expect(experimentSwitchOff("beta")).toBe(true);
        setExperimentSwitches({ alpha: true, beta: false });
        expect(switchEvents).toBe(1);
        setExperimentSwitches({});
        expect(switchEvents).toBe(2);
        unsub();

        // offerChoice
        const defaults = offerDefaults(
          { harness: "h1", model: "m1" } as unknown as Parameters<typeof offerDefaults>[0],
          [
            {
              id: "h1",
              name: "Harness One",
              models: [
                { id: "m1", label: "Model One" },
                { id: "m2", label: "Model Two", unavailable: true },
              ],
            },
          ] as unknown as Parameters<typeof offerDefaults>[1],
        );
        expect(defaults.harness).toBe("h1");
        expect(defaults.harnesses?.[0]?.models[1]?.disabled).toBe(true);
        expect(folderParts("/tmp/demo///")).toEqual({ name: "demo", parent: "/tmp" });
        expect(offerPicks({ harness: "h1", effort: { configId: "e", value: "high" }, mode: "plan" })).toEqual({
          harness: "h1",
          effort: { configId: "e", value: "high" },
          mode: "plan",
        });

        // settings schema
        const firstSection = sections[0]!.id;
        expect(isSection(firstSection)).toBe(true);
        expect(isSection("__nonexistent__")).toBe(false);
        expect(rowsInSection(firstSection).length).toBeGreaterThanOrEqual(0);
        expect(hostRowsByKey.size).toBeGreaterThanOrEqual(rowsByKey.size);
        expect(rowsByKey.size).toBe(schema.rows.length);

        // featureGroups
        const sampleRows = [
          { id: "f1", key: "k1", group: "Labs", on: true, managed: false, title: { text: "Alpha", key: null } },
          { id: "f2", key: "k2", group: "Core", on: false, managed: false, title: { text: "Beta", key: null } },
        ] as unknown as Parameters<typeof featureGroups>[0];
        expect(featureGroups(sampleRows, "").map(([g]) => g)).toEqual(["Labs", "Core"]);
        expect(featureGroups(sampleRows, "beta core").map(([g]) => g)).toEqual(["Core"]);
      } finally {
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});
