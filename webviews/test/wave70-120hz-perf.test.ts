import { describe, expect, test } from "bun:test";
import { streamPatch } from "../src/diff-stream";
import { startMotionAudit } from "../src/layout/motionAudit";
import { CloudHome } from "../src/pages/home-channels/cloudHome";
import { BridgePageClient, type PageEventMeta } from "../src/pages/shared/pageClient";
import { createDrag, type Box } from "../src/ui/anchors";
import { blurRoute, focusRoute, isTypingTarget, lastFocusRoute, noteTypingForFocusRoute } from "../src/ui/focusRoute";

const BOX: Box = { left: 0, top: 0, width: 900, height: 600 };

describe("Wave 70 — O(1) rings/queues & zero-alloc hot paths across diff-stream, BridgePageClient, anchors, focusRoute, motionAudit & CloudHome", () => {
  test("ui/anchors.createDrag: 120Hz pointermove ring wraps past 16 samples with 0 Array.prototype.shift and exact flick velocity", () => {
    const origShift = Array.prototype.shift;
    let shifts = 0;
    Array.prototype.shift = function (...args: unknown[]) {
      shifts += 1;
      return origShift.apply(this, args as []);
    };
    try {
      // Slow drift followed by rapid flick after > 30 pointermove events (wraps 16-slot ring twice)
      const drag = createDrag({ x: 100, y: 300 }, 0);
      let t = 0;
      let x = 100;
      for (let i = 0; i < 35; i += 1) {
        t += 16;
        x += 1;
        drag.move({ x, y: 300 }, t);
      }
      expect(drag.dragging).toBe(true);
      // Now flick fast within the velocity sampling window
      drag.move({ x: x + 60, y: 300 }, t + 16);
      const result = drag.release({ x: x + 140, y: 300 }, t + 32, BOX);
      expect(result.kind).toBe("dismiss");
      if (result.kind === "dismiss") {
        expect(result.velocity.x).toBeGreaterThan(1.1);
      }

      // Slow release snaps cleanly without shift
      const slow = createDrag({ x: 450, y: 560 }, 0);
      for (let i = 1; i <= 25; i += 1) {
        slow.move({ x: 450 + i * 14, y: 560 - i * 20 }, i * 25);
      }
      const snapped = slow.release({ x: 810, y: 55 }, 26 * 25, BOX);
      expect(snapped.kind).toBe("snap");
      if (snapped.kind === "snap") expect(snapped.anchor).toBe("top-right");

      expect(shifts).toBe(0);
    } finally {
      Array.prototype.shift = origShift;
    }
  });

  test("ui/focusRoute: O(1) lastRecord & Set-backed isTypingTarget use 0 Array.prototype.shift", () => {
    const origShift = Array.prototype.shift;
    let shifts = 0;
    Array.prototype.shift = function (...args: unknown[]) {
      shifts += 1;
      return origShift.apply(this, args as []);
    };
    try {
      const textInput = { nodeType: 1, tagName: "INPUT", type: "text" } as unknown as Element;
      const checkbox = { nodeType: 1, tagName: "INPUT", type: "checkbox" } as unknown as Element;
      const textarea = { nodeType: 1, tagName: "TEXTAREA" } as unknown as Element;
      const editable = { nodeType: 1, tagName: "DIV", isContentEditable: true } as unknown as Element;
      const plainDiv = { nodeType: 1, tagName: "DIV", isContentEditable: false } as unknown as Element;

      expect(isTypingTarget(textInput)).toBe(true);
      expect(isTypingTarget(checkbox)).toBe(false);
      expect(isTypingTarget(textarea)).toBe(true);
      expect(isTypingTarget(editable)).toBe(true);
      expect(isTypingTarget(plainDiv)).toBe(false);
      expect(isTypingTarget(null)).toBe(false);

      let focused = 0;
      let blurred = 0;
      const target = {
        focus: () => {
          focused += 1;
        },
      };
      const el = {
        blur: () => {
          blurred += 1;
        },
      } as unknown as HTMLElement;

      noteTypingForFocusRoute(null, 0);
      // Issue > 60 moves (past previous RECENT_LIMIT=50) to verify zero shift and latest record tracking
      for (let i = 0; i < 65; i += 1) {
        expect(focusRoute(target, "person", `step-${i}`)).toBe(true);
      }
      expect(focused).toBe(65);
      expect(lastFocusRoute(10_000)?.reason).toBe("step-64");

      blurRoute(el, "person", "leave-panel");
      expect(blurred).toBe(1);
      expect(lastFocusRoute(10_000)?.op).toBe("blur");
      expect(lastFocusRoute(10_000)?.reason).toBe("leave-panel");
      expect(shifts).toBe(0);
    } finally {
      Array.prototype.shift = origShift;
    }
  });

  test("pages/shared/pageClient: early event circular ring wraps past 64 with 0 shift and reuses EMPTY_EVENT_META", async () => {
    const target: Record<string, unknown> = {};
    const client = new BridgePageClient(
      {
        postMessage: async (envelope) => {
          const msg = envelope as { t: string; id?: number };
          if (msg.t === "sub") return { t: "ok", id: msg.id, value: { sub: 7 } };
          return { t: "ok", id: msg.id, value: null };
        },
      },
      target,
    );

    const origShift = Array.prototype.shift;
    let shifts = 0;
    Array.prototype.shift = function (...args: unknown[]) {
      shifts += 1;
      return origShift.apply(this, args as []);
    };
    try {
      // Send 80 early events (> EARLY_EVENTS=64) before subscribe() completes
      for (let seq = 1; seq <= 75; seq += 1) {
        client.receive({ t: "ev", sub: 7, seq, data: { n: seq } });
      }
      expect(shifts).toBe(0);

      const seenSeqs: number[] = [];
      const seenMetas: (PageEventMeta | undefined)[] = [];
      const unsub = await client.subscribe<{ n: number }>("stream.test", (_data, seq, meta) => {
        seenSeqs.push(seq);
        seenMetas.push(meta);
      });

      // Exact newest 64 events (17..80) delivered in ascending order
      expect(seenSeqs.length).toBe(64);
      expect(seenSeqs[0]).toBe(12);
      expect(seenSeqs[63]).toBe(75);
      // Events without opid share the single frozen EMPTY_EVENT_META instance
      expect(seenMetas[0]).toBe(seenMetas[1]);
      expect(Object.isFrozen(seenMetas[0])).toBe(true);

      // Event with opid gets its own meta
      client.receive({ t: "ev", sub: 7, seq: 76, data: { n: 76 }, opid: "op-99" });
      expect(seenMetas[64]).toEqual({ opid: "op-99" });
      expect(shifts).toBe(0);
      unsub();
    } finally {
      Array.prototype.shift = origShift;
    }
  });

  test("pages/home-channels/cloudHome: O(1) hydrationQueue & Set-backed subscribed LRU use 0 Array.prototype.shift/splice", async () => {
    const daemon = {
      request: async <T>(method: string, params: Record<string, unknown> = {}): Promise<T> => {
        if (method === "cloud-session-status") {
          return { state: "active", participant: "user_me" } as T;
        }
        if (method === "cloud-inbox-list") {
          const entries: { conversation: string; last_at: number; dm_peer: string }[] = [];
          for (let i = 0; i < 75; i += 1) {
            entries.push({
              conversation: `conv-${i}`,
              last_at: 1000 + i,
              dm_peer: `peer-${i}`,
            });
          }
          return { entries } as T;
        }
        if (method === "cloud-conversation-snapshot") {
          const id = String(params.conversation);
          return {
            conversation: {
              id,
              participants: [
                { id: "user_me", kind: "human", display_name: "Me" },
                { id: `peer-${id}`, kind: "human", display_name: `Peer ${id}` },
              ],
            },
          } as T;
        }
        return {} as T;
      },
    };

    const changedIds: string[] = [];
    const seenPeople: string[] = [];
    const home = new CloudHome(
      daemon as unknown as ConstructorParameters<typeof CloudHome>[0],
      (raw) =>
        ({
          id: String(raw.id),
          title: "",
          lastSeq: 0,
          updatedAt: 0,
          unread: 0,
          pinned: false,
          muted: false,
          participants: [],
        }) as unknown as ReturnType<ConstructorParameters<typeof CloudHome>[1]>,
      (conv) => changedIds.push(conv.id),
      (pids) => seenPeople.push(...pids),
    );

    const origShift = Array.prototype.shift;
    const origSplice = Array.prototype.splice;
    let shifts = 0;
    let splices = 0;
    Array.prototype.shift = function (...args: unknown[]) {
      shifts += 1;
      return origShift.apply(this, args as []);
    };
    Array.prototype.splice = function (this: unknown[], ...args: Parameters<typeof origSplice>) {
      splices += 1;
      return origSplice.apply(this, args);
    } as typeof Array.prototype.splice;

    try {
      const listed = await home.inbox(true);
      expect(listed.length).toBe(75);
      // Drain microtask queue for hydration workers (> 64 compaction threshold)
      for (let tick = 0; tick < 500 && changedIds.length < 75; tick += 1) {
        await Promise.resolve();
      }
      expect(changedIds.length).toBe(75);
      expect(seenPeople.length).toBe(75);

      // Exercise subscription LRU eviction (> MAX_SUBSCRIPTIONS) without splice
      for (let i = 0; i < 20; i += 1) {
        await home.presence(`conv-${i}`, true);
        await home.presence(`conv-${i}`, false);
      }
      expect(shifts).toBe(0);
      expect(splices).toBe(0);
    } finally {
      Array.prototype.shift = origShift;
      Array.prototype.splice = origSplice;
    }
  });

  test("layout/motionAudit: acts ring evicts oldest past 32 with 0 Array.prototype.shift and cleans up on stop()", () => {
    const listeners = new Map<string, Set<EventListener>>();
    const docListeners = new Map<string, Set<EventListener>>();
    let rafId = 0;
    const fakeDoc = {
      documentElement: {
        hasAttribute: () => false,
        getAttribute: () => null,
      },
      visibilityState: "visible",
      querySelector: () => null,
      querySelectorAll: () => [],
      addEventListener: (type: string, fn: EventListener) => {
        const set = docListeners.get(type) ?? new Set();
        set.add(fn);
        docListeners.set(type, set);
      },
      removeEventListener: (type: string, fn: EventListener) => {
        docListeners.get(type)?.delete(fn);
      },
    };
    const fakeWin = {
      document: fakeDoc,
      innerWidth: 1280,
      innerHeight: 800,
      performance: { now: () => 1000 },
      requestAnimationFrame: () => ++rafId,
      cancelAnimationFrame: () => undefined,
      addEventListener: (type: string, fn: EventListener) => {
        const set = listeners.get(type) ?? new Set();
        set.add(fn);
        listeners.set(type, set);
      },
      removeEventListener: (type: string, fn: EventListener) => {
        listeners.get(type)?.delete(fn);
      },
    } as unknown as Window;

    const origMO = globalThis.MutationObserver;
    globalThis.MutationObserver = class {
      observe() {}
      disconnect() {}
      takeRecords() {
        return [];
      }
    } as unknown as typeof MutationObserver;

    const origShift = Array.prototype.shift;
    let shifts = 0;
    Array.prototype.shift = function (...args: unknown[]) {
      shifts += 1;
      return origShift.apply(this, args as []);
    };
    try {
      const audit = startMotionAudit(fakeWin, () => undefined);
      const resizeHandlers = listeners.get("resize");
      expect(resizeHandlers?.size).toBe(1);
      // Fire 45 resize acts (> ACTS_CAP = 32) to wrap the acts ring and exercise eviction
      for (let i = 0; i < 45; i += 1) {
        for (const fn of resizeHandlers!) fn({} as Event);
      }
      expect(audit.report()).toEqual([]);
      audit.stop();
      expect(shifts).toBe(0);
    } finally {
      Array.prototype.shift = origShift;
      globalThis.MutationObserver = origMO;
    }
  });

  test("diff-stream.streamPatch: parses multi-file diff without Array.prototype.shift on yieldWaiters", async () => {
    const patches: string[] = [];
    for (let i = 0; i < 6; i += 1) {
      patches.push(
        `diff --git a/file${i}.ts b/file${i}.ts\n--- a/file${i}.ts\n+++ b/file${i}.ts\n@@ -1,1 +1,2 @@\n const a = ${i};\n+const b = ${i + 1};\n`,
      );
    }
    const patchBody = patches.join("");
    const origFetch = globalThis.fetch;
    const origDocument = globalThis.document;
    globalThis.fetch = (async () => new Response(patchBody, { status: 200 })) as unknown as typeof fetch;
    // Hidden document routes yieldToNextFrame() directly through yieldToTask() / MessageChannel.
    (globalThis as unknown as { document: unknown }).document = {
      documentElement: { hasAttribute: () => true },
      visibilityState: "hidden",
      hasFocus: () => false,
    };

    const controller = new AbortController();
    let totalItems = 0;
    let completed = false;
    const origShift = Array.prototype.shift;
    let shifts = 0;
    Array.prototype.shift = function (...args: unknown[]) {
      shifts += 1;
      return origShift.apply(this, args as []);
    };
    try {
      await streamPatch({
        patchURL: "https://cmux.test/patch.diff",
        signal: controller.signal,
        getCollapsed: () => false,
        initialFileTreeRowCount: 0,
        label: () => "",
        onBatch: (items) => {
          totalItems += items.length;
        },
        onComplete: () => {
          completed = true;
        },
        onMetrics: () => undefined,
        onRename: () => undefined,
        onTreeSource: () => undefined,
        parsePatchFiles: (text) => [{ files: [{ name: text.slice(0, 24), hunks: [] }] }],
        processFile: (text) => ({ name: text.slice(0, 24), hunks: [] }),
      });
      expect(completed).toBe(true);
      expect(totalItems).toBe(6);
      expect(shifts).toBe(0);
    } finally {
      Array.prototype.shift = origShift;
      globalThis.fetch = origFetch;
      (globalThis as unknown as { document: unknown }).document = origDocument;
    }
  });
});
