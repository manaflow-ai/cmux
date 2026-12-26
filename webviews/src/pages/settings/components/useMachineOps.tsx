// Settings > Cloud > Machines: one action at a time on a machine or snapshot, and what went wrong.
// A refused or lost action used to end without a word, so a machine that kept running (and costing)
// looked like a slow Pause.
import { useState } from "react";
import { isPageError } from "../../shared/pageClient";
import { t } from "../strings";

/** What the person asked for: it picks the sentence a failure shows. */
export type MachineOpKind = "pause" | "resume" | "delete" | "other";

const FAILED: Record<MachineOpKind, string> = {
  pause: "settingsPage.cloudMachine.pauseFailed",
  resume: "settingsPage.cloudMachine.resumeFailed",
  delete: "settingsPage.cloudMachine.deleteFailed",
  other: "settingsPage.cloudMachine.actionFailed",
};

/** The person closed the host's sheet: nothing was asked for, so nothing failed. */
function cancelled(error: unknown): boolean {
  return isPageError(error) && (error.code === "cmux.page.cancelled" || error.code === "cmux.op.cancelled");
}

type MachineOpFailure = { kind: MachineOpKind; name: string; detail?: string };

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

export function MachineOpFailureRow({ failure }: { failure: MachineOpFailure | null }) {
  if (!failure) return null;
  return (
    <div className="row">
      <div
        className="row-error selectable"
        role="alert"
        data-machine-op-failed={failure.kind}
        /* tooltip-allow: the failure's detail, shown nowhere else */ title={failure.detail}
      >
        {t(FAILED[failure.kind], failure.name)}
      </div>
    </div>
  );
}
