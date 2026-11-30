import { expect, test } from "bun:test";
import type { AcpmuxRow, AcpmuxSnapshot } from "./model";
import { streamedOnly } from "./streamedOnly";
import { drewStreamingRow } from "./streamingRow";

const row: AcpmuxRow = { id: "assistant-1", version: 1, at: 1, kind: "assistant", text: "Reading", streaming: true };
const grown = { ...row, version: 2, text: "Reading the file." };
const of = (rows: AcpmuxRow[], views: Record<string, AcpmuxRow[]>) =>
  ({ rows, subagentViews: views }) as unknown as AcpmuxSnapshot;

test("a member the pane kept from its last redraw still lets a streamed chunk skip the pane", () => {
  // The client's views; the pane drew an equal object it kept (paneSnapshotLane.ts `keepDrawnMembers`).
  const clientViews: Record<string, AcpmuxRow[]> = {};
  const keptViews: Record<string, AcpmuxRow[]> = {};
  const source = of([row], clientViews);
  const drawn = of([row], keptViews);
  drewStreamingRow(row.id, row.text);
  try {
    // Without the source the member's identity differs and the pane redraws (the old miss).
    expect(streamedOnly(drawn, of([grown], clientViews))).toBe(-1);
    expect(streamedOnly(drawn, of([grown], clientViews), source)).toBe(0);
    // A member that changed since the source still redraws the pane.
    expect(streamedOnly(drawn, of([grown], { a: [] }), source)).toBe(-1);
  } finally {
    drewStreamingRow(undefined, undefined);
  }
});
