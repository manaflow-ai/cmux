// Where the chat moved to another machine (acpmux `moved`, `place_move.rs` `move_line`): a thin rule
// across the transcript with the move's own line at its middle, a cloud before it when the chat went
// to Cloud. Leo, 2026-12-01, of a chat whose turns are split by a centered "Handed off to cloud"
// rule: "thsi is the handoff state we need". Before this, the record was written and drawn nowhere,
// so a moved chat just went on, its machine changed under it. A move that failed draws its line in
// the failure colour, with the failure mark.
import type { AcpmuxMoved } from "../model";
import { Icon } from "../icons/Icon";

export function MovedDivider({ moved }: { moved: AcpmuxMoved }) {
  const cloud = moved.to?.toLowerCase().includes("cloud") ?? moved.text.toLowerCase().includes("cloud");
  const icon = moved.failed ? "status.failure" : cloud ? "cloud" : "machine";
  return (
    <div className="cv-tools">
      <div className="cv-moved" data-failed={moved.failed ? "" : undefined} role="separator" aria-label={moved.text}>
        <span className="cv-moved__rule" aria-hidden="true" />
        <span className="cv-moved__label">
          <Icon name={icon} size={14} className="cv-moved__icon" />
          <span className="cv-moved__text">{moved.text}</span>
        </span>
        <span className="cv-moved__rule" aria-hidden="true" />
      </div>
    </div>
  );
}
