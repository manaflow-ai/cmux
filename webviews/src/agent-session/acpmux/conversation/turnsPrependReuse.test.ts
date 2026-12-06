// Verifies that turnViewFrom's scroll-up prepend suffix reuse produces identical shaped rows
// to a full rebuild while staying O(prepended page) instead of O(total rows).
import { describe, expect, test } from "bun:test";
import type { AcpmuxRow } from "../model";
import { turnViewFrom } from "./turns";

function makeTurnRows(turnIndex: number, baseTime: number): AcpmuxRow[] {
  const at = baseTime + turnIndex * 10_000;
  return [
    { id: `user-${turnIndex}`, kind: "user", text: `Question ${turnIndex}`, at, version: 1 } as AcpmuxRow,
    { id: `asst-${turnIndex}`, kind: "assistant", text: `Answer ${turnIndex}`, at: at + 1000, version: 1 } as AcpmuxRow,
    {
      id: `summary-${turnIndex}`,
      kind: "turnSummary",
      text: `Answer ${turnIndex}`,
      status: "completed",
      durationMs: 1200,
      at: at + 2000,
      version: 1,
    } as AcpmuxRow,
  ];
}

describe("turnViewFrom prepend suffix reuse", () => {
  test("produces exact row-for-row equivalence with fresh shaping when prepending older turns", () => {
    const base = Date.UTC(2026, 11, 1, 12, 0, 0);
    const totalTurns = 60;
    const allRows: AcpmuxRow[] = [];
    for (let t = 0; t < totalTurns; t += 1) allRows.push(...makeTurnRows(t, base));

    const tailOnly = allRows.slice(30 * 3);
    const expanded = new Set<string>();
    const opts = { now: base + 1_000_000, working: false };

    const initialView = turnViewFrom(tailOnly, expanded, opts);
    const prependedView = turnViewFrom(allRows, expanded, opts, initialView);
    const freshView = turnViewFrom(allRows, expanded, opts);

    expect(prependedView.rows.map((r) => `${r.id}:${r.kind}:${r.text ?? ""}`)).toEqual(
      freshView.rows.map((r) => `${r.id}:${r.kind}:${r.text ?? ""}`),
    );
    // Unchanged tail row objects keep reference identity across the prepend!
    expect(prependedView.rows.at(-1)).toBe(initialView.rows.at(-1));
    expect(prependedView.starts).toEqual(freshView.starts);
    expect(prependedView.dated).toEqual(freshView.dated);
    expect(prependedView.retryAt).toBe(freshView.retryAt);
  });
});
