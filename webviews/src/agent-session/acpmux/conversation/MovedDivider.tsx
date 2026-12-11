// Centered hairline divider shown in the transcript when a chat moves to cmux Cloud or returns to
// another machine (`moved` record, acpmux `server/place_set.rs`).
import { Tooltip } from "../../../ui/Tooltip";
import { useT } from "../i18n";
import { Icon } from "../icons/Icon";
import type { AcpmuxMoved } from "../model";
import { movedDividerKind, movedSeconds } from "./movedDividerModel";

export function MovedDivider({ moved, localMachineName }: { moved: AcpmuxMoved; localMachineName?: string }) {
  const t = useT();
  const kind = movedDividerKind(moved, localMachineName);
  const done =
    kind === "toCloud"
      ? t("moved.handedOffToCloud")
      : kind === "returned"
        ? t("moved.returnedToMachine", { machine: moved.to })
        : t("moved.handedOffToMachine", { machine: moved.to });
  // A move to another machine draws its live state until the target's `transferred_in` lands, then how long it took.
  const label =
    kind !== "toMachine"
      ? done
      : moved.landedMs !== undefined
        ? `${done} · ${movedSeconds(moved.landedMs)}`
        : moved.moving
          ? t("moved.movingToMachine", { machine: moved.to })
          : done;

  const divider = (
    <div
      className="cv-moved"
      data-kind={kind}
      data-state={moved.landedMs === undefined && moved.moving ? "moving" : "landed"}
      role="separator"
      aria-label={label}
    >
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
