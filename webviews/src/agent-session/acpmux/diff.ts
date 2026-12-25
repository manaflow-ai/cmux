import {
  contentsUnknown,
  pathKey,
  plainEditLabels,
  type AcpmuxActivity,
  type AcpmuxFileDiff,
  type AcpmuxRow,
} from "./model";
import { opensTurn } from "./turnStart";
import type { DiffEdit, DiffHunk, DiffLine, TurnFile } from "./diffTypes";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

export type { DiffEdit, DiffHunk, DiffLine, TurnFile };

/// Lines unchanged around a change that a hunk keeps, as `git diff` does.
const CONTEXT_LINES = 3;
/// Past this many edit steps a file diffs as one replacement, so a rewritten large file
/// cannot stall the pane.
const MAX_EDIT_STEPS = 1_000;

export function splitLines(text: string | undefined | null): string[] {
  if (!text) return [];
  const lines = text.split("\n");
  if (lines[lines.length - 1] === "") lines.pop();
  if (!text.includes("\r")) return lines;
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i]!;
    if (line.charCodeAt(line.length - 1) === 13) lines[i] = line.slice(0, -1);
  }
  return lines;
}

type Op = { type: "context" | "add" | "del"; text: string };

/// Myers' O(ND) line diff of the lines between a shared prefix and suffix.
function myers(a: string[], b: string[]): Op[] | undefined {
  const n = a.length;
  const m = b.length;
  const max = Math.min(n + m, MAX_EDIT_STEPS);
  const offset = max + 1;
  const v = new Int32Array(2 * max + 3);
  const trace: Int32Array[] = [];
  for (let d = 0; d <= max; d += 1) {
    if (d > 0) trace.push(v.slice(offset - d, offset + d + 1));
    for (let k = -d; k <= d; k += 2) {
      let x =
        k === -d || (k !== d && v[offset + k - 1]! < v[offset + k + 1]!) ? v[offset + k + 1]! : v[offset + k - 1]! + 1;
      let y = x - k;
      while (x < n && y < m && a[x] === b[y]) {
        x += 1;
        y += 1;
      }
      v[offset + k] = x;
      if (x >= n && y >= m) return backtrack(trace, a, b, d);
    }
  }
  return undefined;
}

function backtrack(trace: Int32Array[], a: string[], b: string[], steps: number): Op[] {
  const ops: Op[] = [];
  let x = a.length;
  let y = b.length;
  for (let d = steps; d > 0; d -= 1) {
    const v = trace[d - 1]!;
    const k = x - y;
    const down = k === -d || (k !== d && v[d + k - 1]! < v[d + k + 1]!);
    const previousK = down ? k + 1 : k - 1;
    const previousX = v[d + previousK]!;
    const previousY = previousX - previousK;
    while (x > previousX && y > previousY) {
      x -= 1;
      y -= 1;
      ops.push({ type: "context", text: a[x]! });
    }
    if (down) {
      y -= 1;
      ops.push({ type: "add", text: b[y]! });
    } else {
      x -= 1;
      ops.push({ type: "del", text: a[x]! });
    }
  }
  while (x > 0 && y > 0) {
    x -= 1;
    y -= 1;
    ops.push({ type: "context", text: a[x]! });
  }
  return ops.reverse();
}

export function diffLines(oldText: string | undefined | null, newText: string | undefined | null): Op[] {
  const a = splitLines(oldText);
  const b = splitLines(newText);
  let prefix = 0;
  const minLen = a.length < b.length ? a.length : b.length;
  while (prefix < minLen && a[prefix] === b[prefix]) prefix += 1;
  let suffix = 0;
  const maxSuffix = minLen - prefix;
  while (suffix < maxSuffix && a[a.length - 1 - suffix] === b[b.length - 1 - suffix]) suffix += 1;

  const out: Op[] = [];
  for (let i = 0; i < prefix; i += 1) out.push({ type: "context", text: a[i]! });
  const aMidEnd = a.length - suffix;
  const bMidEnd = b.length - suffix;
  if (prefix < aMidEnd || prefix < bMidEnd) {
    // With only insertions or only deletions the replacement below is already
    // the shortest edit script. Avoid building a quadratic trace for it.
    const middle =
      prefix === aMidEnd || prefix === bMidEnd ? undefined : myers(a.slice(prefix, aMidEnd), b.slice(prefix, bMidEnd));
    if (middle) {
      for (let i = 0; i < middle.length; i += 1) out.push(middle[i]!);
    } else {
      for (let i = prefix; i < aMidEnd; i += 1) out.push({ type: "del", text: a[i]! });
      for (let i = prefix; i < bMidEnd; i += 1) out.push({ type: "add", text: b[i]! });
    }
  }
  for (let i = aMidEnd; i < a.length; i += 1) out.push({ type: "context", text: a[i]! });
  return out;
}

/// Groups a diff into hunks with `CONTEXT_LINES` of context, numbering lines from `firstLine`.
export function diffHunks(ops: Op[], firstLine = 1, context = CONTEXT_LINES): DiffHunk[] {
  const total = ops.length;
  const numbered: DiffLine[] = [];
  let oldLine = firstLine;
  let newLine = firstLine;
  const hunks: DiffHunk[] = [];
  let start = -1;
  let end = -1;
  for (let i = 0; i < total; i += 1) {
    const op = ops[i]!;
    if (op.type === "context") {
      numbered.push({ type: "context", text: op.text, oldLine: oldLine++, newLine: newLine++ });
    } else {
      if (op.type === "del") numbered.push({ type: "del", text: op.text, oldLine: oldLine++ });
      else numbered.push({ type: "add", text: op.text, newLine: newLine++ });
      if (start >= 0 && i - context <= end + 1) {
        end = Math.min(total - 1, i + context);
      } else {
        if (start >= 0) hunks.push({ lines: numbered.slice(start, end + 1) });
        start = Math.max(0, i - context);
        end = Math.min(total - 1, i + context);
      }
    }
  }
  if (start >= 0) hunks.push({ lines: numbered.slice(start, end + 1) });
  return hunks;
}

/// The rows of the turn `rowId` belongs to: from its user message up to the next one. A steer goes
/// on with the turn (turnStart.ts), so the turn runs past it.
export function turnRows(rows: readonly AcpmuxRow[], rowId: string): AcpmuxRow[] {
  let index = -1;
  for (let i = 0; i < rows.length; i += 1) {
    if (rows[i]!.id === rowId) {
      index = i;
      break;
    }
  }
  if (index < 0) return [];
  let start = index;
  while (start > 0 && !opensTurn(rows[start])) start -= 1;
  let end = index + 1;
  while (end < rows.length && !opensTurn(rows[end])) end += 1;
  return rows.slice(start, end);
}

/// A summary that ends the turn. A turn a prompt sent now stopped goes on under that prompt
/// (direct.ts `continued`): its summary ends only that part, and the turn ends with a later one.
export const endsTurn = (row: AcpmuxRow) => row.kind === "turnSummary" && !row.continued;

/// The directory `paths` share, with its trailing slash ("" for none): what a file's displayed path
/// leaves out (`toolFiles` `displayPath`).
export function commonDirectory(paths: string[]): string {
  if (paths.length === 0) return "";
  const first = paths[0]!;
  let dirEnd = first.lastIndexOf("/");
  if (dirEnd < 0) return "";
  for (let i = 1; i < paths.length; i += 1) {
    const p = paths[i]!;
    const pSlash = p.lastIndexOf("/");
    if (pSlash < 0) return "";
    const limit = dirEnd < pSlash ? dirEnd : pSlash;
    let lastSlash = -1;
    let matched = true;
    for (let j = 0; j <= limit; j += 1) {
      const c = first.charCodeAt(j);
      if (c !== p.charCodeAt(j)) {
        matched = false;
        break;
      }
      if (c === 47) lastSlash = j;
    }
    if (matched) dirEnd = limit;
    else {
      if (lastSlash < 0) return "";
      dirEnd = lastSlash;
    }
  }
  return first.slice(0, dirEnd + 1);
}

/// Every file the turn's tool calls changed, in the order first changed, each edit in turn. A file a
/// Write rewrote with old contents unknown (model.ts `contentsUnknown`) is left out, with any other
/// edit to it, so nothing counts, diffs or undoes it: the edited-files card lists its path without
/// counts (`plainEditLabels`).
export function turnFiles(rows: readonly AcpmuxRow[]): TurnFile[] {
  const tools: Tool[] = [];
  for (let r = 0; r < rows.length; r += 1) {
    const row = rows[r]!;
    if (row.kind !== "activity" || !row.items) continue;
    for (let i = 0; i < row.items.length; i += 1) {
      const tool = row.items[i]!.tool;
      if (tool) tools.push(tool);
    }
  }
  return toolFiles(tools, { known: true });
}

/// The last activity row whose tool calls changed the file at `path` (one of its spellings: the same
/// canonical path, model.ts `pathKey`), and the file's path in that row's turn, where its diff opens.
/// Undefined when no diff names it.
export function lastChange(rows: readonly AcpmuxRow[], path: string): { rowId: string; path: string } | undefined {
  let canonical: string | undefined;
  outer: for (let r = 0; r < rows.length; r += 1) {
    const row = rows[r]!;
    if (row.kind !== "activity" || !row.items) continue;
    for (let i = 0; i < row.items.length; i += 1) {
      const diffs = row.items[i]!.tool?.diffs;
      if (!diffs) continue;
      for (let d = 0; d < diffs.length; d += 1) {
        const diff = diffs[d]!;
        if (diff.path === path && diff.canonical) {
          canonical = diff.canonical;
          break outer;
        }
      }
    }
  }
  let matchedRow: AcpmuxRow | undefined;
  findRow: for (let r = rows.length - 1; r >= 0; r -= 1) {
    const row = rows[r]!;
    if (row.kind !== "activity" || !row.items) continue;
    for (let i = 0; i < row.items.length; i += 1) {
      const diffs = row.items[i]!.tool?.diffs;
      if (!diffs) continue;
      for (let d = 0; d < diffs.length; d += 1) {
        const diff = diffs[d]!;
        if (diff.path === path || (canonical !== undefined && diff.canonical === canonical)) {
          matchedRow = row;
          break findRow;
        }
      }
    }
  }
  if (!matchedRow) return undefined;
  const files = turnFiles(turnRows(rows, matchedRow.id));
  let matchedPath = path;
  for (let i = 0; i < files.length; i += 1) {
    const file = files[i]!;
    if (file.path === path || (canonical !== undefined && file.canonical === canonical)) {
      matchedPath = file.path;
      break;
    }
  }
  return { rowId: matchedRow.id, path: matchedPath };
}

/// The paths the turn's edits changed with no diff `turnFiles` counts: an edit whose call carried
/// none, and a file a Write rewrote with old contents unknown. A checkpoint file at one of them is
/// still a tool call's change (turnCheckpoint.ts `turnDisplay`), not one made outside them. Not a
/// path only failed calls named: they changed nothing (the card still lists it, as failed).
export function turnPathsOnly(rows: readonly AcpmuxRow[]): PathRef[] {
  const edits: AcpmuxActivity[] = [];
  for (let r = 0; r < rows.length; r += 1) {
    const row = rows[r]!;
    if (row.kind !== "activity" || !row.items) continue;
    for (let i = 0; i < row.items.length; i += 1) {
      const item = row.items[i]!;
      const kind = item.tool?.kind;
      if (kind === "edit" || kind === "fileChange") edits.push(item);
    }
  }
  const labels = plainEditLabels(edits);
  const out: PathRef[] = [];
  for (let i = 0; i < labels.length; i += 1) {
    const { path, canonical, failed } = labels[i]!;
    if (path && !failed) out.push(canonical ? { path, canonical } : { path });
  }
  return out;
}

/// A tool call's path as the agent wrote it, with its canonical path when acpmux recorded one.
export type PathRef = { path: string; canonical?: string };

/// The files these tool calls changed, each edit in turn, named from their shared directory.
/// `known`: without a file a Write rewrote with old contents unknown, whose net change is unknown
/// whatever else edited it; such a Write that failed wrote nothing, so it neither counts nor hides
/// its file. One call's own view (its transcript row, a permission ask) still shows the text such a
/// Write wrote.
export function toolFiles(tools: readonly Tool[], { known = false }: { known?: boolean } = {}): TurnFile[] {
  // An edit still waiting for its permission has changed nothing yet.
  let unknown: Set<string> | undefined;
  if (known) {
    for (let t = 0; t < tools.length; t += 1) {
      const tool = tools[t]!;
      if (tool.status === "failed" || tool.status === "pending" || !tool.diffs) continue;
      for (let d = 0; d < tool.diffs.length; d += 1) {
        const change = tool.diffs[d]!;
        if (contentsUnknown(change)) {
          unknown ??= new Set();
          unknown.add(pathKey(change));
        }
      }
    }
  }
  // One file per canonical path (model.ts `pathKey`), under the spelling its first edit used.
  const files = new Map<string, TurnFile>();
  for (let t = 0; t < tools.length; t += 1) {
    const tool = tools[t]!;
    if (tool.status === "pending" || !tool.diffs) continue;
    const diffs = tool.diffs;
    for (let d = 0; d < diffs.length; d += 1) {
      const change = diffs[d]!;
      const key = pathKey(change);
      if ((unknown && unknown.has(key)) || (known && tool.status === "failed" && contentsUnknown(change))) continue;
      let file = files.get(key);
      if (!file) {
        file = {
          path: change.path,
          ...(change.canonical ? { canonical: change.canonical } : {}),
          displayPath: change.path,
          edits: [],
          additions: 0,
          deletions: 0,
          // A fragment has no whole-file text, so a missing old text is not proof of a new file.
          created: change.oldText == null && !change.fragment,
        };
        files.set(key, file);
      }
      file.edits.push(fileEdit(tool.id, change));
    }
  }
  const list = [...files.values()];
  const paths: string[] = [];
  for (let i = 0; i < list.length; i += 1) paths.push(list[i]!.path);
  const base = commonDirectory(paths);
  for (let i = 0; i < list.length; i += 1) {
    const file = list[i]!;
    file.displayPath = file.path.slice(base.length);
    for (let e = 0; e < file.edits.length; e += 1) {
      const hunks = file.edits[e]!.hunks;
      for (let h = 0; h < hunks.length; h += 1) {
        const lines = hunks[h]!.lines;
        for (let l = 0; l < lines.length; l += 1) {
          const type = lines[l]!.type;
          if (type === "add") file.additions += 1;
          else if (type === "del") file.deletions += 1;
        }
      }
    }
  }
  return list;
}

/// Each change's edit, kept while the change is the same object: a live turn's rows are read again on
/// every record that lands in it (EditedFilesCard, App's last edited turn), and every edit of the turn
/// was diffed again each time, O(the turn's edits × their lines) per tool call. A change is never
/// edited in place (a record that changes a call builds a new one), and nothing writes to an edit.
const editsOf = new WeakMap<AcpmuxFileDiff, DiffEdit>();

function fileEdit(toolId: string, change: AcpmuxFileDiff): DiffEdit {
  const kept = editsOf.get(change);
  if (kept?.toolId === toolId) return kept;
  const numbered = change.oldText == null || change.line !== undefined;
  const edit = { toolId, hunks: diffHunks(diffLines(change.oldText, change.newText), change.line ?? 1), numbered };
  editsOf.set(change, edit);
  return edit;
}

/// One edit as a unified patch Pierre can render, with the edit's hunks and line numbers.
export function editPatch(file: TurnFile, edit: DiffEdit): string {
  const name = file.displayPath;
  const lines = [
    `diff --git a/${name} b/${name}`,
    file.created ? "--- /dev/null" : `--- a/${name}`,
    file.deleted ? "+++ /dev/null" : `+++ b/${name}`,
  ];
  for (let h = 0; h < edit.hunks.length; h += 1) {
    const hunkLines = edit.hunks[h]!.lines;
    let oldCount = 0;
    let newCount = 0;
    let firstOld: number | undefined;
    let firstNew: number | undefined;
    for (let i = 0; i < hunkLines.length; i += 1) {
      const line = hunkLines[i]!;
      if (line.type !== "add") {
        if (oldCount === 0) firstOld = line.oldLine;
        oldCount += 1;
      }
      if (line.type !== "del") {
        if (newCount === 0) firstNew = line.newLine;
        newCount += 1;
      }
    }
    const oldStart = firstOld ?? Math.max(0, (firstNew ?? 1) - 1);
    const newStart = firstNew ?? Math.max(0, (firstOld ?? 1) - 1);
    lines.push(`@@ -${oldStart},${oldCount} +${newStart},${newCount} @@`);
    for (let i = 0; i < hunkLines.length; i += 1) {
      const line = hunkLines[i]!;
      lines.push(`${line.type === "add" ? "+" : line.type === "del" ? "-" : " "}${line.text}`);
    }
  }
  return `${lines.join("\n")}\n`;
}

/// A hunk's identity within a turn: the tool call, its file, which of that call's edits to the
/// file it is in, and its place in that edit. Counting within the call keeps the key when an
/// earlier call's diff arrives late.
export const hunkKey = (file: TurnFile, editIndex: number, hunkIndex: number) => {
  const toolId = file.edits[editIndex]!.toolId;
  let inCall = 0;
  for (let i = 0; i < editIndex; i += 1) {
    if (file.edits[i]!.toolId === toolId) inCall += 1;
  }
  return `${toolId}\u0000${file.path}\u0000${inCall}\u0000${hunkIndex}`;
};

/// One hunk as unified diff text, under the full path the tool call reported, so the agent
/// finds the file. Ranges use the edit's line numbers when they are known; a bare fragment
/// has none, and its context lines place it.
export function hunkPatch(file: TurnFile, edit: DiffEdit, hunk: DiffHunk): string {
  const hunkLines = hunk.lines;
  let header = "@@";
  if (edit.numbered) {
    let oldCount = 0;
    let newCount = 0;
    let firstOld: number | undefined;
    let firstNew: number | undefined;
    for (let i = 0; i < hunkLines.length; i += 1) {
      const line = hunkLines[i]!;
      if (line.type !== "add") {
        if (oldCount === 0) firstOld = line.oldLine;
        oldCount += 1;
      }
      if (line.type !== "del") {
        if (newCount === 0) firstNew = line.newLine;
        newCount += 1;
      }
    }
    header = `@@ -${firstOld ?? 0},${oldCount} +${firstNew ?? 0},${newCount} @@`;
  }
  const out = [`--- ${file.path}`, `+++ ${file.path}`, header];
  for (let i = 0; i < hunkLines.length; i += 1) {
    const line = hunkLines[i]!;
    out.push(`${line.type === "add" ? "+" : line.type === "del" ? "-" : " "}${line.text}`);
  }
  return out.join("\n");
}
