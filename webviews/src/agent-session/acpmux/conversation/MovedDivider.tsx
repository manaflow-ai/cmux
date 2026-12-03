// Centered hairline divider shown in the transcript when a chat moves to cmux Cloud or returns to
// another machine (`moved` record, acpmux `server/place_set.rs`).
import { Tooltip } from "../../../ui/Tooltip";
import { useT } from "../i18n";
import { Icon } from "../icons/Icon";
import type { AcpmuxMoved } from "../model";
import { movedDividerKind } from "./movedDividerModel";

export function MovedDivider({ moved, localMachineName }: { moved: AcpmuxMoved; localMachineName?: string }) {
  const t = useT();
  const kind = movedDividerKind(moved, localMachineName);
  const label =
    kind === "toCloud"
      ? t("moved.handedOffToCloud")
      : kind === "returned"
        ? t("moved.returnedToMachine", { machine: moved.to })
        : t("moved.handedOffToMachine", { machine: moved.to });

  const divider = (
    <div className="cv-moved" data-kind={kind} role="separator" aria-label={label}>
      <span className="cv-moved__rule" aria-hidden="true" />
      <span className="cv-moved__label">
        <Icon name={kind === "toCloud" ? "cloud" : "machine.remote"} size={14} className="cv-moved__icon" />
        <span className="cv-moved__text">{label}</span>
      </span>
      <span className="cv-moved__rule" aria-hidden="true" />
    </div>
  );
  // The move's reason (acpmux `why`) on hover, through the shared Tooltip rather than a native title.
  return moved.why ? <Tooltip label={moved.why}>{divider}</Tooltip> : divider;
}
