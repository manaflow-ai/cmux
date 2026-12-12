// Where the "cmux Updated!" card shows the update's changes (UpdatedCardPreviewMode.swift, Debug
// Settings `sidebar.updatedCard.preview`). The host sends a look other than the shipped one in the
// theme's `updated-card-preview` slot; the shipped page reads no attribute.
//
// Leo 2026-12-11, on the What's New hover: the shipped look keeps the quick-access list in the
// card, where it can scroll through the full update without opening another surface. The beside
// popover remains available as a debug/gallery comparison (`#/surface/updated-notes`).

/**
 * - `beside`: the card rests as it is; its changes open beside the sidebar (debug/gallery).
 * - `beside-titles`: the same, each change's title alone.
 * - `version`: the card's second line is the full version; its changes open beside the sidebar.
 * - `quiet`: no change list; the card's second line is See What's New.
 * - `above`: the shipped list grows up out of the card over the sidebar's rows.
 */
export type UpdatedPreviewMode = "beside" | "beside-titles" | "version" | "quiet" | "above";

export const SHIPPED_PREVIEW_MODE: UpdatedPreviewMode = "above";

const MODES: readonly UpdatedPreviewMode[] = ["beside", "beside-titles", "version", "quiet", "above"];

/** The look the theme's slot names; the shipped one without a slot or with a name it does not know. */
export function parsePreviewMode(value: string | null | undefined): UpdatedPreviewMode {
  return MODES.find((mode) => mode === value) ?? SHIPPED_PREVIEW_MODE;
}
