// The box of what the page lays over the app's rows (useEditing.ts), among those of its transcript row. A prompt's is the
// prompt's own row (projectRow.ts).
import type { MetalRow } from "./schema";
import type { EditBox } from "./useEditing";

/** The press that answers another agent's message in place. */
export const REPLY = "reply";

/** The row of the editor of an answer to message `of`; one that says that it could not be sent begins with it. */
export const replyOf = (of: string) => `${of}:reply`;

/** `rows` of transcript row `of`: with the box, when that is theirs, or without the editor that has none. */
export function withBox(rows: MetalRow[], of: string, box: EditBox | undefined): MetalRow[] {
  const mine = box?.of === of ? box : undefined;
  if (mine?.kind === "timeline")
    return rows.length ? [...rows, { id: mine.id, v: 0, k: "note", above: 0, editing: { h: mine.h } }] : rows;
  const reply = replyOf(of);
  if (!rows.some(({ id }) => id === reply)) return rows;
  // Another one is open: this answer's words are there when its button is pressed again.
  if (mine?.kind !== "reply") return rows.filter(({ id }) => !id.startsWith(reply));
  return rows.map((row) => {
    if (row.id === reply) return { ...row, editing: { h: mine.h } };
    if (row.k !== "received") return row;
    const { buttons: _, ...line } = row;
    return line;
  });
}
