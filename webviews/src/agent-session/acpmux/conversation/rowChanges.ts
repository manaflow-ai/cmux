// Snapshot change boundaries shared by row producers and display projections. A boundary is only
// valid against its exact base; an unknown/skipped step must compare or rebuild explicitly.
import type { AcpmuxRow } from "../model";
import type { RowsChange } from "../threadMinimap/model";
const changes = new WeakMap<readonly AcpmuxRow[], RowsChange>();
export function noteRowsChange(base: readonly AcpmuxRow[], rows: readonly AcpmuxRow[], from: number): void {
  if (base !== rows) changes.set(rows, { base, rows, from });
}
export function rowsChangeFrom(rows: readonly AcpmuxRow[], base: readonly AcpmuxRow[]): number | undefined {
  const change = changes.get(rows);
  return change?.base === base ? change.from : undefined;
}
