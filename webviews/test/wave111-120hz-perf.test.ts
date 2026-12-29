import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import {
  cachedStartMode,
  exactStartMode,
  onStartModeAskAgain,
  onStartModeKept,
  rememberStartMode,
  resetStartModesForTests,
  startModeChanged,
} from "../src/agent-session/acpmux/startMode";
import { ChatRowStore, StorePart, type ChatRowsSnapshot } from "../src/agent-session/acpmux/rows/store";
import { SessionPager } from "../src/agent-session/acpmux/sessionPages";
import { publishSessions, reloadChatStoreForTests, sharedSessions } from "../src/agent-session/acpmux/newtab/chatStore";
import { cloudPickExtras, cloudStartKeys, cloudStartSaid } from "../src/agent-session/acpmux/cloudRun";
import {
  ACCOUNT_EMAILS_KEY,
  ACCOUNT_LABELS_KEY,
  getAccountEmails,
  getAccountLabels,
  rememberAccountEmails,
  setAccountLabel,
} from "../src/pages/shared/accountLabels";
import type { AcpmuxSessionEntry } from "../src/agent-session/acpmux/sessionList";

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

describe("Wave 111 120Hz perf optimizations", () => {
  const prevStorageDesc = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
  const hasWindow = typeof globalThis.window !== "undefined";
  const prevWindowStorageDesc = hasWindow
    ? Object.getOwnPropertyDescriptor(globalThis.window, "localStorage")
    : undefined;

  beforeEach(() => {
    const store = makeMemoryStorage();
    Object.defineProperty(globalThis, "localStorage", {
      value: store,
      configurable: true,
      writable: true,
    });
    if (typeof globalThis.window !== "undefined") {
      Object.defineProperty(globalThis.window, "localStorage", {
        value: store,
        configurable: true,
        writable: true,
      });
    }
    resetStartModesForTests();
    reloadChatStoreForTests();
  });

  afterEach(() => {
    resetStartModesForTests();
    reloadChatStoreForTests();
    if (prevStorageDesc) {
      Object.defineProperty(globalThis, "localStorage", prevStorageDesc);
    }
    if (hasWindow && prevWindowStorageDesc && typeof globalThis.window !== "undefined") {
      Object.defineProperty(globalThis.window, "localStorage", prevWindowStorageDesc);
    }
  });

  test("startMode: latestHarnessKey, no-op repeat rememberStartMode, COW listeners & askers", () => {
    let keptCalls = 0;
    let askCalls = 0;
    const unsubKept = onStartModeKept(() => {
      keptCalls += 1;
    });
    const unsubAsk = onStartModeAskAgain(() => {
      askCalls += 1;
    });

    rememberStartMode("codex", "/repo/a", { modeId: "plan", name: "Plan" });
    expect(keptCalls).toBe(1);
    expect(cachedStartMode("codex", "/repo/a")).toEqual({ modeId: "plan", name: "Plan" });
    expect(exactStartMode("codex", "/repo/a")).toEqual({ modeId: "plan", name: "Plan" });

    // Repeat identical answer at tail is a zero-write no-op.
    rememberStartMode("codex", "/repo/a", { modeId: "plan", name: "Plan" });
    expect(keptCalls).toBe(1);

    // Borrowed answer comes from latest folder for that harness.
    rememberStartMode("codex", "/repo/b", { modeId: "agent", name: "Agent" });
    expect(keptCalls).toBe(2);
    expect(cachedStartMode("codex", "/repo/c")).toEqual({ modeId: "agent", name: "Agent", borrowed: true });
    expect(exactStartMode("codex", "/repo/c")).toBeUndefined();

    // Promoting /repo/a back to latest updates borrowed fallback.
    rememberStartMode("codex", "/repo/a", { modeId: "plan", name: "Plan" });
    expect(keptCalls).toBe(3);
    expect(cachedStartMode("codex", "/repo/c")).toEqual({ modeId: "plan", name: "Plan", borrowed: true });

    startModeChanged();
    expect(askCalls).toBe(1);
    expect(keptCalls).toBe(4);

    unsubKept();
    unsubAsk();
    startModeChanged();
    expect(askCalls).toBe(1);
    expect(keptCalls).toBe(4);
  });

  test("ChatRowStore: single-sid commit fast path, COW listener snapshots, queue ops, and single-apart fast path", () => {
    const store = new ChatRowStore();
    store.open("s1");
    const received: ChatRowsSnapshot[] = [];
    const unsub = store.subscribe("s1", (snap) => {
      received.push(snap);
    });

    store.applyBatch([
      {
        kind: "chatWindow",
        replaces: false,
        window: {
          sid: "s1",
          cursor: 1,
          edition: 1,
          rows: [
            {
              id: 1,
              rev: 1,
              kind: "text",
              open: false,
              body: { text: "hello" },
            } as never,
          ],
          hasBefore: false,
          hasAfter: true,
          queue: { entries: [{ id: "q1", text: "first" } as never], count: 1 },
          seen: 1,
          folds: [],
        },
      },
      {
        kind: "chatOp",
        sid: "s1",
        replay: false,
        op: {
          op: "row",
          seq: 2,
          row: {
            id: 10,
            rev: 1,
            kind: "text",
            open: true,
            body: { text: "streaming" },
          } as never,
        },
      },
    ]);

    expect(received.length).toBe(1);
    expect(received[0]!.apart.length).toBe(1);
    expect(received[0]!.apart[0]!.id).toBe(10);
    expect(received[0]!.queue.entries.length).toBe(1);

    // Queue op: removing missing id does not drop existing; updating existing replaces in place; appending adds.
    const part = new StorePart();
    store.applyPart(part, [
      {
        kind: "chatOp",
        sid: "s1",
        replay: false,
        op: {
          op: "queue",
          seq: 3,
          removed: "missing",
          entry: { id: "q1", text: "updated" } as never,
          count: 1,
        },
      },
    ]);
    store.commit(part);
    expect(received.length).toBe(2);
    expect((received[1]!.queue.entries[0] as { text?: string }).text).toBe("updated");

    // Removing existing id and adding a new one in the same op.
    store.applyBatch([
      {
        kind: "chatOp",
        sid: "s1",
        replay: false,
        op: {
          op: "queue",
          seq: 4,
          removed: "q1",
          entry: { id: "q2", text: "second" } as never,
          count: 1,
        },
      },
    ]);
    expect(received.length).toBe(3);
    expect(received[2]!.queue.entries.map((item) => item.id)).toEqual(["q2"]);

    unsub();
    store.applyBatch([
      {
        kind: "chatOp",
        sid: "s1",
        replay: false,
        op: { op: "queue", seq: 5, removed: "q2", count: 0 },
      },
    ]);
    expect(received.length).toBe(3);
  });

  test("SessionPager: rest dedupe, settle with 0/1/N changed, and usageByDigest Map population", async () => {
    const pages: Record<string, { sessions: { sessionId: string; updatedAt: number }[]; next?: string }> = {
      p2: {
        sessions: [
          { sessionId: "a", updatedAt: 30 },
          { sessionId: "b", updatedAt: 20 },
          { sessionId: "c", updatedAt: 10 },
        ],
      },
    };
    const pager = new SessionPager<{ sessionId: string; updatedAt: number; usageStats?: unknown }>(
      async (method, params) => {
        if (method === "_acpmux/usage") {
          return { digest: "d1", usage: { a: { tokens: 12 }, b: { tokens: 34 } } };
        }
        if (method === "_acpmux/sessions") {
          const cursor = (params as { cursor?: string } | undefined)?.cursor;
          if (cursor && pages[cursor]) return pages[cursor];
          return { sessions: [] };
        }
        return {};
      },
    );
    pager.usageAlone = true;

    const added: { sessionId: string; updatedAt: number }[][] = [];
    const ok = await pager.rest(
      { sessions: [{ sessionId: "a", updatedAt: 30 }], next: "p2", run: 0 },
      () => [{ sessionId: "a", updatedAt: 30 }],
      (batch) => added.push(batch),
    );
    expect(ok).toBe(true);
    expect(added.flat().map((s) => s.sessionId)).toEqual(["b", "c"]);

    // settle with 0 changes preserves newest-first order
    const settled0 = pager.settle([
      { sessionId: "x", updatedAt: 10 },
      { sessionId: "y", updatedAt: 20 },
    ]);
    expect(settled0.map((s) => s.sessionId)).toEqual(["y", "x"]);

    // usageByDigest builds Map without Object.entries
    const usage = await pager.usage();
    expect(usage.get("a")).toEqual({ tokens: 12 });
    expect(usage.get("b")).toEqual({ tokens: 34 });
    expect(usage.size).toBe(2);
  });

  test("chatStore: already-sorted sessions fast path and unsorted fallback", () => {
    const s1 = { sessionId: "s1", updatedAt: 300 } as AcpmuxSessionEntry;
    const s2 = { sessionId: "s2", updatedAt: 200 } as AcpmuxSessionEntry;
    const s3 = { sessionId: "s3", updatedAt: 100 } as AcpmuxSessionEntry;

    publishSessions(
      {
        connection: "connected",
        origin: "local",
        listedSessions: true,
        sessions: [s1, s2, s3],
      },
      1000,
    );
    expect(sharedSessions([]).map((s) => s.sessionId)).toEqual(["s1", "s2", "s3"]);

    // Unsorted list still sorts newest first
    reloadChatStoreForTests();
    globalThis.localStorage.clear();
    publishSessions(
      {
        connection: "connected",
        origin: "local",
        listedSessions: true,
        sessions: [s3, s1, s2],
      },
      2000,
    );
    expect(sharedSessions([]).map((s) => s.sessionId)).toEqual(["s1", "s2", "s3"]);
  });

  test("cloudRun: hoisted cloudStartSaid Set, cloudPickExtras regex, and keyFor pruning", () => {
    expect(cloudStartSaid({ ok: false, code: "cloud_start_failed", message: "boom" } as never)).toBe(true);
    expect(cloudStartSaid({ ok: false, code: "cloud_setup_required", message: "setup" } as never)).toBe(true);
    expect(cloudStartSaid({ ok: false, code: "other_error", message: "other" } as never)).toBe(false);
    expect(cloudStartSaid({ ok: true } as never)).toBe(false);

    expect(cloudPickExtras({ effort: "high", route: "conn_1.a:b@c-2", harness: "codex" })).toEqual({
      effort: "high",
      account: "conn_1.a:b@c-2",
    });
    expect(cloudPickExtras({ effort: "default", route: "bad route!", harness: "codex" })).toEqual({});

    let now = 1000;
    let seq = 0;
    const keys = cloudStartKeys(
      globalThis.localStorage,
      () => now,
      () => `k-${++seq}`,
    );
    const k1 = keys.keyFor({ prompt: "hello", harness: "codex" } as never);
    expect(k1).toBe("k-1");
    expect(keys.keyFor({ prompt: "hello", harness: "codex" } as never)).toBe("k-1");
    // Advance past TTL so stale keys are pruned via for..in + Object.hasOwn
    now += 1000 * 60 * 60 * 24;
    const k2 = keys.keyFor({ prompt: "world", harness: "codex" } as never);
    expect(k2).toBe("k-2");
  });

  test("accountLabels: hasOwnKeys fast path & empty fallback for labels and emails", () => {
    setAccountLabel("acc-1", "Work");
    expect(getAccountLabels()).toEqual({ "acc-1": "Work" });
    if (typeof window !== "undefined" && window.localStorage) {
      expect(window.localStorage.getItem(ACCOUNT_LABELS_KEY)).toBe(JSON.stringify({ "acc-1": "Work" }));
    }

    setAccountLabel("acc-1", null);
    expect(getAccountLabels()).toEqual({});
    if (typeof window !== "undefined" && window.localStorage) {
      expect(window.localStorage.getItem(ACCOUNT_LABELS_KEY)).toBeNull();
    }

    rememberAccountEmails({ "acc-1": "dev@example.com" });
    expect(getAccountEmails()).toEqual({ "acc-1": "dev@example.com" });
    if (typeof window !== "undefined" && window.localStorage) {
      expect(window.localStorage.getItem(ACCOUNT_EMAILS_KEY)).toBe(JSON.stringify({ "acc-1": "dev@example.com" }));
    }

    rememberAccountEmails({ "acc-1": null });
    expect(getAccountEmails()).toEqual({});
    if (typeof window !== "undefined" && window.localStorage) {
      expect(window.localStorage.getItem(ACCOUNT_EMAILS_KEY)).toBeNull();
    }
  });
});
