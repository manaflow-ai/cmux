import { describe, expect, test } from "bun:test";
import {
  ChatPerfCapture,
  arrivalSummary,
  frameSummary,
  keydownSummary,
  layoutShiftSummary,
  longTaskSummary,
  type CaptureEnv,
} from "../src/agent-session/acpmux/chatPerfCapture";
import type { EventRecord } from "../src/agent-session/acpmux/eventRecord";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { AcpmuxPerf } from "../src/agent-session/acpmux/perf";
import { PerfReporter, type PerfReporterEnv } from "../src/agent-session/acpmux/perfReporter";
import {
  KEPT_EVENTS,
  hostTailOf,
  keptEvents,
  packStreamed,
  unpackStreamed,
  type KeptTail,
} from "../src/agent-session/acpmux/tailCache";
import { AcpWireLog } from "../src/agent-session/acpmux/wire";
import { ChiefWire, type ChiefIdentity, type SocketLike } from "../src/chief-web/wire";
import { ProtocolError, ProtocolErrorCode } from "../src/protocol/errors";
import { IntentStore, defineIntent } from "../src/protocol/intents/store";
import { ByteStream, type ByteStreamHost } from "../src/protocol/stream";

function chunkEvent(
  seq: number,
  text: string,
  opts: {
    kind?: "agent_message_chunk" | "agent_thought_chunk";
    at?: number;
    extraMsg?: Record<string, unknown>;
    extraContent?: Record<string, unknown>;
  } = {},
): EventRecord {
  const kind = opts.kind ?? "agent_message_chunk";
  return {
    seq,
    at: opts.at ?? seq * 10,
    dir: "agent",
    kind,
    msg: {
      jsonrpc: "2.0",
      method: "session/update",
      ...opts.extraMsg,
      params: {
        sessionId: "s-1",
        update: {
          sessionUpdate: kind,
          content: { type: "text", text, ...opts.extraContent },
        },
      },
    },
  };
}

function userEvent(seq: number, text: string): EventRecord {
  return {
    seq,
    at: seq * 10,
    dir: "mux",
    kind: "user_message",
    msg: { text },
  };
}

describe("Wave 69 — O(1) rings/queues & zero-stringify hot paths across tailCache, perfReporter, chatPerfCapture, ByteStream, IntentStore, and ChiefWire", () => {
  test("tailCache: keptEvents & packStreamed group streamed runs with 0 JSON.stringify calls and lossless unpack", () => {
    const events: EventRecord[] = [];
    let seq = 1;
    // Build multi-chunk streamed runs with extra metadata keys
    for (let turn = 0; turn < 12; turn += 1) {
      events.push(userEvent(seq++, `prompt-${turn}`));
      for (let c = 0; c < 40; c += 1) {
        events.push(chunkEvent(seq++, `t${turn}:${c} `, { kind: "agent_thought_chunk" }));
      }
      for (let c = 0; c < 40; c += 1) {
        events.push(
          chunkEvent(seq++, `a${turn}:${c} `, {
            kind: "agent_message_chunk",
            extraContent: { channel: "main", unused: undefined },
          }),
        );
      }
      // Different extra metadata starts a distinct run
      events.push(
        chunkEvent(seq++, "distinct-meta", {
          kind: "agent_message_chunk",
          extraContent: { channel: "other" },
        }),
      );
    }

    const origStringify = JSON.stringify;
    let stringifyCalls = 0;
    JSON.stringify = ((...args: Parameters<typeof JSON.stringify>) => {
      stringifyCalls += 1;
      return origStringify(...args);
    }) as typeof JSON.stringify;

    try {
      const kept = keptEvents(events);
      expect(kept.length).toBe(events.length);
      const packed = packStreamed(kept);
      // 12 turns * (1 user + 1 packed thought + 1 packed answer + 1 distinct-meta) = 48 records
      expect(packed.length).toBe(48);
      expect(stringifyCalls).toBe(0);

      const unpacked = unpackStreamed(packed);
      expect(unpacked).toEqual(kept);

      // Verify KEPT_EVENTS cap counts each streamed run once and never cuts mid-run.
      const many: EventRecord[] = [];
      for (let i = 0; i < KEPT_EVENTS + 5; i += 1) {
        many.push(userEvent(i * 10 + 1, `u-${i}`));
        many.push(chunkEvent(i * 10 + 2, "x"));
        many.push(chunkEvent(i * 10 + 3, "y"));
      }
      const capped = keptEvents(many);
      expect(stringifyCalls).toBe(0);
      expect(packStreamed(capped).length).toBe(KEPT_EVENTS);
    } finally {
      JSON.stringify = origStringify;
    }
  });

  test("tailCache.hostTailOf: trims opener-bounded tail linearly without O(N^2) slices or redundant JSON.stringify", () => {
    const bigPayload = "z".repeat(40_000);
    const opener = userEvent(1, "p".repeat(60_000));
    const events: EventRecord[] = [
      { seq: 0, at: 0, dir: "agent", kind: "available_commands_update", msg: { cmds: ["old"] } },
      opener,
      { seq: 2, at: 20, dir: "agent", kind: "available_commands_update", msg: { cmds: ["new"] } },
      { seq: 3, at: 30, dir: "agent", kind: "tool_call", msg: { payload: bigPayload } },
      { seq: 4, at: 40, dir: "agent", kind: "tool_call", msg: { payload: bigPayload } },
      { seq: 5, at: 50, dir: "agent", kind: "tool_call", msg: { payload: bigPayload } },
      { seq: 6, at: 60, dir: "agent", kind: "tool_call", msg: { payload: bigPayload } },
      { seq: 7, at: 70, dir: "agent", kind: "tool_call", msg: { payload: bigPayload } },
      { seq: 8, at: 80, dir: "agent", kind: "tool_call", msg: { payload: bigPayload } },
    ];
    const tail: KeptTail = {
      events,
      summary: undefined,
      turnOpener: undefined,
      historyExhausted: true,
      queue: [],
      configSeq: 0,
      usageFromSeq: 0,
    };

    const origStringify = JSON.stringify;
    let stringifyCalls = 0;
    JSON.stringify = ((...args: Parameters<typeof JSON.stringify>) => {
      stringifyCalls += 1;
      return origStringify(...args);
    }) as typeof JSON.stringify;
    try {
      const bounded = hostTailOf(tail);
      expect(bounded).toBeDefined();
      expect(bounded!.turnOpener).toEqual(opener);
      // Old available_commands_update dropped; bounded events + opener fit within 256 KiB.
      expect(bounded!.events.some((e) => e.seq === 0)).toBe(false);
      expect(bounded!.historyExhausted).toBe(false);
      // 1 (rest) + at most packed.length (newestWithinWithBytes) + 1 (opener) — never 2-3x per event.
      expect(stringifyCalls).toBeLessThanOrEqual(events.length + 2);
    } finally {
      JSON.stringify = origStringify;
    }
  });

  test("perfReporter: sendStarted eviction & flushSends operate with 0 Array.prototype.shift", () => {
    let now = 1_000;
    let frameId = 0;
    const frames = new Map<number, (t: number) => void>();
    const perf = new AcpmuxPerf();
    const wire = new AcpWireLog(
      () => 0,
      () => 0,
    );
    const env: PerfReporterEnv = {
      perf,
      wire,
      now: () => now,
      wall: () => now,
      every: () => 1,
      stopEvery: () => undefined,
      frame: (cb) => {
        const id = ++frameId;
        frames.set(id, cb);
        return id;
      },
      cancelFrame: (id) => frames.delete(id as number),
      afterPaint: (cb) => cb(),
      observe: () => undefined,
      probe: {
        sendRows: () => ({ user: true, reserved: true }),
        rowIds: () => [],
      },
    };
    const reporter = new PerfReporter(env);
    reporter.setOn(true);

    const origShift = Array.prototype.shift;
    let shifts = 0;
    Array.prototype.shift = function (...args: unknown[]) {
      shifts += 1;
      return origShift.apply(this, args as []);
    };
    try {
      // Push 20 sends (> SENDS_CAP = 8) to trigger repeated FIFO eviction and head compaction.
      for (let i = 0; i < 20; i += 1) {
        now += 10;
        reporter.sendStarted({
          rowId: `row-${i}`,
          start: now,
          fromKey: true,
          transport: "local",
          freshChat: false,
          rows: 10,
        });
      }
      // Mark first token on active sends and advance past settle window to flush all.
      reporter.tokenCame(now);
      for (const [, cb] of Array.from(frames)) cb(now);
      frames.clear();
      now += 20_000;
      reporter.flushSends();
      expect(shifts).toBe(0);
    } finally {
      Array.prototype.shift = origShift;
      reporter.setOn(false);
    }
  });

  test("chatPerfCapture: 120Hz painting queue uses 0 Array.prototype.shift and summary helpers match parity", async () => {
    let now = 0;
    let frameCb: ((t: number) => void) | undefined;
    let paintCb: (() => void) | undefined;
    let drawCb: (() => void) | undefined;
    let timerCb: (() => void) | undefined;
    let pendingPosts = 0;

    const env: CaptureEnv = {
      now: () => now,
      visibility: () => "visible",
      onVisibilityChange: () => () => undefined,
      requestFrame: (cb) => {
        frameCb = cb;
        return 1;
      },
      cancelFrame: () => {
        frameCb = undefined;
      },
      setTimer: (cb) => {
        timerCb = cb;
        return 1;
      },
      clearTimer: () => {
        timerCb = undefined;
      },
      channel: (onMessage) => {
        paintCb = onMessage;
        return {
          post: () => {
            pendingPosts += 1;
          },
          close: () => {
            paintCb = undefined;
          },
        };
      },
      watchDraws: (onDraw) => {
        drawCb = onDraw;
        return {
          disconnect: () => {
            drawCb = undefined;
          },
        };
      },
      supportedEntryTypes: () => [],
      observe: () => undefined,
    };

    const capture = new ChatPerfCapture();
    const origShift = Array.prototype.shift;
    let shifts = 0;
    Array.prototype.shift = function (...args: unknown[]) {
      shifts += 1;
      return origShift.apply(this, args as []);
    };
    try {
      const done = capture.capture({ seconds: 1 }, env);
      // Simulate 160 frames with overlapping arrival batches and delayed paint drain (>64 to exercise compaction).
      for (let f = 0; f < 160; f += 1) {
        now += 8;
        capture.arrived("agent_message_chunk", now - 1.5, now);
        drawCb?.();
        frameCb?.(now);
        // Drain every 2 frames so painting queue grows and advances head / compacts.
        if (f % 2 === 1) {
          while (pendingPosts > 0) {
            pendingPosts -= 1;
            now += 2;
            paintCb?.();
          }
        }
      }
      // Leave 1 arrival in `painting` (drawn in frame, not yet painted) + 1 in `pending`
      now += 8;
      capture.arrived("tool_call", now - 2, now);
      drawCb?.();
      frameCb?.(now);
      capture.arrived("other", now - 1, now);

      timerCb?.();
      const report = (await done) as {
        records: { all: { count: number }; agent_message_chunk: { count: number }; unpainted: number };
      };
      expect(shifts).toBe(0);
      expect(report.records.all.count).toBe(160);
      expect(report.records.agent_message_chunk.count).toBe(160);
      expect(report.records.unpainted).toBe(2);
    } finally {
      Array.prototype.shift = origShift;
    }

    // Verify summary helpers parity
    const arr = arrivalSummary([
      { kind: "tool_call", apply: 2, paint: 10 },
      { kind: "agent_message_chunk", apply: 1, paint: 8 },
      { kind: "agent_message_chunk", apply: 3, paint: 16 },
    ]);
    expect(arr.all.count).toBe(3);
    expect(arr.tool_call.count).toBe(1);
    expect(arr.agent_message_chunk.count).toBe(2);
    expect(arr.other.count).toBe(0);

    const fr = frameSummary([0, 8, 16, 52, 110]);
    expect(fr.count).toBe(5);
    expect(fr.over_33_ms).toBe(2);
    expect(fr.over_50_ms).toBe(1);
    expect(fr.interval_max_ms).toBe(58);

    const lt = longTaskSummary(
      [
        {
          duration: 85,
          scripts: [{ invoker: "rAF", sourceURL: "app.js?v=1", sourceFunctionName: "tick", duration: 40 }],
        },
        {
          duration: 125,
          blockingDuration: 60,
          scripts: [{ invoker: "rAF", sourceURL: "app.js#hash", sourceFunctionName: "tick", duration: 50 }],
        },
      ],
      "long-animation-frame",
    );
    expect(lt.count).toBe(2);
    expect(lt.longest_ms).toBe(125);
    expect(lt.total_ms).toBe(210);
    expect(lt.blocking_ms).toBe(95);
    expect(lt.script_ms).toBe(90);
    expect(lt.top_scripts[0]!.count).toBe(2);
    expect(lt.top_scripts[0]!.total_ms).toBe(90);

    const kd = keydownSummary([
      { name: "click", duration: 99 },
      { name: "keydown", duration: 24 },
      { name: "keydown", duration: 16 },
    ]);
    expect(kd.count).toBe(2);
    expect(kd.max_ms).toBe(24);

    const ls = layoutShiftSummary([
      { value: 0.1, hadRecentInput: true },
      { value: 0.05 },
      { value: 0.025, hadRecentInput: false },
    ]);
    expect(ls).toEqual({ count: 2, sum: 0.075 });
  });

  test("ByteStream: O(1) write queue uses 0 Array.prototype.shift and single-listener dispatch avoids Array.from", async () => {
    const frames: number[] = [];
    let ended = false;
    const host: ByteStreamHost = {
      sendFrame: (_stream, payload) => frames.push(payload[0]!),
      sendCredit: () => undefined,
      sendEnd: () => {
        ended = true;
      },
      forget: () => undefined,
    };
    const stream = new ByteStream(host, 1, "test.stream", { window: 1024 });
    stream.start();

    const origShift = Array.prototype.shift;
    const origFrom = Array.from;
    let shifts = 0;
    let arrayFromCalls = 0;
    Array.prototype.shift = function (...args: unknown[]) {
      shifts += 1;
      return origShift.apply(this, args as []);
    };
    Array.from = function (...args: Parameters<typeof Array.from>) {
      arrayFromCalls += 1;
      return origFrom(...args);
    } as typeof Array.from;

    try {
      // Queue 150 writes before granting credit so writeHead advances past compaction threshold (64).
      const pending: Promise<void>[] = [];
      for (let i = 0; i < 150; i += 1) {
        pending.push(stream.write(new Uint8Array([i % 256])));
      }
      // Drain in small credit chunks so writeHead compacts mid-drain.
      for (let i = 0; i < 150; i += 1) {
        stream.receiveCredit(1);
      }
      await Promise.all(pending);
      expect(frames.length).toBe(150);
      expect(frames[0]).toBe(0);
      expect(frames[149]).toBe(149);

      // Single-listener dispatch fast path preserves snapshot semantics without Array.from.
      const received: number[] = [];
      let secondCalled = false;
      stream.onData((chunk) => {
        received.push(chunk[0]!);
        // Adding a listener mid-dispatch must NOT fire for the current chunk.
        if (received.length === 1) {
          stream.onData(() => {
            secondCalled = true;
          });
        }
      });
      stream.receiveData(new Uint8Array([42]), 0);
      expect(received).toEqual([42]);
      expect(secondCalled).toBe(false);
      expect(arrayFromCalls).toBe(0);
      expect(shifts).toBe(0);

      await stream.end();
      expect(ended).toBe(true);
    } finally {
      Array.prototype.shift = origShift;
      Array.from = origFrom;
    }

    // Fail rejects only remaining queued writes after partial drain.
    const stream2 = new ByteStream(host, 2, "test.fail");
    const w1 = stream2.write(new Uint8Array([1]));
    const w2 = stream2.write(new Uint8Array([2]));
    stream2.receiveCredit(1);
    await w1;
    stream2.fail(new ProtocolError(ProtocolErrorCode.closed, "closed"));
    await expect(w2).rejects.toThrow("closed");
  });

  test("IntentStore: O(1) trace ring, single-listener notify, and single-pass status()", async () => {
    const store = new IntentStore({
      initial: { count: 0 },
      kinds: {
        inc: defineIntent<{ count: number }, { resource: string; delta: number }>({
          op: null,
          resource: (p) => p.resource,
          apply: (s, p) => ({ count: s.count + p.delta }),
        }),
        remote: defineIntent<{ count: number }, { resource: string; delta: number }>({
          op: "remote.inc",
          resource: (p) => p.resource,
          apply: (s, p) => ({ count: s.count + p.delta }),
        }),
      },
      traceLimit: 5,
    });

    const origShift = Array.prototype.shift;
    const origFrom = Array.from;
    let shifts = 0;
    let arrayFromCalls = 0;
    Array.prototype.shift = function (...args: unknown[]) {
      shifts += 1;
      return origShift.apply(this, args as []);
    };
    Array.from = function (...args: Parameters<typeof Array.from>) {
      arrayFromCalls += 1;
      return origFrom(...args);
    } as typeof Array.from;

    try {
      let notifications = 0;
      const unsub = store.subscribe(() => {
        notifications += 1;
      });
      for (let i = 0; i < 12; i += 1) {
        store.dispatch("inc", { resource: `r-${i}`, delta: 1 });
      }
      expect(store.getState().count).toBe(12);
      expect(notifications).toBe(12);
      const traced = store.trace();
      expect(traced.map((t) => t.resource)).toEqual(["r-7", "r-8", "r-9", "r-10", "r-11"]);
      expect(shifts).toBe(0);
      expect(arrayFromCalls).toBe(0);

      // Queued remote intent -> pending status; unrelated resource -> idle.
      store.dispatch("remote", { resource: "doc-1", delta: 1 });
      expect(store.status("doc-1")).toBe("pending");
      expect(store.status("other")).toBe("idle");

      // Link loss transitions resource to waiting status.
      store.setSender({
        call: async () => {
          throw new ProtocolError(ProtocolErrorCode.closed, "link lost");
        },
      });
      await Promise.resolve();
      await Promise.resolve();
      expect(store.status("doc-1")).toBe("waiting");
      unsub();
    } finally {
      Array.prototype.shift = origShift;
      Array.from = origFrom;
    }

    // traceLimit = 0 stays empty without crashing.
    const noTrace = new IntentStore({
      initial: 0,
      kinds: {
        bump: defineIntent<number, void>({ op: null, resource: () => "x", apply: (s) => s + 1 }),
      },
      traceLimit: 0,
    });
    noTrace.dispatch("bump", undefined);
    expect(noTrace.trace()).toEqual([]);
  });

  test("ChiefWire: O(1) ended tombstone Set eviction (cap 512) and zero-shift single/multi-step draw()", async () => {
    const socket: SocketLike & { frame: (f: Record<string, unknown>) => Promise<void> } = {
      onopen: null,
      onmessage: null,
      onclose: null,
      send: () => undefined,
      close: () => undefined,
      async frame(f: Record<string, unknown>) {
        await this.onmessage?.({ data: JSON.stringify(f) });
      },
    };
    const identity: ChiefIdentity = {
      handle: "sam",
      mainConversationId: "conv_chief",
      chiefId: "chief_sam",
    };
    let latestLive: AcpmuxRow[] = [];
    const wire = new ChiefWire(
      {
        identity,
        ticket: async () => ({ websocketUrl: "wss://example.test", ticket: "t" }),
        open: () => socket,
      },
      {
        connection: () => undefined,
        rows: (_committed, live) => {
          latestLive = live;
        },
      },
    );
    wire.connect();
    await Promise.resolve();
    socket.onopen?.();
    await socket.frame({ t: "welcome", principal: { user: "user_sam" } });
    await socket.frame({
      t: "snapshot",
      stream: `conv:${identity.mainConversationId}`,
      seq: 1,
      state: {
        id: identity.mainConversationId,
        participants: [
          { id: "user_sam", kind: "human", display_name: "Sam" },
          { id: "agent_chief", kind: "agent", agent_class: "mux", display_name: "Chief" },
        ],
      },
      rows: { table: "msg", rows: [] },
    });
    await socket.frame({ type: "run.live", conversation: identity.mainConversationId, runs: [] });

    const origShift = Array.prototype.shift;
    let shifts = 0;
    Array.prototype.shift = function (...args: unknown[]) {
      shifts += 1;
      return origShift.apply(this, args as []);
    };
    try {
      // End 520 runs (> 512 cap) via run.changed(failed): 0 shifts, oldest evicted, newest still tombstoned.
      for (let i = 0; i < 520; i += 1) {
        await socket.frame({
          type: "conversation-run-changed",
          conversation: identity.mainConversationId,
          run: { id: `run-${i}`, author: "agent_chief", status: "failed" },
        });
      }
      expect(shifts).toBe(0);

      // Late delta for a recent ended run (run-519) is ignored.
      await socket.frame({
        type: "step.delta",
        conversation: identity.mainConversationId,
        author: "agent_chief",
        run: "run-519",
        step: "talk:0",
        seq: 0,
        kind: "talk",
        text: "late",
      });
      expect(latestLive.length).toBe(0);

      // Oldest tombstone (run-0) was evicted past cap 512, so a new frame for run-0 is accepted.
      await socket.frame({
        type: "step.delta",
        conversation: identity.mainConversationId,
        author: "agent_chief",
        run: "run-0",
        step: "talk:0",
        seq: 0,
        kind: "talk",
        text: "evicted-reopened",
      });
      expect(latestLive.length).toBe(1);
      expect(latestLive[0]!.text).toBe("evicted-reopened");
      // End run-0 again so live tail is clean for multi-step check below.
      await socket.frame({
        type: "conversation-run-changed",
        conversation: identity.mainConversationId,
        run: { id: "run-0", author: "agent_chief", status: "failed" },
      });
      expect(latestLive.length).toBe(0);

      // Multi-step talk ordering (talk:2, talk:0, talk:1 + thought ignored).
      await socket.frame({
        type: "step.delta",
        conversation: identity.mainConversationId,
        author: "agent_chief",
        run: "run-live",
        step: "talk:2",
        seq: 0,
        kind: "talk",
        text: "third",
      });
      expect(latestLive.length).toBe(1);
      expect(latestLive[0]!.text).toBe("third");

      await socket.frame({
        type: "step.delta",
        conversation: identity.mainConversationId,
        author: "agent_chief",
        run: "run-live",
        step: "thought:0",
        seq: 0,
        kind: "thought",
        text: "secret",
      });
      expect(latestLive[0]!.text).toBe("third");

      await socket.frame({
        type: "step.delta",
        conversation: identity.mainConversationId,
        author: "agent_chief",
        run: "run-live",
        step: "talk:0",
        seq: 0,
        kind: "talk",
        text: "first",
      });
      await socket.frame({
        type: "step.delta",
        conversation: identity.mainConversationId,
        author: "agent_chief",
        run: "run-live",
        step: "talk:1",
        seq: 0,
        kind: "talk",
        text: "second",
      });
      expect(latestLive[0]!.text).toBe("first\n\nsecond\n\nthird");
      expect(shifts).toBe(0);
    } finally {
      Array.prototype.shift = origShift;
      wire.stop();
    }
  });
});
