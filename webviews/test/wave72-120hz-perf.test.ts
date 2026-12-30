// l10n-allow-file: Wave 72 120Hz performance parity and allocation-guard tests.
import { afterEach, describe, expect, test } from "bun:test";
import { Window } from "happy-dom";
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { inlineToken, type ComposerAttachment } from "../src/agent-session/acpmux/attachments";
import { CheckpointClient } from "../src/agent-session/acpmux/checkpoints/client";
import { WatchedWorker } from "../src/agent-session/acpmux/conversation/highlightWatchdog";
import { PresenceClient } from "../src/agent-session/acpmux/multiplayer/presenceClient";
import { PermissionGroupClient } from "../src/agent-session/acpmux/permissions/client";
import {
  readSessionAuth,
  sessionAuthQueryKey,
  UNKNOWN_AUTH,
  useSessionAuth,
  type ReadSessionAuth,
  type SessionAuth,
  type SessionAuthQuery,
} from "../src/agent-session/acpmux/sessionAuth";
import {
  draftMessage,
  keepSubagentDraft,
  resetSubagentDraftsForTests,
  sendingSubagentDraft,
  wakeSubagentDrafts,
} from "../src/agent-session/acpmux/subagents/subagentDrafts";

function makeCountingStorage() {
  const data = new Map<string, string>();
  const counts = { get: 0, set: 0, remove: 0 };
  const storage: Storage = {
    get length() {
      return data.size;
    },
    clear() {
      data.clear();
    },
    getItem(key: string) {
      counts.get += 1;
      return data.get(key) ?? null;
    },
    key(index: number) {
      let i = 0;
      for (const k of data.keys()) {
        if (i === index) return k;
        i += 1;
      }
      return null;
    },
    removeItem(key: string) {
      counts.remove += 1;
      data.delete(key);
    },
    setItem(key: string, value: string) {
      counts.set += 1;
      data.set(key, String(value));
    },
  };
  return { data, counts, storage };
}

class FakeWorker extends EventTarget {
  readonly posted: unknown[] = [];
  terminated = false;

  postMessage(message: unknown): void {
    this.posted.push(message);
  }

  terminate(): void {
    this.terminated = true;
  }

  reply(data: unknown): void {
    this.dispatchEvent(new MessageEvent("message", { data }));
  }

  fail(): void {
    this.dispatchEvent(new Event("error"));
  }
}

describe("Wave 72 120Hz perf optimizations", () => {
  const originalLocalStorage = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
  const originalSessionStorage = Object.getOwnPropertyDescriptor(globalThis, "sessionStorage");

  afterEach(() => {
    resetSubagentDraftsForTests();
    if (originalLocalStorage) Object.defineProperty(globalThis, "localStorage", originalLocalStorage);
    else delete (globalThis as { localStorage?: Storage }).localStorage;
    if (originalSessionStorage) Object.defineProperty(globalThis, "sessionStorage", originalSessionStorage);
    else delete (globalThis as { sessionStorage?: Storage }).sessionStorage;
  });

  describe("sessionAuth: zero-JSON query keys and hook render stability", () => {
    test("sessionAuthQueryKey is injective across delimiters, empty strings, and optional fields", () => {
      expect(sessionAuthQueryKey(undefined)).toBeUndefined();
      const keys = new Set<string | undefined>([
        sessionAuthQueryKey({ sessionId: "" }),
        sessionAuthQueryKey({ sessionId: "a|b:c" }),
        sessionAuthQueryKey({ target: { harness: "claude" } }),
        sessionAuthQueryKey({ target: { harness: "claude", host: "" } }),
        sessionAuthQueryKey({ target: { harness: "claude", host: "a|b", routeId: "c" } }),
        sessionAuthQueryKey({ target: { harness: "claude", host: "a", routeId: "b|c" } }),
        sessionAuthQueryKey({ target: { harness: "claude", cwd: "/tmp/a" } }),
        sessionAuthQueryKey({ target: { harness: "claude", routeId: "/tmp/a" } }),
      ]);
      expect(keys.size).toBe(8);
      // Explicit undefined matches omitted optional field.
      expect(sessionAuthQueryKey({ target: { harness: "claude", host: undefined } })).toBe(
        sessionAuthQueryKey({ target: { harness: "claude" } }),
      );
    });

    test("readSessionAuth preserves full field parity without spread churn", () => {
      expect(readSessionAuth(null)).toBe(UNKNOWN_AUTH);
      expect(readSessionAuth({ state: "signedOut", source: "none" })).toBe(UNKNOWN_AUTH);
      expect(readSessionAuth({ state: "ready", source: "authCheck", host: 42 })).toBe(UNKNOWN_AUTH);

      const parsed = readSessionAuth({
        state: "signedOut",
        source: "authCheck",
        evidenceAt: 1700000000000,
        detail: "needs login",
        harness: "claude",
        host: null,
        routeId: "route-1",
        fromSessionId: "sess-1",
        credential: "apiKey",
        provider: "opencode-go",
        login: { kind: "terminal", command: "claude login", host: null, routeId: "route-1" },
      });
      expect(parsed).toEqual({
        state: "signedOut",
        source: "authCheck",
        evidenceAt: 1700000000000,
        detail: "needs login",
        harness: "claude",
        host: null,
        routeId: "route-1",
        fromSessionId: "sess-1",
        credential: "apiKey",
        provider: "opencode-go",
        login: { kind: "terminal", command: "claude login", host: null, routeId: "route-1" },
      });
    });

    test("useSessionAuth performs zero JSON.stringify and zero JSON.parse calls across renders", async () => {
      const dom = new Window({ url: "http://localhost/" });
      const prevWindow = globalThis.window;
      const prevDocument = globalThis.document;
      const prevRaf = globalThis.requestAnimationFrame;
      const prevCancelRaf = globalThis.cancelAnimationFrame;
      const prevSetTimeout = globalThis.setTimeout;
      const prevClearTimeout = globalThis.clearTimeout;
      const prevAct = (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT;
      const prevStringify = JSON.stringify;
      const prevParse = JSON.parse;

      (globalThis as unknown as { window: unknown }).window = dom.window;
      (globalThis as unknown as { document: unknown }).document = dom.window.document;
      (globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
      const rafQueue = new Map<number, () => void>();
      let nextRafId = 1;
      globalThis.requestAnimationFrame = ((cb: FrameRequestCallback) => {
        const id = nextRafId++;
        rafQueue.set(id, () => cb(0));
        return id;
      }) as typeof requestAnimationFrame;
      globalThis.cancelAnimationFrame = ((id: number) => {
        rafQueue.delete(id);
      }) as typeof cancelAnimationFrame;
      const timerQueue = new Map<number, () => void>();
      let nextTimerId = 1;
      globalThis.setTimeout = ((cb: (...args: unknown[]) => void) => {
        const id = nextTimerId++;
        timerQueue.set(id, () => cb());
        return id as unknown as ReturnType<typeof setTimeout>;
      }) as typeof setTimeout;
      globalThis.clearTimeout = ((id: ReturnType<typeof setTimeout> | undefined) => {
        if (id !== undefined) timerQueue.delete(id as unknown as number);
      }) as typeof clearTimeout;
      const flushPaint = async () => {
        for (let step = 0; step < 4 && (rafQueue.size > 0 || timerQueue.size > 0); step += 1) {
          const rafs = [...rafQueue.values()];
          rafQueue.clear();
          for (const run of rafs) run();
          const timers = [...timerQueue.values()];
          timerQueue.clear();
          for (const run of timers) run();
          await Promise.resolve();
        }
      };

      const host = dom.window.document.createElement("div");
      dom.window.document.body.appendChild(host);
      let root: Root | undefined;

      try {
        let stringifyCalls = 0;
        let parseCalls = 0;
        let inHook = false;
        root = createRoot(host as unknown as Element);
        JSON.stringify = ((...args: Parameters<typeof JSON.stringify>) => {
          if (inHook) stringifyCalls += 1;
          return prevStringify(...args);
        }) as typeof JSON.stringify;
        JSON.parse = ((...args: Parameters<typeof JSON.parse>) => {
          if (inHook) parseCalls += 1;
          return prevParse(...args);
        }) as typeof JSON.parse;

        const queriesSeen: SessionAuthQuery[] = [];
        const resolvers: Array<(reply: unknown) => void> = [];
        const read: ReadSessionAuth = (q) => {
          queriesSeen.push(q);
          return new Promise((resolve) => {
            resolvers.push(resolve);
          });
        };

        let latest: { auth: SessionAuth; pending: boolean; revalidating: boolean } | undefined;
        function Probe({
          query,
          epoch,
          refreshEpoch,
          observationEpoch,
        }: {
          query: SessionAuthQuery;
          epoch: string | number;
          refreshEpoch: number;
          observationEpoch: number;
        }) {
          inHook = true;
          let view: ReturnType<typeof useSessionAuth>;
          try {
            view = useSessionAuth(query, read, epoch, refreshEpoch, observationEpoch);
          } finally {
            inHook = false;
          }
          latest = { auth: view.auth, pending: view.pending, revalidating: view.revalidating };
          return null;
        }

        await act(async () => {
          root!.render(
            createElement(Probe, {
              query: { target: { harness: "claude", host: "mac-1", cwd: "/repo" } },
              epoch: 0,
              refreshEpoch: 0,
              observationEpoch: 0,
            }),
          );
        });
        await act(flushPaint);
        expect(queriesSeen.length).toBe(1);
        expect(latest?.pending).toBe(true);

        // Re-render with fresh object literal containing the same target fields — must NOT re-probe or JSON.stringify.
        await act(async () => {
          root!.render(
            createElement(Probe, {
              query: { target: { harness: "claude", host: "mac-1", cwd: "/repo" } },
              epoch: 0,
              refreshEpoch: 0,
              observationEpoch: 0,
            }),
          );
        });
        expect(queriesSeen.length).toBe(1);

        // Resolve numeric epoch 0.
        await act(async () => {
          resolvers.shift()!({ state: "ready", source: "authCheck", harness: "claude", host: "mac-1" });
          await Promise.resolve();
        });
        expect(latest?.auth.state).toBe("ready");
        expect(latest?.pending).toBe(false);

        // Switch to string epoch "0" — must distinguish from numeric epoch 0 and re-probe while keeping stale verdict.
        await act(async () => {
          root!.render(
            createElement(Probe, {
              query: { target: { harness: "claude", host: "mac-1", cwd: "/repo" } },
              epoch: "0",
              refreshEpoch: 0,
              observationEpoch: 0,
            }),
          );
        });
        await act(flushPaint);
        expect(queriesSeen.length).toBe(2);
        expect(latest?.auth.state).toBe("ready");
        expect(latest?.revalidating).toBe(true);

        expect(stringifyCalls).toBe(0);
        expect(parseCalls).toBe(0);
      } finally {
        JSON.stringify = prevStringify;
        JSON.parse = prevParse;
        if (root) {
          await act(async () => {
            root!.unmount();
          });
        }
        (globalThis as unknown as { window: unknown }).window = prevWindow;
        (globalThis as unknown as { document: unknown }).document = prevDocument;
        globalThis.requestAnimationFrame = prevRaf;
        globalThis.cancelAnimationFrame = prevCancelRaf;
        globalThis.setTimeout = prevSetTimeout;
        globalThis.clearTimeout = prevClearTimeout;
        (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = prevAct;
        await dom.happyDOM.close();
      }
    });
  });

  describe("highlightWatchdog: O(1) replay cursor and single-pass expire", () => {
    test("replays initialize and set-render-options in order with zero Array.prototype.shift calls", () => {
      const workers: FakeWorker[] = [];
      let nextTimerId = 1;
      const timers = new Map<number, () => void>();
      const clock = {
        setTimeout: (run: () => void) => {
          const id = nextTimerId++;
          timers.set(id, run);
          return id;
        },
        clearTimeout: (handle: never) => {
          timers.delete(handle as unknown as number);
        },
      };

      const watched = new WatchedWorker(
        () => {
          const w = new FakeWorker();
          workers.push(w);
          return w as unknown as Worker;
        },
        { budgetMs: 500, clock },
      );

      const received: unknown[] = [];
      watched.addEventListener("message", (event) => {
        received.push((event as MessageEvent).data);
      });

      // Setup worker 0 with initialize + resolvedLanguages + customExtensions + set-render-options.
      watched.postMessage({
        type: "initialize",
        id: "init-1",
        resolvedLanguages: [{ name: "ts", grammar: "ts-grammar" }],
        customExtensionsVersion: 2,
        customExtensionMap: { cmux: "ts" },
      });
      workers[0]!.reply({ type: "success", id: "init-1" });
      watched.postMessage({ type: "set-render-options", id: "opts-1", lineDiffType: "none" });
      workers[0]!.reply({ type: "success", id: "opts-1" });

      expect(watched.suspend()).toBe(true);
      expect(watched.suspended).toBe(true);
      expect(workers[0]!.terminated).toBe(true);

      const originalShift = Array.prototype.shift;
      let shiftCalls = 0;
      Array.prototype.shift = function shiftSpy<T>(this: T[]) {
        shiftCalls += 1;
        return originalShift.call(this);
      };

      try {
        watched.postMessage({ type: "file", id: "job-1", file: { name: "a.ts" } });
        watched.postMessage({ type: "file", id: "job-2", file: { name: "b.ts" } });

        const w1 = workers[1]!;
        expect(w1.posted.length).toBe(1);
        const replayedInit = w1.posted[0] as {
          type: string;
          id: string;
          resolvedLanguages?: Array<{ name: string }>;
          customExtensionsVersion?: number;
        };
        expect(replayedInit.type).toBe("initialize");
        expect(replayedInit.resolvedLanguages?.map((entry) => entry.name)).toEqual(["ts"]);
        expect(replayedInit.customExtensionsVersion).toBe(2);

        w1.reply({ type: "success", id: replayedInit.id });
        expect(w1.posted.length).toBe(2);
        const replayedOpts = w1.posted[1] as { type: string; id: string };
        expect(replayedOpts.type).toBe("set-render-options");

        w1.reply({ type: "success", id: replayedOpts.id });
        // Both queued jobs flushed immediately after setup replay completed.
        expect(w1.posted.length).toBe(4);
        expect((w1.posted[2] as { id: string }).id).toBe("job-1");
        expect((w1.posted[3] as { id: string }).id).toBe("job-2");
        expect(shiftCalls).toBe(0);
      } finally {
        Array.prototype.shift = originalShift;
      }

      // Expire job-1 while job-2 is also in flight: both jobs receive error and all timers are cleared.
      const firstEntry = timers.entries().next().value;
      expect(firstEntry).toBeDefined();
      timers.delete(firstEntry![0]);
      firstEntry![1]();
      expect(timers.size).toBe(0);
      expect(watched.suspended).toBe(true);
      const errors = received.filter((msg) => (msg as { type?: string }).type === "error") as Array<{ id: string }>;
      expect(errors.map((e) => e.id)).toEqual(["job-1", "job-2"]);
    });
  });

  describe("presenceClient: zero-allocation equality without delimiter collisions", () => {
    test("deduplicates identical updates and distinguishes names containing commas or colons", () => {
      let changes = 0;
      const client = new PresenceClient(
        () => {},
        () => {
          changes += 1;
        },
        () => "owner",
      );

      client.attached("chat-1", {
        presence: {
          participants: [
            { id: "a", name: "x,b:y", viewing: true, typing: false },
            { id: "c", name: "z", viewing: true, typing: true },
          ],
        },
      });
      expect(changes).toBe(1);

      // Identical presence emits zero change notifications.
      client.notification({
        sessionId: "chat-1",
        participants: [
          { id: "a", name: "x,b:y", viewing: true, typing: false },
          { id: "c", name: "z", viewing: true, typing: true },
        ],
      });
      expect(changes).toBe(1);

      // Different participant split that would collide under `${id}:${name}` + `.join(",")`.
      client.notification({
        sessionId: "chat-1",
        participants: [
          { id: "a", name: "x", viewing: true, typing: false },
          { id: "b", name: "y,c:z", viewing: true, typing: true },
        ],
      });
      expect(changes).toBe(2);

      client.detached();
      expect(client.presence).toBeUndefined();
      expect(changes).toBe(3);
    });
  });

  describe("subagentDrafts: storage write dedup and single-pass composition", () => {
    test("skips redundant localStorage.removeItem and localStorage.setItem writes", () => {
      const { counts, storage } = makeCountingStorage();
      Object.defineProperty(globalThis, "localStorage", { value: storage, configurable: true, writable: true });

      // Clearing an already-absent draft performs zero removeItem calls.
      keepSubagentDraft("chat-1\u0000sub-1", { text: "", attachments: [] }, 1000);
      expect(counts.remove).toBe(0);
      expect(counts.set).toBe(0);

      // Writing a non-empty draft writes once; rewriting identical draft + timestamp writes zero times.
      keepSubagentDraft("chat-1\u0000sub-1", { text: "hello", attachments: [] }, 1000);
      expect(counts.set).toBe(1);
      keepSubagentDraft("chat-1\u0000sub-1", { text: "hello", attachments: [] }, 1000);
      expect(counts.set).toBe(1);

      // Clearing once removes once; clearing again removes zero additional times.
      keepSubagentDraft("chat-1\u0000sub-1", { text: "", attachments: [] }, 2000);
      expect(counts.remove).toBe(1);
      keepSubagentDraft("chat-1\u0000sub-1", { text: "", attachments: [] }, 3000);
      expect(counts.remove).toBe(1);
    });

    test("draftMessage and wakeSubagentDrafts preserve exact parity across inline, loose, and in-flight text", () => {
      expect(wakeSubagentDrafts("chat-empty", 1000)).toBeUndefined();

      const inlineChip: ComposerAttachment = {
        id: "p1",
        kind: "pasted",
        name: "paste 1",
        mimeType: "text/plain",
        size: 6,
        text: "INLINE",
      };
      const looseChip: ComposerAttachment = {
        id: "p2",
        kind: "pasted",
        name: "paste 2",
        mimeType: "text/plain",
        size: 9,
        text: "  LOOSE  ",
      };
      const blankChip: ComposerAttachment = {
        id: "p3",
        kind: "pasted",
        name: "paste 3",
        mimeType: "text/plain",
        size: 3,
        text: "   ",
      };
      expect(
        draftMessage({
          text: `  prefix ${inlineToken("p1")} suffix  `,
          attachments: [inlineChip, looseChip, blankChip],
        }),
      ).toBe("prefix INLINE suffix  \n\n  LOOSE");
      expect(draftMessage({ text: "  plain only  ", attachments: [] })).toBe("plain only");

      keepSubagentDraft("chat-1\u0000sub-a", { text: "queued draft", attachments: [] }, 5000);
      const done = sendingSubagentDraft("chat-1\u0000sub-a", "first in flight");
      const woken = wakeSubagentDrafts("chat-1", 6000);
      expect(woken).toEqual({
        "chat-1\u0000sub-a": { text: "first in flight\n\nqueued draft", at: 6000 },
      });
      done();
    });
  });

  describe("checkpoints/client: guarded persistence and stable key parity", () => {
    test("skips redundant localStorage deletes and treats differently ordered body keys as identical", async () => {
      const { counts, storage } = makeCountingStorage();
      Object.defineProperty(globalThis, "localStorage", { value: storage, configurable: true, writable: true });

      const client = new CheckpointClient(
        async (method) => {
          if (method === "git.checkpoint.create") {
            return {
              revision: "1",
              replayed: false,
              result: {
                checkpoint_id: "cp-1",
                repository_id: "repo-1",
                worktree_id: "wt-1",
                ref: "refs/cmux/checkpoints/cp-1",
                object_id: "abcdef123456",
                revision: "1",
                complete: true,
                skipped: [],
                skipped_total: 0,
                created_at: "2026-01-01T00:00:00Z",
                expires_at: null,
                base: { head: "123456", branch: "main", detached: false },
                coverage: { included: 1, omitted: 0, unavailable: 0 },
                included: { tracked: 1, untracked: 0, staged_entries: 0 },
                bytes: { logical: 100, newly_stored: 100 },
                limits: { max_bytes: 1000, max_files: 10, max_untracked_file_bytes: 500 },
                pins: [],
              },
            };
          }
          throw { code: "resource.not_found" };
        },
        {
          key: () => "idem-1",
          capabilities: async () => ({ checkpoints: true }),
        },
      );

      await client.refreshCapabilities();
      client.select({ cwd: "/repo" });

      // Seed a pending mutation with keys in reverse insertion order to verify stable() parity.
      const storageKey = `cmux.checkpoint.pending:{"cwd":"/repo"}`;
      storage.setItem(
        storageKey,
        JSON.stringify({
          idempotency_key: "idem-seeded",
          attempted: false,
          operation: "create",
          body: { reason: "manual", include_untracked: [] },
        }),
      );
      counts.set = 0;
      counts.remove = 0;

      // Calling create with keys in a different order matches the pending body (no idempotency.conflict).
      const envelope = await client.create({ include_untracked: [], reason: "manual" });
      expect(envelope.result.checkpoint_id).toBe("cp-1");
      expect(counts.set).toBe(1); // Only the attempted=true transition wrote to storage.
      expect(counts.remove).toBe(1); // Cleared once after success.

      // A failing non-uncertain create after deletion does not issue a redundant removeItem if key was already gone.
      storage.clear();
      counts.remove = 0;
      const clientFail = new CheckpointClient(
        async () => {
          throw { code: "validation.invalid", origin: "native", userMessage: "bad" };
        },
        {
          key: () => "idem-2",
          capabilities: async () => ({ checkpoints: true }),
        },
      );
      await clientFail.refreshCapabilities();
      clientFail.select({ cwd: "/repo" });
      await expect(clientFail.create({ reason: "manual" })).rejects.toThrow();
      expect(counts.remove).toBe(1);

      // If storage already lacks the pending key when deletion runs, removeItem is skipped.
      const clientMissing = new CheckpointClient(
        async () => {
          storage.clear();
          throw { code: "validation.invalid", origin: "native", userMessage: "bad" };
        },
        {
          key: () => "idem-3",
          capabilities: async () => ({ checkpoints: true }),
        },
      );
      await clientMissing.refreshCapabilities();
      clientMissing.select({ cwd: "/repo" });
      counts.remove = 0;
      await expect(clientMissing.create({ reason: "manual" })).rejects.toThrow();
      expect(counts.remove).toBe(0);
    });
  });

  describe("permissions/client: direct idempotency equality, guarded sessionStorage, and shared empty groups", () => {
    test("reuses shared empty groups across switches and checks idempotency without stable() churn", async () => {
      const { counts, storage } = makeCountingStorage();
      Object.defineProperty(globalThis, "sessionStorage", { value: storage, configurable: true, writable: true });

      const sampleList = (sessionId: string) => ({
        groups: [
          {
            groupId: "g1",
            sessionId,
            turnId: null,
            revision: 2,
            state: "pending",
            items: [{ permissionId: "p1", request: { title: "Run build" }, state: "pending" }],
            decisions: ["allow_once", "allow_chat", "deny"],
            decision: null,
          },
        ],
        chatAllowance: { active: false, expires: "session_stop_or_daemon_restart" },
        coverage: { label: "acp_requests_only", isolation: "unverified", detail: "ACP requests only" },
        batching: { windowMs: 50, maxItems: 8, maxPendingGroups: 4, maxReceipts: 8 },
      });

      const client = new PermissionGroupClient(
        async (method, params) => {
          if (method === "_acpmux/permission_groups") return sampleList(String(params.sessionId));
          return {
            replayed: false,
            group: {
              ...sampleList(String(params.sessionId)).groups[0],
              state: "resolved",
              decision: params.decision,
            },
          };
        },
        () => {},
      );

      const initialGroups = client.state.groups;
      client.configure(true);
      client.select("s1");
      expect(client.state.groups).toBe(initialGroups);
      await client.refresh();

      // Pre-populate a pending decision for g1/rev2/allow_once and verify conflicting decision rejects cleanly.
      const pendingKey = "cmux.permission.group:s1";
      storage.setItem(
        pendingKey,
        JSON.stringify({
          sessionId: "s1",
          groupId: "g1",
          revision: 2,
          decisionKey: "dk-1",
          decision: "allow_once",
        }),
      );
      counts.set = 0;
      counts.remove = 0;

      await expect(client.respond("g1", 2, "deny")).rejects.toMatchObject({ code: "idempotency.conflict" });
      expect(counts.set).toBe(0);

      // Re-sending the exact matching decision succeeds and removes the pending entry once.
      await client.respond("g1", 2, "allow_once");
      expect(counts.remove).toBe(1);
      expect(storage.getItem(pendingKey)).toBeNull();

      // Switching to an unread session reuses the shared empty groups array.
      client.select("s2");
      expect(client.state.groups).toBe(initialGroups);
    });
  });
});
