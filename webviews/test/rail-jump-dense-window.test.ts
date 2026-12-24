// Regression tests for dense-chat far scroll-rail jumps, mid-chat olderRoom preservation,
// post-paint older-backfill deferral on rail jumps, and non-stylesheet <head> motion token caching.
import { afterEach, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { EventRecord } from "../src/agent-session/acpmux/direct";
import { HELD_RECORDS } from "../src/agent-session/acpmux/direct";
import { OlderAsk } from "../src/agent-session/acpmux/list/listOlderAsk";
import { olderRoom } from "../src/agent-session/acpmux/list/listOlderRoom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { PromptHeads } from "../src/agent-session/acpmux/promptHeads";
import { motionToken } from "../src/ui/motion/motionTokens";
import { connectClient, FakeDaemon, VirtualClock } from "../bench/stateGrowth";

const SESSION = "dense-rail-jump";
let clock: VirtualClock | undefined;

afterEach(() => {
  clock?.uninstall();
  clock = undefined;
});

function denseEvents(turns: number): EventRecord[] {
  const out: EventRecord[] = [];
  const bigBody = "x".repeat(4000);
  let seq = 1;
  for (let t = 0; t < turns; t += 1) {
    const at = 1_700_000_000_000 + t * 1000;
    out.push({
      sessionId: SESSION,
      seq: seq++,
      at,
      dir: "mux",
      kind: "user_message",
      msg: { text: `Turn ${t + 1}: dense prompt`, promptId: `p-${t + 1}` },
    });
    for (let c = 0; c < 4; c += 1) {
      out.push({
        sessionId: SESSION,
        seq: seq++,
        at: at + c + 1,
        dir: "in",
        kind: "agent_message_chunk",
        msg: {
          method: "session/update",
          params: {
            sessionId: SESSION,
            update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: bigBody } },
          },
        },
      } as EventRecord);
    }
    out.push({
      sessionId: SESSION,
      seq: seq++,
      at: at + 10,
      dir: "mux",
      kind: "turn_result",
      msg: { status: "completed" },
    });
  }
  return out;
}

test("far loadThrough on a dense chat reads forward from seq in 1 RPC without missing target or collapsing to 1 turn", async () => {
  clock = new VirtualClock().install();
  const events = denseEvents(400);
  const daemon = new FakeDaemon();
  daemon.add(
    { sessionId: SESSION, cwd: "/home/dev/x", title: "dense", harness: "claude", status: "idle", updatedAt: clock.now },
    [...events],
  );
  const { client } = await connectClient(daemon, SESSION, clock);
  const internal = client as any;
  const tailStart: number = internal.firstSeq;
  const prompts = events.filter((event) => event.kind === "user_message" && event.seq < tailStart);
  expect(tailStart - prompts[100]!.seq).toBeGreaterThan(HELD_RECORDS);
  internal.promptIndex = {
    sessionId: SESSION,
    generation: internal.selectionGeneration,
    tries: 1,
    retryAt: 0,
    heads: PromptHeads.fromRows(
      prompts.map((event): AcpmuxRow => ({
        id: `user-${event.seq}`,
        version: 1,
        at: event.at,
        kind: "user",
        text: String((event.msg as any)?.text ?? ""),
      })),
    ),
  };

  const reads: Array<{ afterSeq?: number; beforeSeq?: number; maxBytes?: number }> = [];
  const typed = internal.typed.bind(internal);
  internal.typed = (method: string, params: any, ...rest: unknown[]) => {
    if (method === "_acpmux/events") {
      reads.push({ afterSeq: params.afterSeq, beforeSeq: params.beforeSeq, maxBytes: params.maxBytes });
    }
    return typed(method, params, ...rest);
  };

  const target = prompts[100]!.seq;
  const jumped = client.loadThrough(target);
  await clock.advance(60_000);
  expect(await jumped).toBe(true);

  expect(reads.length).toBe(1);
  expect(reads[0]!.afterSeq).toBe(target - 1);
  expect(reads[0]!.beforeSeq).toBeUndefined();
  expect(internal.firstSeq).toBe(target);
  const heldPrompts = (internal.events as EventRecord[]).filter((e) => e.kind === "user_message").length;
  expect(heldPrompts).toBeGreaterThan(5);
  expect(client.hasNewerLeft()).toBe(true);
  client.close();
});

test("olderRoom does not collapse to 0 on a short mid-chat window when loadsNewer is true", () => {
  const rows: AcpmuxRow[] = [
    { id: "u-354", kind: "user", text: "Turn 354", version: 1, at: 1 },
    { id: "a-354", kind: "assistant", text: "Reply 354", version: 1, at: 2 },
  ];
  const next = olderRoom(undefined, {
    sessionId: SESSION,
    rows,
    geometry: { topAt: (index) => index * 120 },
    rowsHeight: 240,
    loadsOlder: true,
    loadsNewer: true,
    earlier: 353,
    promptCount: 1500,
    before: undefined,
    rose: 0,
    dragging: false,
    scrolling: false,
    viewHeight: 820,
    content: 280,
    under: 0,
  });
  expect(next.room).toBeGreaterThan(0);
  expect(next.gone).toBeUndefined();
});

test("OlderAsk.deferUntilPaint defers non-fill non-reader asks until after paint while keeping fill immediate", () => {
  let now = 0;
  let raf: (() => void) | undefined;
  let timer: (() => void) | undefined;
  let rechecked = 0;
  const asks: Array<{ rising: boolean; fill: boolean }> = [];
  const ask = new OlderAsk(
    {
      now: () => now,
      frame: (run) => {
        raf = run;
        return 1;
      },
      timer: (run) => {
        timer = run;
        return 1;
      },
      cancelTimer: () => {
        timer = undefined;
      },
    },
    () => {
      rechecked += 1;
    },
  );
  // First mark as painted (simulating an already-open chat before a rail jump).
  ask.check(
    {
      ask: (rising, fill) => {
        asks.push({ rising, fill });
      },
      under: 10_000,
      viewHeight: 800,
      fill: false,
      key: "row-tail:100",
    },
    false,
    false,
  );
  // Rail jump calls deferUntilPaint(): non-fill ask at top must wait for paint.
  ask.deferUntilPaint();
  ask.check(
    {
      ask: (rising, fill) => {
        asks.push({ rising, fill });
      },
      under: 0,
      viewHeight: 800,
      fill: false,
      key: "row-354:2500",
    },
    false,
    false,
  );
  expect(asks.length).toBe(0);
  expect(raf).toBeDefined();
  raf?.();
  timer?.();
  expect(rechecked).toBe(1);

  // Fill ask still runs immediately even right after deferUntilPaint().
  ask.deferUntilPaint();
  ask.check(
    {
      ask: (rising, fill) => {
        asks.push({ rising, fill });
      },
      under: 0,
      viewHeight: 800,
      fill: true,
      key: "row-short:2500",
    },
    false,
    false,
  );
  expect(asks).toEqual([{ rising: false, fill: true }]);
});

test("motionToken ignores non-stylesheet <head> mutations while invalidating on stylesheet changes", async () => {
  const dom = new JSDOM("<!doctype html><html><head><title>A</title></head><body></body></html>", {
    url: "http://localhost/",
    virtualConsole: new VirtualConsole(),
  });
  const doc = dom.window.document;
  const root = doc.documentElement;
  const ms = (n: number) => `${n}ms`;
  const initialDuration = ms(180);
  const updatedDuration = ms(0);
  let calls = 0;
  let current = initialDuration;
  dom.window.getComputedStyle = (() => {
    calls += 1;
    return {
      getPropertyValue: (name: string) => (name === "--agent-motion-in" ? current : ""),
    } as CSSStyleDeclaration;
  }) as typeof dom.window.getComputedStyle;

  expect(motionToken(root, "--agent-motion-in", doc)).toBe(initialDuration);
  expect(calls).toBe(1);

  // Mutating <title> and adding <meta> must not bump the motion token epoch.
  doc.title = "B";
  const meta = doc.createElement("meta");
  meta.setAttribute("name", "test");
  doc.head.appendChild(meta);
  await Promise.resolve();
  expect(motionToken(root, "--agent-motion-in", doc)).toBe(initialDuration);
  expect(calls).toBe(1);

  // Adding a <style> element must invalidate the cache.
  current = updatedDuration;
  const style = doc.createElement("style");
  style.textContent = `:root { --agent-motion-in: ${updatedDuration}; }`;
  doc.head.appendChild(style);
  await Promise.resolve();
  expect(motionToken(root, "--agent-motion-in", doc)).toBe(updatedDuration);
  expect(calls).toBe(2);
  dom.window.close();
});
