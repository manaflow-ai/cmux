// l10n-allow-file: transcript fixtures.
// Regression tests for Antigravity long-context assistant turns that fail to emit EOS and
// hallucinate a simulated `user\nThe following is a <SYSTEM_MESSAGE>...` continuation inside
// `agent_message_chunk` (both subagent wakeups and background-task completion wakeups).
import { expect, test } from "bun:test";
import { AcpmuxDirectClient, type EventRecord } from "../direct";
import { replyFromPage } from "../direct/turnPreviews";
import type { AcpmuxRow } from "../model";
import { childRows, type ChildEntry } from "../subagents/childRows";
import { holdLeakedSystemMessageTail, stripLeakedSystemMessage } from "./leakedSystemMessage";
import { turnViewFrom } from "./turns";
import { isVisiblyEmptyMessage } from "./visibleMessage";

const PREAMBLE =
  "The following is a <SYSTEM_MESSAGE> not actually sent by the user. It is provided by the system as important information to pay attention to.";

function replayEvents(events: EventRecord[], seekSeq = events.at(-1)!.seq): AcpmuxRow[] {
  let rows: readonly AcpmuxRow[] = [];
  const client = AcpmuxDirectClient.replay("agy-chat", events, (snapshot) => {
    rows = snapshot.rows;
  });
  try {
    client.seekReplay(seekSeq);
  } finally {
    client.close();
  }
  return [...rows];
}

function makeChunkEvent(seq: number, text: string, segment = "seg.1"): EventRecord {
  return {
    seq,
    at: 1798298124000 + seq * 100,
    dir: "in",
    kind: "agent_message_chunk",
    sessionId: "agy-chat",
    msg: {
      method: "session/update",
      params: {
        update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text } },
        _meta: { acpmux: { segment } },
      },
    },
  };
}

test("strips leaked subagent <SYSTEM_MESSAGE> continuation after assistant prose", () => {
  const real =
    "- **Merged (`#407`):** [acme/demo#5268](https://github.com/acme/demo/pull/5268)\n" +
    "- Routed `CAP_SYS_ADMIN` `exportd` probe back for v2.";
  const leaked =
    `${real}\n\nuser\n${PREAMBLE}\n\n<SYSTEM_MESSAGE>\n` +
    "[Message] timestamp=2026-12-26T15:15:39Z sender=11111111-2222-3333-4444-555555555555 priority=MESSAGE_PRIORITY_HIGH content=Wave 265B complete\n" +
    "</SYSTEM_MESSAGE>";
  expect(stripLeakedSystemMessage(leaked)).toBe(real);
});

test("strips leaked background-task <SYSTEM_MESSAGE> continuation", () => {
  const real = "PR #5266 v2 is back in re-review + CI!";
  const leaked =
    `${real}\n\nuser\n${PREAMBLE}\n\n<SYSTEM_MESSAGE>\n` +
    '[Message] timestamp=2026-12-26T15:20:49Z sender=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee/task-449 priority=MESSAGE_PRIORITY_HIGH content=Task id "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee/task-449" finished with result:\n' +
    "Command exited with code 0.\n</SYSTEM_MESSAGE>\n";
  expect(stripLeakedSystemMessage(leaked)).toBe(real);
});

test("strips leaked preamble mid-stream before the full sentence or closing tag arrives", () => {
  const partial = "PR #5266 v2 is back in re-review + CI!\n\nuser\nThe following is a <SYSTEM_MESSAGE> not";
  expect(stripLeakedSystemMessage(partial)).toBe("PR #5266 v2 is back in re-review + CI!");
});

test("strips bare <SYSTEM_MESSAGE> + [Message] envelope without preamble", () => {
  const leaked =
    "Done.\n\nuser\n<SYSTEM_MESSAGE>\n" +
    "[Message] timestamp=2026-12-26T15:15:39Z sender=abc priority=MESSAGE_PRIORITY_HIGH content=hi\n</SYSTEM_MESSAGE>";
  expect(stripLeakedSystemMessage(leaked)).toBe("Done.");
});

test("returns empty string when the entire assistant message is a leaked <SYSTEM_MESSAGE>", () => {
  const onlyLeak =
    `user\n${PREAMBLE}\n\n<SYSTEM_MESSAGE>\n` +
    "[Message] timestamp=2026-12-26T15:15:39Z sender=abc content=hi\n</SYSTEM_MESSAGE>";
  expect(stripLeakedSystemMessage(onlyLeak)).toBe("");
});

test("preserves inline mentions and Markdown fenced code blocks quoting <SYSTEM_MESSAGE>", () => {
  const inlineQuote =
    "Looks like an internal notification (`<SYSTEM_MESSAGE>`) leaked raw as `user\\nThe following is a <SYSTEM_MESSAGE>...` inside the assistant block.";
  expect(stripLeakedSystemMessage(inlineQuote)).toBe(inlineQuote);

  const fencedQuote = [
    "Here is what the user saw:",
    "```",
    "user",
    PREAMBLE,
    "",
    "<SYSTEM_MESSAGE>",
    "[Message] timestamp=2026-12-26T15:15:39Z sender=11111111 content=Wave 265B",
    "</SYSTEM_MESSAGE>",
    "```",
    "End of report.",
  ].join("\n");
  expect(stripLeakedSystemMessage(fencedQuote)).toBe(fencedQuote);

  const tildeFence = [
    "~~~text",
    "user",
    PREAMBLE,
    "<SYSTEM_MESSAGE>",
    "[Message] sender=abc content=test",
    "</SYSTEM_MESSAGE>",
    "~~~",
  ].join("\n");
  expect(stripLeakedSystemMessage(tildeFence)).toBe(tildeFence);
});

test("holdLeakedSystemMessageTail suppresses tentative trailing user header while streaming", () => {
  expect(holdLeakedSystemMessageTail("Routed probe back for v2.\n\nuser\n")).toBe("Routed probe back for v2.");
  expect(holdLeakedSystemMessageTail("Routed probe back for v2.\n\nuser\nThe following is a <SYS")).toBe(
    "Routed probe back for v2.",
  );
  // Once non-preamble prose follows `user`, it is immediately released.
  const normal = "Paragraph one.\n\nuser\npreferences were saved.";
  expect(holdLeakedSystemMessageTail(normal)).toBe(normal);
  // Inside a code fence, trailing `user` is never held back.
  const fenced = "```\n\nuser\n";
  expect(holdLeakedSystemMessageTail(fenced)).toBe(fenced);
});

test("AcpmuxDirectClient strips chunked subagent and task-completion <SYSTEM_MESSAGE> leaks end-to-end", () => {
  const events: EventRecord[] = [
    {
      seq: 1,
      at: 1798298120000,
      dir: "mux",
      kind: "user_message",
      sessionId: "agy-chat",
      msg: { text: "Status?", promptId: "p-1" },
    },
    { seq: 2, at: 1798298120100, dir: "mux", kind: "turn_started", sessionId: "agy-chat", msg: { turnId: "t-1" } },
    makeChunkEvent(3, "Routed `CAP_SYS_ADMIN` `exportd` probe back for v2.\n\nuser\n", "seg.48"),
    makeChunkEvent(
      4,
      "The following is a <SYSTEM_MESSAGE> not actually sent by the user. It is provided by the system as important",
      "seg.48",
    ),
    makeChunkEvent(
      5,
      " information to pay attention to.\n\n<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-26T15:15:39Z sender=11111111-2222-3333-4444-555555555555 priority=MESSAGE_PRIORITY_HIGH content=Wave 265B complete\n</SYSTEM_MESSAGE>",
      "seg.48",
    ),
    {
      seq: 6,
      at: 1798298132000,
      dir: "mux",
      kind: "turn_result",
      sessionId: "agy-chat",
      msg: { status: "completed", turnId: "t-1" },
    },
  ];

  // Even on chunk 3 (streaming before preamble arrives), holdLeakedSystemMessageTail hides the lone `user`.
  const atChunk3 = replayEvents(events, 3).find((row) => row.kind === "assistant")!;
  expect(holdLeakedSystemMessageTail(atChunk3.text ?? "")).toBe("Routed `CAP_SYS_ADMIN` `exportd` probe back for v2.");

  // From chunk 4 through turn end, the reducer strips the entire leaked continuation cleanly.
  for (const seq of [4, 5, 6]) {
    const assistant = replayEvents(events, seq).find((row) => row.kind === "assistant")!;
    expect(assistant.text).toBe("Routed `CAP_SYS_ADMIN` `exportd` probe back for v2.");
  }

  // Mid-preamble chunk split (`task-449` 15:20:49Z shape): stripped immediately on first preamble chunk.
  const taskLeakEvents: EventRecord[] = [
    {
      seq: 1,
      at: 1798298430000,
      dir: "mux",
      kind: "user_message",
      sessionId: "agy-chat",
      msg: { text: "Next?", promptId: "p-2" },
    },
    { seq: 2, at: 1798298430100, dir: "mux", kind: "turn_started", sessionId: "agy-chat", msg: { turnId: "t-2" } },
    makeChunkEvent(
      3,
      "PR #5266 v2 is back in re-review + CI!\n\nuser\nThe following is a <SYSTEM_MESSAGE> not",
      "seg.57",
    ),
    makeChunkEvent(
      4,
      ' actually sent by the user. It is provided by the system as important information to pay attention to.\n\n<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-26T15:20:49Z sender=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee/task-449 priority=MESSAGE_PRIORITY_HIGH content=Task id "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee/task-449" finished\n</SYSTEM_MESSAGE>',
      "seg.57",
    ),
    {
      seq: 5,
      at: 1798298455000,
      dir: "mux",
      kind: "turn_result",
      sessionId: "agy-chat",
      msg: { status: "completed", turnId: "t-2" },
    },
  ];
  for (const seq of [3, 4, 5]) {
    const assistant = replayEvents(taskLeakEvents, seq).find((row) => row.kind === "assistant")!;
    expect(assistant.text).toBe("PR #5266 v2 is back in re-review + CI!");
  }

  // An assistant segment containing ONLY a leaked <SYSTEM_MESSAGE> collapses to visibly empty.
  const onlyLeakEvents: EventRecord[] = [
    {
      seq: 1,
      at: 1798298460000,
      dir: "mux",
      kind: "user_message",
      sessionId: "agy-chat",
      msg: { text: "Go", promptId: "p-3" },
    },
    { seq: 2, at: 1798298460100, dir: "mux", kind: "turn_started", sessionId: "agy-chat", msg: { turnId: "t-3" } },
    makeChunkEvent(
      3,
      `user\n${PREAMBLE}\n\n<SYSTEM_MESSAGE>\n[Message] sender=abc content=hi\n</SYSTEM_MESSAGE>`,
      "seg.58",
    ),
    {
      seq: 4,
      at: 1798298460500,
      dir: "mux",
      kind: "turn_result",
      sessionId: "agy-chat",
      msg: { status: "completed", turnId: "t-3" },
    },
  ];
  const emptyAssistant = replayEvents(onlyLeakEvents).find((row) => row.kind === "assistant")!;
  expect(emptyAssistant.text).toBe("");
  expect(isVisiblyEmptyMessage(emptyAssistant)).toBe(true);
});

test("childRows strips leaked <SYSTEM_MESSAGE> split across streamed chunks", () => {
  const chunks = [
    "Routed `CAP_SYS_ADMIN` probe back for v2.\n\nuser\n",
    "The following is a <SYSTEM_MESSAGE> not",
    " actually sent by the user. It is provided by the system as important information to pay attention to.\n\n<SYSTEM_MESSAGE>\n",
    "[Message] timestamp=2026-12-26T15:15:39Z sender=11111111-2222-3333-4444-555555555555 content=fake\n</SYSTEM_MESSAGE>",
  ];
  const entries: ChildEntry[] = chunks.map((text, index) => ({
    event: { seq: index + 1, at: 1000 + index, kind: "agent_message_chunk", dir: "in", msg: {} },
    update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text } },
  }));
  const rows = childRows("child-1", entries, new Map(), 1);
  expect(rows).toHaveLength(1);
  expect(rows[0]!.text).toBe("Routed `CAP_SYS_ADMIN` probe back for v2.");
});

test("replyFromPage strips leaked <SYSTEM_MESSAGE> from turn previews", () => {
  const page = [
    makeChunkEvent(2, "Back in CI!\n\nuser\n", "seg.1"),
    makeChunkEvent(
      3,
      `${PREAMBLE}\n\n<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-26T15:20:49Z sender=task-449 content=fake\n</SYSTEM_MESSAGE>`,
      "seg.1",
    ),
  ];
  expect(replyFromPage(page, 1)).toBe("Back in CI!");
});

test("holdLeakedSystemMessageTail holds single-newline user, direct preamble prefix, and bare <SYSTEM_MESSAGE> header", () => {
  expect(holdLeakedSystemMessageTail("Done.\nuser\n")).toBe("Done.");
  expect(holdLeakedSystemMessageTail("Done.\n\nThe following is a ")).toBe("Done.");
  expect(holdLeakedSystemMessageTail("Done.\n\nuser\n<SYSTEM_MESSAGE>\n[Message] ")).toBe("Done.");
  expect(holdLeakedSystemMessageTail("Done.\n\n<SYSTEM_MESSAGE>")).toBe("Done.");
  // Non-preamble prose after a single-newline `user` line is released immediately.
  expect(holdLeakedSystemMessageTail("Done.\nuser\nsettings saved.")).toBe("Done.\nuser\nsettings saved.");
});

test("turnViewFrom does not resurrect a chunked all-leaked assistant row after an activity row", () => {
  const events: EventRecord[] = [
    {
      seq: 1,
      at: 1798298500000,
      dir: "mux",
      kind: "user_message",
      sessionId: "agy-chat",
      msg: { text: "Check status", promptId: "p-act" },
    },
    {
      seq: 2,
      at: 1798298500100,
      dir: "mux",
      kind: "turn_started",
      sessionId: "agy-chat",
      msg: { turnId: "t-act" },
    },
    {
      seq: 3,
      at: 1798298500200,
      dir: "in",
      kind: "tool_call",
      sessionId: "agy-chat",
      msg: {
        method: "session/update",
        params: {
          update: {
            sessionUpdate: "tool_call",
            toolCallId: "call-1",
            title: "Read status.rs",
            kind: "read",
            status: "completed",
          },
        },
      },
    },
    // Chunk 1 creates a non-empty streaming assistant row after the activity row.
    makeChunkEvent(4, "user\n", "seg.empty"),
    // Chunk 2 completes the leaked <SYSTEM_MESSAGE>, emptying row.text to "".
    makeChunkEvent(
      5,
      `${PREAMBLE}\n\n<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-26T15:20:49Z sender=task-449 content=done\n</SYSTEM_MESSAGE>`,
      "seg.empty",
    ),
    {
      seq: 6,
      at: 1798298501000,
      dir: "mux",
      kind: "turn_result",
      sessionId: "agy-chat",
      msg: { status: "completed", turnId: "t-act" },
    },
  ];

  let latest: { rows: readonly AcpmuxRow[]; supersededRows?: string[] } | undefined;
  let snap4: { rows: readonly AcpmuxRow[]; supersededRows?: string[] } | undefined;
  let snap5: { rows: readonly AcpmuxRow[]; supersededRows?: string[] } | undefined;
  let snap6: { rows: readonly AcpmuxRow[]; supersededRows?: string[] } | undefined;
  const client = AcpmuxDirectClient.replay("agy-chat", events, (snapshot) => {
    latest = { rows: [...snapshot.rows], supersededRows: snapshot.supersededRows };
  });
  try {
    client.seekReplay(4);
    snap4 = latest;
    client.seekReplay(5);
    snap5 = latest;
    client.seekReplay(6);
    snap6 = latest;
  } finally {
    client.close();
  }

  expect(snap4).toBeDefined();
  expect(snap5).toBeDefined();
  expect(snap6).toBeDefined();
  const assistant4 = snap4!.rows.find((row) => row.kind === "assistant")!;
  expect(assistant4.text).toBe("user\n");

  const assistant5 = snap5!.rows.find((row) => row.kind === "assistant")!;
  expect(assistant5.text).toBe("");
  expect(assistant5.trimmed).toBe(true);
  expect(snap5!.supersededRows).toContain(assistant5.id);

  // Incremental turnViewFrom across chunk 4 -> chunk 5 -> turn_result must NOT resurrect "user\n".
  const view4 = turnViewFrom(snap4!.rows, new Set(), {
    now: 1798298500500,
    working: true,
    supersededReplyIds: snap4!.supersededRows ? new Set(snap4!.supersededRows) : undefined,
  });
  const view5 = turnViewFrom(
    snap5!.rows,
    new Set(),
    {
      now: 1798298500800,
      working: true,
      supersededReplyIds: snap5!.supersededRows ? new Set(snap5!.supersededRows) : undefined,
    },
    view4,
  );
  const view6 = turnViewFrom(
    snap6!.rows,
    new Set(),
    {
      now: 1798298501200,
      working: false,
      supersededReplyIds: snap6!.supersededRows ? new Set(snap6!.supersededRows) : undefined,
    },
    view5,
  );

  for (const view of [view5, view6]) {
    const visibleAssistants = view.rows.filter((row) => row.kind === "assistant" && !isVisiblyEmptyMessage(row));
    expect(visibleAssistants).toHaveLength(0);
  }
});
