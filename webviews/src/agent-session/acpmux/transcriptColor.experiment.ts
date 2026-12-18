// l10n-allow-file: experiment descriptions are gallery/debug text, never shown in the pane.
import { defineExperiment } from "../../experiments/experiment";

/** Settings > Chat > Chat Text > Harmonized Code Color (`agentPane.display.code.harmonizedColor`, off by default). */
export const CODE_HARMONIZED_COLOR_KEY = "agentPane.display.code.harmonizedColor";

export const transcriptColorLook = defineExperiment({
  id: "transcript-semantic-color",
  title: "Transcript semantic color",
  description:
    "Compare monochrome transcript prose against three semantic color and inline-code palettes across dark, light, and wallpaper glass themes.",
  arms: {
    off: {
      label: "Baseline (monochrome)",
      description: "Current monochrome transcript text and neutral inset inline-code pill unchanged.",
    },
    periwinkle: {
      label: "A · Cool Periwinkle Code",
      description:
        "Soft cool-blue/periwinkle inline code on a tinted pill surface with brighter bold and headings (96%) over calmer body prose (84%).",
    },
    harmonized: {
      label: "B · Theme-Accent Harmonized",
      description:
        "Derives inline-code ink and pill tint via color-mix() from the active theme accent and terminal palette, paired with a two-step bold/body luminance hierarchy.",
    },
    editorial: {
      label: "C · Editorial Dual-Tone",
      description:
        "Muted coral-rose inline code with a crisp 1px hairline pill border for legibility over busy wallpapers, paired with cool blue links and crisp bold/headings.",
    },
  },
  defaultArm: "off",
});

export type TranscriptColorArm = keyof typeof transcriptColorLook.arms;

export function transcriptColorAttribute(arm: TranscriptColorArm): Exclude<TranscriptColorArm, "off"> | null {
  return arm === "off" ? null : arm;
}

/**
 * Resolves the active transcript color arm from saved display settings and any explicit
 * experiment override: an active non-default experiment arm wins (for gallery A/B comparison),
 * otherwise `agentPane.display.code.harmonizedColor: true` enables Variant B (`harmonized`).
 */
export function resolveTranscriptColorArm(
  values: Record<string, unknown>,
  experiment: TranscriptColorArm,
): TranscriptColorArm {
  if (experiment !== "off") return experiment;
  return values[CODE_HARMONIZED_COLOR_KEY] === true ? "harmonized" : "off";
}
