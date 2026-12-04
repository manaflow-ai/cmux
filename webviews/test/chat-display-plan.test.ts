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
  test("covers a Claude Code chat, a Codex chat and one with subagents and many commands", () => {
    expect(names).toEqual(["claude-code-edits", "claude-subagents-bash", "codex-commands"]);
  });

  for (const name of names)
    test(`${name}: the committed plan is what the pane draws`, () => {
      const want = JSON.parse(readFileSync(join(FIXTURES, `${name}.plan.json`), "utf8"));
      expect(want.schema).toBe(PLAN_SCHEMA);
      const got = macDisplayPlan(readRecords(join(FIXTURES, `${name}.ndjson`)), { family: want.family });
      expect(JSON.parse(JSON.stringify(got))).toEqual(want);
    });

  test("a finished turn opens on its prompt, one closed Worked for line, its conclusion and its footer", () => {
    const want = JSON.parse(readFileSync(join(FIXTURES, "claude-code-edits.plan.json"), "utf8"));
    const worked = want.closed.filter((row: { kind: string }) => row.kind === "worked");
    expect(worked.length).toBeGreaterThan(0);
    expect(worked.every((row: { open: boolean }) => !row.open)).toBe(true);
    // Normal draws no thoughts (chatDetail.ts `detailParts`), open or closed.
    for (const state of [want.closed, want.open])
      expect(state.some((row: { kind: string }) => row.kind === "thinking" || row.kind === "thought")).toBe(false);
  });
});
