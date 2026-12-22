// One changed file as the row its card draws (conversation/EditDiff.tsx): the file's name, its counts,
// and its patch, one per edit, each from its own `diff --git` line.
import { editPatch, type TurnFile } from "../diff";
import { fileName } from "../conversation/toolGroups";
import type { MetalEnv } from "./drawn";
import type { MetalRow } from "./schema";

/** Lines added and removed, as the counts beside a name read. */
export const counts = (additions: number, deletions: number, zero: boolean): string[] =>
  zero || deletions > 0 ? [`+${additions}`, `-${deletions}`] : [`+${additions}`];

/** The file's patch, and which of its edits have no line numbers or changed no line (EditDiffHunks.tsx). */
export function filePatch(file: TurnFile, unchanged: string): Partial<MetalRow> {
  const bare = file.edits.flatMap((edit, at) => (edit.numbered ? [] : [at]));
  return {
    text: file.edits.map((edit) => editPatch(file, edit)).join(""),
    ...(bare.length > 0 && { bare }),
    ...(file.edits.some((edit) => !edit.hunks.length) && { none: unchanged }),
  };
}

/** The card of one file under the line `key`, open. */
export const fileRow = ({ t, wraps }: MetalEnv, key: string, file: TurnFile): MetalRow => ({
  id: `${key}:${file.path}`,
  v: 0,
  k: "diff",
  icon: "diff.file",
  label: fileName(file.path),
  counts: counts(file.additions, file.deletions, true),
  open: true,
  ...filePatch(file, t("changes.noLineChanges")),
  wrap: wraps.file(file.path),
});
