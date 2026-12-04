// The Mac chat's display plans (src/agent-session/acpmux/sim/displayPlan.ts) for the recorded chats in
// test/fixtures/chat-display-plan: each committed NAME.plan.json is what the pane draws for NAME.ndjson
// now. The iPhone's renderer is held to the same files (cmux-tui/crates/cmux-chat-plan), so a pane
// change that moves what a chat shows fails here until its plans are written again
// (`bun scripts/chat-display-plan.ts --update`), and then fails the iPhone's side until it follows.
import { describe, expect, test } from "bun:test";
import { readdirSync, readFileSync } from "node:fs";
import { basename, join } from "node:path";
import { readRecords } from "../src/agent-session/acpmux/sim/records";
import { macDisplayPlan, PLAN_SCHEMA } from "../src/agent-session/acpmux/sim/displayPlan";

const FIXTURES = join(import.meta.dir, "fixtures/chat-display-plan");
const names = readdirSync(FIXTURES)
  .filter((file) => file.endsWith(".ndjson"))
  .map((file) => basename(file, ".ndjson"))
  .sort();

describe("the Mac chat's display plan", () => {
  test("covers recorded Claude Code and Codex chats and the simulator's turn shapes", () => {
    expect(names).toEqual([
      "claude-code-edits",
      "claude-subagents-bash",
      "codex-commands",
      "sim-basic",
      "sim-codex-turn",
      "sim-failed-turn",
      "sim-long-turn-messages",
      "sim-parallel-tools",
      "sim-permission-wait",
      "sim-steer-mid-turn",
      "sim-stopped-turn",
      "sim-think-then-answer",
      "sim-thought-only-turn",
    ]);
  });

  for (const name of names)
    test(`${name}: the committed plan is what the pane draws`, () => {
      const want = JSON.parse(readFileSync(join(FIXTURES, `${name}.plan.json`), "utf8"));
      expect(want.schema).toBe(PLAN_SCHEMA);
      const got = macDisplayPlan(readRecords(join(FIXTURES, `${name}.ndjson`)), { family: want.family });
      expect(JSON.parse(JSON.stringify(got))).toEqual(want);
    });

  test("a stopped turn's Worked for draws open", () => {
    const want = JSON.parse(readFileSync(join(FIXTURES, "sim-stopped-turn.plan.json"), "utf8"));
    expect(want.closed.find((row: { kind: string }) => row.kind === "worked")).toMatchObject({ open: true });
  });

  test("a finished turn opens on its prompt, one closed Worked for line, its conclusion and its footer", () => {
    const want = JSON.parse(readFileSync(join(FIXTURES, "claude-code-edits.plan.json"), "utf8"));
    const worked = want.closed.filter((row: { kind: string }) => row.kind === "worked");
    expect(worked.length).toBeGreaterThan(0);
    // The person's prompt's turn closes; a turn another agent's message opened stays open (turns.ts `promptOnly`).
    expect(worked[0]).toMatchObject({ id: "worked-user-1", open: false });
    // Normal draws no thoughts (chatDetail.ts `detailParts`), open or closed.
    for (const state of [want.closed, want.open])
      expect(state.some((row: { kind: string }) => row.kind === "thinking" || row.kind === "thought")).toBe(false);
  });
});
