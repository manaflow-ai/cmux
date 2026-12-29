import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import {
  answerState,
  resetAnswerClaims,
  setAnswerState,
  subscribeAnswers,
} from "../src/agent-session/acpmux/conversation/waitingAskStore";
import {
  notifyDisclosure,
  resetPageSpaces,
  subscribeDisclosure,
} from "../src/agent-session/acpmux/conversation/disclosureStore";
import { createRowsStore, sameShallowList } from "../src/agent-session/acpmux/pane/rowsStore";
import { liveSummary, usageOnly } from "../src/agent-session/acpmux/liveSummary";
import {
  newChatModeFor,
  rememberNewChatMode,
  resetNewChatModesForTests,
  seedNewChatModes,
  subscribeNewChatModes,
} from "../src/agent-session/acpmux/newChatMode";
import { lastHarnessOf, lastPick, seedLastPicks } from "../src/agent-session/acpmux/lastPick";
import { createViewerAnnotationStore, type ViewerAnnotation } from "../src/annotations/viewerAnnotationStore";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";

function makeMemoryStorage(): Storage {
  const map = new Map<string, string>();
  return {
    get length() {
      return map.size;
    },
    clear() {
      map.clear();
    },
    getItem(key: string) {
      return map.has(key) ? map.get(key)! : null;
    },
    key(index: number) {
      return [...map.keys()][index] ?? null;
    },
    removeItem(key: string) {
      map.delete(key);
    },
    setItem(key: string, value: string) {
      map.set(key, String(value));
    },
  };
}

describe("Wave 113 120Hz perf optimizations", () => {
  const prevStorageDesc = Object.getOwnPropertyDescriptor(globalThis, "localStorage");

  beforeEach(() => {
    const store = makeMemoryStorage();
    Object.defineProperty(globalThis, "localStorage", {
      value: store,
      configurable: true,
      writable: true,
    });
    resetAnswerClaims();
    resetPageSpaces();
    resetNewChatModesForTests();
    liveSummary.clear();
  });

  afterEach(() => {
    resetAnswerClaims();
    resetPageSpaces();
    resetNewChatModesForTests();
    liveSummary.clear();
    if (prevStorageDesc) {
      Object.defineProperty(globalThis, "localStorage", prevStorageDesc);
    }
  });

  test("waitingAskStore: COW global and keyed listener snapshots", () => {
    let globalCalls = 0;
    let keyedCalls = 0;
    const unsubG = subscribeAnswers(() => {
      globalCalls += 1;
    });
    const unsubK = subscribeAnswers(() => {
      keyedCalls += 1;
    }, "k1");

    setAnswerState("k1", { sending: "Yes" });
    expect(globalCalls).toBe(1);
    expect(keyedCalls).toBe(1);
    expect(answerState("k1")).toEqual({ sending: "Yes" });

    setAnswerState("k2", { sent: "No" });
    expect(globalCalls).toBe(2);
    expect(keyedCalls).toBe(1);

    unsubK();
    setAnswerState("k1", { sent: "Yes" });
    expect(globalCalls).toBe(3);
    expect(keyedCalls).toBe(1);

    unsubG();
    setAnswerState("k1", {});
    expect(globalCalls).toBe(3);
  });

  test("disclosureStore: COW snapshot handles multiple listeners and mid-emit unsubscribe", () => {
    let a = 0;
    let b = 0;
    let unsubB: (() => void) | undefined;
    const unsubA = subscribeDisclosure(() => {
      a += 1;
      if (a === 1) unsubB?.();
    });
    unsubB = subscribeDisclosure(() => {
      b += 1;
    });

    notifyDisclosure("s1", ["r1"]);
    notifyDisclosure("s1", ["r2"]);
    expect(a).toBe(2);
    expect(b).toBe(1);
    unsubA();
  });

  test("rowsStore: COW listener snapshot and zero-alloc sameShallowList", () => {
    const store = createRowsStore([]);
    let calls1 = 0;
    let calls2 = 0;
    const unsub1 = store.subscribe(() => {
      calls1 += 1;
    });
    const unsub2 = store.subscribe(() => {
      calls2 += 1;
    });

    const rowsA = [{ id: "1" } as never];
    store.current = rowsA;
    store.current = rowsA; // same ref is no-op
    expect(calls1).toBe(1);
    expect(calls2).toBe(1);

    unsub1();
    store.current = [{ id: "2" } as never];
    expect(calls1).toBe(1);
    expect(calls2).toBe(2);
    unsub2();

    expect(sameShallowList([{ a: 1, b: "x" }], [{ b: "x", a: 1 }])).toBe(true);
    expect(sameShallowList([{ a: 1 }], [{ a: 1, b: undefined }])).toBe(false);
    expect(sameShallowList([{ a: 1 }], [{ a: 2 }])).toBe(false);
  });

  test("liveSummary: COW listener snapshot and zero-alloc usageOnly", () => {
    const rows: AcpmuxSnapshot["rows"] = [];
    const baseSummary = { sessionId: "s1", model: "gpt-5", usage: { totalTokens: 10 } } as unknown as NonNullable<
      AcpmuxSnapshot["summary"]
    >;
    const nextSummary = { sessionId: "s1", model: "gpt-5", usage: { totalTokens: 20 } } as unknown as NonNullable<
      AcpmuxSnapshot["summary"]
    >;
    const diffSummary = { sessionId: "s1", model: "claude", usage: { totalTokens: 20 } } as unknown as NonNullable<
      AcpmuxSnapshot["summary"]
    >;

    const snapA = { rows, summary: baseSummary, connection: "connected" } as unknown as AcpmuxSnapshot;
    const snapB = { rows, summary: nextSummary, connection: "connected" } as unknown as AcpmuxSnapshot;
    const snapC = { rows, summary: diffSummary, connection: "connected" } as unknown as AcpmuxSnapshot;
    const snapExtra = { rows, summary: nextSummary, connection: "connected", extra: 1 } as unknown as AcpmuxSnapshot;

    expect(usageOnly(snapA, snapB)).toBe(true);
    expect(usageOnly(snapA, snapC)).toBe(false);
    expect(usageOnly(snapA, snapExtra)).toBe(false);

    let notified = 0;
    const unsub = liveSummary.subscribe(() => {
      notified += 1;
    });
    liveSummary.set(baseSummary, nextSummary);
    expect(notified).toBe(1);
    unsub();
    liveSummary.set(baseSummary, diffSummary);
    expect(notified).toBe(1);
  });

  test("newChatMode: COW listeners and hoisted BUCKETS seed", () => {
    let calls = 0;
    const unsub = subscribeNewChatModes(() => {
      calls += 1;
    });
    seedNewChatModes({ cloud: { codex: "auto" }, local: { claude: "plan" } });
    expect(calls).toBe(1);
    expect(newChatModeFor("cloud", "codex")).toBe("auto");
    expect(newChatModeFor("local", "claude")).toBe("plan");

    rememberNewChatMode("local", "codex", "bypass");
    expect(calls).toBe(2);
    expect(newChatModeFor("local", "codex")).toBe("bypass");
    unsub();
  });

  test("lastPick: direct seedLastPicks loops and zero-alloc lastHarnessOf", () => {
    seedLastPicks({
      global: { harness: "codex", model: "gpt-5" },
      folders: [{ folder: "/repo/a", harness: "claude", model: "opus" }],
      harnesses: [
        { harness: "claude", model: "opus" },
        { harness: "gemini", model: "pro" },
        { harness: "codex", model: "gpt-5" },
      ],
    });
    expect(lastPick("/repo/a")).toEqual({ harness: "claude", model: "opus" });
    expect(lastHarnessOf(["claude", "gemini"])).toBe("gemini");
    expect(lastHarnessOf(["claude", "codex", "gemini"])).toBe("codex");
    expect(lastHarnessOf(["a", "b", "c", "d", "claude", "codex"])).toBe("codex");
    expect(lastHarnessOf(["unknown"])).toBeUndefined();
    expect(lastHarnessOf([])).toBeUndefined();
  });

  test("viewerAnnotationStore: EMPTY_ANNOTATIONS singleton and COW listeners", () => {
    type Ann = ViewerAnnotation<{ kind: "diff"; path: string }>;
    const store = createViewerAnnotationStore<Ann, string>((value) => value as Ann);
    const empty0 = store.now();
    expect(empty0).toEqual([]);

    let calls = 0;
    const unsub = store.subscribe(() => {
      calls += 1;
    });

    store.receive({ annotations: [] }, "scope1");
    expect(store.now()).toBe(empty0);
    expect(calls).toBe(1);

    const ann: Ann = {
      id: "a1",
      text: "hello",
      source: { messageId: "m1", startOffset: 0, endOffset: 5 },
      where: { kind: "diff", path: "a.ts" },
    };
    store.change("a1", ann);
    expect(store.now().length).toBe(1);
    expect(calls).toBe(2);

    store.refuse("a1");
    expect(store.now()).toBe(empty0);
    expect(calls).toBe(3);

    unsub();
    store.change("a1", ann);
    expect(calls).toBe(3);
  });
});
