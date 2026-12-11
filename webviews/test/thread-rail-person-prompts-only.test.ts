// l10n-allow-file: test fixture prompts and senders, not shipped UI.
// The prompt rail ticks only the prompts the person typed: a notice, another agent's message or a
// task's result gets no tick, held or read from the prompt index (Leo, 2026-11-27: "honestly non-user
// messages shouldnt appear in the scroll rail anymore. we've basically categorized all of them now so
// just... anything we've tagged as a tool call (or whatever ordering of logic we wanna do) we gotta
// just... have those not show up in the scroll rail. simple"). Before: the rail drew a tick for each,
// and a notice's card read "[notice from glaeda-land on … · WARN] glaeda land: https://gith…".
import { expect, test } from "bun:test";
import { incomingPrompt } from "../src/agent-session/acpmux/conversation/incomingMessage";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { PromptHeads } from "../src/agent-session/acpmux/promptHeads";
import {
  minimapTurns,
  railEntries,
  railShowsOffered,
  rowTopsOf,
  visibleTurns,
} from "../src/agent-session/acpmux/threadMinimap/model";

const CHAT = "0190a000-0000-7000-8000-0000000c0de3";
const prompt = (n: number, text: string, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id: `user-${n}`,
  version: 1,
  at: n,
  kind: "user",
  text,
  promptId: `p-${n}`,
  ...extra,
});
const reply = (n: number): AcpmuxRow => ({
  id: `a-${n}`,
  version: 1,
  at: n + 0.5,
  kind: "assistant",
  text: `Answer ${n}`,
});

const NOTICE = "[notice from glaeda-land · WARN] glaeda land: https://github.com/example/pull/1";
const notice = (n: number): AcpmuxRow =>
  prompt(n, NOTICE, { incoming: { kind: "notice", text: NOTICE }, untyped: true });
function agentMessage(n: number): AcpmuxRow {
  const body = "HQ mirror stash cleared on the helper's branch.";
  const incoming = incomingPrompt(body, {
    _meta: { provenance: { kind: "session_message", from: "hq-mirror-id", fromName: "hq-mirror", to: "me" } },
  });
  if (incoming?.kind !== "message") throw new Error(`not a message: ${JSON.stringify(incoming)}`);
  return prompt(n, incoming.message.text, { incoming, resend: body, untyped: true });
}

const rows = [
  prompt(1, "Fix the sidebar"),
  reply(1),
  notice(2),
  reply(2),
  agentMessage(3),
  reply(3),
  prompt(4, "Thanks"),
  reply(4),
];

test("a notice and another agent's message get no tick; the person's typed prompts keep theirs", () => {
  const read = minimapTurns(rows, CHAT);
  // The model still reads every turn (the full-height map, Find and the cards use them).
  expect(read.turns.map((turn) => turn.id)).toEqual(["user-1", "user-2", "user-3", "user-4"]);
  expect(read.ticks.map((tick) => tick.others ?? false)).toEqual([false, true, true, false]);
  const kept = railEntries(read.turns, read.ticks, 0, "prompts");
  expect(kept.ticks.map((tick) => tick.prompt)).toEqual(["Fix the sidebar", "Thanks"]);
  expect(kept.turns.map((turn) => turn.id)).toEqual(["user-1", "user-4"]);
  // My prompts keeps the same; prompts and replies drops the others' prompt tick but keeps its reply.
  expect(railEntries(read.turns, read.ticks, 0, "mine").ticks.map((tick) => tick.id)).toEqual(["user-1", "user-4"]);
  expect(railEntries(read.turns, read.ticks, 0, "everything").ticks.map((tick) => tick.id)).toEqual([
    "user-1",
    "a-1",
    "a-2",
    "a-3",
    "user-4",
    "a-4",
  ]);
  // Only the explicit "received" choice ticks them.
  expect(railEntries(read.turns, read.ticks, 0, "received").ticks.map((tick) => tick.id)).toEqual(["user-2", "user-3"]);
  expect(railShowsOffered(read.turns, read.ticks).has("received")).toBe(true);
});

test("a chat of only the person's prompts keeps its lists as they are", () => {
  const own = [prompt(1, "One"), reply(1), prompt(2, "Two"), reply(2)];
  const read = minimapTurns(own, CHAT);
  const kept = railEntries(read.turns, read.ticks, 0, "prompts");
  expect(kept.ticks).toBe(read.ticks);
  expect(kept.turns).toBe(read.turns);
  expect(read.ticks.some((tick) => tick.others)).toBe(false);
});

test("the prompt index's prompts acpmux marks others get no tick either", () => {
  const heads = PromptHeads.of([
    { seq: 1, at: 1, text: "Fix the sidebar", promptId: "p-1" },
    { seq: 3, at: 3, text: NOTICE, others: true },
    { seq: 5, at: 5, text: "Thanks", promptId: "p-5" },
  ]);
  const persons = PromptHeads.persons(heads);
  expect(persons.length).toBe(2);
  expect([0, 1].map((at) => PromptHeads.text(persons, at))).toEqual(["Fix the sidebar", "Thanks"]);
  expect(PromptHeads.persons(heads)).toBe(persons);
  // A row read back as a placeholder stays someone else's, and an index of the person's alone is itself.
  expect(PromptHeads.row(heads, 1).untyped).toBe(true);
  const mine = PromptHeads.of([{ seq: 1, at: 1, text: "One" }]);
  expect(PromptHeads.persons(mine)).toBe(mine);
  // A view cut before the notice holds none of it.
  expect(PromptHeads.persons(PromptHeads.before(heads, 3)).length).toBe(1);
});

test("a person's steered or continued prompt gets its own rail tick and lights when on screen", () => {
  // Mirrors a chat where a background notice woke the agent and the person sent a follow-up screenshot
  // mid-turn (recorded as a steer), plus a non-person steered notice and a carried steer turn opener.
  const chatRows: AcpmuxRow[] = [
    prompt(1, "Capture menus on mac mini"),
    reply(1),
    prompt(2, "Try that now please"),
    reply(2),
    notice(3),
    prompt(4, "here is another screen as well", { steer: "landed" }),
    { id: "a-4", version: 1, at: 4.5, kind: "assistant", text: "Checking the Import shot." },
    prompt(5, NOTICE, { steer: "landed", incoming: { kind: "notice", text: NOTICE }, untyped: true }),
    prompt(6, "also check dark mode", { continues: true }),
    {
      id: "carried-user-6",
      version: 1,
      at: 6.1,
      kind: "user",
      text: "",
      untyped: true,
      incoming: { kind: "hidden" },
      carries: "user-6",
    },
    { id: "a-6", version: 1, at: 6.5, kind: "assistant", text: "Dark mode checked." },
    prompt(7, "this is another example of a bad screen"),
    reply(7),
  ];
  const read = minimapTurns(chatRows, CHAT);
  const kept = railEntries(read.turns, read.ticks, 0, "prompts");
  expect(kept.turns.map((turn) => turn.id)).toEqual(["user-1", "user-2", "user-4", "user-6", "user-7"]);
  expect(kept.ticks.map((tick) => tick.prompt)).toEqual([
    "Capture menus on mac mini",
    "Try that now please",
    "here is another screen as well",
    "also check dark mode",
    "this is another example of a bad screen",
  ]);
  // The steered prompt and carried continuation each preview their own reply (hidden carried-* row does not split it).
  expect(kept.turns[2]!.reply.map((b) => b.spans.map((s) => s.text).join("")).join(" ")).toContain(
    "Checking the Import shot.",
  );
  expect(kept.turns[3]!.reply.map((b) => b.spans.map((s) => s.text).join("")).join(" ")).toContain(
    "Dark mode checked.",
  );
  // Scrolling directly onto the steered prompt (`user-4`) lights its tick on the rail.
  const ROW_STEP = 1000;
  const tops = rowTopsOf({
    count: chatRows.length,
    topAt: (index) => index * ROW_STEP,
    heightAt: () => 220,
  });
  const steerRowIndex = kept.turns[2]!.index;
  const band = visibleTurns(
    kept.turns,
    tops,
    chatRows.length * ROW_STEP,
    steerRowIndex * ROW_STEP - 100,
    700,
    0,
    0,
    620,
  );
  expect(band.lit).toBe(2);
  expect(band.end).toBe(2);
});

test("a non-carried hidden turn opener still closes the preceding person turn", () => {
  const chatRows: AcpmuxRow[] = [
    prompt(1, "Ship the release"),
    reply(1),
    { id: "s-1", version: 1, at: 1.9, kind: "turnSummary", status: "completed", durationMs: 2_000 },
    {
      id: "user-2",
      version: 1,
      at: 2,
      kind: "user",
      text: "",
      untyped: true,
      incoming: { kind: "hidden" },
    },
    { id: "s-2", version: 1, at: 2.9, kind: "turnSummary", status: "failed", durationMs: 9_000 },
    prompt(3, "Check status"),
    reply(3),
  ];
  const read = minimapTurns(chatRows, CHAT);
  const kept = railEntries(read.turns, read.ticks, 0, "prompts");
  expect(kept.turns.map((turn) => turn.id)).toEqual(["user-1", "user-3"]);
  // The failed hidden turn's summary must not leak onto the preceding completed person turn.
  expect(kept.turns[0]!.metadata?.failed).toBeUndefined();
  expect(kept.turns[0]!.metadata?.durationMs).toBe(2_000);
});

test("a carried hidden opener for a non-person steer still closes the preceding person turn", () => {
  const rows: AcpmuxRow[] = [
    prompt(100, "Person prompt"),
    reply(101),
    { id: "s-102", version: 1, at: 102, kind: "turnSummary", text: "", status: "completed", durationMs: 1_500 },
    prompt(105, "Inbox notice steered mid-turn", {
      steer: "landed",
      incoming: { kind: "notice", text: "Inbox notice steered mid-turn" },
    }),
    {
      id: "carried-user-105",
      version: 1,
      at: 105.5,
      kind: "user",
      text: "Inbox notice steered mid-turn",
      carries: "user-105",
      incoming: { kind: "hidden" },
    },
    reply(106),
    { id: "s-107", version: 1, at: 107, kind: "turnSummary", text: "", status: "failed", durationMs: 9_000 },
  ];

  const read = minimapTurns(rows, CHAT);
  const kept = railEntries(read.turns, read.ticks, 0, "prompts");
  expect(kept.turns.map((turn) => turn.id)).toEqual(["user-100"]);
  expect(kept.turns[0]!.metadata?.failed).toBeUndefined();
  expect(kept.turns[0]!.metadata?.durationMs).toBe(1_500);
});
