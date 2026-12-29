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
  "HTMLElement",
  "Element",
  "Event",
  "CustomEvent",
  "MutationObserver",
];

function saveGlobals(keys: readonly string[]): Array<[string, boolean, unknown]> {
  const scope = globalThis as Record<string, unknown>;
  return keys.map((key) => [key, key in scope, scope[key]]);
}

function createDomEnv(initialHidden = false) {
  const saved = saveGlobals(DOM_KEYS);
  const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window as unknown as Window & typeof globalThis;
  const doc = dom.window.document;
  let hidden = initialHidden;
  let visListeners = 0;

  const origAdd = doc.addEventListener.bind(doc);
  const origRemove = doc.removeEventListener.bind(doc);
  doc.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
    if (type === "visibilitychange") visListeners += 1;
    return origAdd(type, listener, options as AddEventListenerOptions);
  }) as typeof doc.addEventListener;
  doc.removeEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
    if (type === "visibilitychange") visListeners = Math.max(0, visListeners - 1);
    return origRemove(type, listener, options as EventListenerOptions);
  }) as typeof doc.removeEventListener;

  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });
  Object.defineProperty(doc, "hidden", {
    configurable: true,
    get: () => hidden,
  });

  Object.assign(globalThis, {
    window: win,
    document: doc,
    navigator: win.navigator,
    Node: win.Node,
    HTMLElement: win.HTMLElement,
    Element: win.Element,
    Event: win.Event,
    CustomEvent: win.CustomEvent,
    MutationObserver: win.MutationObserver,
  });

  return {
    dom,
    saved,
    visibilityListeners: () => visListeners,
    setHidden(next: boolean) {
      hidden = next;
      doc.dispatchEvent(new win.Event("visibilitychange"));
    },
  };
}

describe("Webviews Runtime Perf Wave 13Z", () => {
  test(
    "dropPush.pushedDropPaths hibernates PUSH_WAIT_MS timer while hidden and settles on visibility restore past deadline",
    async () => {
      const env = createDomEnv(true);
      const origDateNow = Date.now;
      const origSetTimeout = globalThis.setTimeout;
      const origClearTimeout = globalThis.clearTimeout;
      let fakeNow = 50_000;
      let armedTimers = 0;
      const callbacks: Array<() => void> = [];
      Date.now = () => fakeNow;
      globalThis.setTimeout = ((fn: TimerHandler) => {
        armedTimers += 1;
        if (typeof fn === "function") callbacks.push(fn as () => void);
        return armedTimers as unknown as ReturnType<typeof setTimeout>;
      }) as unknown as typeof setTimeout;
      globalThis.clearTimeout = (() => {}) as typeof clearTimeout;
      try {
        const { clearPushedDrops, noteDomDrop, pushedDropPaths, PUSH_WAIT_MS } = await importWithDom(
          () => import("../src/agent-session/acpmux/composer/dropPush"),
        );
        clearPushedDrops();
        const file = new File(["hello"], "notes.txt");
        noteDomDrop([file]);

        let settled = false;
        const pending = pushedDropPaths([file], async () => undefined).then((res) => {
          settled = true;
          return res;
        });
        await Promise.resolve();
        await Promise.resolve();

        expect(armedTimers).toBe(0);
        expect(env.visibilityListeners()).toBeGreaterThan(0);
        expect(settled).toBe(false);

        fakeNow += PUSH_WAIT_MS + 50;
        env.setHidden(false);
        expect(callbacks.length).toBe(1);
        callbacks.shift()!();
        const result = await pending;
        expect(settled).toBe(true);
        expect(result).toBeUndefined();
        expect(env.visibilityListeners()).toBe(0);
        clearPushedDrops();
      } finally {
        globalThis.setTimeout = origSetTimeout;
        globalThis.clearTimeout = origClearTimeout;
        Date.now = origDateNow;
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "listEstimate.heightLook, AgentMark helpers, and whoElseCardModel.whatText preserve exact behavior",
    async () => {
      const env = createDomEnv(false);
      try {
        const { heightLook } = await importWithDom(() => import("../src/agent-session/acpmux/list/listEstimate"));
        const { knownMark, monogramOf } = await importWithDom(() => import("../src/agent-session/shared/AgentMark"));
        const { whatText } = await importWithDom(
          () => import("../src/agent-session/acpmux/conversation/whoElseCardModel"),
        );

        const lookKey = heightLook({
          look: {
            font: "sans",
            fontSize: 14,
            transcriptLook: { look: "clean", tokens: { z: "2", a: "1" } },
          },
          attachments: "inline",
          view: "verbose",
        });
        expect(lookKey).toContain("clean{a=1,z=2}:inline:verbose");

        expect(monogramOf("Grok bot")).toBe("GB");
        expect(monogramOf("  alpha_beta-gamma ")).toBe("AB");
        expect(monogramOf("   ")).toBe("?");
        expect(knownMark(undefined, "claude", "custom")).toBe("claude");
        expect(knownMark(undefined, "unknown-a", "unknown-b")).toBe("unknown-b");

        const t = (key: string, vars?: Record<string, string | number>) =>
          vars ? `${key}:${JSON.stringify(vars)}` : key;
        const summary = whatText(
          t as never,
          {
            sessionId: "s1",
            title: "Refactor parser",
            filesInCommon: 5,
            sameWorktree: true,
            sameBranch: false,
            topicWords: ["parser"],
            files: [
              { path: "/repo/a.ts", edited: true },
              { path: "/repo/b.ts", edited: false },
              { path: "/repo/c.ts", edited: true },
              { path: "/repo/d.ts", edited: false },
            ],
          } as never,
        );
        expect(summary).toContain('whoElse.edited:{"files":"a.ts, c.ts"}');
        expect(summary).toContain('whoElse.read:{"files":"b.ts"}');
        expect(summary).toContain('whoElse.more:{"count":"2"}');
        expect(summary).toContain("whoElse.sameWorktree");
        expect(summary).toContain("Refactor parser");
      } finally {
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});
