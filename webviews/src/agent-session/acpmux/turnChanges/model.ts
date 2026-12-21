// The edited-files card's data, apart from its React view (it may later move into the thread
// widget system): the turn's files with their counts and what Undo can do for each, built from the
// ACP tool calls' `diff` contents (path, oldText, newText).
//
// Undo is a host revert (`turn.undo`, Swift AgentPaneTurnUndo): for each file the host writes the
// turn's FIRST oldText back only while the file still holds exactly the turn's LAST newText. The
// page can offer it only when those two texts are the whole file: every later edit's oldText is
// the previous edit's newText. An edit sent as a fragment (Claude's Edit sends old_string and
// new_string) breaks that chain unless the fragment is the whole file, which the host's exact
// compare then proves. Never git, never the agent.
import { pathKey, type AcpmuxFileDiff, type AcpmuxRow } from "../model";

/// What Undo can do for one file.
export type FileUndo =
  /// Write `before` back while the file holds `after`.
  | { kind: "revert"; before: string; after: string }
  /// The turn created the file: move it to the Trash while it holds `after`.
  | { kind: "trash"; after: string }
  /// No full before and after text: "Cannot undo this edit".
  | { kind: "cannot" };

/// `path`: the path Undo names the file by (`undoPath`); `key`: the file's `pathKey`, which the card
/// finds it by.
export type EditedFile = { path: string; key?: string; added: number; removed: number; undo: FileUndo };
export type TurnChanges = { turnId: string; files: EditedFile[] };

/// The tool-call diffs of `rows` per file (model.ts `pathKey`: its canonical path, else its path), in
/// order. A failed tool call wrote nothing.
const EMPTY_DIFFS: readonly AcpmuxFileDiff[] = [];

export function diffsByPath(rows: readonly AcpmuxRow[]): Map<string, AcpmuxFileDiff[]> {
  const byPath = new Map<string, AcpmuxFileDiff[]>();
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (row.kind !== "activity") continue;
    const items = row.items;
    if (!items) continue;
    for (let j = 0; j < items.length; j += 1) {
      const tool = items[j]!.tool;
      if (!tool || tool.status === "failed") continue;
      const diffs = tool.diffs;
      if (!diffs) continue;
      for (let k = 0; k < diffs.length; k += 1) {
        const diff = diffs[k]!;
        const key = pathKey(diff);
        const list = byPath.get(key);
        if (list) list.push(diff);
        else byPath.set(key, [diff]);
      }
    }
  }
  return byPath;
}

/// The path Undo names a file by: the first absolute spelling its diffs used (the agent's own, so
/// never another letter case of it), else its canonical path, else `file.path`. A file edited at
/// `./x` and then at `/repo/x` undoes as `/repo/x`.
export function undoPath(file: { path: string; canonical?: string }, diffs: readonly AcpmuxFileDiff[]): string {
  for (let i = 0; i < diffs.length; i += 1) {
    const p = diffs[i]!.path;
    if (p.charCodeAt(0) === 47) return p;
  }
  return file.canonical ?? file.path;
}

/// What Undo can do for a file the turn changed with `diffs` (in order), named `path` to the host.
export function fileUndo(diffs: readonly AcpmuxFileDiff[], path = diffs[0]?.path): FileUndo {
  const len = diffs.length;
  if (len === 0 || !path || path.charCodeAt(0) !== 47) return { kind: "cannot" };
  const first = diffs[0]!;
  const last = diffs[len - 1]!;
  const emptyFinal = last.newText === "";
  if (first.fragment || (emptyFinal && first.oldText)) return { kind: "cannot" };
  for (let index = 1; index < len; index += 1) {
    const diff = diffs[index]!;
    if (diff.fragment || diff.oldText !== diffs[index - 1]!.newText || (emptyFinal && diff.oldText))
      return { kind: "cannot" };
  }
  if (first.oldText === undefined) return { kind: "trash", after: last.newText };
  return { kind: "revert", before: first.oldText, after: last.newText };
}

/// The card's files: `counts` (the display's paths and line counts) with each file's Undo, named by
/// `undoPath`.
export function turnChanges(
  turnId: string,
  rows: readonly AcpmuxRow[],
  counts: readonly { path: string; canonical?: string; additions: number; deletions: number }[],
): TurnChanges {
  const byPath = diffsByPath(rows);
  const files: EditedFile[] = [];
  for (let i = 0; i < counts.length; i += 1) {
    const file = counts[i]!;
    const key = pathKey(file);
    const diffs = byPath.get(key) ?? EMPTY_DIFFS;
    const path = undoPath(file, diffs);
    files.push({
      path,
      key,
      added: file.additions,
      removed: file.deletions,
      undo: fileUndo(diffs, path),
    });
  }
  return { turnId, files };
}

/// One file of a `turn.undo` request.
export type UndoFileParam = { path: string; before: string | null; after: string };

/// The `turn.undo` files of the ones Undo can do.
export function undoFiles(files: readonly EditedFile[]): UndoFileParam[] {
  const out: UndoFileParam[] = [];
  for (let i = 0; i < files.length; i += 1) {
    const file = files[i]!;
    if (file.undo.kind === "revert") out.push({ path: file.path, before: file.undo.before, after: file.undo.after });
    else if (file.undo.kind === "trash") out.push({ path: file.path, before: null, after: file.undo.after });
  }
  return out;
}

/// The host's answer for one file (Swift AgentPaneTurnUndo.Status).
export type UndoStatus =
  | "reverted"
  | "trashed"
  | "wouldRevert"
  | "wouldTrash"
  | "changed"
  | "cannotUndo"
  | "outsideRoots";

const STATUSES = new Set<string>([
  "reverted",
  "trashed",
  "wouldRevert",
  "wouldTrash",
  "changed",
  "cannotUndo",
  "outsideRoots",
]);

/// The host's `{files: [{path, status}]}`; an unknown status reads as cannotUndo.
export function readUndoReply(value: unknown): Map<string, UndoStatus> {
  const files = (value && typeof value === "object" ? (value as { files?: unknown }).files : undefined) ?? [];
  const statuses = new Map<string, UndoStatus>();
  if (!Array.isArray(files)) return statuses;
  for (const entry of files) {
    if (!entry || typeof entry !== "object") continue;
    const { path, status } = entry as { path?: unknown; status?: unknown };
    if (typeof path !== "string") continue;
    statuses.set(path, typeof status === "string" && STATUSES.has(status) ? (status as UndoStatus) : "cannotUndo");
  }
  return statuses;
}

/// What the confirmation says before anything is written: files Undo will put back, files that
/// changed since the turn, and edits it cannot undo.
export function undoSummary(files: readonly EditedFile[], dryRun: ReadonlyMap<string, UndoStatus>) {
  let undo = 0;
  let changed = 0;
  let cannot = 0;
  for (const file of files) {
    const status = dryRun.get(file.path);
    if (status === "wouldRevert" || status === "wouldTrash") undo += 1;
    else if (status === "changed") changed += 1;
    else cannot += 1;
  }
  return { undo, changed, cannot };
}
