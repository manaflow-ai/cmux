// l10n-allow-file: experiment descriptions are gallery/debug text, never shown in the pane.
import { defineExperiment, experimentArm } from "../../../experiments/experiment";

/**
 * Composer motion polish variants (default off until chosen and merged).
 *
 * Compares three motion treatments across New Tab and Agent Chat:
 * - `crisp-spring` (Variant A): preserves the 2-row composer layout and upgrades height settle,
 *   Send ready morph, focus elevation, and New Tab suggestions fade to critically damped springs.
 * - `pill-morph` (Variant B): compact single-line pill when empty/single-line that fluidly
 *   FLIP-morphs into a multi-line card with a gliding bottom toolbar, top-right expand toggle,
 *   Send cross-morph, and coordinated suggestions fade.
 * - `hero-dock` (Variant C): Variant B's pill-to-card morph plus a continuous shared-element
 *   FLIP glide when submitting from New Tab into the docked chat composer.
 */
export const composerMotionPolish = defineExperiment({
  id: "composer-motion-polish",
  title: "Composer motion polish",
  description:
    "Compare three composer motion variants across New Tab and Agent Chat: Crisp Spring (A), Pill-to-Card Morph (B), and Continuous Hero-to-Dock + Pill Morph (C).",
  arms: {
    off: {
      label: "Off (shipped)",
      description: "Shipped composer layout and snap growth with no motion polish overrides.",
    },
    "crisp-spring": {
      label: "Variant A · Crisp Spring",
      description:
        "Preserves current 2-row ergonomics; adds critically damped settle on height changes, smooth Send ready morph, focus settle, and New Tab suggestions fade.",
    },
    "pill-morph": {
      label: "Variant B · Pill-to-Card Morph",
      description:
        "Compact single-line pill that FLIP-morphs into a multi-line card with a gliding toolbar, top-right expand toggle, Send morph, and coordinated suggestions fade.",
    },
    "hero-dock": {
      label: "Variant C · Hero-to-Dock + Pill Morph",
      description:
        "Variant B's pill-to-card morph plus a continuous shared-element FLIP glide when submitting from New Tab into the docked chat composer.",
    },
  },
  defaultArm: "off",
});

export type ComposerMotionArm = keyof typeof composerMotionPolish.arms;

/** Reads the active composer motion arm (`off` by default). */
export function composerMotionArm(): ComposerMotionArm {
  return experimentArm(composerMotionPolish);
}

/** True when the compact single-line pill -> multi-line card morph is active (Variants B & C). */
export function isPillMorphArm(arm: ComposerMotionArm): boolean {
  return arm === "pill-morph" || arm === "hero-dock";
}

/** True when the continuous New Tab -> docked chat glide is active (Variant C). */
export function isHeroDockArm(arm: ComposerMotionArm): boolean {
  return arm === "hero-dock";
}
