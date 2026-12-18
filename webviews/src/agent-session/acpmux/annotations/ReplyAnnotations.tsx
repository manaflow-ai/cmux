// Each answered batch starts at 1 again. A reply can cite more than one batch.
// Only its display numbers change: the prompt, source chips and jump targets keep their IDs.
import { createContext, useContext, useMemo, type ReactNode } from "react";
import type { AcpmuxRow } from "../model";
import { TranscriptRowsContext } from "../pane/rowsStore";
import { opensTurn } from "../turnStart";
import { DIRECTIVE_RE } from "./annotationModel";

export const ReplyNumbers = createContext<ReadonlyMap<string, number> | undefined>(undefined);

export function replyNumbers(rows: readonly AcpmuxRow[], row: AcpmuxRow) {
  const numbers = new Map<string, number>();
  const used = new Set<number>();
  let next = 1;
  function read(text: string) {
    for (const [, raw, id] of text.matchAll(DIRECTIVE_RE)) {
      if (!id || numbers.has(id)) continue;
      const requested = Number(raw);
      while (used.has(next)) next++;
      const number = used.has(requested) ? next : requested;
      used.add(number);
      numbers.set(id, number);
    }
  }

  // Include progress messages even when folded away. Read in transcript order, never
  // mount order, so streaming, scrolling back and replay give the same labels.
  let end = rows.length - 1;
  while (end >= 0 && rows[end]!.id !== row.id) end--;
  let start = end;
  while (start > 0 && !opensTurn(rows[start - 1]!)) start--;
  for (let i = start; i < end; i++) {
    const prior = rows[i]!;
    if (prior.kind === "assistant" && prior.inBackground === row.inBackground && prior.text) read(prior.text);
  }
  read(row.text ?? "");
  return numbers;
}

export function ReplyAnnotations({ row, children }: { row: AcpmuxRow; children: ReactNode }) {
  const store = useContext(TranscriptRowsContext);
  const numbers = useMemo(
    () => (row.text?.includes(":cmux-annotation{") ? replyNumbers(store.snapshot(), row) : undefined),
    [row, store],
  );
  return <ReplyNumbers.Provider value={numbers}>{children}</ReplyNumbers.Provider>;
}
