import { particleHidden, type ParticleRow } from "../../experiments/particleGate";

/** Routes select a model provider; they are never agent harnesses. IDs and display names are not kinds. */
export function isModelRouterKind(kind: unknown): boolean {
  return kind === "cmux-router" || kind === "local-coderouter";
}

/** Whether an `_acpmux/harnesses` row (named `id` when its row does not say) is an agent the model
 *  picker lists: not a terminal, not a model router, not hidden from the picker, and not Particle's
 *  while its release gate is closed (experiments/particleGate.ts). The composer's catalog, a
 *  machine's agents and the Chief's Harness menu (`parseBackends`) all read harnesses through this
 *  one rule, so a harness the person added (a profile such as claude-sr2) shows in every picker or
 *  in none (#79893). */
export function isPickerHarness(row: { kind?: unknown; pickerHidden?: unknown } & ParticleRow, id?: string): boolean {
  return (
    row.kind !== "terminal" && !isModelRouterKind(row.kind) && row.pickerHidden !== true && !particleHidden(row, id)
  );
}
