// l10n-allow-file: test fixture prompts, notices and replies, not shipped UI.
// An error a turn showed stays drawn where it is when the turn ends and its work folds under "Worked
// for" (Leo, 2026-11-30, ask-8789813421: "THERE WAS A FUCKIGN ERROR MESSAGE AND THEN IT FUCKING
// DISAPPEARED ... EITHER KEEP THE RENDER OR REMOVE THE SPACE IT AND ITS ICONS WOULDVE TAKEN UP"). The
// turn's notes fold with its calls; a notice (an error or refusal the pane noted), a failed background
// command and a failed subagent stay beside the fold (turns.ts `staysOut`), in both harness families.
import { expect, test } from "bun:test";
import type { AcpmuxRow } from "../model";
import { turnView, WORKED } from "./turns";

const START = Date.UTC(2026, 10, 30, 1, 0, 0);
const row = (id: string, kind: string, second: number, extra: Record<string, unknown> = {}): AcpmuxRow =>
  ({ id, kind, version: 1, at: START + second * 1000, ...extra }) as AcpmuxRow;
const call = (id: string, second: number): AcpmuxRow =>
  row(id, "activity", second, {
    items: [
      { kind: "tool", text: "", tool: { id: `c-${id}`, title: "bun test", kind: "execute", status: "completed" } },
    ],
  });

/// A prompt, calls, a note, an error the pane noted mid-turn, more calls, the answer, and the turn's end.
const turn = (errors: AcpmuxRow[], ended = true): AcpmuxRow[] => [
  row("u-0", "user", 0, { text: "Fix the retry helper" }),
  call("t-1", 2),
  call("t-2", 4),
  row("note-1", "assistant", 6, { text: "Progress: I read the retry helper." }),
  ...errors,
  call("t-3", 20),
  call("t-4", 22),
  row("a-1", "assistant", 30, { text: "Fixed; the helper retries twice now." }),
  ...(ended ? [row("sum", "turnSummary", 31, { status: "completed", durationMs: 31_000, toolCount: 4 })] : []),
];
const notice = row("notice-1", "notice", 10, { text: "API Error: 529 Overloaded. Retrying." });
const failedBackground = row("bg-1", "backgroundTask", 12, {
  backgroundTask: { id: "b1", state: "failed", command: "bun run build", exitCode: 1 },
});

const ids = (rows: AcpmuxRow[]) => rows.map((r) => r.id);

for (const family of ["claude", "codex"] as const) {
  const view = (rows: AcpmuxRow[]) =>
    turnView(rows, new Set(), { agentFamily: family, now: START + 60_000 }).filter((r) => r.kind !== "date");

  test(`${family}: an error noted mid-turn stays drawn when the turn ends and its work folds`, () => {
    const live = ids(view(turn([notice], false)));
    expect(live).toContain("notice-1");
    const ended = view(turn([notice]));
    expect(ended.some((r) => r.kind === WORKED && r.foldOpen !== true)).toBe(true);
    // The note folded with the calls; the error did not.
    expect(ids(ended)).not.toContain("note-1");
    expect(ids(ended)).toContain("notice-1");
    expect(ids(ended)).toContain("a-1");
  });

  test(`${family}: a failed background command stays drawn when the turn ends`, () => {
    const ended = ids(view(turn([failedBackground])));
    expect(ended).toContain("bg-1");
    expect(ended).not.toContain("note-1");
  });
}
