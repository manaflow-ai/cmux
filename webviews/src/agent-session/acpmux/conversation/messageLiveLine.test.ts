// l10n-allow-file: test fixtures.
// A run of messages in a running turn: the one still going out is on the live line (turns.ts
// `codexRuns`), so the line, not a group, says who it goes to. The finished one draws no row while
// the turn runs under liveTurnWork.experiment.ts `line`, as chatgpt.com draws a running turn.
import { afterEach, beforeEach, expect, test } from "bun:test";
import type { AcpmuxRow } from "../model";
import { turnView } from "./turns";

// This file covers the `line` arm of liveTurnWork.experiment.ts (the shipped arm is `runs`).
beforeEach(() => {
  globalThis.cmuxExperiments = { ...globalThis.cmuxExperiments, "live-turn-work": "line" };
});
afterEach(() => {
  delete globalThis.cmuxExperiments;
});

const sendMessage = (id: string, to: string, status: string) => ({
  kind: "tool",
  text: "SendMessage",
  tool: { id, title: "SendMessage", kind: "other", status, inputSummary: JSON.stringify({ to, message: "go" }) },
});

test("the live line names the recipient of a SendMessage in flight", () => {
  const rows: AcpmuxRow[] = [
    { id: "p1", version: 1, at: 1_000, kind: "user", text: "Brief the picker lane" },
    {
      id: "a1",
      version: 1,
      at: 2_000,
      kind: "activity",
      items: [sendMessage("m1", "picker", "completed"), sendMessage("m2", "picker", "in_progress")],
    } as AcpmuxRow,
  ];
  const view = turnView(rows, new Set(), { now: 10_000, working: true });
  const line = view.find((row) => row.doingSendTo !== undefined);
  expect(line?.doingSendTo).toBe("picker");
  // Neither draws a row: the one in flight is only on the line, the finished one under Worked for
  // once the turn ends.
  const items = view.flatMap((row) => (row.kind === "activity" ? (row.items ?? []) : []));
  expect(items.map((item) => item.tool?.id)).toEqual([]);
});

test("Antigravity Run send_message in flight uses the resolved subagent name or carries recipient id", () => {
  const childId = "f8219bfa-f2ca-4086-905d-beb38536b04a";
  const namedRow: AcpmuxRow[] = [
    { id: "p1", version: 1, at: 1_000, kind: "user", text: "Message the auditor" },
    {
      id: "a1",
      version: 1,
      at: 2_000,
      kind: "activity",
      items: [
        {
          kind: "tool",
          text: "Run send_message",
          tool: {
            id: "agy-m1",
            title: "Run send_message",
            kind: "other",
            status: "in_progress",
            recipient: "UI Auditor",
            inputSummary: JSON.stringify({ Recipient: childId, Message: "Check preview" }),
          },
        },
      ],
    } as AcpmuxRow,
  ];
  const namedView = turnView(namedRow, new Set(), { now: 10_000, working: true });
  const namedLine = namedView.find((row) => row.doingSendTo !== undefined);
  expect(namedLine?.doingSendTo).toBe("UI Auditor");

  const unnamedRow: AcpmuxRow[] = [
    { id: "p2", version: 1, at: 1_000, kind: "user", text: "Message the auditor" },
    {
      id: "a2",
      version: 1,
      at: 2_000,
      kind: "activity",
      items: [
        {
          kind: "tool",
          text: "Run send_message",
          tool: {
            id: "agy-m2",
            title: "Run send_message",
            kind: "other",
            status: "in_progress",
            inputSummary: JSON.stringify({ Recipient: childId, Message: "Check preview" }),
          },
        },
      ],
    } as AcpmuxRow,
  ];
  const unnamedView = turnView(unnamedRow, new Set(), { now: 10_000, working: true });
  const unnamedLine = unnamedView.find((row) => row.doingSendTo !== undefined);
  expect(unnamedLine?.doingSendTo).toBe("f8219bfa…");
  expect(unnamedLine?.doingSendSession).toBe(childId);
});
