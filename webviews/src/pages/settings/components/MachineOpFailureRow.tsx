// Settings > Cloud > Machines: the sentence a refused or lost action leaves (useMachineOps.ts).
import { Tooltip } from "../../../ui/Tooltip";
import { t } from "../strings";
import type { MachineOpFailure, MachineOpKind } from "./useMachineOps";

const FAILED: Record<MachineOpKind, string> = {
  pause: "settingsPage.cloudMachine.pauseFailed",
  resume: "settingsPage.cloudMachine.resumeFailed",
  delete: "settingsPage.cloudMachine.deleteFailed",
  other: "settingsPage.cloudMachine.actionFailed",
};

export function MachineOpFailureRow({ failure }: { failure: MachineOpFailure | null }) {
  if (!failure) return null;
  return (
    <div className="row">
      <Tooltip label={failure.detail} disabled={!failure.detail}>
        <div
          className="row-error selectable"
          role="alert"
          aria-description={failure.detail}
          data-machine-op-failed={failure.kind}
        >
          {t(FAILED[failure.kind], failure.name)}
        </div>
      </Tooltip>
    </div>
  );
}
