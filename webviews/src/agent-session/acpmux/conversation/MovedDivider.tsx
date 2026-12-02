// Centered hairline divider shown in the transcript when a chat moves to cmux Cloud or returns to
// another machine (`moved` record, acpmux `server/place_set.rs`).
import { useT } from "../i18n";
import type { AcpmuxMoved } from "../model";
import { movedDividerKind } from "./movedDividerModel";

function CloudGlyph() {
  return (
    <svg
      className="cv-moved__icon"
      width={14}
      height={14}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth={1.25}
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      focusable="false"
    >
      <path d="M4.6 12.5h7a2.6 2.6 0 0 0 .4-5.17A3.6 3.6 0 0 0 5.1 6.2 3.15 3.15 0 0 0 4.6 12.5Z" />
    </svg>
  );
}

function DevicesGlyph() {
  return (
    <svg
      className="cv-moved__icon"
      width={14}
      height={14}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth={1.25}
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      focusable="false"
    >
      <path d="M10 10.5H2.5A1 1 0 0 1 1.5 9.5V4A1 1 0 0 1 2.5 3h7.75a1 1 0 0 1 1 1v1.5M.75 12.5H10" />
      <rect x="11.75" y="7" width="3.5" height="6" rx=".8" />
    </svg>
  );
}

export function MovedDivider({ moved, localMachineName }: { moved: AcpmuxMoved; localMachineName?: string }) {
  const t = useT();
  const kind = movedDividerKind(moved, localMachineName);
  const label =
    kind === "toCloud"
      ? t("moved.handedOffToCloud")
      : kind === "returned"
        ? t("moved.returnedToMachine", { machine: moved.to })
        : t("moved.handedOffToMachine", { machine: moved.to });

  return (
    <div className="cv-moved" data-kind={kind} title={moved.why}>
      <span className="cv-moved__rule" aria-hidden="true" />
      <span className="cv-moved__label">
        {kind === "toCloud" ? <CloudGlyph /> : <DevicesGlyph />}
        <span className="cv-moved__text">{label}</span>
      </span>
      <span className="cv-moved__rule" aria-hidden="true" />
    </div>
  );
}
