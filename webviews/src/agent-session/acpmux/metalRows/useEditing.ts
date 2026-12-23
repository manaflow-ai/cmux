// Edit under a prompt in the app's transcript: the app leaves an empty box in the bubble's place, as tall as the page says
// (the prompt's row has `editing`), says where that is (asked.ts `{editing}`), and the page lays its own editor over it
// (AppEdit.tsx). One is open at a time; what was typed in another is there when it is opened again.
import { useCallback, useMemo, useState } from "react";
import { useT } from "../i18n";
import type { AcpmuxRow } from "../model";
import { pressShown } from "./drawn";
import { metalOnly, useMetalOnly } from "./overTranscript";

/** The box the app leaves for the editor of prompt `id`. */
export type EditBox = { id: string; h: number };

export type Editing = {
  row: AcpmuxRow;
  /** Its editor's height; undefined until it is measured. */
  h: number | undefined;
  /** What was typed in it before. */
  draft: string | undefined;
  typed: (text: string) => void;
  tall: (h: number) => void;
  done: () => void;
};

export function useEditing(rows: readonly AcpmuxRow[]) {
  const t = useT();
  const solo = useMetalOnly();
  const [open, setOpen] = useState<{ row: AcpmuxRow; h?: number }>();
  const [drafts] = useState(() => new Map<string, string>());
  /// With the page's own transcript on screen too, the bubble there opens.
  const edit = useCallback(
    (row: AcpmuxRow) =>
      metalOnly() ? setOpen((was) => (was?.row.id === row.id ? was : { row })) : pressShown(row.id, t("message.edit")),
    [t],
  );
  const shown = solo && open && rows.some(({ id }) => id === open.row.id) ? open : undefined;
  const id = shown?.row.id;
  const h = shown?.h;
  const box = useMemo<EditBox | undefined>(() => (id !== undefined && h ? { id, h } : undefined), [id, h]);
  const editing: Editing | undefined = shown && {
    ...shown,
    h,
    draft: drafts.get(shown.row.id),
    typed: (text) => void drafts.set(shown.row.id, text),
    tall: (h) => setOpen((was) => (was?.row.id === shown.row.id && was.h !== h ? { ...was, h } : was)),
    done: () => {
      drafts.delete(shown.row.id);
      setOpen((was) => (was?.row.id === shown.row.id ? undefined : was));
    },
  };
  return { edit, box, editing };
}
