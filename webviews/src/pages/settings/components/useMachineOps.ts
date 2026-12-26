// Settings > Cloud > Machines: one action at a time on a machine or snapshot, and what went wrong.
// A refused or lost action used to end without a word, so a machine that kept running (and costing)
// looked like a slow Pause.
import { useState } from "react";
import { isPageError } from "../../shared/pageClient";

/** What the person asked for: it picks the sentence a failure shows. */
export type MachineOpKind = "pause" | "resume" | "delete" | "other";

/** The person closed the host's sheet: nothing was asked for, so nothing failed. */
function cancelled(error: unknown): boolean {
  return isPageError(error) && (error.code === "cmux.page.cancelled" || error.code === "cmux.op.cancelled");
}

export type MachineOpFailure = { kind: MachineOpKind; name: string; detail?: string };

export function useMachineOps(onMutated: () => void) {
  const [busyId, setBusyId] = useState<string | null>(null);
  const [failure, setFailure] = useState<MachineOpFailure | null>(null);
  const run = (kind: MachineOpKind, id: string, name: string, work: () => Promise<unknown>) => {
    setBusyId(id);
    setFailure(null);
    void work()
      .catch((error: unknown) => {
        if (cancelled(error)) return;
        setFailure({ kind, name, detail: error instanceof Error ? error.message : undefined });
      })
      .finally(() => {
        // After a failure too: a lost answer can hide a change that did happen.
        onMutated();
        setBusyId((current) => (current === id ? null : current));
      });
  };
  return { busyId, failure, run };
}
