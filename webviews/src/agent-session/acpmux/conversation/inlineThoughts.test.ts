// l10n-allow-file: model output fixtures, not shipped UI.
// Reasoning a model wrote into its reply's text (Gemini's `<thought>`, DeepSeek R1's and Qwen's
// `<think>`, a template's lone `</think>`) draws as a thought under the turn's fold, never as the
// reply beside the closed "Worked for", for every harness family.
import { expect, test } from "bun:test";
import { AcpmuxDirectClient, type EventRecord } from "../direct";
import type { AcpmuxRow } from "../model";
import { inlineParts } from "./inlineThoughts";
import { withoutQuietThoughts } from "./thoughts";
import { turnView, WORKED } from "./turns";

const THOUGHT =
  "**Analyzing the Request**\n\nI'm currently focused on understanding the request about the fold. I need to read the transcript code to see how it groups rows.";

test("tagged reasoning splits from the reply, in order", () => {
  expect(inlineParts(`<thought>${THOUGHT}</thought>Here is the fix.`)).toEqual([
    { thought: true, text: THOUGHT },
    { thought: false, text: "Here is the fix." },
  ]);
  expect(inlineParts("<think>\nplan it\n</think>\n\nDone.")).toEqual([
    { thought: true, text: "plan it" },
    { thought: false, text: "Done." },
  ]);
  expect(inlineParts("<THINKING>a</THINKING>\nb\n<think>c</think>\nd")).toEqual([
    { thought: true, text: "a" },
    { thought: false, text: "b\n" },
    { thought: true, text: "c" },
    { thought: false, text: "d" },
  ]);
});

test("a block still streaming is all reasoning", () => {
  expect(inlineParts("<think>\nstill going")).toEqual([{ thought: true, text: "still going" }]);
  expect(inlineParts("<think>")).toEqual([]);
});

test("a lone closing tag ends reasoning the template opened", () => {
  expect(inlineParts("The user wants a fix.\n</think>\n\nFixed it.")).toEqual([
    { thought: true, text: "The user wants a fix." },
    { thought: false, text: "Fixed it." },
  ]);
});

test("tags the model writes about stay text", () => {
  expect(inlineParts("Plain reply.")).toBeUndefined();
  expect(inlineParts("Models emit `<think>` blocks; we strip them.")).toBeUndefined();
  expect(inlineParts("Wrap it like this:\n```xml\n<think>\nx\n</think>\n```\nThat's all.")).toBeUndefined();
  expect(inlineParts("a < b and <thought> mid-sentence")).toBeUndefined();
});

let seq = 0;
const event = (kind: string, dir: "mux" | "in", msg: EventRecord["msg"]): EventRecord => ({
  seq: (seq += 1),
  kind,
  dir,
  msg,
  sessionId: "s",
  at: 1794473499000 + seq * 4000,
});
const update = (kind: string, data: Record<string, unknown>) =>
  event(kind, "in", { method: "session/update", params: { update: { sessionUpdate: kind, ...data } } });
const say = (text: string) => update("agent_message_chunk", { content: { type: "text", text } });
const call = (id: string, title: string) => [
  update("tool_call", { toolCallId: id, title, kind: "execute", status: "in_progress", rawInput: { command: title } }),
  update("tool_call_update", { toolCallId: id, status: "completed" }),
];
function replay(events: EventRecord[]): AcpmuxRow[] {
  let rows: readonly AcpmuxRow[] = [];
  const client = AcpmuxDirectClient.replay("s", events, (snapshot) => {
    rows = snapshot.rows;
  });
  try {
    client.seekReplay(events.at(-1)!.seq);
  } finally {
    client.close();
  }
  return [...rows];
}

const turn = (ended: boolean) => {
  seq = 0;
  return [
    event("user_message", "mux", { text: "fix the fold" }),
    event("turn_started", "mux", {}),
    // Streamed in pieces that cut through the tags.
    say("<tho"),
    say(`ught>${THOUGHT}</thou`),
    say("ght>"),
    ...call("a", "ls"),
    say(`<think>\n${THOUGHT} Second pass.\n</think>\n\nThe fold is fixed.\n\nIt works.`),
    ...(ended ? [event("turn_result", "mux", { status: "completed" })] : []),
  ];
};

for (const family of ["claude", "codex", "gemini", "antigravity", "opencode", undefined])
  test(`a finished turn shows only the reply beside its closed Worked for (${family ?? "no family"})`, () => {
    const view = turnView(withoutQuietThoughts(replay(turn(true))), new Set(), { agentFamily: family });
    const drawn = view.map((row) => `${row.kind}:${row.text ?? ""}`).join("\n");
    expect(drawn).not.toContain("Analyzing");
    expect(drawn).not.toContain("<think");
    const answer = view.find((row) => row.kind === "assistant");
    expect(answer?.text).toBe("The fold is fixed.\n\nIt works.");
    expect(view.some((row) => row.kind === WORKED)).toBe(true);
    // Opened, the reasoning reads as thoughts in the work.
    const open = turnView(withoutQuietThoughts(replay(turn(true))), new Set([`${WORKED}-${view.find((row) => row.kind === "user")!.id}`]), {
      agentFamily: family,
    });
    const thoughts = open.flatMap((row) => (row.items ?? []).filter((item) => item.kind === "thought"));
    expect(thoughts.map((item) => item.text)).toContain(THOUGHT);
  });

test("a running turn draws no reasoning in the open under its closed Working for", () => {
  const view = turnView(withoutQuietThoughts(replay(turn(false)), true), new Set(), {
    agentFamily: "claude",
    working: true,
  });
  const drawn = view.map((row) => `${row.kind}:${row.text ?? ""}`).join("\n");
  expect(drawn).not.toContain("Analyzing");
  expect(view.filter((row) => row.kind === "assistant").map((row) => row.text)).toEqual([
    "The fold is fixed.\n\nIt works.",
  ]);
});
