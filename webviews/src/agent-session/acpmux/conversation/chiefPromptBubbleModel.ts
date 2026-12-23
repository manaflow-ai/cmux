import type { ChiefFace } from "../chiefFace";

/// More than this many lines, or characters, and a Chief prompt opens collapsed.
export const COLLAPSED_LINES = 6;
const COLLAPSED_CHARS = 600;

/// Whether a prompt is long enough to open collapsed.
export const isLongPrompt = (text: string) =>
  text.length > COLLAPSED_CHARS || text.split("\n").length > COLLAPSED_LINES;

// l10n-allow: Chief is the product's name for it, never translated.
export const chiefName = (face: ChiefFace | undefined) => face?.name ?? "Chief";

/// What the reader opened of a prompt is kept by, a Chief's as anyone's (PromptText.tsx): the whole of it,
/// and what the Chief showed its agent with it.
export const promptFoldKey = (rowId: string) => `prompt:${rowId}`;
export const chiefContextKey = (rowId: string) => `${promptFoldKey(rowId)}:context`;
