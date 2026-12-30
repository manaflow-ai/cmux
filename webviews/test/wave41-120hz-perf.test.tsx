// l10n-allow-file: unit test fixtures for Wave 41 120Hz + CPU/RAM optimizations.
import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  Event: dom.window.Event,
  StorageEvent: dom.window.StorageEvent,
  MutationObserver: dom.window.MutationObserver,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  addEventListener: dom.window.addEventListener.bind(dom.window),
  removeEventListener: dom.window.removeEventListener.bind(dom.window),
  dispatchEvent: dom.window.dispatchEvent.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const { createStringLru, MAX_CACHED_JSON_LENGTH } =
  await import("../src/agent-session/acpmux/conversation/jsonParseCache");
const { acpmuxMcpSendCall } = await import("../src/agent-session/acpmux/conversation/acpmuxMcpSends");
const { agentCall } = await import("../src/agent-session/acpmux/conversation/agentCalls");
const { notDeliveredReason } = await import("../src/agent-session/acpmux/conversation/agentMessages");
const { toolArtifacts } = await import("../src/agent-session/acpmux/conversation/artifactWrites");
const { readAnswer } = await import("../src/agent-session/acpmux/conversation/cmuxExec");
const { chartBox } = await import("../src/agent-session/acpmux/conversation/chartBox");
const { chartSpec } = await import("../src/agent-session/acpmux/conversation/chartSpec");
const { approvedPlanClosed, rememberApprovedPlanClosed } = await import("../src/agent-session/acpmux/approvedPlan");
const { clearCloudLastPick, cloudLastPick, rememberCloudPick } =
  await import("../src/agent-session/acpmux/cloudLastPick");
const { savedProjectCloudOptions, saveProjectCloudOptions } =
  await import("../src/agent-session/acpmux/cloudOptions/chatCloudOptions");
const { forgetAddedRepos, readAddedRepos, rememberAddedRepo } = await import("../src/agent-session/acpmux/addedRepos");
const { loadRecents, rememberCombo } = await import("../src/agent-session/acpmux/composerPickerModel");
const { CloudInferenceStore } = await import("../src/agent-session/acpmux/cloudV2Inference");
const { CLOUD_INCLUDED_KEPT_KEY, keepCloudIncluded } = await import("../src/agent-session/acpmux/cloudIncludedKept");
const { customizeRunState, dispatchCustomizeRun, resetCustomizeRunsForTest, subscribeCustomizeRun } =
  await import("../src/agent-session/acpmux/conversation/customizeRun");
const { fieldGrowth } = await import("../src/agent-session/acpmux/composer/fieldGrowth");
const { setExperimentSwitches } = await import("../src/experiments/switches");

const savedLocalStorage = scope.localStorage;

function makeMockStorage() {
  const store = new Map<string, string>();
  const mock: Storage = {
    get length() {
      return store.size;
    },
    clear: () => store.clear(),
    getItem: (key: string) => store.get(key) ?? null,
    key: (index: number) => [...store.keys()][index] ?? null,
    removeItem: (key: string) => {
      store.delete(key);
    },
    setItem: (key: string, value: string) => {
      store.set(key, value);
    },
  };
  return { store, mock };
}

afterEach(() => {
  scope.localStorage = savedLocalStorage;
  setExperimentSwitches({});
  clearCloudLastPick();
  forgetAddedRepos();
  resetCustomizeRunsForTest();
});

afterAll(async () => {
  scope.localStorage = savedLocalStorage;
  await teardownDom(saved, { window: dom.window, scope });
});

describe("Wave 41: streaming JSON LRU caches, localStorage memoization, shared storage & scoped observers", () => {
  test("createStringLru enforces LRU eviction and skips oversized payloads", () => {
    const cache = createStringLru<number>(2, 16);
    let calls = 0;
    const compute = (k: string) => {
      calls += 1;
      return k.length;
    };
    expect(cache.getOrCompute("a", compute)).toBe(1);
    expect(cache.getOrCompute("bb", compute)).toBe(2);
    // Touch "a" so "bb" becomes oldest.
    expect(cache.getOrCompute("a", compute)).toBe(1);
    expect(calls).toBe(2);
    // Inserting "ccc" evicts "bb" and retains "a".
    expect(cache.getOrCompute("ccc", compute)).toBe(3);
    expect(cache.size).toBe(2);
    expect(cache.getOrCompute("a", compute)).toBe(1);
    expect(calls).toBe(3);
    expect(cache.getOrCompute("bb", compute)).toBe(2);
    expect(calls).toBe(4);
    // Oversized key bypasses cache without pinning memory.
    const big = "x".repeat(MAX_CACHED_JSON_LENGTH + 1);
    expect(cache.getOrCompute(big, compute)).toBe(big.length);
    expect(cache.size).toBe(2);
  });

  test("streaming tool-call and chart parsers reuse LRU results across cloned tool snapshots", () => {
    const sendSummary = JSON.stringify({ to: "worker-1", text: "status update" });
    const callSummary = JSON.stringify({ prompt: "inspect perf", subagent_type: "research", description: "Audit" });
    const failedOutput = JSON.stringify({ error: "agent is stopped" });
    const artifactSummary = JSON.stringify({
      file_path: "/tmp/report.html",
      content: "<!doctype html><html><body>hi</body></html>",
    });
    const execOutput = JSON.stringify({ ok: true, result: { rows: 3 }, call_log: [{ name: "git.status", ok: true }] });
    const vegaSpec = JSON.stringify({ width: 300, height: 180 });
    const chartSrc = JSON.stringify({
      type: "bar",
      data: [
        { name: "A", value: 10 },
        { name: "B", value: 20 },
      ],
    });

    // Warm each cache once.
    expect(acpmuxMcpSendCall({ title: "acpmux_send", inputSummary: sendSummary } as never)?.tool).toBe("acpmux_send");
    expect(agentCall({ title: "Agent", inputSummary: callSummary, status: "completed" } as never)?.prompt).toBe(
      "inspect perf",
    );
    expect(notDeliveredReason({ output: failedOutput })).toBe("stopped");
    expect(
      toolArtifacts({ title: "Write", kind: "edit", status: "completed", inputSummary: artifactSummary } as never)
        .length,
    ).toBe(1);
    expect(readAnswer(execOutput)?.exact).toBe(true);
    const box1 = chartBox(vegaSpec);
    expect(box1).toEqual({ width: 356, height: 232 });
    // Mutating returned chartBox object must not corrupt cached dimensions.
    box1!.width = 9999;
    expect(chartBox(vegaSpec)).toEqual({ width: 356, height: 232 });
    const spec1 = chartSpec(chartSrc);
    expect(spec1).toBeDefined();

    let parseCalls = 0;
    const origParse = JSON.parse;
    JSON.parse = ((...args: Parameters<typeof JSON.parse>) => {
      parseCalls += 1;
      return origParse(...args);
    }) as typeof JSON.parse;
    try {
      for (let i = 0; i < 20; i += 1) {
        // Fresh object identities every iteration (simulating streaming snapshot clones).
        expect(acpmuxMcpSendCall({ title: "acpmux_send", inputSummary: sendSummary } as never)?.tool).toBe(
          "acpmux_send",
        );
        expect(agentCall({ title: "Agent", inputSummary: callSummary, status: "completed" } as never)?.prompt).toBe(
          "inspect perf",
        );
        expect(notDeliveredReason({ output: failedOutput })).toBe("stopped");
        expect(
          toolArtifacts({ title: "Write", kind: "edit", status: "completed", inputSummary: artifactSummary } as never)
            .length,
        ).toBe(1);
        expect(readAnswer(execOutput)?.exact).toBe(true);
        expect(chartBox(vegaSpec)).toEqual({ width: 356, height: 232 });
        expect(chartSpec(chartSrc)).toBe(spec1);
      }
      expect(parseCalls).toBe(0);
    } finally {
      JSON.parse = origParse;
    }
  });

  test("approvedPlan, cloudLastPick, chatCloudOptions, addedRepos, and composerPickerModel memoize localStorage JSON.parse", () => {
    const { store, mock } = makeMockStorage();
    scope.localStorage = mock;

    rememberApprovedPlanClosed("chat-1:perm-1");
    rememberCloudPick({ harness: "claude", model: "opus", effort: "high" }, () => Promise.resolve());
    saveProjectCloudOptions("manaflow-ai/cmux", { size: "large", environment: "env-1" });
    rememberAddedRepo({ fullName: "manaflow-ai/cmux", private: true }, 1000);
    rememberCombo([], { harness: "claude", model: "opus" });

    // Prime read caches once after writes that clear cache.
    expect(approvedPlanClosed("chat-1:perm-1")).toBe(true);
    expect(cloudLastPick()?.model).toBe("opus");
    expect(savedProjectCloudOptions("manaflow-ai/cmux").size).toBe("large");
    expect(readAddedRepos()[0]?.fullName).toBe("manaflow-ai/cmux");
    expect(loadRecents()[0]?.model).toBe("opus");

    let parseCalls = 0;
    const origParse = JSON.parse;
    JSON.parse = ((...args: Parameters<typeof JSON.parse>) => {
      parseCalls += 1;
      return origParse(...args);
    }) as typeof JSON.parse;
    try {
      for (let i = 0; i < 20; i += 1) {
        expect(approvedPlanClosed("chat-1:perm-1")).toBe(true);
        expect(approvedPlanClosed("chat-1:perm-missing")).toBe(false);
        expect(cloudLastPick()?.model).toBe("opus");
        expect(savedProjectCloudOptions("manaflow-ai/cmux").size).toBe("large");
        const repos = readAddedRepos();
        expect(repos[0]?.fullName).toBe("manaflow-ai/cmux");
        // Mutating returned array/item must not corrupt cache.
        repos[0]!.fullName = "mutated/repo";
        repos.push({ fullName: "extra/repo", private: false, at: 9999 });
        const recents = loadRecents();
        expect(recents.length).toBe(1);
        recents.pop();
      }
      expect(parseCalls).toBe(0);

      // External localStorage writes invalidate each cache immediately.
      store.set("cmux.agentPane.approvedPlanClosed", JSON.stringify(["chat-2:perm-2"]));
      expect(approvedPlanClosed("chat-1:perm-1")).toBe(false);
      expect(approvedPlanClosed("chat-2:perm-2")).toBe(true);
      expect(parseCalls).toBe(1);

      store.set(
        "cmux.acpmux.cloudLastPick",
        JSON.stringify({ pick: { harness: "codex", model: "gpt-5" }, picked: true }),
      );
      expect(cloudLastPick()?.harness).toBe("codex");
      expect(parseCalls).toBe(2);
    } finally {
      JSON.parse = origParse;
    }
  });

  test("CloudInferenceStore shares 1 window storage listener across instances and caches lastKept() parses", () => {
    const { mock } = makeMockStorage();
    scope.localStorage = mock;

    let storageAdds = 0;
    let storageRemoves = 0;
    const origAdd = scope.addEventListener as typeof dom.window.addEventListener;
    const origRemove = scope.removeEventListener as typeof dom.window.removeEventListener;
    scope.addEventListener = (type: string, listener: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "storage") storageAdds += 1;
      return origAdd(type, listener, opts as AddEventListenerOptions);
    };
    scope.removeEventListener = (type: string, listener: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "storage") storageRemoves += 1;
      return origRemove(type, listener, opts as AddEventListenerOptions);
    };

    const bridge = { ask: () => Promise.resolve({}), ticket: () => Promise.resolve(undefined) };
    const instances = Array.from({ length: 5 }, () => new CloudInferenceStore().keepAcrossPages());
    try {
      for (const inst of instances) inst.connect(bridge);
      expect(storageAdds).toBe(1);

      const keptTiers = {
        state: "ready",
        zdr: { status: "available", models: [{ id: "opus", name: "Opus", provider: "anthropic" }] },
      };
      const keptPayload = JSON.stringify(keptTiers);
      keepCloudIncluded(keptTiers);

      let parseCalls = 0;
      const origParse = JSON.parse;
      JSON.parse = ((...args: Parameters<typeof JSON.parse>) => {
        parseCalls += 1;
        return origParse(...args);
      }) as typeof JSON.parse;
      try {
        dom.window.dispatchEvent(
          new dom.window.StorageEvent("storage", { key: CLOUD_INCLUDED_KEPT_KEY, newValue: keptPayload }),
        );
        // 5 followers all read lastKept() on the same storage event -> only 1 JSON.parse total!
        expect(parseCalls).toBe(1);
      } finally {
        JSON.parse = origParse;
      }

      for (const inst of instances) inst.connect(undefined);
      expect(storageRemoves).toBe(1);
    } finally {
      scope.addEventListener = origAdd;
      scope.removeEventListener = origRemove;
    }
  });

  test("CloudInferenceStore lastKept respects live particleInferenceRelease flag flips without re-parsing", () => {
    const { mock } = makeMockStorage();
    scope.localStorage = mock;
    const keptTiers = {
      state: "ready",
      zdr: { status: "available", models: [{ id: "opus", name: "Opus", provider: "anthropic" }] },
    };
    keepCloudIncluded(keptTiers);

    // 1. Read while release flag is off -> undefined, but raw JSON is parsed and cached.
    setExperimentSwitches({ particleInferenceRelease: false });
    const storeOff = new CloudInferenceStore().keepAcrossPages();
    expect(storeOff.get()).toBeUndefined();

    // 2. Turn flag on and read the exact same JSON -> must return valid tiers with 0 extra JSON.parse calls.
    setExperimentSwitches({ particleInferenceRelease: true });
    let parseCalls = 0;
    const origParse = JSON.parse;
    JSON.parse = ((...args: Parameters<typeof JSON.parse>) => {
      parseCalls += 1;
      return origParse(...args);
    }) as typeof JSON.parse;
    try {
      const storeOn = new CloudInferenceStore().keepAcrossPages();
      expect(storeOn.get()?.state).toBe("ready");
      expect(parseCalls).toBe(0);
    } finally {
      JSON.parse = origParse;
    }
  });

  test("customizeRun bounds memoryRuns in LRU order while preserving active/running keys", () => {
    const { mock } = makeMockStorage();
    scope.localStorage = mock;
    const run = { customize: "try" as const, target: "pr:1" };

    // Mark key-running as in-flight and key-watched as subscribed.
    dispatchCustomizeRun("key-running", { type: "start", run });
    dispatchCustomizeRun("key-watched", { type: "start", run });
    dispatchCustomizeRun("key-watched", { type: "done", run, ok: false, output: "failed" });
    const unsub = subscribeCustomizeRun(() => {}, "key-watched");

    try {
      // Flood > 220 transient failed runs (not persisted in localStorage).
      for (let i = 0; i < 220; i += 1) {
        const key = `transient-${i}`;
        dispatchCustomizeRun(key, { type: "start", run });
        dispatchCustomizeRun(key, { type: "done", run, ok: false, output: `err-${i}` });
      }
      // Running and subscribed entries are preserved; oldest transient-0 was evicted back to idle.
      expect(customizeRunState("key-running").phase).toBe("running");
      expect(customizeRunState("key-watched").failed).toBe(true);
      expect(customizeRunState("transient-219").failed).toBe(true);
      expect(customizeRunState("transient-0").failed).toBe(false);
    } finally {
      unsub();
    }
  });

  test("fieldGrowth scopes tile MutationObserver to attachment tiles instead of view.dom", async () => {
    const scroller = dom.window.document.createElement("div");
    scroller.className = "acpmux-md-field";
    const editorDom = dom.window.document.createElement("div");
    const paragraph = dom.window.document.createElement("p");
    const tile = dom.window.document.createElement("span");
    tile.setAttribute("data-inline-attachment", "1");
    editorDom.append(paragraph, tile);
    scroller.append(editorDom);
    dom.window.document.body.append(scroller);

    const observedNodes: Node[] = [];
    let callbackRuns = 0;
    const OrigMO = scope.MutationObserver as typeof MutationObserver;
    const OrigRO = scope.ResizeObserver;

    class TrackingRO {
      observe() {}
      unobserve() {}
      disconnect() {}
    }
    class TrackingMO {
      private inner: MutationObserver;
      constructor(cb: MutationCallback) {
        this.inner = new OrigMO((records, observer) => {
          callbackRuns += 1;
          cb(records, observer);
        });
      }
      observe(target: Node, opts?: MutationObserverInit) {
        observedNodes.push(target);
        this.inner.observe(target, opts);
      }
      disconnect() {
        this.inner.disconnect();
      }
      takeRecords() {
        return this.inner.takeRecords();
      }
    }

    scope.MutationObserver = TrackingMO;
    scope.ResizeObserver = TrackingRO;
    try {
      const plugin = fieldGrowth(() => false);
      const docA = { eq: (other: unknown) => other === docA };
      const docB = { eq: (other: unknown) => other === docB };
      const mockView = { dom: editorDom, state: { doc: docA } } as never;
      const handle = plugin.spec.view!(mockView);
      handle.update?.({ dom: editorDom, state: { doc: docB } } as never, { doc: docA } as never);

      // MutationObserver is attached strictly to the tile, NEVER to editorDom.
      expect(observedNodes).toContain(tile);
      expect(observedNodes).not.toContain(editorDom);

      // Typing mutations outside the tile produce 0 MutationObserver callbacks.
      paragraph.textContent = "typing at 120Hz";
      paragraph.setAttribute("data-typing", "1");
      await Promise.resolve();
      expect(callbackRuns).toBe(0);

      // Mutations inside the tile still wake tileDrew.
      tile.setAttribute("data-loaded", "1");
      await Promise.resolve();
      expect(callbackRuns).toBe(1);

      handle.destroy?.();
    } finally {
      scope.MutationObserver = OrigMO;
      scope.ResizeObserver = OrigRO;
      scroller.remove();
    }
  });
});
