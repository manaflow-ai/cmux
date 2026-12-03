// l10n-allow-file: test fixtures for forward rail jumps (`jumpNewer`), not shipped UI.
// Leo: "scroll rail clicking and fast scroll need to be able to respond quickly".
// Verifies two whole-class defects in `jumpNewer` found during long heavy-output chat dogfooding:
// 1. A partial forward page trims to complete turns (matching `jumpWindow`), and the parallel prior
//    read uses `OLDER_PAGE_BYTES` (1 MiB) and hands any partial prefix to `olderCarry` so `loadOlder`
//    never re-reads `beforeSeq: seq`.
// 2. When a single turn exceeds `OLDER_PAGE_BYTES`, `jumpNewer` captures `newerLeft.fold` so
//    `loadNewer` resumes folding that turn instead of resetting to `betweenTurns()`.
import { afterEach, expect, test } from "bun:test";
import type { EventRecord } from "../src/agent-session/acpmux/direct";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { PromptHeads } from "../src/agent-session/acpmux/promptHeads";
import { connectClient, FakeDaemon, VirtualClock } from "../bench/stateGrowth";

const SESSION = "jump-newer-whole-turns";
let clock: VirtualClock | undefined;

afterEach(() => {
  clock?.uninstall();
  clock = undefined;
});

function buildChat(turns: number, toolsPerTurn: (turn: number) => number, blobSize = 180_000): EventRecord[] {
  const out: EventRecord[] = [];
  const big = "y".repeat(blobSize);
  let seq = 0;
  let at = Date.UTC(2026, 11, 1, 10, 0, 0);
  const push = (dir: string, kind: string, msg: Record<string, unknown>) => {
    seq += 1;
    at += 100;
    out.push({ sessionId: SESSION, seq, at, dir, kind, msg });
  };
  for (let t = 1; t <= turns; t += 1) {
    push("mux", "user_message", { text: `Prompt ${t}`, promptId: `p-${t}` });
    push("mux", "turn_started", { prompt: `Prompt ${t}` });
    const tools = toolsPerTurn(t);
    const text = t >= 18 && t <= 32 ? big : "ok";
    for (let k = 0; k < tools; k += 1) {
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
            content: [{ type: "content", content: { type: "text", text } }],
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
    push("mux", "turn_result", { status: "completed", durationMs: 400 });
  }
  return out;
}

function seedPromptIndex(internal: any, events: EventRecord[]): EventRecord[] {
  const prompts = events.filter((e) => e.kind === "user_message");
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
        seq: event.seq,
        text: String(event.msg?.text ?? ""),
      })),
    ),
  };
  return prompts;
}

test("jumpNewer trims partial forward page to whole turns, reads full prior page, and carries partial prefix", async () => {
  clock = new VirtualClock().install();
  // 2 tools x 180 KiB = ~360 KiB per turn: 1 MiB page holds ~2 turns (~720 KiB) and cuts mid-turn 3.
  const events = buildChat(320, (t) => (t >= 18 && t <= 32 ? 2 : 1), 180_000);
  const daemon = new FakeDaemon();
  daemon.add(
    { sessionId: SESSION, cwd: "/home/dev/x", title: "heavy", harness: "claude", status: "idle", updatedAt: clock.now },
    [...events],
  );
  const { client } = await connectClient(daemon, SESSION, clock);
  const internal = client as any;
  const prompts = seedPromptIndex(internal, events);

  // Jump far back to turn 2 so `newerLeft` is active.
  const backJump = client.loadThrough(prompts[1]!.seq);
  await clock.advance(60_000);
  expect(await backJump).toBe(true);
  expect(client.hasNewerLeft()).toBe(true);

  const calls: Array<{ afterSeq?: number; beforeSeq?: number; maxBytes?: number }> = [];
  const origTyped = internal.typed.bind(internal);
  internal.typed = (method: string, params: any) => {
    if (method === "_acpmux/events")
      calls.push({ afterSeq: params?.afterSeq, beforeSeq: params?.beforeSeq, maxBytes: params?.maxBytes });
    return origTyped(method, params);
  };

  // Forward rail jump to turn 25 -> runs `jumpNewer`.
  const targetSeq = prompts[24]!.seq;
  const fwdJump = client.loadThrough(targetSeq);
  await clock.advance(60_000);
  expect(await fwdJump).toBe(true);

  // Parallel prior read used full OLDER_PAGE_BYTES (1 MiB) and landed whole turns above `targetSeq`.
  const priorRead = calls.find((c) => c.beforeSeq === targetSeq);
  expect(priorRead?.maxBytes).toBe(1024 * 1024);
  expect(internal.firstSeq).toBeLessThan(targetSeq);

  // Forward window trimmed to complete turns: last held event is a completed turn boundary, not mid-turn.
  const held: EventRecord[] = internal.events;
  expect(held.at(-1)!.kind).toBe("turn_result");
  expect(client.hasNewerLeft()).toBe(true);

  // Partial prefix from `prior` was saved into `olderCarry`, so `loadOlder` starts strictly before the carried bytes
  // and never re-requests `beforeSeq: targetSeq`.
  const beforeCount = calls.length;
  const older = client.loadOlder();
  await clock.advance(60_000);
  await older;
  const olderCalls = calls.slice(beforeCount);
  expect(olderCalls.some((c) => c.beforeSeq === targetSeq)).toBe(false);
  expect(olderCalls.length).toBeGreaterThan(0);
  expect(olderCalls[0]!.beforeSeq).toBeLessThan(internal.firstSeq + 100);
  client.close();
});

test("jumpNewer preserves turn fold state when a single turn exceeds OLDER_PAGE_BYTES", async () => {
  clock = new VirtualClock().install();
  // Turn 25 alone has 8 tools x 180 KiB (~1.44 MiB > 1 MiB OLDER_PAGE_BYTES).
  const events = buildChat(320, (t) => (t === 25 ? 8 : 1), 180_000);
  const daemon = new FakeDaemon();
  daemon.add(
    { sessionId: SESSION, cwd: "/home/dev/x", title: "giant", harness: "claude", status: "idle", updatedAt: clock.now },
    [...events],
  );
  const { client } = await connectClient(daemon, SESSION, clock);
  const internal = client as any;
  const prompts = seedPromptIndex(internal, events);

  const backJump = client.loadThrough(prompts[1]!.seq);
  await clock.advance(60_000);
  expect(await backJump).toBe(true);

  const targetSeq = prompts[24]!.seq;
  const fwdJump = client.loadThrough(targetSeq);
  await clock.advance(60_000);
  expect(await fwdJump).toBe(true);

  // Single turn exceeded 1 MiB -> `newerLeft.fold` must be captured (not undefined / betweenTurns),
  // retaining the open turn's `toolRows` so `loadNewer` updates in-flight tools instead of orphaning them.
  expect(internal.newerLeft?.fold).toBeDefined();
  expect((internal.newerLeft?.fold?.toolRows as Map<string, string> | undefined)?.size).toBeGreaterThan(0);

  // `loadNewer` folds the remainder of turn 25 into the same open turn cleanly.
  const newer = client.loadNewer();
  await clock.advance(60_000);
  await newer;
  const rows: AcpmuxRow[] = internal.rows.snapshot;
  expect(rows.some((r) => r.kind === "assistant" && String(r.text ?? "").includes("Reply 25"))).toBe(true);
  // Every tool call split across the 1 MiB page boundary must update in place via preserved `toolRows`
  // (exactly 8 unique c-25-* tools total, zero orphaned/duplicate entries, all completed).
  const turn25Tools = rows
    .filter((r) => r.kind === "activity")
    .flatMap((r) => r.items ?? [])
    .filter((item) => item.tool?.id.startsWith("c-25-"));
  expect(turn25Tools.length).toBe(8);
  expect(new Set(turn25Tools.map((item) => item.tool?.id)).size).toBe(8);
  expect(turn25Tools.every((item) => item.tool?.status === "completed")).toBe(true);
  expect(rows.some((r) => r.kind === "turnSummary" && (r.durationMs ?? 0) > 0)).toBe(true);
  client.close();
});
