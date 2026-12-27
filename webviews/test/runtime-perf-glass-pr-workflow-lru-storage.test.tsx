import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import {
  knownSessionRef,
  resetSessionRefs,
  resolveSessionRef,
  setSessionRefResolver,
} from "../src/agent-session/acpmux/conversation/sessionRefs";
import { tradeGlyph } from "../src/agent-session/acpmux/conversation/thinkingGlyphSamples";
import { resolveThinkingLook, THINKING_GLYPH_KEY } from "../src/agent-session/acpmux/conversation/thinkingLook";
import { prIdentityKey } from "../src/agent-session/acpmux/header/pullRequestOps";
import { watchLaunchSettle } from "../src/agent-session/acpmux/launchSettle";
import { addSessionListHost, removeSessionListHost } from "../src/agent-session/acpmux/session-list/receiver";
import { workflowAgentKey } from "../src/agent-session/acpmux/summary/foldWorkflows";
import { choreographyDocKey } from "../src/apps/scene/choreographyDocKey";
import { resetDetails, setDetail } from "../src/pages/home-channels/presentation";
import { setAccountLabel } from "../src/pages/shared/accountLabels";
import { installPageHealth } from "../src/pages/shared/pageHealth";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";

function makeCountingStorage(): { store: Storage; sets: number; removes: number } {
  const map = new Map<string, string>();
  const box = { sets: 0, removes: 0 };
  const store: Storage = {
    get length() {
      return map.size;
    },
    clear() {
      map.clear();
    },
    getItem(key: string) {
      return map.get(key) ?? null;
    },
    key(index: number) {
      return Array.from(map.keys())[index] ?? null;
    },
    removeItem(key: string) {
      box.removes += 1;
      map.delete(key);
    },
    setItem(key: string, value: string) {
      box.sets += 1;
      map.set(key, String(value));
    },
  };
  return {
    store,
    get sets() {
      return box.sets;
    },
    get removes() {
      return box.removes;
    },
  };
}

const scope = globalThis as Record<string, unknown>;
const savedWindow = Object.getOwnPropertyDescriptor(globalThis, "window");
const savedDocument = Object.getOwnPropertyDescriptor(globalThis, "document");
const savedLocalStorage = Object.getOwnPropertyDescriptor(globalThis, "localStorage");

afterEach(() => {
  resetSessionRefs();
  if (savedWindow) Object.defineProperty(globalThis, "window", savedWindow);
  else delete scope.window;
  if (savedDocument) Object.defineProperty(globalThis, "document", savedDocument);
  else delete scope.document;
  if (savedLocalStorage) Object.defineProperty(globalThis, "localStorage", savedLocalStorage);
  else delete scope.localStorage;
});

describe("zero-JSON scalar keys and WeakMap-cached choreography keys", () => {
  test("prIdentityKey and workflowAgentKey are injective against delimiters and undefined", () => {
    expect(prIdentityKey("a|b", "u", 1, "sha")).not.toBe(prIdentityKey("a", "b|u", 1, "sha"));
    expect(prIdentityKey(undefined, "u", 1, undefined)).not.toBe(prIdentityKey("", "u", 1, ""));
    expect(prIdentityKey("s", "https://example.com/1", 1, "abc")).toBe(
      prIdentityKey("s", "https://example.com/1", 1, "abc"),
    );

    expect(workflowAgentKey("a:1", 2)).toBe(JSON.stringify(["a:1", 2]));
    expect(workflowAgentKey("node-1", 0)).toBe(JSON.stringify(["node-1", 0]));
    expect(workflowAgentKey('quote"slash\\id', 3)).toBe(JSON.stringify(['quote"slash\\id', 3]));
    expect(workflowAgentKey("node-1", Number.NaN)).toBe(JSON.stringify(["node-1", Number.NaN]));
  });

  test("choreographyDocKey and resolveThinkingLook memoize object serialization via WeakMap", () => {
    let serialized = 0;
    const doc = {
      version: 1,
      width: 4,
      height: 4,
      frames: [{ durationMs: 100, dots: [{ x: 0, y: 0 }] }],
      toJSON() {
        serialized += 1;
        return { version: 1, width: 4, height: 4, frames: this.frames };
      },
    };
    const k1 = choreographyDocKey(doc);
    const k2 = choreographyDocKey(doc);
    expect(k1).toBe(k2);
    expect(serialized).toBe(1);
    expect(choreographyDocKey(undefined)).toBe("null");
    expect(choreographyDocKey(null)).toBe("null");

    let glyphSerialized = 0;
    const glyphDoc = {
      ...tradeGlyph,
      toJSON() {
        glyphSerialized += 1;
        return tradeGlyph;
      },
    };
    const first = resolveThinkingLook({ [THINKING_GLYPH_KEY]: glyphDoc });
    const second = resolveThinkingLook({ [THINKING_GLYPH_KEY]: glyphDoc });
    expect(first.glyph).not.toBeNull();
    expect(first.glyphKey).toBe(second.glyphKey);
    expect(glyphSerialized).toBe(1);
    for (const bad of ["\uD800", "\uDFFF", "a\uD800b"]) {
      expect(workflowAgentKey(bad, 0)).toBe(JSON.stringify([bad, 0]));
    }
    expect(workflowAgentKey(null as unknown as string, 1)).toBe(JSON.stringify([null, 1]));
  });
});

describe("sessionRefs true LRU hit-promotion", () => {
  test("knownSessionRef and resolveSessionRef promote hits so hot refs survive MAX_KNOWN eviction", async () => {
    resetSessionRefs();
    setSessionRefResolver(async (query) => ({ session: { sessionId: `sid:${query}`, name: query } }));

    // Fill cache to MAX_KNOWN (2000) entries.
    for (let i = 0; i < 2000; i += 1) {
      await resolveSessionRef(`q-${i}`);
    }
    // Promote q-0 via knownSessionRef and q-1 via resolveSessionRef before inserting q-2000 & q-2001.
    expect(knownSessionRef("q-0")?.sessionId).toBe("sid:q-0");
    expect((await resolveSessionRef("q-1"))?.sessionId).toBe("sid:q-1");

    await resolveSessionRef("q-2000");
    await resolveSessionRef("q-2001");

    expect(knownSessionRef("q-0")?.sessionId).toBe("sid:q-0");
    expect(knownSessionRef("q-1")?.sessionId).toBe("sid:q-1");
    expect(knownSessionRef("q-2")).toBeUndefined();
    expect(knownSessionRef("q-3")).toBeUndefined();
  });
});

describe("parked-tab visibility in session-list receiver and launchSettle", () => {
  test("addSessionListHost notifies visible(false) when data-cmux-page-hidden is set on mount", () => {
    const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
    Object.defineProperty(globalThis, "document", { value: dom.window.document, configurable: true, writable: true });

    const seen: boolean[] = [];
    const host = {
      store: { commit() {} },
      visible(shown: boolean) {
        seen.push(shown);
      },
    };
    addSessionListHost(host as never, async () => undefined);
    try {
      expect(seen).toEqual([false]);
    } finally {
      removeSessionListHost(host as never);
      dom.window.close();
    }
  });

  test("watchLaunchSettle skips RAF loop when data-cmux-page-hidden is set", () => {
    const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
    const win = dom.window as unknown as Window & { __cmuxLaunchMeasured?: boolean };
    win.__cmuxLaunchMeasured = true;
    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
    let rafCalls = 0;
    win.requestAnimationFrame = () => {
      rafCalls += 1;
      return 1;
    };
    const stop = watchLaunchSettle(async () => undefined, "x-snap", dom.window.document);
    stop();
    expect(rafCalls).toBe(0);
    dom.window.close();
  });
});

describe("live storage write/remove-skip in pageHealth, accountLabels, and home-channels presentation", () => {
  test("home-channels setDetail and resetDetails skip absent legacy/main removeItem writes", () => {
    const mock = makeCountingStorage();
    Object.defineProperty(globalThis, "window", {
      value: { localStorage: mock.store },
      configurable: true,
      writable: true,
    });
    resetDetails();
    expect(mock.removes).toBe(0);
    setDetail("conv-1", "normal");
    expect(mock.sets).toBe(1);
    expect(mock.removes).toBe(0);
    setDetail("conv-1", "normal");
    expect(mock.sets).toBe(1);
    expect(mock.removes).toBe(0);
    resetDetails();
    resetDetails();
    expect(mock.removes).toBe(1);
  });

  test("accountLabels skips redundant removeItem when clearing after storage was already cleared", () => {
    const mock = makeCountingStorage();
    Object.defineProperty(globalThis, "window", {
      value: { localStorage: mock.store },
      configurable: true,
      writable: true,
    });
    setAccountLabel("acct-1", "Work");
    expect(mock.sets).toBe(1);
    mock.store.clear();
    setAccountLabel("acct-1", null);
    expect(mock.removes).toBe(0);
  });

  test("pageHealth skips redundant sessionStorage removeItem on initial empty state", () => {
    const dom = new JSDOM("<!doctype html><html><body></body></html>", {
      url: "https://cmux.agent/",
      pretendToBeVisual: true,
    });
    const mock = makeCountingStorage();
    Object.defineProperty(dom.window, "sessionStorage", { value: mock.store, configurable: true });
    const turns: Array<() => void> = [];
    (dom.window as unknown as Record<string, unknown>).setTimeout = (run: () => void) => {
      turns.push(run);
      return turns.length;
    };
    (dom.window as unknown as Record<string, unknown>).clearTimeout = () => {};
    const client = {
      call: async <R,>(): Promise<R> => null as R,
      handle: () => () => {},
    };
    installPageHealth(client, dom.window.document);
    try {
      for (const run of turns.splice(0)) run();
      dom.window.dispatchEvent(new dom.window.Event("pagehide"));
      expect(mock.removes).toBe(0);
      expect(mock.sets).toBe(0);
    } finally {
      dom.window.close();
    }
  });
});
