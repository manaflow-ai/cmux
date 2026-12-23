// What a finished read or a file search found, as rows of the app: its card (conversation/FileResultCard.tsx).
import { SEARCH_PREVIEW_ROWS, searchFold, searchRows, searchSummary } from "../conversation/fileCardWords";
import { fileCard, type FileCard } from "../conversation/fileResults";
import type { Translate } from "../i18n";
import type { Tool } from "./drawn";
import type { FoundPart } from "./md/found";
import type { MetalRow } from "./schema";

export type Found = { card: FileCard; parts: readonly FoundPart[] };

/** By the call: its result is read once, whatever its row is drawn again for. */
const read = new WeakMap<Tool, { text: string | undefined; cwd: string | undefined; found: Found | undefined }>();

/** What the result `text` of `tool` draws as; undefined for one drawn as its text. */
export function foundCard(tool: Tool, text: string | undefined, cwd: string | undefined): Found | undefined {
  const held = read.get(tool);
  if (held && held.text === text && held.cwd === cwd) return held.found;
  const card = fileCard(tool, text, cwd);
  const found = card && { card, parts: partsOf(card) };
  read.set(tool, { text, cwd, found });
  return found;
}

const partsOf = (card: FileCard): FoundPart[] =>
  card.kind === "read"
    ? [{ type: "peek", read: card.read }]
    : card.result.files.map((file) => ({ type: "hits", file }));

export function foundRow(t: Translate, id: string, { card }: Found): MetalRow {
  const row = { id, v: 0, k: "found" as const };
  if (card.kind === "read") return row;
  const { result, tool } = card;
  return {
    ...row,
    label: searchSummary(t, result, tool === "search"),
    ...(searchRows(result) > SEARCH_PREVIEW_ROWS && { fold: { ...searchFold(t, result), rows: SEARCH_PREVIEW_ROWS } }),
  };
}
