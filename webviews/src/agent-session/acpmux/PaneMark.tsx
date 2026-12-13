// The pane's one loading mark, from launch until the chat draws (Leo, 2026-12-08: "when i loaded in after
// restarting to update i saw the usual loading spinner then it shrunk to a smaller loading spinner?"). The
// host's cover draws its spinner natively (AgentPaneLoadingView: an 18 pt slot, the arc at 1.5 pt over 72%
// of the circle, centered in the pane below the tab row). When the cover gave up or left before the chat
// drew, the page showed its own: a 20 px box whose arc is 13 px across, centered in the transcript's own
// box, so the mark shrank and jumped. This draws the host's ring, at the host's size and in the host's
// place, so the handoff changes nothing on screen.
import { createPortal } from "react-dom";
import { useDelayedVisible } from "./conversation/useDelayedVisible";
import { useTabRow } from "./header/tabRow";
import { PANE_MARK, paneMarkBox, paneRing } from "./paneMarkGeometry";
import "./conversation/spinner.css";

/// The host's ring, turning on the shared spinner clock (spinner.css).
export function PaneSpinner() {
  const { side, thickness, opacity } = PANE_MARK;
  const { radius, dash } = paneRing();
  const middle = side / 2;
  return (
    <svg
      className="cv-spinner acpmux-pane-spinner"
      width={side}
      height={side}
      viewBox={`0 0 ${side} ${side}`}
      fill="none"
      opacity={opacity}
      aria-hidden="true"
      data-spinner-look="pane"
    >
      <circle
        cx={middle}
        cy={middle}
        r={radius}
        stroke="currentColor"
        strokeWidth={thickness}
        strokeDasharray={dash}
        transform={`rotate(-90 ${middle} ${middle})`}
      />
    </svg>
  );
}

/// The pane's loading mark: announced at once, its ring after `delayMs` (the host's beat), drawn over the
/// whole pane wherever the page asks for it.
export function PaneMark({ label, delayMs = 0, shown = true }: { label: string; delayMs?: number; shown?: boolean }) {
  const late = useDelayedVisible(delayMs);
  const tabRow = useTabRow();
  const mark = (
    <output className="acpmux-pane-mark" aria-label={label} style={paneMarkBox(tabRow.height)}>
      {shown && late && <PaneSpinner />}
    </output>
  );
  return typeof document === "undefined" ? mark : createPortal(mark, document.body);
}
