// The helper's agent cursor as the preview card draws it (ComputerUsePreviewCard.tsx):
// cmux NEXT Computer Use's logo without its midnight tile (computerUseTile.png, matching
// cmux-computer-use's macOS overlay.rs and CmuxRemote's AgentCursorOverlay.swift), filled
// with the logo's gradient (#62d8fb, #2691fc at 45%, #3060f6). The tip sits at (0, 0) in
// the -1..18 viewBox. The card draws it at the window's scale, so the preview shows the
// cursor as the app does, never smaller than CURSOR_MIN_PX.
// The person's pointer is a second telepointer: a plain small arrow in a neutral tone with a "You"
// label, at a fixed size so it never competes with the agent's cursor. Its arrow is Petal's
// telepointer arrow (kiruna-labs/petal @ 7ac436a, web-harness/src/telepointerDisplay.ts,
// Apache-2.0).
import { useId } from "react";
import type { ComputerUsePreviewTelepointer } from "./computerUsePreview";
export function AgentCursorArt() {
  const fillId = useId();
  return (
    <svg className="acpmux-cu-preview__arrow" viewBox="-1 -1 19 19" aria-hidden="true">
      <defs>
        <linearGradient id={fillId} gradientUnits="userSpaceOnUse" x1="0" y1="0" x2="10.34" y2="13.38">
          <stop offset="0" stopColor="#62d8fb" />
          <stop offset="0.45" stopColor="#2691fc" />
          <stop offset="1" stopColor="#3060f6" />
        </linearGradient>
      </defs>
      <path
        d="M-0.46 2.40 A2.16 2.16 0 0 1 2.40 -0.38 L15.54 5.25 A1.08 1.08 0 0 1 15.66 7.17 L10.17 10.41 A0.81 0.81 0 0 0 9.83 10.79 L8.15 14.83 A2.03 2.03 0 0 1 4.39 14.79 Z"
        fill={`url(#${fillId})`}
      />
    </svg>
  );
}

/// The person's pointer: Petal's arrow (tip at 5,3 of its 24-point box) with its tip and corners
/// rounded, filled in the card's neutral tone, with `label` beside it on a capsule. Outside the window it hides; idle,
/// it dims (computerUsePreview.css).
export function PersonPointerArt({ pointer, label }: { pointer: ComputerUsePreviewTelepointer; label: string }) {
  return (
    <span
      className="acpmux-cu-preview__person"
      data-outside={pointer.visible ? undefined : ""}
      data-idle={pointer.idle ? "" : undefined}
      aria-hidden="true"
    >
      <svg className="acpmux-cu-preview__person-arrow" viewBox="0 0 24 24">
        <path d="M5.54 4.72 L9.46 17.28 Q10 19 10.65 17.32 L12.5 12.5 L17.32 10.65 Q19 10 17.39 9.2 L6.61 3.8 Q5 3 5.54 4.72 Z" />
      </svg>
      <span className="acpmux-cu-preview__person-label">{label}</span>
    </span>
  );
}
