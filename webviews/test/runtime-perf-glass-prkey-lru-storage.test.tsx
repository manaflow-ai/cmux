import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { forgetCopy } from "../src/agent-session/acpmux/composer/composerCopy";
import { cardPhase, setCardPhase } from "../src/agent-session/acpmux/conversation/githubConnect";
import { setThreadRead, threadRead } from "../src/agent-session/acpmux/conversation/inboxThreadRead";
import { TurnWindowCursors } from "../src/agent-session/acpmux/direct/turnWindow";
import { writeLastKind } from "../src/agent-session/acpmux/header/headerTrio";
import { saveDock } from "../src/agent-session/acpmux/liveFrames/dockState";
import { writeBootChromeCache } from "../src/agent-session/acpmux/newtab/bootChromeCache";
import { readSteerLog, recordSteer } from "../src/agent-session/acpmux/steerQueue/log";
import { pullRequestRowKey } from "../src/agent-session/acpmux/summary/transcriptPullRequests";
import { GuestPrompts } from "../src/agent-session/guest/guestPrompts";
import { createGlassHost, type GlassHostWindow } from "../src/glass-host";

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

const origLocalStorage = Object.getOwnPropertyDescriptor(globalThis, "localStorage");

afterEach(() => {
  if (origLocalStorage) Object.defineProperty(globalThis, "localStorage", origLocalStorage);
  else delete (globalThis as Record<string, unknown>).localStorage;
});

describe("glass-host parked-tab rAF suppression", () => {
  test("does not schedule follow-up rAF frames while data-cmux-page-hidden is set", async () => {
    const dom = new JSDOM("<!doctype html><html><body><div id='g'></div></body></html>", {
      url: "http://localhost/",
      pretendToBeVisual: true,
    });
    const doc = dom.window.document;
    doc.documentElement.setAttribute("data-cmux-page-hidden", "");
    let rafs = 0;
    dom.window.requestAnimationFrame = () => {
      rafs += 1;
      return rafs;
    };
    dom.window.cancelAnimationFrame = () => {};
    const el = doc.getElementById("g")!;
    el.getBoundingClientRect = () =>
      ({
        left: 10,
        top: 20,
        right: 110,
        bottom: 80,
        width: 100,
        height: 60,
        x: 10,
        y: 20,
        toJSON: () => ({}),
      }) as DOMRect;

    const host = createGlassHost({
      view: dom.window as unknown as GlassHostWindow,
      transport: () => Promise.resolve(),
      applies: () => true,
    });
    host.attach(el);
    await Promise.resolve();
    expect(rafs).toBe(0);

    // Unparking resumes tracking via rAF
    doc.documentElement.removeAttribute("data-cmux-page-hidden");
    await Promise.resolve();
    expect(rafs).toBeGreaterThan(0);
    host.destroy();
  });
});

describe("pullRequestRowKey scalar fingerprint", () => {
  test("distinguishes streaming vs settled and different PR titles with delimiters", () => {
    const a = {
      id: "r1",
      version: 1,
      at: 1,
      kind: "assistant" as const,
      streaming: true,
      text: "Opened https://github.com/acme/repo/pull/42",
    };
    const b = { ...a, streaming: false };
    const c = {
      id: "r2",
      version: 1,
      at: 2,
      kind: "assistant" as const,
      streaming: false,
      text: "Opened https://github.com/acme/repo/pull/43",
    };
    expect(pullRequestRowKey(a, true)).not.toBe(pullRequestRowKey(b, true));
    expect(pullRequestRowKey(b, true)).not.toBe(pullRequestRowKey(c, true));
    expect(pullRequestRowKey(b, true)).toBe(pullRequestRowKey({ ...b }, true));
  });
});

describe("LRU hit-promotion for inboxThreadRead, githubConnect, and TurnWindowCursors", () => {
  test("TurnWindowCursors refreshes cursor recency on before() hit", () => {
    const cursors = new TurnWindowCursors();
    cursors.note("s", 1, "c1");
    for (let i = 2; i <= 8; i += 1) cursors.note("s", i, `c${i}`);
    // Promote seq 1 to MRU
    expect(cursors.before("s", 1)).toBe("c1");
    // Adding seq 9 evicts seq 2, not seq 1
    cursors.note("s", 9, "c9");
    expect(cursors.before("s", 1)).toBe("c1");
    expect(cursors.before("s", 2)).toBe("w1.2");
  });

  test("githubConnect cardPhase refreshes entry recency on read", () => {
    setCardPhase("hot-card", { kind: "waiting", left: false });
    for (let i = 0; i < 63; i += 1) setCardPhase(`fill-card-${i}`, { kind: "opening" });
    expect(cardPhase("hot-card")).toEqual({ kind: "waiting", left: false });
    setCardPhase("overflow-card", { kind: "continuing" });
    expect(cardPhase("hot-card")).toEqual({ kind: "waiting", left: false });
    expect(cardPhase("fill-card-0")).toEqual({ kind: "idle" });
  });

  test("inboxThreadRead promotes hit on threadRead()", () => {
    const msgs = [{ id: "m1", from: "a", text: "hi", at: 1 }] as unknown as NonNullable<ReturnType<typeof threadRead>>;
    setThreadRead("s1", "hot", "p1", msgs);
    for (let i = 0; i < 127; i += 1) setThreadRead("s1", `line-${i}`, "p1", null);
    expect(threadRead("s1", "hot", "p1")).toBe(msgs);
    setThreadRead("s1", "overflow", "p1", null);
    expect(threadRead("s1", "hot", "p1")).toBe(msgs);
    expect(threadRead("s1", "line-0", "p1")).toBeUndefined();
  });
});

describe("live storage write/remove-skip and safe localStorage reads", () => {
  test("bootChromeCache skips identical writes and recovers after external clear()", () => {
    const mock = makeCountingStorage();
    const fakeWin = { localStorage: mock.store } as unknown as Window;
    writeBootChromeCache({ placeholder: "Ask anything" }, fakeWin);
    expect(mock.sets).toBe(1);
    writeBootChromeCache({ placeholder: "Ask anything" }, fakeWin);
    expect(mock.sets).toBe(1);

    mock.store.clear();
    writeBootChromeCache({ placeholder: "Ask anything" }, fakeWin);
    expect(mock.sets).toBe(2);
  });

  test("readSteerLog and recordSteer survive throwing localStorage getter", () => {
    Object.defineProperty(globalThis, "localStorage", {
      configurable: true,
      get() {
        throw new Error("SecurityError");
      },
    });
    expect(readSteerLog()).toEqual([]);
    const out = recordSteer([], { sessionId: "s1", act: "steer", at: 100 });
    expect(out).toHaveLength(1);
  });

  test("headerTrio, dockState, composerCopy, and GuestPromptStore skip redundant writes/removes", () => {
    const mock = makeCountingStorage();
    writeLastKind("terminal", mock.store);
    writeLastKind("terminal", mock.store);
    expect(mock.sets).toBe(1);

    saveDock("p1", { x: 1, y: 2, width: 300, height: 400, mode: "open" }, mock.store);
    saveDock("p1", { x: 1, y: 2, width: 300, height: 400, mode: "open" }, mock.store);
    expect(mock.sets).toBe(2);

    forgetCopy(mock.store);
    expect(mock.removes).toBe(0);

    const guest = new GuestPrompts("share-1", mock.store);
    guest.keepDraft("");
    expect(mock.removes).toBe(0);
    guest.keepDraft("hello");
    guest.keepDraft("hello");
    expect(mock.sets).toBe(3);
    guest.keepDraft("");
    guest.keepDraft("");
    expect(mock.removes).toBe(1);
  });
});
