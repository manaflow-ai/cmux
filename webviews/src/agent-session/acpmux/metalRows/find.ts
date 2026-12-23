// Find in Chat for the app's transcript: the page finds the matches, picks the current one and opens what hides it, as for its
// own transcript (VirtualTranscript.tsx), and the app marks what it draws and goes to the match, by these words of it.
import { useMemo, useSyncExternalStore } from "react";
import { onFindRepaint } from "../../../ui/findPaint";
import { resolveCssColor } from "../../../ui/highlightContrast";
import { CHAT_FIND_COLORS, findMemberRowId, findRowIndex, rowHolds, type ChatFind } from "../conversation/chatFind";
import type { AcpmuxRow } from "../model";
import { sameJson } from "../sameJson";
import { drawnNow } from "../transcript/drawnNow";
import { findNow, subscribeFindNow } from "./findNow";
import type { MetalFind } from "./schema";

/** What Find looks for, and the transcript row that draws the current match (`card`: its edited-files card), when one does. */
export type Looking = Pick<MetalFind, "q" | "step" | "nth" | "colors"> & { row?: { id: string; card: boolean } };

/** What `find` looks for in the transcript's `rows`; undefined while it looks for nothing. */
export function lookingFor(find: ChatFind | undefined, rows: readonly AcpmuxRow[]): Looking | undefined {
  const q = find?.open ? (find.settledQuery ?? find.query) : "";
  if (!find || !q) return undefined;
  const { matches, active } = find;
  const match = matches[active];
  const row = match && rows[findRowIndex(rows, match.rowId, rowHolds({ needle: q }))];
  if (!row) return { q, step: "" };
  const card = Boolean(row.ended);
  // One of the messages a row draws together: the matches of those before it are over its own.
  const inside = findMemberRowId(row, match.rowId) !== undefined;
  const nth = inside
    ? matches.slice(0, active).filter(({ rowId }) => rowId === row.id || row.joined!.includes(rowId)).length
    : match.occurrence;
  return { q, step: JSON.stringify([row.id, card, match.rowId, match.occurrence, q]), nth, row: { id: row.id, card } };
}

let colors: MetalFind["colors"];
let stale = true;
/** The theme's colours, read again only once it may have changed. */
const readColors = () => {
  if (!stale) return colors;
  stale = false;
  const { match, current, currentInk } = CHAT_FIND_COLORS;
  const resolved = [match, current, currentInk].flatMap((color) => resolveCssColor(document, color) ?? []);
  const next = resolved.length === 3 ? resolved.map(({ r, g, b, a }) => [r, g, b, a]) : undefined;
  if (!sameJson(next, colors)) colors = next;
  return colors;
};
const subscribeColors = (listener: () => void) => {
  const changed = () => {
    stale = true;
    listener();
  };
  const quiet = onFindRepaint(document, changed);
  return () => {
    // Nothing says when it changes from here on.
    stale = true;
    quiet();
  };
};
const none = () => () => {};

/** What Find looks for in `rows` now, in the theme's colours. */
export function useLooking(rows: readonly AcpmuxRow[]): Looking | undefined {
  const find = useSyncExternalStore(subscribeFindNow, findNow, () => undefined);
  const looking = useMemo(() => lookingFor(find, drawnNow(rows)), [find, rows]);
  const theme = useSyncExternalStore(looking ? subscribeColors : none, () => (looking ? readColors() : undefined));
  return useMemo(() => looking && { ...looking, ...(theme && { colors: theme }) }, [looking, theme]);
}
