// l10n-allow-file: generated agent replies for a property test, not shipped UI.
// cmux-web-test-timeout: 300
// One list item drew as three blocks (Leo, 2026-11-29: "the fuck happened here the formatting fucking broke"). A
// finished reply, a bullet list of one line per item, drew the item "... owner vm-lane-11/dictator-two; moved 55m
// ago" as a bullet that ended at "owner vm-lane-11/", then a paragraph "dictator-two; moved 55m", then a paragraph
// "ago", and the next bullet as before. Each break sat at a boundary between two of the reply's text deltas: the
// pane drew one reply (one stamped segment, one message) in three rows, each its own Markdown. These hold the whole
// pipeline to the source's text at any chunking: the Markdown model's incremental parse, and the rows a reply's
// chunks fold into, replayed or delivered live with records between them, swapped, late, or across a dropped socket.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import type { EventRecord } from "../src/agent-session/acpmux/direct";
import { IncrementalMarkdown } from "../src/agent-session/acpmux/conversation/incrementalMarkdown";
import { parseMarkdown } from "../src/agent-session/acpmux/conversation/markdownModel";
import { prng } from "../bench/godFixture";
import { connectClient, FakeDaemon, VirtualClock } from "../bench/stateGrowth";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved: [string, boolean, unknown][] = ["window", "document"].map((key) => [key, key in scope, scope[key]]);
beforeAll(() => Object.assign(scope, { window: dom.window, document: dom.window.document }));
afterAll(() => teardownDom(saved, { window: dom.window }));

let clock: VirtualClock | undefined;
afterEach(() => {
  clock?.uninstall();
  clock = undefined;
});

const LIST = [
  "Open cards that moved:",
  "",
  "- c-001 Trim the cache mirrors, VM lifecycle heuristics: idle; no PR; owner vm-lane-11/dictator-two; moved 55m ago",
  "- c-002 Keep the startup time going down: in progress; #1201 merged; owner vm-lane-1/successor; moved 32m ago",
  "- c-003 Flicker when switching chat tabs: in progress; no PR; owner host-a/coord; moved 32m ago",
  "- c-004 Pack the build boxes: in progress; #1202 open; owner pr: #1202; moved 31m ago",
  "- c-005 Hold these items: in progress; #1203 open; owner host-a/coord; moved 26m ago",
  "- c-006 Refine the bot notes: blocked (withheld: needs reach); no PR; owner -; moved 1h ago",
  "- 39 more changed: see the board",
  "",
  "None of these needs you; I am acting on the two in progress.",
].join("\n");
const TABLE = [
  "| card | state | owner |",
  "| --- | --- | --- |",
  "| c-001 | idle | vm-lane-11/dictator-two |",
  "| c-002 | in progress; #1201 | vm-lane-1/successor |",
  "| c-003 | blocked (needs reach) | - |",
  "",
  "That is the board.",
].join("\n");
const FENCE = [
  "Run this:",
  "",
  "```sh",
  "wt new repo lane/dictator-two --topic md",
  "cmux-ci test -- 'cd webviews && bun test'",
  "```",
  "",
  "Then read it back.",
].join("\n");
const PARAGRAPH = [
  "The reply streamed as one message under one segment, so its text is one row: owner vm-lane-11/dictator-two;",
  "moved 55m ago, and the next line goes on in the same paragraph.",
  "",
  "A second paragraph, with `code/with/slashes` and a [link](https://example.com/a/b) in it.",
].join("\n");
const NESTED = [
  "1. First step: owner vm-lane-11/dictator-two; moved 55m ago",
  "   - a child item / with a slash",
  "   - another child",
  "2. Second step",
  "",
  "> quoted / text that spans",
  "> two lines",
].join("\n");
const SOURCES: Record<string, string> = { LIST, TABLE, FENCE, PARAGRAPH, NESTED };

/// Cuts `text` into chunks the way a model's deltas fall: at a random length, and often right before or after a
/// "/" or a space, where the reported item broke.
function chunked(text: string, seed: number): string[] {
  const random = prng(seed);
  const out: string[] = [];
  let at = 0;
  while (at < text.length) {
    let end = Math.min(text.length, at + 1 + Math.floor(random() * 24));
    if (random() < 0.5) {
      const near = text.slice(at + 1, end + 8).search(random() < 0.5 ? /\// : / /);
      if (near >= 0) end = Math.min(text.length, at + 1 + near + (random() < 0.5 ? 1 : 0));
    }
    out.push(text.slice(at, end));
    at = end;
  }
  return out;
}

/// The reported cut, chunk for chunk: "/" ends one delta, a space opens another, "ago" opens a third.
function reportedChunks(): string[] {
  const at = (needle: string) => LIST.indexOf(needle);
  const cuts = [
    at("c-001"),
    at("dictator-two;"),
    at(" moved 55m ago\n"),
    at("ago\n- c-002"),
    at("c-003"),
    at("c-005"),
    at("39 more"),
    at("None of"),
  ];
  const out: string[] = [];
  let from = 0;
  for (const cut of cuts) {
    out.push(LIST.slice(from, cut));
    from = cut;
  }
  out.push(LIST.slice(from));
  return out;
}

const SEEDS = 40;

for (const [name, source] of Object.entries(SOURCES))
  test(`the incremental Markdown model ends where the whole text's parse does: ${name}`, () => {
    const whole = JSON.stringify(parseMarkdown(source));
    for (let seed = 1; seed <= SEEDS; seed++) {
      const parser = new IncrementalMarkdown();
      let text = "";
      for (const piece of chunked(source, seed)) {
        text += piece;
        parser.update(text, { streaming: true });
      }
      const settled = parser.update(text, { streaming: false });
      expect([seed, text]).toEqual([seed, source]);
      expect([seed, JSON.stringify(settled.map((keyed) => keyed.block))]).toEqual([seed, whole]);
    }
  });

// ---------- the rows a reply's chunks fold into ----------

const SESSION = "split-chat";
const SUB = `${SESSION}/toolu_sub1`;
type Built = { events: EventRecord[]; stored: number };

/// A chat whose first turn is stored, then a background turn whose reply streams as `chunks`, one stamped segment
/// and one message, with the records the reported chat had between its deltas: a subagent's call and progress, a
/// tool gate and its answer, a hook's control response, and the subagent count. `pad`: records of a subagent's
/// progress before the reply, in a turn that never ends (a coordinator's), so the pane sheds and refolds held
/// records while the reply streams.
function chat(chunks: string[], seed: number, pad = 0): Built {
  const random = prng(seed * 7919);
  const events: EventRecord[] = [];
  let seq = 100;
  const T0 = 1_795_900_000_000;
  const push = (kind: string, msg: unknown, dir = "in", sessionId = SESSION) => {
    seq += 1;
    events.push({ seq, at: T0 + seq * 10, dir, kind, sessionId, msg } as unknown as EventRecord);
  };
  const update = (sessionUpdate: string, fields: Record<string, unknown>, meta?: unknown, sessionId = SESSION) => ({
    jsonrpc: "2.0",
    method: "session/update",
    params: { ...(meta ? { _meta: meta } : {}), sessionId, update: { sessionUpdate, ...fields } },
  });
  const say = (text: string, messageId: string, segment: string) =>
    push(
      "agent_message_chunk",
      update("agent_message_chunk", { messageId, content: { type: "text", text } }, { acpmux: { segment } }),
    );
  push("created", { harness: "claude" }, "mux");
  push("user_message", { client: "pane", promptId: "p-1", text: "status?" }, "mux");
  push("turn_started", { client: "pane", prompt: "status?", promptId: "p-1", turnId: "t1" }, "mux");
  say("Looking now.", "msg_t1", "t1.b.1");
  push("turn_end", { stopReason: "end_turn", turnId: "t1" }, "mux");
  push("turn_result", { status: "completed", turnId: "t1" }, "mux");
  push("status", { status: "ready" }, "mux");
  const stored = events.length;
  if (pad > 0) {
    push("user_message", { client: "pane", promptId: "p-2", text: "keep going" }, "mux");
    push("turn_started", { client: "pane", prompt: "keep going", promptId: "p-2", turnId: "t2" }, "mux");
    say("On it.", "msg_t2", "t2.b.1");
  }
  const subCall = (id: string) =>
    push(
      "tool_call",
      update(
        "tool_call",
        {
          _meta: { claude: { tool: "Bash" } },
          kind: "execute",
          rawInput: { command: "true" },
          status: "in_progress",
          title: "Bash",
          toolCallId: id,
        },
        { acpmux: { subagent: SUB } },
        SUB,
      ),
      "in",
    );
  const progress = (n: number) =>
    push(
      "subagent_progress",
      update(
        "subagent_progress",
        { action: "Bash", agentId: "sub1", elapsedMs: n * 100, subagentSessionId: SUB, tokens: n, toolUses: n },
        {
          acpmux: {
            subagents: [
              {
                action: "Bash",
                agentId: "sub1",
                background: true,
                elapsedMs: n * 100,
                id: SUB,
                name: "A helper",
                parent: null,
                startedAt: T0,
                state: "running",
                task: "A helper",
                tokens: n,
                toolUses: n,
              },
            ],
          },
        },
      ),
    );
  for (let n = 0; n < pad; n++) progress(n);
  push(
    "background_turn",
    {
      cause: { kind: "unknown", origin: "toolu_bg", status: "completed", summary: "A task ended.", weight: "result" },
      id: "bg-1",
      state: "started",
      trigger: "task_notification",
    },
    "mux",
  );
  const segment = "-.b.2";
  const messageId = "msg_bg";
  say("", messageId, segment);
  let calls = 0;
  let gate = 0;
  for (const piece of chunks) {
    say(piece, messageId, segment);
    const roll = random();
    if (roll < 0.12) subCall(`toolu_c${(calls += 1)}`);
    else if (roll < 0.2) {
      gate += 1;
      push("_acpmux/claude/tool_gate", {
        id: 9_000 + gate,
        jsonrpc: "2.0",
        method: "_acpmux/claude/tool_gate",
        params: {
          options: [{ kind: "allow_once", name: "Allow", optionId: "allow_once" }],
          sessionId: SESSION,
          toolCall: {
            _meta: { claude: { agentId: "sub1", gate: "preToolUse", tool: "Bash" } },
            kind: "execute",
            status: "pending",
            title: "Bash",
            toolCallId: `toolu_g${gate}`,
          },
        },
      });
      push("response", { id: 9_000 + gate, jsonrpc: "2.0", result: { decision: "none" } }, "out");
    } else if (roll < 0.28)
      push("claude.control_response", {
        response: {
          request_id: `r-${seq}`,
          response: { hookSpecificOutput: { additionalContext: "[acpmux] A background task you started ended." } },
          subtype: "success",
        },
        type: "control_response",
      });
    else if (roll < 0.34) progress(pad + seq);
    else if (roll < 0.38) push("subagents_running", { count: 3 }, "mux");
  }
  push(
    "background_turn",
    { failed: false, id: "bg-1", quiet: false, reason: "result", state: "ended", trigger: "task_notification" },
    "mux",
  );
  if (pad === 0) push("status", { status: "ready" }, "mux");
  return { events, stored };
}

type Row = { id: string; kind: string; text?: string };

/// Whether the rows hold `source` as one reply row, byte for byte; else what they hold of it.
function oneReply(rows: readonly Row[], source: string): string | undefined {
  const replies = rows.filter(
    (row) => row.kind === "assistant" && row.text && row.text !== "Looking now." && row.text !== "On it.",
  );
  if (replies.length === 1 && replies[0]!.text === source) return undefined;
  return JSON.stringify(replies.map((row) => ({ id: row.id, text: row.text })));
}

async function replayed(events: EventRecord[], stepwise: boolean): Promise<Row[]> {
  const { AcpmuxDirectClient } = await import("../src/agent-session/acpmux/direct");
  let snapshot: { rows: Row[] } = { rows: [] };
  // A replayed log's records name no chat: the replay is the one chat.
  const records = events.map(({ sessionId: _chat, ...event }) => event);
  const client = AcpmuxDirectClient.replay("split", records as never, (next) => {
    snapshot = next as never;
  });
  try {
    if (stepwise) for (const event of events) client.seekReplay(event.seq);
    else client.seekReplay(events.at(-1)!.seq);
  } finally {
    client.close();
  }
  return snapshot.rows;
}

test("a replayed reply is one row whatever its chunking and the records between its chunks", async () => {
  const failures: string[] = [];
  const cases: [string, string, string[]][] = [["reported", LIST, reportedChunks()]];
  for (const [name, source] of Object.entries(SOURCES))
    for (let seed = 1; seed <= 6; seed++) cases.push([`${name}#${seed}`, source, chunked(source, seed)]);
  for (const [name, source, chunks] of cases) {
    const { events } = chat(chunks, name.length);
    for (const stepwise of [false, true]) {
      const wrong = oneReply(await replayed(events, stepwise), source);
      if (wrong) failures.push(`${name} ${stepwise ? "stepwise" : "whole"}: ${wrong}`);
    }
  }
  for (const failure of failures) console.log(`reply-split ${failure}`);
  expect(failures).toEqual([]);
});

/// Plays the chat live: its first turn stored, the rest delivered in `order` (indexes into the live records, a
/// record may repeat), with the socket dropped before `dropAt`, and every record logged.
async function live(built: Built, order: number[], dropAt?: number): Promise<Row[]> {
  clock = new VirtualClock().install();
  const daemon = new FakeDaemon();
  daemon.add(
    { sessionId: SESSION, cwd: "/home/dev/x", title: "x", harness: "claude", status: "running", updatedAt: clock.now },
    built.events.slice(0, built.stored),
  );
  const { client, rows } = await connectClient(daemon, SESSION, clock);
  const rest = built.events.slice(built.stored);
  for (const event of rest) daemon.sessions.get(SESSION)!.history.push(event);
  for (let index = 0; index < order.length; index++) {
    if (index === dropAt) {
      daemon.drop();
      await clock.advance(5_000);
    }
    daemon.deliver(rest[order[index]!]!);
    if (index % 5 === 0) await clock.advance(16);
  }
  await clock.advance(120_000);
  const drawn = rows() as Row[];
  client.close();
  clock.uninstall();
  clock = undefined;
  return drawn;
}

test("a reply delivered live is one row: in order, swapped, late, or across a dropped socket", async () => {
  const failures: string[] = [];
  const built = chat(reportedChunks(), 3);
  const count = built.events.length - built.stored;
  const inOrder = Array.from({ length: count }, (_, index) => index);
  const plays: [string, number[], number?][] = [["in order", inOrder]];
  for (let at = 0; at + 1 < count; at++) {
    const swapped = [...inOrder];
    [swapped[at], swapped[at + 1]] = [swapped[at + 1]!, swapped[at]!];
    plays.push([`swap ${at}`, swapped]);
    const late = inOrder.filter((index) => index !== at);
    late.splice(Math.min(late.length, at + 3), 0, at);
    plays.push([`late ${at}`, late]);
    plays.push([`drop before ${at}`, inOrder, at]);
  }
  for (const [name, order, dropAt] of plays) {
    const wrong = oneReply(await live(built, order, dropAt), LIST);
    if (wrong) failures.push(`${name}: ${wrong}`);
  }
  for (const failure of failures) console.log(`reply-split live ${failure}`);
  expect(failures).toEqual([]);
});

test("a reply streamed live in a turn that never ends is one row while the pane sheds what it holds", async () => {
  const failures: string[] = [];
  for (const [name, chunks] of [
    ["reported", reportedChunks()],
    ["seed 5", chunked(LIST, 5)],
    ["seed 9", chunked(LIST, 9)],
  ] as const) {
    const built = chat([...chunks], name.length, 1_400);
    const count = built.events.length - built.stored;
    const inOrder = Array.from({ length: count }, (_, index) => index);
    const reply = built.events.findIndex((event) => event.kind === "background_turn") - built.stored;
    const plays: [string, number[], number?][] = [["in order", inOrder]];
    for (const at of [reply + 3, reply + 9, reply + 15]) {
      const swapped = [...inOrder];
      [swapped[at], swapped[at + 1]] = [swapped[at + 1]!, swapped[at]!];
      plays.push([`swap ${at - reply}`, swapped]);
      plays.push([`drop before ${at - reply}`, inOrder, at]);
    }
    for (const [play, order, dropAt] of plays) {
      const wrong = oneReply(await live(built, order, dropAt), LIST);
      if (wrong) failures.push(`${name} ${play}: ${wrong}`);
    }
  }
  for (const failure of failures) console.log(`reply-split shed ${failure}`);
  expect(failures).toEqual([]);
});
