// l10n-allow-file: test fixtures for scroll rail jump and window replacement, not shipped UI.
// Leo: "scroll rail clicking and fast scroll need to be able to respond quickly".
// Verifies two whole-class rail-jump defects found by live long-chat dogfooding:
// 1. `indexedPage(seq)` reads forward from `seq - 1` (no `beforeSeq`), so heavy tool outputs right after
//    `seq` hitting `maxBytes` never omit `seq` and force `loadThrough` into an O(N) backward page walk.
// 2. `indexedPage(seq)` keys by exact `seq` (reusing resolved slices only when they actually contain `seq`),
//    so two prompts within one 240-seq bucket never suffer a byte-capped cache collision.
import { afterEach, expect, test } from "bun:test";
import type { EventRecord } from "../src/agent-session/acpmux/direct";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { PromptHeads } from "../src/agent-session/acpmux/promptHeads";
import { connectClient, FakeDaemon, VirtualClock } from "../bench/stateGrowth";

const SESSION = "rail-jump-heavy-forward";
let clock: VirtualClock | undefined;

afterEach(() => {
  clock?.uninstall();
  clock = undefined;
});

function buildHeavyChat(turns: number): EventRecord[] {
  const out: EventRecord[] = [];
  const big = "x".repeat(180_000); // ~180 KiB per tool update: 6 tools > 1 MiB OLDER_PAGE_BYTES within ~25 seqs
  let seq = 0;
  let at = Date.UTC(2026, 11, 1, 9, 0, 0);
  const push = (dir: string, kind: string, msg: Record<string, unknown>) => {
    seq += 1;
    at += 100;
    out.push({ sessionId: SESSION, seq, at, dir, kind, msg });
  };
  for (let t = 1; t <= turns; t += 1) {
    push("mux", "user_message", { text: `Prompt ${t}`, promptId: `p-${t}` });
    push("mux", "turn_started", { prompt: `Prompt ${t}` });
    for (let k = 0; k < 2; k += 1) {
      const id = `c-${t}-${k}`;
      push("in", "tool_call", {
        method: "session/update",
        params: {
          sessionId: SESSION,
          update: { sessionUpdate: "tool_call", toolCallId: id, title: `Read ${t}-${k}`, kind: "read" },
        },
      });
      push("in", "tool_call_update", {
        method: "session/update",
        params: {
          sessionId: SESSION,
          update: {
            sessionUpdate: "tool_call_update",
            toolCallId: id,
            status: "completed",
            content: [{ type: "content", content: { type: "text", text: t % 2 === 0 ? big : "ok" } }],
          },
        },
      });
    }
    push("in", "agent_message_chunk", {
      method: "session/update",
      params: {
        sessionId: SESSION,
        update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: `Reply ${t}` } },
      },
    });
    push("mux", "turn_result", { stopReason: "end_turn" });
  }
  return out;
}

async function setupHeavyClient(turns: number) {
  const events = buildHeavyChat(turns);
  const daemon = new FakeDaemon();
  daemon.add(
    { sessionId: SESSION, cwd: "/tmp/proj", title: "heavy", harness: "claude", status: "idle", updatedAt: clock!.now },
    [...events],
  );
  const { client } = await connectClient(daemon, SESSION, clock!);
  const internal = client as any;
  const tailStart: number = internal.firstSeq;
  const prompts = events.filter((event) => event.kind === "user_message" && event.seq < tailStart);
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
        text: String(event.msg.text ?? ""),
      })),
    ),
  };
  return { client, internal, events, prompts };
}

test("a far rail click on a heavy-output chat reads forward in one RPC without falling back to a backward walk", async () => {
  clock = new VirtualClock().install();
  const { client, internal, prompts } = await setupHeavyClient(260);
  const target = prompts[5]!.seq;
  const reads: Record<string, unknown>[] = [];
  const typed = internal.typed.bind(internal);
  internal.typed = (method: string, params: Record<string, unknown>, ...rest: unknown[]) => {
    if (method === "_acpmux/events") reads.push(params);
    return typed(method, params, ...rest);
  };

  const jumped = client.loadThrough(target);
  await clock.advance(60_000);
  expect(await jumped).toBe(true);
  // One forward read starting at `target - 1` (no `beforeSeq`), never a multi-page backward walk.
  expect(reads.length).toBe(1);
  expect(reads[0]!.afterSeq).toBe(target - 1);
  expect(reads[0]!.beforeSeq).toBeUndefined();
  expect(internal.firstSeq).toBe(target);
  expect(client.hasNewerLeft()).toBe(true);
  client.close();
});

test("two prompts in the same 240-seq bucket do not collide when a byte-capped slice omits the earlier prompt", async () => {
  clock = new VirtualClock().install();
  const { client, internal, prompts } = await setupHeavyClient(260);
  // Pick two prompts in the same 240-seq bucket separated by >1 MiB of tool output.
  const later = prompts[20]!.seq;
  const earlier = prompts[5]!.seq;
  expect(Math.floor(later / 240)).toBe(Math.floor(earlier / 240));

  const reads: Record<string, unknown>[] = [];
  const typed = internal.typed.bind(internal);
  internal.typed = (method: string, params: Record<string, unknown>, ...rest: unknown[]) => {
    if (method === "_acpmux/events") reads.push(params);
    return typed(method, params, ...rest);
  };

  // First jump to the later prompt (caches a forward slice starting at `later`).
  const firstJump = client.loadThrough(later);
  await clock.advance(60_000);
  expect(await firstJump).toBe(true);
  expect(reads.length).toBe(1);
  expect(internal.firstSeq).toBe(later);

  // Now jump to the earlier prompt in the same bucket: must NOT reuse `later`'s slice and fall back to a
  // backward `beforeSeq` walk (near jumps still prefetch neighbors and fill any byte-capped gap forward).
  reads.length = 0;
  const secondJump = client.loadThrough(earlier);
  await clock.advance(60_000);
  expect(await secondJump).toBe(true);
  expect(reads.length).toBeGreaterThanOrEqual(1);
  expect(reads[0]!.afterSeq).toBe(earlier - 1);
  expect(reads[0]!.beforeSeq).toBeUndefined();
  expect(reads.some((r) => r.beforeSeq !== undefined)).toBe(false);
  expect(internal.firstSeq).toBe(earlier);
  client.close();
});

test("cached slice reuse skips a prompt sitting at the tail edge without a complete turn", async () => {
  clock = new VirtualClock().install();
  const events: EventRecord[] = [];
  let seq = 1;
  let at = clock.now;
  const push = (kind: string, msg: Record<string, unknown>) => {
    events.push({ sessionId: SESSION, seq: seq++, at: (at += 10), dir: "mux", kind, msg });
  };
  for (let i = 1; i <= 40; i++) {
    push("user_message", { text: `Turn ${i}` });
    push("agent_message_chunk", { text: `Reply ${i}` });
    push("turn_completed", {});
  }
  const daemon = new FakeDaemon();
  daemon.add(
    { sessionId: SESSION, cwd: "/home/dev/x", title: "x", harness: "claude", status: "idle", updatedAt: clock.now },
    [...events],
  );
  const { client } = await connectClient(daemon, SESSION, clock);
  const internal = client as any;
  const prompts = events.filter((e) => e.kind === "user_message");
  const p1 = prompts[0]!.seq;
  const p2 = prompts[1]!.seq;
  const p3 = prompts[2]!.seq;

  // Seed a cached slice that holds p1 + its reply, p2 + its reply, and ends RIGHT ON p3 (no reply for p3).
  const key = `${SESSION}:${internal.selectionGeneration}:${p1}`;
  const truncatedSlice = events.filter((e) => e.seq >= p1 && e.seq <= p3);
  internal.indexedPages.set(key, Promise.resolve(truncatedSlice));
  internal.indexedPageData.set(key, truncatedSlice);

  const calls: Array<{ afterSeq?: number; beforeSeq?: number }> = [];
  const origTyped = internal.typed.bind(internal);
  internal.typed = (method: string, params: any) => {
    if (method === "_acpmux/events") calls.push({ afterSeq: params?.afterSeq, beforeSeq: params?.beforeSeq });
    return origTyped(method, params);
  };

  // p2 has a full turn inside the cached slice (followed by user_message p3) -> 0 RPC cache hit.
  const hitPage = await internal.indexedPage(p2);
  expect(hitPage.some((e: EventRecord) => e.seq === p2)).toBe(true);
  expect(calls.length).toBe(0);

  // p3 sits at the tail edge with no reply -> must NOT reuse truncatedSlice; fetches forward starting at p3.
  const freshPage = await internal.indexedPage(p3);
  expect(calls.length).toBe(1);
  expect(calls[0]!.afterSeq).toBe(p3 - 1);
  expect(calls[0]!.beforeSeq).toBeUndefined();
  expect(freshPage.some((e: EventRecord) => e.seq === p3 + 1 && e.kind === "agent_message_chunk")).toBe(true);
  client.close();
});
