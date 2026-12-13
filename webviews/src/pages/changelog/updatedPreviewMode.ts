// Where the "cmux Updated!" card shows the update's changes (UpdatedCardPreviewMode.swift, Debug
// Settings `sidebar.updatedCard.preview`). The host sends a look other than the shipped one in the
// theme's `updated-card-preview` slot; the shipped page reads no attribute.
//
// The shipped look keeps the card still and opens its changes beside the sidebar, in the app's
// hover card window (`#/surface/updated-notes`). The in-card list remains a debug/gallery choice.

/**
 * - `beside`: the card rests as it is; its changes open beside the sidebar (shipped).
 * - `beside-titles`: the same, each change's title alone.
 * - `version`: the card's second line is the full version; its changes open beside the sidebar.
 * - `quiet`: no change list; the card's second line is See What's New.
 * - `above`: the list grows up out of the card over the sidebar's rows (debug/gallery).
 */
export type UpdatedPreviewMode = "beside" | "beside-titles" | "version" | "quiet" | "above";

export const SHIPPED_PREVIEW_MODE: UpdatedPreviewMode = "beside";

const MODES: readonly UpdatedPreviewMode[] = ["beside", "beside-titles", "version", "quiet", "above"];

/** The look the theme's slot names; the shipped one without a slot or with a name it does not know. */
export function parsePreviewMode(value: string | null | undefined): UpdatedPreviewMode {
  return MODES.find((mode) => mode === value) ?? SHIPPED_PREVIEW_MODE;
}
