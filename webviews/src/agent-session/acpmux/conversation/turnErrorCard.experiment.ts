// l10n-allow-file: experiment descriptions are gallery (developer tool) text, never shown in the pane.
import { defineExperiment } from "../../../experiments/experiment";

/// How a failed turn shows its failure (Leo 2026-10-22: "we need to have prettier errors"): the
/// cause in one human line, the way out first, and the agent's own words under Details with Copy.
/// The arms differ only in the surface (`line*` arms draw in the footer row, TurnRows.tsx TurnFooter); compare them in the gallery's `agent-pane.turn-error-card`.
export const turnErrorCard = defineExperiment({
  id: "turn-error-card",
  title: "Turn error card",
  description: "How a failed turn draws its cause, its way out and the agent's own error.",
  arms: {
    card: {
      label: "Glass card",
      description: "A glass card where the answer would be: an icon and the cause, the way out, Details.",
    },
    rail: {
      label: "Accent rail",
      description: "No surface: a thin warning rail beside the cause, the buttons under it.",
    },
    note: {
      label: "Quiet note",
      description: "The note as before, in the transcript's text, with the new cause line and way out.",
    },
    line: {
      label: "Footer line",
      description:
        "One line in the turn's footer, where the live line was: an icon, the cause, the way out, Details opening on click. The end moves nothing.",
    },
    "line-tint": {
      label: "Tinted footer line",
      description: "The footer line on a faint failure tint, the same height as the live line.",
    },
    "line-quiet": {
      label: "Quiet footer line",
      description: "The footer line in muted ink, no icon: the cause reads as the turn's time would.",
    },
  },
  // A failure draws in the line the live turn already held, so the turn's end moves nothing on screen
  // (Leo, 2026-12-09: "we need to prevent layout shifts on all manner of completions").
  defaultArm: "line",
});

/// Whether an arm draws the failure in the turn's footer row (one line, the live line's slot) instead of a block above it.
export const failureInFooter = (arm: string): boolean => arm === "line" || arm === "line-tint" || arm === "line-quiet";
