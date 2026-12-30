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
import { EMPTY_STRINGS, extractFirstLines, extractLastLines, trimCommonLineSpans } from "../../diffTextTrim";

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

const OP_CONTEXT = 0;
const OP_DEL = 1;
const OP_ADD = 2;

/// Module-level reusable Myers frontier and flat packed trace buffers (bounded RAM).
/// Avoids per-step `Int32Array.slice` allocations and per-call frontier allocations.
const MYERS_V_LEN = 2 * MAX_EDIT_STEPS + 3;
const myersV = new Int32Array(MYERS_V_LEN);
const TRACE_INITIAL_LEN = 4_096;
const TRACE_RETAIN_CAP = 65_536;
let myersTrace = new Int32Array(TRACE_INITIAL_LEN);

/// Lazily intern strings to Int32Array IDs only once Myers exceeds shallow edit depth: sparse edits
/// (d <= 24) finish in a few dozen native string compares without paying for a Map over all lines,
/// while deeper edits (d > 24) switch to integer comparisons for the remaining quadratic search.
const INTERN_AFTER_D = 24;
const INTERN_MIN_LINES = 64;

type OpcodeScript = { ops: Uint8Array; start: number };

function growTrace(needed: number): void {
  let nextLen = myersTrace.length;
  while (nextLen < needed) nextLen <<= 1;
  const grown = new Int32Array(nextLen);
  grown.set(myersTrace);
  myersTrace = grown;
}

function saveTraceStep(v: Int32Array, offset: number, d: number): void {
  const base = (d * (d - 1)) >> 1;
  if (base + d > myersTrace.length) growTrace(base + d);
  const trace = myersTrace;
  for (let j = 0, idx = offset - (d - 1); j < d; j += 1, idx += 2) trace[base + j] = v[idx]!;
}

function backtrackOpcodes(trace: Int32Array, n: number, m: number, steps: number): OpcodeScript {
  const buf = new Uint8Array(n + m);
  let pos = n + m;
  let x = n;
  let y = m;
  for (let d = steps; d > 0; d -= 1) {
    const base = (d * (d - 1)) >> 1;
    const k = x - y;
    const down = k === -d || (k !== d && trace[base + ((k - 1 + d - 1) >> 1)]! < trace[base + ((k + 1 + d - 1) >> 1)]!);
    const previousK = down ? k + 1 : k - 1;
    const previousX = trace[base + ((previousK + d - 1) >> 1)]!;
    const previousY = previousX - previousK;
    while (x > previousX && y > previousY) {
      x -= 1;
      y -= 1;
      buf[--pos] = OP_CONTEXT;
    }
    if (down) {
      y -= 1;
      buf[--pos] = OP_ADD;
    } else {
      x -= 1;
      buf[--pos] = OP_DEL;
    }
  }
  while (x > 0 && y > 0) {
    x -= 1;
    y -= 1;
    buf[--pos] = OP_CONTEXT;
  }
  return { ops: buf, start: pos };
}

/// Myers' O(ND) line diff over `a[aStart..aEnd)` and `b[bStart..bEnd)`, returning compact opcodes
/// with zero per-step `Int32Array.slice` allocations and lazy integer-ID interning for deep edits.
function myersOpcodes(
  a: readonly string[],
  aStart: number,
  aEnd: number,
  b: readonly string[],
  bStart: number,
  bEnd: number,
): OpcodeScript | undefined {
  const n = aEnd - aStart;
  const m = bEnd - bStart;
  const max = Math.min(n + m, MAX_EDIT_STEPS);
  const offset = max + 1;
  const v = myersV;
  v[offset + 1] = 0;

  try {
    const shallowMax = n + m >= INTERN_MIN_LINES && max > INTERN_AFTER_D ? INTERN_AFTER_D : max;
    for (let d = 0; d <= shallowMax; d += 1) {
      if (d > 0) saveTraceStep(v, offset, d);
      for (let k = -d; k <= d; k += 2) {
        let x =
          k === -d || (k !== d && v[offset + k - 1]! < v[offset + k + 1]!)
            ? v[offset + k + 1]!
            : v[offset + k - 1]! + 1;
        let y = x - k;
        while (x < n && y < m && a[aStart + x] === b[bStart + y]) {
          x += 1;
          y += 1;
        }
        v[offset + k] = x;
        if (x >= n && y >= m) return backtrackOpcodes(myersTrace, n, m, d);
      }
    }
    if (shallowMax >= max) return undefined;

    // Deep edit: intern strings once so the remaining O(D^2) search compares 32-bit integers.
    const ids = new Map<string, number>();
    const aIds = new Int32Array(n);
    const bIds = new Int32Array(m);
    let nextId = 1;
    for (let i = 0; i < n; i += 1) {
      const line = a[aStart + i]!;
      let id = ids.get(line);
      if (id === undefined) {
        id = nextId++;
        ids.set(line, id);
      }
      aIds[i] = id;
    }
    for (let j = 0; j < m; j += 1) {
      const id = ids.get(b[bStart + j]!);
      bIds[j] = id === undefined ? 0 : id;
    }

    for (let d = shallowMax + 1; d <= max; d += 1) {
      saveTraceStep(v, offset, d);
      for (let k = -d; k <= d; k += 2) {
        let x =
          k === -d || (k !== d && v[offset + k - 1]! < v[offset + k + 1]!)
            ? v[offset + k + 1]!
            : v[offset + k - 1]! + 1;
        let y = x - k;
        while (x < n && y < m && aIds[x] === bIds[y]) {
          x += 1;
          y += 1;
        }
        v[offset + k] = x;
        if (x >= n && y >= m) return backtrackOpcodes(myersTrace, n, m, d);
      }
    }
    return undefined;
  } finally {
    if (myersTrace.length > TRACE_RETAIN_CAP) {
      myersTrace = new Int32Array(TRACE_INITIAL_LEN);
    }
  }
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
    // the shortest edit script. Avoid running Myers for it.
    const middle =
      prefix === aMidEnd || prefix === bMidEnd ? undefined : myersOpcodes(a, prefix, aMidEnd, b, prefix, bMidEnd);
    if (middle) {
      const { ops, start } = middle;
      let ai = prefix;
      let bi = prefix;
      for (let i = start; i < ops.length; i += 1) {
        const op = ops[i]!;
        if (op === OP_CONTEXT) {
          out.push({ type: "context", text: a[ai++]! });
          bi += 1;
        } else if (op === OP_DEL) {
          out.push({ type: "del", text: a[ai++]! });
        } else {
          out.push({ type: "add", text: b[bi++]! });
        }
      }
    } else {
      for (let i = prefix; i < aMidEnd; i += 1) out.push({ type: "del", text: a[i]! });
      for (let i = prefix; i < bMidEnd; i += 1) out.push({ type: "add", text: b[i]! });
    }
  }
  for (let i = aMidEnd; i < a.length; i += 1) out.push({ type: "context", text: a[i]! });
  return out;
}

/// Groups a diff into hunks with `CONTEXT_LINES` of context, numbering lines from `firstLine`.
/// Materializes `DiffLine` objects only for lines inside hunks (skips untouched context runs).
export function diffHunks(ops: Op[], firstLine = 1, context = CONTEXT_LINES): DiffHunk[] {
  const total = ops.length;
  const ctx = Math.max(0, context);
  const hunks: DiffHunk[] = [];
  let start = -1;
  let end = -1;
  const spans: number[] = [];
  for (let i = 0; i < total; i += 1) {
    if (ops[i]!.type === "context") continue;
    if (start >= 0 && i - ctx <= end + 1) {
      end = Math.min(total - 1, i + ctx);
    } else {
      if (start >= 0) spans.push(start, end);
      start = Math.max(0, i - ctx);
      end = Math.min(total - 1, i + ctx);
    }
  }
  if (start >= 0) spans.push(start, end);
  if (spans.length === 0) return hunks;

  let oldLine = firstLine;
  let newLine = firstLine;
  let cursor = 0;
  for (let s = 0; s < spans.length; s += 2) {
    const hunkStart = spans[s]!;
    const hunkEnd = spans[s + 1]!;
    // Every op skipped between hunks is guaranteed to be "context" (advances both line numbers).
    const skip = hunkStart - cursor;
    oldLine += skip;
    newLine += skip;
    const lines: DiffLine[] = [];
    for (let i = hunkStart; i <= hunkEnd; i += 1) {
      const op = ops[i]!;
      if (op.type === "context") {
        lines.push({ type: "context", text: op.text, oldLine: oldLine++, newLine: newLine++ });
      } else if (op.type === "del") {
        lines.push({ type: "del", text: op.text, oldLine: oldLine++ });
      } else {
        lines.push({ type: "add", text: op.text, newLine: newLine++ });
      }
    }
    hunks.push({ lines });
    cursor = hunkEnd + 1;
  }
  return hunks;
}

function emitHunksFromTrimmed(
  preCtx: readonly string[],
  aMid: readonly string[],
  aStart: number,
  aEnd: number,
  bMid: readonly string[],
  bStart: number,
  bEnd: number,
  sufCtx: readonly string[],
  midOldLine: number,
  midNewLine: number,
  context: number,
): DiffHunk[] {
  const middle = aStart === aEnd || bStart === bEnd ? undefined : myersOpcodes(aMid, aStart, aEnd, bMid, bStart, bEnd);

  let oldLine = midOldLine - preCtx.length;
  let newLine = midNewLine - preCtx.length;
  let current: DiffLine[] = [];
  for (let i = 0; i < preCtx.length; i += 1) {
    current.push({ type: "context", text: preCtx[i]!, oldLine: oldLine++, newLine: newLine++ });
  }

  if (!middle) {
    for (let i = aStart; i < aEnd; i += 1) current.push({ type: "del", text: aMid[i]!, oldLine: oldLine++ });
    for (let i = bStart; i < bEnd; i += 1) current.push({ type: "add", text: bMid[i]!, newLine: newLine++ });
    for (let i = 0; i < sufCtx.length; i += 1) {
      current.push({ type: "context", text: sufCtx[i]!, oldLine: oldLine++, newLine: newLine++ });
    }
    return [{ lines: current }];
  }

  const hunks: DiffHunk[] = [];
  const { ops, start } = middle;
  const opsEnd = ops.length;
  const maxGap = 2 * context;
  let ai = aStart;
  let bi = bStart;
  let idx = start;
  while (idx < opsEnd) {
    const op = ops[idx]!;
    if (op === OP_DEL) {
      current.push({ type: "del", text: aMid[ai++]!, oldLine: oldLine++ });
      idx += 1;
    } else if (op === OP_ADD) {
      current.push({ type: "add", text: bMid[bi++]!, newLine: newLine++ });
      idx += 1;
    } else {
      let runEnd = idx + 1;
      while (runEnd < opsEnd && ops[runEnd] === OP_CONTEXT) runEnd += 1;
      const runLen = runEnd - idx;
      if (runLen <= maxGap) {
        for (let r = 0; r < runLen; r += 1) {
          current.push({ type: "context", text: aMid[ai++]!, oldLine: oldLine++, newLine: newLine++ });
          bi += 1;
        }
      } else {
        for (let r = 0; r < context; r += 1) {
          current.push({ type: "context", text: aMid[ai++]!, oldLine: oldLine++, newLine: newLine++ });
          bi += 1;
        }
        hunks.push({ lines: current });
        const skip = runLen - maxGap;
        ai += skip;
        bi += skip;
        oldLine += skip;
        newLine += skip;
        current = [];
        for (let r = 0; r < context; r += 1) {
          current.push({ type: "context", text: aMid[ai++]!, oldLine: oldLine++, newLine: newLine++ });
          bi += 1;
        }
      }
      idx = runEnd;
    }
  }

  for (let i = 0; i < sufCtx.length; i += 1) {
    current.push({ type: "context", text: sufCtx[i]!, oldLine: oldLine++, newLine: newLine++ });
  }
  hunks.push({ lines: current });
  return hunks;
}

/// Computes unified hunks directly from raw old/new text without splitting unchanged prefix/suffix
/// lines or materializing `Op[]` / `DiffLine[]` outside hunks. Bit-for-bit identical to
/// `diffHunks(diffLines(oldText, newText), firstLine, context)`.
export function diffTextToHunks(
  oldText: string | undefined | null,
  newText: string | undefined | null,
  firstLine = 1,
  context = CONTEXT_LINES,
): DiffHunk[] {
  const aRaw = oldText ?? "";
  const bRaw = newText ?? "";
  if (aRaw === bRaw) return [];
  const ctx = Math.max(0, context);

  if (!aRaw) {
    const bLines = splitLines(bRaw);
    if (bLines.length === 0) return [];
    const lines: DiffLine[] = [];
    for (let i = 0; i < bLines.length; i += 1) lines.push({ type: "add", text: bLines[i]!, newLine: firstLine + i });
    return [{ lines }];
  }
  if (!bRaw) {
    const aLines = splitLines(aRaw);
    if (aLines.length === 0) return [];
    const lines: DiffLine[] = [];
    for (let i = 0; i < aLines.length; i += 1) lines.push({ type: "del", text: aLines[i]!, oldLine: firstLine + i });
    return [{ lines }];
  }

  // CRLF / bare-CR inputs can equate `\r\n` with `\n`; trim at line level after `splitLines`.
  if (aRaw.includes("\r") || bRaw.includes("\r")) {
    const a = splitLines(aRaw);
    const b = splitLines(bRaw);
    let prefix = 0;
    const minLen = a.length < b.length ? a.length : b.length;
    while (prefix < minLen && a[prefix] === b[prefix]) prefix += 1;
    let suffix = 0;
    const maxSuffix = minLen - prefix;
    while (suffix < maxSuffix && a[a.length - 1 - suffix] === b[b.length - 1 - suffix]) suffix += 1;
    const aMidEnd = a.length - suffix;
    const bMidEnd = b.length - suffix;
    if (prefix === aMidEnd && prefix === bMidEnd) return [];
    const preStart = Number.isFinite(ctx) ? Math.max(0, prefix - ctx) : 0;
    const preCtx = preStart < prefix ? a.slice(preStart, prefix) : EMPTY_STRINGS;
    const sufEnd = Number.isFinite(ctx) ? Math.min(a.length, aMidEnd + ctx) : a.length;
    const sufCtx = aMidEnd < sufEnd ? a.slice(aMidEnd, sufEnd) : EMPTY_STRINGS;
    return emitHunksFromTrimmed(
      preCtx,
      a,
      prefix,
      aMidEnd,
      b,
      prefix,
      bMidEnd,
      sufCtx,
      firstLine + prefix,
      firstLine + prefix,
      ctx,
    );
  }

  const trimmed = trimCommonLineSpans(aRaw, bRaw, false, true);
  if (trimmed.identical) return [];
  const preCtx =
    trimmed.prefixEndChar >= 0 ? extractLastLines(trimmed.prefixSrc, trimmed.prefixEndChar, ctx) : EMPTY_STRINGS;
  const sufCtx =
    trimmed.suffixStartChar >= 0
      ? extractFirstLines(aRaw, trimmed.suffixStartChar, trimmed.aEnd, ctx).lines
      : EMPTY_STRINGS;
  const aMidLines = trimmed.aHasMid ? aRaw.slice(trimmed.aMidStart, trimmed.aMidEnd).split("\n") : EMPTY_STRINGS;
  const bMidLines = trimmed.bHasMid ? bRaw.slice(trimmed.bMidStart, trimmed.bMidEnd).split("\n") : EMPTY_STRINGS;

  return emitHunksFromTrimmed(
    preCtx,
    aMidLines,
    0,
    aMidLines.length,
    bMidLines,
    0,
    bMidLines.length,
    sufCtx,
    firstLine + trimmed.prefixLineCount,
    firstLine + trimmed.prefixLineCount,
    ctx,
  );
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
      const counts = editLineCounts(file.edits[e]!);
      file.additions += counts.additions;
      file.deletions += counts.deletions;
    }
  }
  return list;
}

/// Each change's edit, kept while the change is the same object: a live turn's rows are read again on
/// every record that lands in it (EditedFilesCard, App's last edited turn), and every edit of the turn
/// was diffed again each time, O(the turn's edits × their lines) per tool call. A change is never
/// edited in place (a record that changes a call builds a new one), and nothing writes to an edit.
const editsOf = new WeakMap<AcpmuxFileDiff, DiffEdit>();
const countsOf = new WeakMap<DiffEdit, { additions: number; deletions: number }>();

function editLineCounts(edit: DiffEdit): { additions: number; deletions: number } {
  let cached = countsOf.get(edit);
  if (cached) return cached;
  let additions = 0;
  let deletions = 0;
  const hunks = edit.hunks;
  for (let h = 0; h < hunks.length; h += 1) {
    const lines = hunks[h]!.lines;
    for (let l = 0; l < lines.length; l += 1) {
      const type = lines[l]!.type;
      if (type === "add") additions += 1;
      else if (type === "del") deletions += 1;
    }
  }
  cached = { additions, deletions };
  countsOf.set(edit, cached);
  return cached;
}

function fileEdit(toolId: string, change: AcpmuxFileDiff): DiffEdit {
  const kept = editsOf.get(change);
  if (kept?.toolId === toolId) return kept;
  const numbered = change.oldText == null || change.line !== undefined;
  const edit = { toolId, hunks: diffTextToHunks(change.oldText, change.newText, change.line ?? 1), numbered };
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
