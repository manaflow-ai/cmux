// Centered hairline divider shown in the transcript when a chat moves to cmux Cloud or returns to
// another machine (`moved` record, acpmux `server/place_set.rs`), and where a turn paused while cmux
// updated or restarted and went on in the next daemon (`restart_pause` record, `update_turns.rs`).
import { Tooltip } from "../../../ui/Tooltip";
import { useT } from "../i18n";
import { Icon } from "../icons/Icon";
import type { AcpmuxMoved, AcpmuxRestartPause } from "../model";
import { movedDividerKind, restartPauseKind, restartPauseSeconds } from "./movedDividerModel";

export function MovedDivider({
  moved,
  pause,
  localMachineName,
}: {
  moved?: AcpmuxMoved;
  pause?: AcpmuxRestartPause;
  localMachineName?: string;
}) {
  const t = useT();
  if (!moved && !pause) return null;
  const kind = pause ? restartPauseKind(pause) : movedDividerKind(moved!, localMachineName);
  const label =
    kind === "updated"
      ? t("moved.updatedCmux", { seconds: restartPauseSeconds(pause!) })
      : kind === "restarted"
        ? t("moved.restartedCmux", { seconds: restartPauseSeconds(pause!) })
        : kind === "toCloud"
          ? t("moved.handedOffToCloud")
          : kind === "returned"
            ? t("moved.returnedToMachine", { machine: moved!.to })
            : t("moved.handedOffToMachine", { machine: moved!.to });
  const icon = pause ? "action.restart" : kind === "toCloud" ? "cloud" : "machine.remote";

  const divider = (
    <div className="cv-moved" data-kind={kind} role="separator" aria-label={label}>
      <span className="cv-moved__rule" aria-hidden="true" />
      <span className="cv-moved__label">
        <Icon name={icon} size={14} className="cv-moved__icon" />
        <span className="cv-moved__text">{label}</span>
      </span>
      <span className="cv-moved__rule" aria-hidden="true" />
    </div>
  );
  // The move's reason (acpmux `why`) on hover, through the shared Tooltip rather than a native title.
  return moved?.why ? <Tooltip label={moved.why}>{divider}</Tooltip> : divider;
}
