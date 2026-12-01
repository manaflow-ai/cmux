// A finished turn's edited-files card is one row, however many calls its steps ran. The card merges
// the turn's edit steps with all their items (turns.ts editsCard), and the long-run cut (runParts.ts)
// cut it when those held more than 8 stretches: the part with the edits stayed the card, and a part
// with calls alone drew as a run line ("Ran 8 commands") under the reply, outside the closed
// "Worked for" its calls belong to. Seen in a Claude chat on 2026-11-28: "Edited 2 files", then
// "Ran 8 commands", below "Still compiling. I wait for its end notice."
import { afterEach, expect, test } from "bun:test";
import { isEditCard, type AcpmuxActivity, type AcpmuxRow } from "../../../chat/transcript/model";
import { isRunPart } from "../../../chat/transcript/conversation/runPartId";
import { cutLongRuns } from "../../../chat/transcript/conversation/runParts";
import { turnView, WORKED } from "../../../chat/transcript/conversation/turns";

const row = (id: string, at: number, kind: string, fields: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  at,
  kind,
  version: 1,
  ...fields,
});

const call = (id: string, at: number, kind: "execute" | "edit"): AcpmuxActivity => ({
  kind: "tool",
  text: id,
  tool: { id, title: id, kind, status: "completed", startedAt: at, endedAt: at + 1 },
});

/// A step that thought, then ran a command, 12 times, with one edit among them.
const editStep = (id: string, at: number): AcpmuxRow => {
  const items: AcpmuxActivity[] = [];
  for (let k = 0; k < 12; k += 1) {
    items.push({ kind: "thought", text: `thought ${k}`, startedAt: at + k * 10, endedAt: at + k * 10 + 1 });
    items.push(call(`${id}-run-${k}`, at + k * 10 + 2, k === 5 ? "edit" : "execute"));
  }
  return row(id, at, "activity", { items, toolCount: items.filter((item) => item.tool).length });
};

const finishedTurn = (): AcpmuxRow[] => [
  row("user-1", 1, "user", { text: "remove the stray tab" }),
  editStep("activity-2", 2),
  row("assistant-1", 200, "assistant", { text: "Now the test." }),
  editStep("activity-3", 201),
  row("assistant-2", 400, "assistant", { text: "Still compiling. I wait for its end notice." }),
  row("summary-1", 401, "turnSummary", { status: "completed", toolCount: 24 }),
];

const ARMS: (Record<string, string> | undefined)[] = [
  undefined,
  { "claude-turn-fold": "runs" },
  ...["groups", "runs", "replies"].map((arm) => ({ "turn-fold-replies": arm })),
];
afterEach(() => {
  delete (globalThis as { cmuxExperiments?: unknown }).cmuxExperiments;
});

test("the long-run cut leaves an edited-files card whole", () => {
  const card = editStep("activity-2", 2);
  expect(isEditCard(card)).toBe(true);
  expect(cutLongRuns([card])).toEqual([card]);
});

for (const arms of ARMS)
  test(`a closed turn draws its edits as one card and no run line beside it (${JSON.stringify(arms ?? {})})`, () => {
    if (arms) globalThis.cmuxExperiments = arms;
    for (const agentFamily of ["claude", "codex", undefined]) {
      const view = turnView(finishedTurn(), new Set(), { agentFamily });
      const label = `${agentFamily} ${JSON.stringify(arms ?? {})}`;
      expect(
        view.filter(isRunPart).map((entry) => entry.id),
        label,
      ).toEqual([]);
      // Folded (a "Worked for", or run lines under the `runs` arm), the turn's edits are one card,
      // and no step's calls draw as a run line of their own beside it.
      if (agentFamily !== "claude" || arms?.["claude-turn-fold"] !== "runs")
        expect(
          view.some((entry) => entry.kind === WORKED),
          label,
        ).toBe(true);
      const work = view.filter((entry) => entry.kind === "activity" && !entry.foldRun);
      expect(
        work.map((entry) => `${entry.id} card=${isEditCard(entry)}`),
        label,
      ).toEqual(["activity-2 card=true"]);
    }
  });
