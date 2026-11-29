// l10n-allow-file: test fixture replies, not shipped UI.
// cmux#65928: a turn's final reply drew under its closed "Worked for" from mid-sentence ("and very
// little of it is Claude: ..."), its first words folded away. One streamed message had been cut in
// two rows where something steered in while it was written and was read (`steer_read`): a background
// task's notice, another agent's message, a task notification Claude Code wrote into the turn. Since
// #45049 every such read ended the reply's row, as only the person's steer should (the agent's next
// words answer the person, below their message). The words before the read became a short note
// beside a line that folds as the turn's work, and the closed fold took them both.
//
// These replay the transcript's reducer (direct.ts) and fold (turns.ts): a reply that straddles each
// kind of line stays one row and draws whole after the turn's "Worked for", for Claude and Codex,
// under every fold arm; while it streams; and when the chat opens on a page that starts inside it.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { AcpmuxDirectClient, type EventRecord } from "../direct";
import type { AcpmuxRow } from "../model";
import { turnView, WORKED } from "./turns";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved = {
  window: scope.window,
  document: scope.document,
  had: "window" in scope,
};
beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
});
afterAll(async () => {
  await settleReact();
  if (saved.had)
    Object.assign(scope, { window: saved.window, document: saved.document });
  else {
    delete scope.window;
    delete scope.document;
  }
});

const HEAD = "I measured where the time goes. Neither wait is normal,";
const TAIL =
  " and very little of it is Claude: the model's first output arrives about 0.7 s after we send the prompt.\n\n**What I measured.** I ran Cloud chat starts from the CLI with `--timings`.\n\n| Run | Total |\n|---|---|\n| No folder | 16.9 s |";
const REPLY = HEAD + TAIL;
const SESSION = "0190a000-0000-7000-8000-00000006592a";

type Line = { name: string; steer: Record<string, unknown> };
/// What can steer into a turn while its reply is written, none of it the person's.
const LINES: Line[] = [
  {
    name: "a background task's notice",
    steer: {
      client: "acpmux",
      promptId: "bg-done-bg-1",
      text: "[notice from acpmux] Background command finished: Wait for the Nightly app (exit 0)",
      _meta: {
        provenance: {
          bgTaskId: "bg-1",
          from: "fromAgent",
          fromName: "acpmux",
          kind: "notice",
          notice: {
            sender: "acpmux",
            severity: "info",
            title: "Background command finished: Wait for the Nightly app",
          },
        },
      },
    },
  },
  {
    name: "another agent's message",
    steer: {
      client: "peer",
      promptId: "msg-1",
      text: "[message 1 from helper (an agent)] Map cloud chat start hops: finished",
      _meta: {
        provenance: {
          from: "fromAgent",
          fromName: "helper",
          kind: "agent_message",
        },
      },
    },
  },
  {
    name: "a task notification Claude Code wrote into the turn",
    steer: {
      client: "watch",
      promptId: "p-1-harness-1",
      text: "<task-notification><status>completed</status></task-notification>",
      _meta: { lineOrigin: "task-notification" },
    },
  },
];

/// A turn of work, then one reply streamed in chunks that `line` steers into and is read in the
/// middle of, then the turn's end (unless `ended` is false).
function chat(
  line: Line | Line[],
  family: "claude" | "codex",
  ended = true,
): EventRecord[] {
  let seq = 0;
  const events: EventRecord[] = [];
  const at = (n: number) => 1_795_910_380_000 + n * 1_000;
  const push = (dir: "mux" | "in", kind: string, msg: EventRecord["msg"]) =>
    events.push({
      seq: (seq += 1),
      at: at(seq),
      dir,
      kind,
      msg,
      sessionId: SESSION,
    });
  const update = (
    kind: string,
    data: Record<string, unknown>,
    meta?: Record<string, unknown>,
  ) =>
    push("in", kind, {
      jsonrpc: "2.0",
      method: "session/update",
      params: {
        sessionId: SESSION,
        ...(meta && { _meta: meta }),
        update: { sessionUpdate: kind, ...data },
      },
    });
  const say = (text: string) =>
    update(
      "agent_message_chunk",
      {
        messageId: "msg_reply",
        content: { type: "text", text },
        ...(family === "codex" && {
          _meta: { codex: { phase: "final_answer" } },
        }),
      },
      { acpmux: { segment: "t-1.a.5" } },
    );
  push("mux", "created", { harness: family });
  push("mux", "user_message", {
    client: "pane",
    promptId: "p-1",
    text: "why is a Cloud chat start slow?",
  });
  push("mux", "turn_started", { promptId: "p-1", turnId: "t-1" });
  for (const [id, title] of [
    ["c-1", "cmux new --cloud --timings"],
    ["c-2", "cmux new --cloud --timings --folder ."],
  ]) {
    update("tool_call", {
      toolCallId: id,
      title,
      kind: "execute",
      status: "in_progress",
      rawInput: { command: title },
    });
    update("tool_call_update", { toolCallId: id, status: "completed" });
  }
  // Streamed in pieces, as the daemon logs them; the line lands and is read mid-message.
  const chunks = REPLY.match(/[\s\S]{1,18}/g)!;
  const cut = chunks.findIndex(
    (_, index) => chunks.slice(0, index).join("").length >= HEAD.length,
  );
  chunks.forEach((chunk, index) => {
    if (index === cut) {
      for (const each of [line].flat()) {
        push("mux", "user_message", {
          ...each.steer,
          steer: true,
          turnId: "t-1",
        });
        push("mux", "steer_read", {
          promptId: each.steer.promptId,
          turnId: "t-1",
        });
      }
    }
    say(chunk);
  });
  if (!ended) return events;
  push("mux", "turn_end", { stopReason: "end_turn", turnId: "t-1" });
  push("mux", "turn_result", {
    promptId: "p-1",
    status: "completed",
    stopReason: "end_turn",
    turnId: "t-1",
  });
  return events;
}

/// The rows the transcript's own reducer folds `events` into, as a reopen reads them.
function replay(events: readonly EventRecord[]): AcpmuxRow[] {
  let rows: readonly AcpmuxRow[] = [];
  const client = AcpmuxDirectClient.replay(SESSION, [...events], (snapshot) => {
    rows = snapshot.rows;
  });
  try {
    client.seekReplay(events.at(-1)!.seq);
  } finally {
    client.close();
  }
  return [...rows];
}

/// Every arm of the fold experiments a host can set (as replyAlwaysVisible.test.ts lists them).
const ARMS: Record<string, string>[] = [
  {},
  { "claude-turn-fold": "runs" },
  ...["nested-open", "nested", "header", "split"].map((arm) => ({
    "turn-fold-steered": arm,
  })),
  ...["groups", "runs", "replies"].map((arm) => ({ "turn-fold-replies": arm })),
];
function eachArm(check: (arm: string) => void) {
  try {
    for (const arms of ARMS) {
      globalThis.cmuxExperiments = arms;
      check(JSON.stringify(arms));
    }
  } finally {
    delete (globalThis as { cmuxExperiments?: unknown }).cmuxExperiments;
  }
}

const replies = (rows: readonly AcpmuxRow[]) =>
  rows.filter((row) => row.kind === "assistant");

for (const family of ["claude", "codex"] as const)
  for (const line of LINES) {
    test(`${family}: a reply that ${line.name} came into and was read in stays one row, whole after Worked for`, () => {
      const rows = replay(chat(line, family));
      const reply = replies(rows);
      expect(reply.map((row) => row.text)).toEqual([REPLY]);
      eachArm((arm) => {
        const drawn = turnView(rows, new Set(), { agentFamily: family });
        const said = replies(drawn);
        expect(
          said.map((row) => row.text),
          arm,
        ).toEqual([REPLY]);
        // The reply opens with its first words, after the turn's closed Worked for, never inside it.
        const worked = drawn.findIndex((row) => row.kind === WORKED);
        const at = drawn.findIndex((row) => row.kind === "assistant");
        if (worked >= 0) expect(at, arm).toBeGreaterThan(worked);
      });
    });

    test(`${family}: while it streams, the reply ${line.name} came into is one row`, () => {
      const events = chat(line, family, false);
      const rows = replay(events);
      expect(replies(rows).map((row) => row.text)).toEqual([REPLY]);
    });
  }

const PERSON: Line = {
  name: "the person's steer",
  steer: { client: "pane", promptId: "p-steer", text: "and the flicker?" },
};
/// The person's steer cuts the reply in two at its read: the words before it, then the rest below.
function expectCutAtPerson(rows: readonly AcpmuxRow[]) {
  const texts = replies(rows).map((row) => row.text ?? "");
  expect(texts.length).toBe(2);
  expect(texts[0]!.startsWith(HEAD)).toBe(true);
  expect(texts.join("")).toBe(REPLY);
}

for (const family of ["claude", "codex"] as const) {
  test(`${family}: the person's own steer still ends the row: the words after its read answer them, below it (#45049)`, () => {
    expectCutAtPerson(replay(chat(PERSON, family)));
    expectCutAtPerson(replay(chat(PERSON, family, false)));
  });

  test(`${family}: a notice then the person's steer: the person's read still ends the row`, () => {
    expectCutAtPerson(replay(chat([LINES[0]!, PERSON], family)));
    expectCutAtPerson(replay(chat([PERSON, LINES[1]!], family)));
  });
}

/// A stand-in acpmux serving `all` in pages of `limit` records, newest first, the newest page
/// starting inside the reply (as a settled view cut by its bytes does).
function daemon(all: EventRecord[], newestFrom: number, limit: number) {
  const summary = {
    sessionId: SESSION,
    cwd: "/home/dev/cmux",
    title: "straddled reply",
    harness: "claude",
    family: "claude",
    status: "idle",
    turnCount: 1,
    updatedAt: all.at(-1)!.at,
  };
  const before = (beforeSeq: number) => {
    const asked = all.filter((event) => event.seq < beforeSeq);
    const events = asked.slice(-limit);
    return { events, hasMore: events.length < asked.length };
  };
  return class Socket {
    readyState = 0;
    onopen: (() => void) | null = null;
    onclose: (() => void) | null = null;
    onerror: (() => void) | null = null;
    onmessage: ((message: { data: string }) => void) | null = null;
    constructor() {
      setTimeout(() => {
        this.readyState = 1;
        this.onopen?.();
      }, 0);
    }
    close() {}
    send(text: string) {
      const message = JSON.parse(text) as {
        id?: number;
        method: string;
        params?: Record<string, any>;
      };
      if (message.id === undefined) return;
      const params = message.params ?? {};
      let result: unknown = null;
      if (message.method === "initialize")
        result = {
          protocolVersion: 1,
          _meta: {
            acpmux: { origin: "local", extensions: [], operations: [] },
          },
        };
      else if (message.method === "_acpmux/watch")
        result = { sessions: [summary] };
      else if (message.method === "_acpmux/attach") {
        const events = all.filter((event) => event.seq >= newestFrom);
        const turnOpener = [...all]
          .reverse()
          .find(
            (event) => event.kind === "user_message" && event.seq < newestFrom,
          );
        result = {
          session: summary,
          lastSeq: all.at(-1)!.seq,
          events,
          hasMore: true,
          turnOpener: turnOpener ?? null,
        };
      } else if (message.method === "_acpmux/events") {
        const beforeSeq =
          params.beforeSeq === undefined
            ? Number.POSITIVE_INFINITY
            : Number(params.beforeSeq);
        result = { ...before(beforeSeq), lastSeq: all.at(-1)!.seq };
      }
      setTimeout(
        () =>
          this.onmessage?.({
            data: JSON.stringify({ jsonrpc: "2.0", id: message.id, result }),
          }),
        0,
      );
    }
  };
}

async function restored(all: EventRecord[], newestFrom: number) {
  const { mockHost } = await import("../mock");
  const { forgetTail } = await import("../tailCache");
  forgetTail(SESSION);
  const Socket = daemon(all, newestFrom, 400);
  const state: { snapshot?: { rows: AcpmuxRow[]; canLoadOlder?: boolean } } =
    {};
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (next) => {
      state.snapshot = next as never;
    },
    undefined,
    () => new Socket() as unknown as WebSocket,
  );
  try {
    await client.select(SESSION);
    for (let asks = 0; state.snapshot?.canLoadOlder && asks < 5; asks++)
      await client.loadOlder();
    return state.snapshot!.rows;
  } finally {
    client.close();
  }
}

test("restored: the person's steer and its read on two pages still cut the reply at the read", async () => {
  const all = chat(PERSON, "claude");
  const read = all.findIndex((event) => event.kind === "steer_read");
  // The newest page starts at the read: the steer and the reply's first words come in with loadOlder.
  expectCutAtPerson(await restored(all, all[read]!.seq));
});

test("restored: a chat that opens on a page starting inside the straddled reply draws it whole once its page above is in", async () => {
  const { mockHost } = await import("../mock");
  const { forgetTail } = await import("../tailCache");
  forgetTail(SESSION);
  const all = chat(LINES[0]!, "claude");
  // The newest page starts after the reply's first chunks, past the notice and its read.
  const read = all.findIndex((event) => event.kind === "steer_read");
  const Socket = daemon(all, all[read + 2]!.seq, 400);
  const state: { snapshot?: { rows: AcpmuxRow[]; canLoadOlder?: boolean } } =
    {};
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (next) => {
      state.snapshot = next as never;
    },
    undefined,
    () => new Socket() as unknown as WebSocket,
  );
  try {
    await client.select(SESSION);
    for (let asks = 0; state.snapshot?.canLoadOlder && asks < 5; asks++)
      await client.loadOlder();
    const rows = state.snapshot!.rows;
    expect(replies(rows).map((row) => row.text)).toEqual([REPLY]);
    eachArm((arm) => {
      expect(
        replies(turnView(rows, new Set(), { agentFamily: "claude" })).map(
          (row) => row.text,
        ),
        arm,
      ).toEqual([REPLY]);
    });
  } finally {
    client.close();
  }
});
