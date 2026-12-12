// l10n-allow-file: test fixture thoughts, not shipped UI.
// A finished thought draws as Claude Desktop and Codex draw it (Leo 2026-10-20): consecutive thoughts
// in one step are one, and a thought with nothing to read (empty, as Claude's omitted or redacted
// thinking arrives, or a short one done in under a second) draws no row, nor does a step that held
// only such thoughts.
import { expect, test } from "bun:test";
import { showsThoughts } from "../chatDetail";
import type { AcpmuxActivity, AcpmuxRow } from "../model";
import {
  QUIET_THOUGHT_CHARS,
  hasThoughtHeading,
  isQuietThought,
  mergeThoughts,
  shapeThoughts,
  thoughtParts,
  withoutQuietThoughts,
  withoutThoughts,
} from "./thoughts";

const thought = (text: string, startedAt?: number, endedAt?: number): AcpmuxActivity => ({
  kind: "thought",
  text,
  ...(startedAt !== undefined && { startedAt, endedAt }),
});
const call: AcpmuxActivity = {
  kind: "tool",
  text: "Read",
  tool: { id: "t1", title: "Read", kind: "read", status: "completed" },
};
const step = (id: string, items: AcpmuxActivity[], fields: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  version: 1,
  at: 1,
  kind: "activity",
  items,
  ...fields,
});
const reply: AcpmuxRow = { id: "reply", version: 1, at: 2, kind: "assistant", text: "Done." };
const LONG = "Check how the helper parses errors before changing the retry.";

test("a thought is quiet when empty, blank, or short and quick or undated", () => {
  expect(isQuietThought(thought(""))).toBe(true);
  expect(isQuietThought(thought(" \n\t "))).toBe(true);
  expect(isQuietThought(thought("I am here", 0, 400))).toBe(true);
  expect(isQuietThought(thought("I am here"))).toBe(true);
  // Seconds of thinking, or a line long enough to read, still draw.
  expect(isQuietThought(thought("I am here", 0, 1_000))).toBe(false);
  expect(isQuietThought(thought("x".repeat(QUIET_THOUGHT_CHARS)))).toBe(false);
  expect(isQuietThought(thought(LONG, 0, 0))).toBe(false);
});

test("consecutive thoughts merge a blank line apart, for the sum of their durations", () => {
  expect(mergeThoughts([thought("one ", 1_000, 3_000), thought("two", 10_000, 14_000), call])).toEqual([
    { kind: "thought", text: "one\n\ntwo", startedAt: 1_000, endedAt: 7_000 },
    call,
  ]);
  // Undated thoughts merge undated; a list with no two thoughts side by side is returned as it is.
  expect(mergeThoughts([thought("one"), thought("two")])).toEqual([{ kind: "thought", text: "one\n\ntwo" }]);
  const apart = [thought("one"), call, thought("two")];
  expect(mergeThoughts(apart)).toBe(apart);
});

test("drops quiet thoughts, and a step that held only them, keeping each unchanged row", () => {
  const kept = step("a", [thought(LONG, 0, 5_000), call]);
  const quiet = step("b", [thought("Hmm.", 0, 200)]);
  const mixed = step("c", [thought("", 0, 0), call]);
  const rows = [kept, quiet, mixed, reply];
  const out = withoutQuietThoughts(rows);
  expect(out.map((row) => row.id)).toEqual(["a", "c", "reply"]);
  expect(out[0]).toBe(kept);
  expect(out[1]!.items).toEqual([call]);
  // The changed row draws again: its version is one no row reaches by itself.
  expect(out[1]!.version).not.toBe(mixed.version);
  // The same rows shape to the same objects, so turnViewFrom reuses its turns.
  expect(withoutQuietThoughts(rows)[1]).toBe(out[1]);
  const plain = [kept, reply];
  expect(withoutQuietThoughts(plain)).toBe(plain);
});

test("short quick thoughts side by side are judged merged: together they took over a second", () => {
  const out = withoutQuietThoughts([step("a", [thought("Read the helper", 0, 600), thought("then the loop", 0, 600)])]);
  expect(out[0]!.items).toEqual([
    { kind: "thought", text: "Read the helper\n\nthen the loop", startedAt: 0, endedAt: 1_200 },
  ]);
});

test("keeps a thought that may still stream: the last one of a working chat or a live row", () => {
  const streaming = step("a", [call, thought("Hm", 0, 0)]);
  expect(withoutQuietThoughts([streaming], true)[0]!.items).toEqual(streaming.items);
  expect(withoutQuietThoughts([step("a", [call, thought("Hm", 0, 0)], { live: true }), reply])[0]!.items).toHaveLength(
    2,
  );
  // Once the chat stops, it goes, and the row draws again.
  const done = withoutQuietThoughts([streaming], false);
  expect(done[0]!.items).toEqual([call]);
  expect(done[0]!.version).not.toBe(withoutQuietThoughts([streaming], true)[0]!.version);
});

test("a snapshot after the last shapes as a fresh read of it would, live or not", () => {
  // Seeded, so a failure replays. The client's snapshots keep their unchanged rows' objects and
  // change at the tail; each step here is checked against a copy of every row, which no cache knows.
  let seed = 11;
  const random = () => (seed = (seed * 1103515245 + 12345) % 2 ** 31) / 2 ** 31;
  let made = 0;
  const any = (): AcpmuxRow => {
    made += 1;
    const pick = random();
    return pick < 0.3
      ? step(`q${made}`, [thought("Hmm.", 0, 200)])
      : pick < 0.6
        ? step(`k${made}`, [thought(LONG, 0, 5_000), call])
        : pick < 0.8
          ? step(`m${made}`, [thought("", 0, 0), call])
          : { ...reply, id: `r${made}` };
  };
  const shape = (rows: AcpmuxRow[]) => rows.map((row) => [row.id, row.items?.length ?? 0]);
  let rows = Array.from({ length: 30 }, any);
  for (let step = 0; step < 300; step += 1) {
    const next = rows.slice();
    const pick = random();
    if (pick < 0.5) next.push(any());
    else if (pick < 0.85) next[next.length - 1 - Math.floor(random() * 2)] = any();
    else next[Math.floor(random() * next.length)] = any();
    const live = random() < 0.5;
    expect(shape(withoutQuietThoughts(next, live))).toEqual(
      shape(
        withoutQuietThoughts(
          next.map((row) => ({ ...row })),
          live,
        ),
      ),
    );
    rows = next;
  }
});

// https://github.com/manaflow-ai/cmux/issues/66574: the Normal level (the default) drew every
// finished thought as a row between the tool rows ("I'm checking whether ..."), for every harness.
test("Normal draws no finished thought, of any length, nor a step that held only thoughts", () => {
  const between = step("b", [call, thought(LONG, 0, 5_000), { ...call, tool: { ...call.tool!, id: "t2" } }]);
  const only = step("o", [thought(LONG, 0, 5_000)]);
  const inline: AcpmuxRow = { ...reply, id: "inline", text: `<think>${LONG}</think>\nDone.` };
  const rows = withoutThoughts([between, only, inline]);
  expect(rows.map((row) => row.id)).not.toContain("o");
  for (const row of rows) expect(row.items?.some((item) => item.kind === "thought") ?? false).toBe(false);
  expect(rows.find((row) => row.id === "b")!.items).toHaveLength(2);
  // The reasoning a model wrote into its reply goes too; its words stay.
  expect(rows.some((row) => row.kind === "assistant" && row.text?.includes("Done."))).toBe(true);
  expect(rows.some((row) => row.text?.includes(LONG))).toBe(false);
  // Thinking and Verbose still draw them.
  expect(shapeThoughts([between, only], false, true).map((row) => row.items!.length)).toEqual([3, 1]);
  expect(shapeThoughts([between, only], false, false).map((row) => row.id)).toEqual(["b"]);
});

test("Normal keeps only the thought that may still stream, for the live line, and drops it after", () => {
  const streaming = step("a", [call, thought(LONG, 0, 5_000), call, thought(LONG, 6_000, 9_000)]);
  expect(withoutThoughts([streaming], true)[0]!.items).toEqual([call, call, streaming.items![3]!]);
  expect(withoutThoughts([step("a", streaming.items!, { live: true }), reply])[0]!.items).toHaveLength(3);
  expect(withoutThoughts([streaming], false)[0]!.items).toEqual([call, call]);
});

test("Normal's pass shapes a snapshot after the last as a fresh read would", () => {
  let rows: AcpmuxRow[] = [step("x", [thought(LONG, 0, 5_000), call]), reply];
  for (let at = 0; at < 40; at += 1) {
    rows = [...rows, step(`s${at}`, [thought(LONG, 0, 5_000), call]), { ...reply, id: `r${at}` }];
    const live = at % 2 === 0;
    const fresh = withoutThoughts(
      rows.map((row) => ({ ...row })),
      live,
    );
    expect(withoutThoughts(rows, live).map((row) => row.items?.length ?? 0)).toEqual(
      fresh.map((row) => row.items?.length ?? 0),
    );
    // The two levels' caches are their own: Thinking still draws what Normal left out.
    expect(withoutQuietThoughts(rows, live).at(-2)!.items).toHaveLength(2);
  }
});

test("Gemini sessions in Normal mode retain thoughts as tool calls arrive and after the turn ends", () => {
  const gemini = { family: "antigravity", model: "gemini-4-neon" };
  const claude = { family: "claude", model: "claude-opus-5-5" };
  const t1 = thought(LONG, 0, 2_000);
  const t2 = thought("Now inspect the caller after the first tool result came back.", 3_000, 5_000);
  const c2: AcpmuxActivity = { ...call, tool: { ...call.tool!, id: "t2" } };

  const afterTool1 = [step("a", [t1, call], { streaming: true })];
  const afterThought2 = [step("a", [t1, call, t2], { streaming: true })];
  const afterTool2 = [step("a", [t1, call, t2, c2], { streaming: true })];
  const ended = [step("a", [t1, call, t2, c2]), reply];

  // Gemini keeps every non-quiet thought across each tool call and at turn end.
  expect(shapeThoughts(afterTool1, true, showsThoughts("normal", gemini))[0]!.items).toEqual([t1, call]);
  expect(shapeThoughts(afterThought2, true, showsThoughts("normal", gemini))[0]!.items).toEqual([t1, call, t2]);
  expect(shapeThoughts(afterTool2, true, showsThoughts("normal", gemini))[0]!.items).toEqual([t1, call, t2, c2]);
  expect(shapeThoughts(ended, false, showsThoughts("normal", gemini))[0]!.items).toEqual([t1, call, t2, c2]);

  // Inline <thought> blocks from Gemini stay across subsequent tool calls too.
  const inlineWithCall: AcpmuxRow[] = [
    { id: "msg-1", version: 1, at: 1, kind: "assistant", text: `<thought>${LONG}</thought>` },
    step("b", [call], { streaming: true }),
  ];
  const shapedInline = shapeThoughts(inlineWithCall, true, showsThoughts("normal", gemini));
  expect(shapedInline[0]!.items?.[0]).toMatchObject({ kind: "thought", text: LONG });

  // Non-Gemini sessions keep #66574 Normal behavior.
  expect(shapeThoughts(afterTool2, true, showsThoughts("normal", claude))[0]!.items).toEqual([call, c2]);
});

test("structured heading thoughts and inline bold lead-ins stay visible and parse without raw asterisks", () => {
  expect(hasThoughtHeading("**Checking tests**")).toBe(true);
  expect(hasThoughtHeading("**Analyzing the bug:** Let me check chatDetail.ts.")).toBe(true);
  expect(hasThoughtHeading("**Step 1**: Run the suite.")).toBe(true);
  expect(hasThoughtHeading("I am here")).toBe(false);
  expect(hasThoughtHeading("**Important** note without separator")).toBe(false);

  // Short single-chunk and undated inline heading thoughts are not dropped as quiet.
  expect(isQuietThought(thought("**Checking tests**", 1_000, 1_000))).toBe(false);
  expect(isQuietThought(thought("**Checking tests**"))).toBe(false);
  expect(isQuietThought(thought("**Step 1**: Check logs", 0, 0))).toBe(false);

  const inlineHeading: AcpmuxRow[] = [
    { id: "inline-short", version: 1, at: 1, kind: "assistant", text: "<thought>**Checking tests**</thought>" },
    step("b", [call], { streaming: true }),
  ];
  const shaped = shapeThoughts(inlineHeading, true, showsThoughts("normal", { family: "antigravity" }));
  expect(shaped[0]!.items?.[0]).toMatchObject({ kind: "thought", text: "**Checking tests**" });

  expect(thoughtParts("**Analyzing the bug:** Let me check chatDetail.ts.\nMore context.")).toEqual([
    { title: "Analyzing the bug" },
    { text: "Let me check chatDetail.ts.\nMore context." },
  ]);
  expect(thoughtParts("**Step 1**: Run the suite.")).toEqual([{ title: "Step 1" }, { text: "Run the suite." }]);
  expect(thoughtParts("**Step 2** — Verify output.")).toEqual([{ title: "Step 2" }, { text: "Verify output." }]);
});
