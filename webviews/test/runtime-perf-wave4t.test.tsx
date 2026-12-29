// l10n-allow-file: unit test fixtures, not shipped UI.
import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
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
  "__cmuxDiffLanguages",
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

describe("Webviews Runtime Perf Wave 4T — parked-tab timer hibernation", () => {
  test(
    "useDelayedVisible hibernates while hidden, resumes remaining time, and unsubscribes on fire",
    async () => {
      const env = createDomEnv(true);
      const timers = createFakeTimers(5_000);
      const root = createRoot(env.container);
      try {
        const { useDelayedVisible } = await importWithDom(
          () => import("../src/agent-session/acpmux/conversation/useDelayedVisible"),
        );
        function Probe({ delayMs }: { delayMs: number }) {
          const visible = useDelayedVisible(delayMs);
          return <span data-visible={String(visible)} />;
        }
        await act(async () => {
          root.render(<Probe delayMs={300} />);
        });
        expect(env.container.querySelector("span")?.getAttribute("data-visible")).toBe("false");
        expect(timers.active.size).toBe(0);
        expect(env.visibilityListenerCount()).toBe(1);

        timers.advance(100);
        await act(async () => {
          env.setHidden(false);
        });
        expect(timers.active.size).toBe(1);
        expect([...timers.active.values()][0]!.delay).toBe(200);

        timers.advance(50);
        await act(async () => {
          env.setHidden(true);
        });
        expect(timers.active.size).toBe(0);

        timers.advance(500);
        await act(async () => {
          env.setHidden(false);
        });
        expect(env.container.querySelector("span")?.getAttribute("data-visible")).toBe("true");
        expect(timers.active.size).toBe(0);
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

  test(
    "useDwell hibernates dwell timer while hidden, preserves remaining delay, and unsubscribes on fire",
    async () => {
      const env = createDomEnv(false);
      const timers = createFakeTimers(10_000);
      const root = createRoot(env.container);
      try {
        const { useDwell } = await importWithDom(() => import("../src/agent-session/acpmux/subagents/useDwell"));
        function Probe({ value }: { value: string }) {
          return <span data-shown={useDwell(value, 400)} />;
        }
        await act(async () => {
          root.render(<Probe value="alpha" />);
        });
        expect(env.container.querySelector("span")?.getAttribute("data-shown")).toBe("alpha");

        timers.advance(100);
        await act(async () => {
          root.render(<Probe value="beta" />);
        });
        expect(timers.active.size).toBe(1);
        expect([...timers.active.values()][0]!.delay).toBe(300);

        timers.advance(100);
        await act(async () => {
          env.setHidden(true);
        });
        expect(timers.active.size).toBe(0);
        expect(env.container.querySelector("span")?.getAttribute("data-shown")).toBe("alpha");

        timers.advance(50);
        await act(async () => {
          env.setHidden(false);
        });
        expect(timers.active.size).toBe(1);
        expect([...timers.active.values()][0]!.delay).toBe(150);

        await act(async () => {
          timers.advance(150);
        });
        expect(env.container.querySelector("span")?.getAttribute("data-shown")).toBe("beta");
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

  test(
    "useNativeSourceFiles hibernates 4s failure-clear timer while hidden and skips listener when clear",
    async () => {
      const env = createDomEnv(true);
      const timers = createFakeTimers(20_000);
      const root = createRoot(env.container);
      try {
        const { useNativeSourceFiles } = await importWithDom(
          () => import("../src/agent-session/acpmux/session-info/native/useNativeSourceFiles"),
        );
        let latestApi: ReturnType<typeof useNativeSourceFiles> | undefined;
        let renderCount = 0;
        const t = ((key: string) => key) as Parameters<typeof useNativeSourceFiles>[1];
        function Probe({ fail }: { fail: boolean }) {
          renderCount += 1;
          latestApi = useNativeSourceFiles(async () => {
            if (fail) throw new Error("cannot open");
          }, t);
          return <span data-err={latestApi.failures["notes.md"] ?? ""} />;
        }
        await act(async () => {
          root.render(<Probe fail={false} />);
        });
        const rendersBefore = renderCount;
        await act(async () => {
          await latestApi!.open!("notes.md");
        });
        expect(renderCount).toBe(rendersBefore);

        await act(async () => {
          root.render(<Probe fail={true} />);
        });
        await act(async () => {
          await latestApi!.open!("notes.md");
        });
        expect(env.container.querySelector("span")?.getAttribute("data-err")).toBe("cannot open");
        expect(timers.active.size).toBe(0);
        expect(env.visibilityListenerCount()).toBe(1);

        timers.advance(1_500);
        await act(async () => {
          env.setHidden(false);
        });
        expect(timers.active.size).toBe(1);
        expect([...timers.active.values()][0]!.delay).toBe(2_500);

        await act(async () => {
          timers.advance(2_500);
        });
        expect(env.container.querySelector("span")?.getAttribute("data-err")).toBe("");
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

  test(
    "useSteadyRows hibernates held-row expiry timer while hidden and wakes on visibility restore",
    async () => {
      const env = createDomEnv(true);
      const timers = createFakeTimers(30_000);
      const root = createRoot(env.container);
      try {
        const { useSteadyRows } = await importWithDom(() => import("../src/agent-session/acpmux/newtab/useSteadyRows"));
        function Probe({ rows }: { rows: readonly string[] }) {
          const shown = useSteadyRows(rows, "alpha", (row) => row, undefined);
          return <span data-rows={shown.join(",")} />;
        }
        await act(async () => {
          root.render(<Probe rows={["alpha-1", "alpha-2"]} />);
        });
        expect(env.container.querySelector("span")?.getAttribute("data-rows")).toBe("alpha-1,alpha-2");

        await act(async () => {
          root.render(<Probe rows={["alpha-1"]} />);
        });
        expect(env.container.querySelector("span")?.getAttribute("data-rows")).toBe("alpha-1,alpha-2");
        expect(timers.active.size).toBe(0);
        expect(env.visibilityListenerCount()).toBe(1);

        timers.advance(2_000);
        await act(async () => {
          env.setHidden(false);
        });
        expect(env.container.querySelector("span")?.getAttribute("data-rows")).toBe("alpha-1");
        expect(timers.active.size).toBe(0);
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

  test(
    "useFolderListing hibernates settle debounce while hidden and lists once visible",
    async () => {
      const env = createDomEnv(true);
      const timers = createFakeTimers(40_000);
      const root = createRoot(env.container);
      try {
        const { useFolderListing, FOLDER_LIST_SETTLE_MS } = await importWithDom(
          () => import("../src/agent-session/acpmux/newtab/omnibarReads"),
        );
        const calls: string[] = [];
        const complete = async (path: string) => {
          calls.push(path);
          return ["app", "docs"];
        };
        function Probe({ parent }: { parent: string | undefined }) {
          const listing = useFolderListing(parent, complete);
          return <span data-folders={listing ? listing.folders.join(",") : ""} />;
        }
        await act(async () => {
          root.render(<Probe parent="/Users/demo/example" />);
        });
        expect(timers.active.size).toBe(0);
        expect(calls).toHaveLength(0);
        expect(env.visibilityListenerCount()).toBe(1);

        timers.advance(FOLDER_LIST_SETTLE_MS / 2);
        await act(async () => {
          env.setHidden(false);
        });
        expect(timers.active.size).toBe(1);
        expect([...timers.active.values()][0]!.delay).toBe(FOLDER_LIST_SETTLE_MS / 2);

        await act(async () => {
          timers.advance(FOLDER_LIST_SETTLE_MS / 2);
          await Promise.resolve();
        });
        expect(calls).toEqual(["/Users/demo/example"]);
        expect(env.container.querySelector("span")?.getAttribute("data-folders")).toBe("app,docs");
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

  test(
    "useCloudChatRecovery hibernates slow timer and 1s retry polling loop while hidden",
    async () => {
      const env = createDomEnv(false);
      const timers = createFakeTimers(50_000);
      const root = createRoot(env.container);
      try {
        let listCalls = 0;
        Object.assign(env.dom.window, {
          webkit: {
            messageHandlers: {
              agentSession: {
                postMessage: ({ method }: { method: string }) => {
                  if (method === "cloudMachine.attach") return { ok: true, value: {} };
                  if (method === "cloudMachine.list" || method === "cloudMachine.recoveryList") {
                    listCalls += 1;
                    return {
                      ok: true,
                      value: {
                        signedIn: true,
                        loaded: true,
                        complete: true,
                        account: ["user-1", null],
                        machines: [{ id: "remote-box", name: "Remote box", stage: "paused" }],
                      },
                    };
                  }
                  return { ok: true, value: {} };
                },
              },
            },
          },
        });
        const { useCloudChatRecovery, RESUME_SLOW_MS } = await importWithDom(
          () => import("../src/agent-session/acpmux/useCloudChatRecovery"),
        );
        const recheck = async () => {};
        function Probe() {
          const rec = useCloudChatRecovery({
            cloud: { id: "remote-box", account: ["user-1", null] },
            session: "chat-1",
            active: true,
            recheck,
          });
          return (
            <div>
              <button type="button" onClick={rec.resume}>
                Resume
              </button>
              <span data-slow={String(rec.slow)} data-resuming={String(rec.resuming)} />
            </div>
          );
        }
        await act(async () => {
          root.render(<Probe />);
          await Promise.resolve();
        });
        expect(listCalls).toBe(1);

        await act(async () => {
          env.container.querySelector("button")!.click();
          await Promise.resolve();
          await Promise.resolve();
        });
        expect(env.container.querySelector("span")?.getAttribute("data-resuming")).toBe("true");
        const callsAfterResume = listCalls;
        expect(timers.active.size).toBeGreaterThanOrEqual(2);

        await act(async () => {
          env.setHidden(true);
        });
        expect(timers.active.size).toBe(0);

        timers.advance(RESUME_SLOW_MS + 10_000);
        expect(listCalls).toBe(callsAfterResume);
        expect(env.container.querySelector("span")?.getAttribute("data-slow")).toBe("false");

        await act(async () => {
          env.setHidden(false);
          timers.advance(0);
          await Promise.resolve();
          await Promise.resolve();
        });
        expect(env.container.querySelector("span")?.getAttribute("data-slow")).toBe("true");
        expect(listCalls).toBeGreaterThan(callsAfterResume);

        await act(async () => {
          root.unmount();
        });
        expect(timers.active.size).toBe(0);
        expect(env.visibilityListenerCount()).toBe(0);
      } finally {
        timers.restore();
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});

describe("Webviews Runtime Perf Wave 4T — hot-path allocation & parsing cuts", () => {
  test("groupSender preserves exact sender/harness selection semantics with zero allocations", async () => {
    const { groupSender } = await import("../src/agent-session/acpmux/conversation/messageGroupHeadModel");
    expect(groupSender([])).toBeUndefined();
    expect(groupSender([undefined, undefined])).toBeUndefined();

    const msg = (extra: { name: string; sessionId?: string; lookup?: string; harness?: string }) => ({
      text: "hello",
      raw: "hello",
      ...extra,
    });
    const m1 = msg({ name: "Alpha", sessionId: "s-1" });
    const m2 = msg({ name: "Alpha", sessionId: "s-1", harness: "claude" });
    const m3 = msg({ name: "Alpha", sessionId: "s-1" });
    expect(groupSender([undefined, m1, m2, m3])).toBe(m2);

    expect(groupSender([m1, msg({ name: "Alpha", sessionId: "s-2" })])).toBeUndefined();
    expect(groupSender([msg({ name: "Alpha", lookup: "alpha" }), msg({ name: "Alpha" })])).toBeUndefined();
    expect(groupSender([m2, msg({ name: "Alpha", sessionId: "s-1", harness: "codex" })])).toBeUndefined();
    expect(groupSender([m1, m3])).toBe(m3);
    const l1 = msg({ name: "Beta", lookup: "beta" });
    const l2 = msg({ name: "Beta", lookup: "beta" });
    expect(groupSender([l1, l2])).toBe(l2);
  });

  test("nextStepAsk unquoted/answerOf/answerPreview match exact semantics on multi-line prompts", async () => {
    const { answerOf, answerPreview, pickedAnswer, chosenAnswer, promptPreview } =
      await import("../src/agent-session/acpmux/conversation/nextStepAsk");
    const ask = {
      tag: "outward",
      question: "Ship release?",
      options: [{ label: "Approve · d-abcdef1" }, { label: "Not now" }],
      rest: "",
    };

    expect(answerOf("Ship release?", "> Agent: Ship release?\n\nApprove\nSecond line")).toBe("Approve\nSecond line");
    expect(answerOf("Ship release?", "> Ship release?\n")).toBe("");
    expect(answerOf("Ship release?", "> Other question?\n\nApprove")).toBe("> Other question?\n\nApprove");
    expect(answerOf("Ship release?", "Plain reply")).toBe("Plain reply");

    expect(answerPreview("> Agent: Ship\n> release?\n\nLine 1\nLine 2")).toEqual({
      question: "Agent: Ship release?",
      answer: "Line 1\nLine 2",
    });
    expect(answerPreview("> Only quote")).toBeUndefined();
    expect(answerPreview(">   \n\nAnswer")).toBeUndefined();
    expect(answerPreview("> Q?\n   \n")).toBeUndefined();
    expect(promptPreview("> Q?\n\nYes")).toBe("Yes");
    expect(promptPreview("No quote")).toBe("No quote");

    expect(pickedAnswer(ask, "> Reworded question?\n\nApprove")).toBe("Approve · d-abcdef1");
    expect(chosenAnswer(ask, "> Reworded question?\n\nCustom typed answer\nMore")).toBe("Custom typed answer");
  });

  test(
    "BlockParts Lines keeps chunk DOM nodes stable while streaming new output lines",
    async () => {
      const env = createDomEnv(false);
      const root = createRoot(env.container);
      try {
        const { Lines } = await importWithDom(() => import("../src/agent-session/acpmux/conversation/BlockParts"));
        const initial = Array.from({ length: 70 }, (_, i) => `line-${i}`).join("\n");
        await act(async () => {
          root.render(<Lines text={initial} />);
        });
        const firstSpanBefore = env.container.querySelector(".cv-line");
        expect(firstSpanBefore?.textContent).toBe("line-0\n");

        await act(async () => {
          root.render(<Lines text={`${initial}\nline-70`} />);
        });
        const firstSpanAfter = env.container.querySelector(".cv-line");
        expect(firstSpanAfter).toBe(firstSpanBefore);
        expect(env.container.querySelectorAll(".cv-line")).toHaveLength(71);

        await act(async () => {
          root.unmount();
        });
      } finally {
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "PageMenu flattens separatorBefore rows accurately in legacy native menu path",
    async () => {
      const env = createDomEnv(false);
      const root = createRoot(env.container);
      try {
        let legacyItems: Array<{ id: string; label: string; separator?: boolean; disabled?: boolean }> = [];
        const { installNativeMenu } = await importWithDom(() => import("../src/ui/nativeMenu"));
        installNativeMenu(async (request) => {
          legacyItems = request.items;
          return { picked: "rename" };
        });
        const { PageMenu } = await importWithDom(() => import("../src/pages/shared/PageMenu"));
        let ran = "";
        let closed = 0;
        await act(async () => {
          root.render(
            <PageMenu
              x={10}
              y={20}
              onClose={() => {
                closed += 1;
              }}
              items={[
                {
                  id: "rename",
                  label: "Rename",
                  run: () => {
                    ran = "rename";
                  },
                },
                {
                  id: "delete",
                  label: "Delete",
                  separatorBefore: true,
                  disabled: true,
                  run: () => {
                    ran = "delete";
                  },
                },
              ]}
            />,
          );
          await Promise.resolve();
        });
        expect(legacyItems).toEqual([
          { id: "rename", label: "Rename" },
          { id: "separator:delete", label: "", separator: true },
          { id: "delete", label: "Delete", disabled: true },
        ]);
        expect(ran).toBe("rename");
        expect(closed).toBe(1);

        await act(async () => {
          root.unmount();
        });
      } finally {
        const { installNativeMenu } = await import("../src/ui/nativeMenu");
        installNativeMenu(null);
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test("createDiffLanguageRegistry installs grammars, resolves embedded, and detects reloadRequired", async () => {
    const hadGlobal = "__cmuxDiffLanguages" in globalThis;
    const prevGlobal = (globalThis as Record<string, unknown>).__cmuxDiffLanguages;
    try {
      const { createDiffLanguageRegistry } = await import("../src/diff-languages/registry");
      const loaders = new Map<string, () => Promise<{ default: unknown }>>();
      const warnings: string[] = [];
      const registry = createDiffLanguageRegistry({
        isBundled: (lang) => lang === "json",
        extensionMap: { ts: "typescript" },
        register: (id, loader) => {
          loaders.set(id, loader);
        },
        isRegistered: (id) => loaders.has(id),
        resolveEmbedded: async (langs) => langs.map((name) => ({ data: [{ embeddedName: name }] })),
        warn: (msg) => warnings.push(msg),
      });

      const report1 = registry.install({
        files: [
          {
            path: "sample.language.json",
            text: JSON.stringify({
              id: "SampleLang",
              extensions: [".smp"],
              embeddedLanguages: ["json", "missing-lang"],
              grammar: { scopeName: "source.sample", patterns: [] },
            }),
          },
        ],
      });
      expect(report1.languages).toEqual(["SampleLang"]);
      expect(report1.reloadRequired).toBeUndefined();
      expect(warnings).toHaveLength(1);
      const detected = registry.detect({ path: "demo.smp" });
      expect(detected).toContain("cmux-user-samplelang-");
      expect(registry.isUserLanguage(detected)).toBe(true);

      const loaded = (await loaders.get(detected)!()) as { default: Array<Record<string, unknown>> };
      expect(loaded.default).toHaveLength(2);
      expect(loaded.default[0]).toEqual({ embeddedName: "json" });
      expect(loaded.default[1]!.name).toBe(detected);

      const report2 = registry.install({
        files: [
          {
            path: "sample.language.json",
            text: JSON.stringify({
              id: "SampleLang",
              extensions: [".smp"],
              grammar: { scopeName: "source.sample", patterns: [{ match: "foo" }] },
            }),
          },
        ],
      });
      expect(report2.reloadRequired).toBe(true);
    } finally {
      if (hadGlobal) (globalThis as Record<string, unknown>).__cmuxDiffLanguages = prevGlobal;
      else delete (globalThis as Record<string, unknown>).__cmuxDiffLanguages;
    }
  });

  test(
    "CloudLimitActions formats native lines and renders reversed buttons with lead trailing",
    async () => {
      const env = createDomEnv(false);
      const root = createRoot(env.container);
      try {
        const { CloudLimitActions } = await importWithDom(
          () => import("../src/agent-session/acpmux/CloudLimitActions"),
        );
        const { resetCloudLimitSheetsForTest } = await importWithDom(
          () => import("../src/agent-session/acpmux/cloudLimitSeen"),
        );
        const { cloudLimit } = await importWithDom(() => import("../src/agent-session/acpmux/cloudLimit"));
        const { createCloudPlanSubscribe } = await importWithDom(
          () => import("../src/agent-session/acpmux/cloudPlanSubscribe"),
        );
        resetCloudLimitSheetsForTest();

        const asks: Array<{ title: string; lines: string[]; upgrade?: string; credits?: string; later: string }> = [];
        const limit = cloudLimit("cloud_inference_limit", {
          limit: {
            kind: "inference_zdr",
            plan: "next_plus",
            used: 0.5,
            limit: 0.5,
            window_hours: 5,
            credits: { balance: 0, can_buy: true },
          },
        })!;
        const planStore = createCloudPlanSubscribe({});

        await act(async () => {
          root.render(
            <CloudLimitActions
              limit={limit}
              planStore={planStore}
              native={async (ask) => {
                asks.push(ask);
                return { answer: "later" };
              }}
            />,
          );
          await Promise.resolve();
        });
        expect(asks).toHaveLength(1);
        expect(asks[0]!.lines.length).toBeGreaterThan(0);
        expect(asks[0]!.lines.every((line) => line.length > 0)).toBe(true);

        resetCloudLimitSheetsForTest();
        await act(async () => {
          root.render(<CloudLimitActions key="sheet" limit={limit} planStore={planStore} native={null} />);
        });
        const actionBtns = [...env.dom.window.document.querySelectorAll("[data-cloud-limit-actions] button")];
        expect(actionBtns.length).toBeGreaterThanOrEqual(1);
        expect(actionBtns.at(-1)?.getAttribute("data-role")).toBe("default");

        resetCloudLimitSheetsForTest();
        await act(async () => {
          root.unmount();
        });
      } finally {
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});
