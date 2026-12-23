// What a press in the app opens in place among its rows: a prompt's editor (Edit), a turn's Timeline. The app leaves an empty
// box as tall as the page says (a row with `editing`: the prompt's own in its bubble's place, or one more under the footer),
// says where that is (asked.ts `{editing}`), and the page lays its own component over it (AppEdit.tsx). One is open at a time;
// what was typed in another prompt is there when it is opened again.
import { useCallback, useMemo, useState } from "react";
import { useT } from "../i18n";
import type { AcpmuxRow } from "../model";
import { pressShown } from "./drawn";
import { metalOnly, useMetalOnly } from "./overTranscript";

/** What is laid over the app's rows, each with the name of its button. */
const LAID = { edit: "message.edit", timeline: "turn.timeline.show" } as const;
export type Laid = keyof typeof LAID;

/** The box the app leaves: its row `id`, of transcript row `of`. */
export type EditBox = { kind: Laid; of: string; id: string; h: number };

export type Editing = {
  row: AcpmuxRow;
  id: string;
  /** How tall it is; undefined until it is measured. */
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
  const [open, setOpen] = useState<{ kind: Laid; of: string; h?: number }>();
  const [drafts] = useState(() => new Map<string, string>());
  /// With the page's own transcript on screen too, it opens there.
  const lay = useCallback(
    (kind: Laid, { id: of }: AcpmuxRow) => {
      if (!metalOnly()) return pressShown(of, t(LAID[kind]));
      setOpen((was) => {
        if (was?.kind !== kind || was.of !== of) return { kind, of };
        // The Timeline's button closes it too.
        return kind === "timeline" ? undefined : was;
      });
    },
    [t],
  );
  const row = solo && open ? rows.find(({ id }) => id === open.of) : undefined;
  const { kind, of, h } = (row && open) || {};
  const id = kind === "timeline" ? `${of}:timeline` : of;
  const box = useMemo<EditBox | undefined>(
    () => (kind && of !== undefined && id !== undefined && h ? { kind, of, id, h } : undefined),
    [kind, of, id, h],
  );
  const mine = (was: typeof open) => was?.kind === kind && was?.of === of;
  const editing: (Editing & { kind: Laid }) | undefined =
    row && kind && of !== undefined && id !== undefined
      ? {
          kind,
          row,
          id,
          h,
          draft: drafts.get(of),
          typed: (text) => void drafts.set(of, text),
          tall: (h) => setOpen((was) => (was && mine(was) && was.h !== h ? { ...was, h } : was)),
          done: () => {
            drafts.delete(of);
            setOpen((was) => (mine(was) ? undefined : was));
          },
        }
      : undefined;
  return { lay, box, editing };
}
