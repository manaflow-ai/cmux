// The rows a pass between the client's snapshot and the transcript draws in place of the snapshot's
// own: a copy of one snapshot row (a row with its held calls left out, turnEndHold.ts
// `withoutHeldCalls`; a subagent's report with its line, runningTray.ts `reportLine`), or a line made
// of the subagent groups (a group's start line, a subagent's done line, a workflow's card,
// runningTray.ts `withSubagentLines`). liveCallLine.ts `turnOf` reads them, so a running turn with a
// subagent or a held call still counts as the pane's own rows.
import type { AcpmuxRow } from "./model";

const copies = new WeakMap<AcpmuxRow, AcpmuxRow>();
const lines = new WeakSet<AcpmuxRow>();

/// `copy` draws `source`, a snapshot row, with some of its fields changed.
export function noteRowCopy(copy: AcpmuxRow, source: AcpmuxRow): void {
  copies.set(copy, source);
}

/// `line` is made of the subagent groups, no snapshot row of its own.
export function noteGroupLine(line: AcpmuxRow): void {
  lines.add(line);
}

/// The snapshot row `row` draws: the end of its chain of copies (`noteRowCopy`; a held-call copy
/// of a subagent report's line is a copy of a copy), else undefined when `row` is no copy. A chain
/// that comes back to a row it passed (it cannot, as made: each copy is new) ends there.
export function rowCopyOf(row: AcpmuxRow): AcpmuxRow | undefined {
  let source = copies.get(row);
  if (!source) return undefined;
  const seen = new Set<AcpmuxRow>([row]);
  for (let next = copies.get(source); next && !seen.has(next); next = copies.get(source)) {
    seen.add(source);
    source = next;
  }
  return source;
}

/// Whether `row` is a line made of the subagent groups (`noteGroupLine`).
export const isGroupLine = (row: AcpmuxRow): boolean => lines.has(row);
