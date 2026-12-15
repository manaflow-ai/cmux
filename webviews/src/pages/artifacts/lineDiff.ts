// A revision's change to a text file as unified hunks: the common prefix and suffix are trimmed, the
// rest is a linear-space Myers O((N+M)D) shortest-edit-script diff, and each hunk keeps a few lines
// of context. Past `MAX_EDIT_DISTANCE` edits in a single differing span, that span shows as removed
// then added so pathological inputs stay bounded in both time and memory.

/** `noNewline`: the file ends on this line with no newline after it, as git's "\\ No newline at end of file". */
export type DiffLine = { type: "context" | "add" | "del"; text: string; noNewline?: boolean };
export type DiffHunk = DiffLine[];

/** A line of one side: its text, and whether the file ends on it with no newline after it. */
type Line = { text: string; noNewline: boolean };

const CONTEXT = 3;
/** Half-edit-distance bound for Myers divide-and-conquer (max total edits = 2 * MAX_HALF_D = 8,192).
 *  Keeps both scratch frontier buffers under 64 KB total even on 50,000-line files. */
const MAX_HALF_D = 4_096;

export function lineHunks(before: string, after: string, context = CONTEXT): DiffHunk[] {
  const lines = lineDiff(split(before), split(after));
  // The index of the next change at or after each line, read from the end once.
  const nextChanges = new Int32Array(lines.length);
  let upcoming = -1;
  for (let at = lines.length - 1; at >= 0; at--) {
    if (lines[at]!.type !== "context") upcoming = at;
    nextChanges[at] = upcoming;
  }
  const hunks: DiffHunk[] = [];
  let hunk: DiffHunk | undefined;
  let since = Infinity;
  lines.forEach((line, index) => {
    if (line.type !== "context") {
      if (!hunk) {
        hunk = lines.slice(Math.max(0, index - context), index);
        hunks.push(hunk);
      }
      hunk.push(line);
      since = 0;
      return;
    }
    since += 1;
    if (!hunk) return;
    // Context after a change, then a gap wider than two contexts closes the hunk.
    const nextChange = nextChanges[index]!;
    if (since <= context || (nextChange !== -1 && nextChange - index <= context)) hunk.push(line);
    else hunk = undefined;
  });
  return hunks;
}

/** Its lines; the last one says when no newline follows it, so adding or dropping one is a change. */
function split(text: string): Line[] {
  if (!text) return [];
  const parts = text.split("\n");
  const ends = parts.at(-1) === "";
  if (ends) parts.pop();
  return parts.map((part, index) => ({ text: part, noNewline: !ends && index === parts.length - 1 }));
}

const same = (a: Line, b: Line) => a.text === b.text && a.noNewline === b.noNewline;

function makeDiffLine(type: DiffLine["type"], { text, noNewline }: Line): DiffLine {
  return noNewline ? { type, text, noNewline } : { type, text };
}

function lineDiff(a: Line[], b: Line[]): DiffLine[] {
  let start = 0;
  while (start < a.length && start < b.length && same(a[start]!, b[start]!)) start += 1;
  let end = 0;
  while (end < a.length - start && end < b.length - start && same(a[a.length - 1 - end]!, b[b.length - 1 - end]!))
    end += 1;
  const out: DiffLine[] = [];
  for (let i = 0; i < start; i += 1) out.push(makeDiffLine("context", a[i]!));
  const a1 = a.length - end;
  const b1 = b.length - end;
  const n = a1 - start;
  const m = b1 - start;
  if (n === 0) {
    for (let j = start; j < b1; j += 1) out.push(makeDiffLine("add", b[j]!));
  } else if (m === 0) {
    for (let i = start; i < a1; i += 1) out.push(makeDiffLine("del", a[i]!));
  } else {
    const maxStep = Math.min(Math.ceil((n + m) / 2), MAX_HALF_D);
    const bufLen = 2 * maxStep + 3;
    const vf = new Int32Array(bufLen);
    const vb = new Int32Array(bufLen);
    diffRange(a, start, a1, b, start, b1, vf, vb, maxStep, out);
  }
  for (let i = a1; i < a.length; i += 1) out.push(makeDiffLine("context", a[i]!));
  normalizeEditBlocks(out);
  return out;
}

/** Order deletions before additions inside each contiguous edit block, matching unified diff convention. */
function normalizeEditBlocks(lines: DiffLine[]): void {
  let i = 0;
  while (i < lines.length) {
    if (lines[i]!.type === "context") {
      i += 1;
      continue;
    }
    const blockStart = i;
    let hasAddBeforeDel = false;
    let sawAdd = false;
    while (i < lines.length && lines[i]!.type !== "context") {
      if (lines[i]!.type === "add") sawAdd = true;
      else if (sawAdd) hasAddBeforeDel = true;
      i += 1;
    }
    if (!hasAddBeforeDel) continue;
    const dels: DiffLine[] = [];
    const adds: DiffLine[] = [];
    for (let k = blockStart; k < i; k += 1) {
      const item = lines[k]!;
      if (item.type === "del") dels.push(item);
      else adds.push(item);
    }
    let w = blockStart;
    for (const item of dels) lines[w++] = item;
    for (const item of adds) lines[w++] = item;
  }
}

type MiddleSplit = {
  /** End of the left recursive subproblem (relative to `a0`, `b0`). */
  leftA: number;
  leftB: number;
  /** Start of the right recursive subproblem (relative to `a0`, `b0`). */
  rightA: number;
  rightB: number;
  /** Whether the single middle edit occurs before or after the diagonal snake. */
  editBeforeSnake: boolean;
  editType: "del" | "add";
  /** Relative index in `a` (for `del`) or `b` (for `add`) of the middle edit line. */
  editIndex: number;
  /** Relative start and length of the middle diagonal snake (context lines). */
  snakeA: number;
  snakeLen: number;
};

/**
 * Myers (1986) §4b middle-snake search: meets forward and reverse edit frontiers in O((N+M)D)
 * time and O(min(N+M, MAX_HALF_D)) space, returning both the diagonal snake and its adjacent edit
 * step so both recursive subproblems strictly shrink in edit distance.
 */
function findMiddleSplit(
  a: Line[],
  a0: number,
  a1: number,
  b: Line[],
  b0: number,
  b1: number,
  vf: Int32Array,
  vb: Int32Array,
  maxStep: number,
): MiddleSplit | null {
  const n = a1 - a0;
  const m = b1 - b0;
  const delta = n - m;
  const odd = (delta & 1) !== 0;
  const limit = Math.min(Math.ceil((n + m) / 2), maxStep);
  const offset = limit + 1;
  vf[offset + 1] = 0;
  vb[offset + 1] = 0;

  for (let d = 0; d <= limit; d += 1) {
    // Forward frontier: diagonal k = x - y.
    for (let k = -d; k <= d; k += 2) {
      const goDown = k === -d || (k !== d && vf[offset + k - 1]! < vf[offset + k + 1]!);
      const sx = goDown ? vf[offset + k + 1]! : vf[offset + k - 1]! + 1;
      const sy = sx - k;
      let ex = sx;
      let ey = sy;
      while (ex < n && ey < m && same(a[a0 + ex]!, b[b0 + ey]!)) {
        ex += 1;
        ey += 1;
      }
      vf[offset + k] = ex;
      if (odd) {
        const rk = delta - k;
        if (rk >= -(d - 1) && rk <= d - 1 && ex + vb[offset + rk]! >= n) {
          return {
            leftA: goDown ? sx : sx - 1,
            leftB: goDown ? sy - 1 : sy,
            rightA: ex,
            rightB: ey,
            editBeforeSnake: true,
            editType: goDown ? "add" : "del",
            editIndex: goDown ? sy - 1 : sx - 1,
            snakeA: sx,
            snakeLen: ex - sx,
          };
        }
      }
    }

    // Reverse frontier: u = n - x, v = m - y, reverse diagonal rk = u - v = delta - k.
    for (let rk = -d; rk <= d; rk += 2) {
      const goUp = rk === -d || (rk !== d && vb[offset + rk - 1]! < vb[offset + rk + 1]!);
      const su = goUp ? vb[offset + rk + 1]! : vb[offset + rk - 1]! + 1;
      const sv = su - rk;
      let eu = su;
      let ev = sv;
      while (eu < n && ev < m && same(a[a1 - 1 - eu]!, b[b1 - 1 - ev]!)) {
        eu += 1;
        ev += 1;
      }
      vb[offset + rk] = eu;
      if (!odd) {
        const fk = delta - rk;
        if (fk >= -d && fk <= d && vf[offset + fk]! + eu >= n) {
          const snakeA = n - eu;
          const snakeLen = eu - su;
          return {
            leftA: snakeA,
            leftB: m - ev,
            rightA: goUp ? n - su : n - su + 1,
            rightB: goUp ? m - sv + 1 : m - sv,
            editBeforeSnake: false,
            editType: goUp ? "add" : "del",
            editIndex: goUp ? m - sv : n - su,
            snakeA,
            snakeLen,
          };
        }
      }
    }
  }
  return null;
}

function diffRange(
  a: Line[],
  a0: number,
  a1: number,
  b: Line[],
  b0: number,
  b1: number,
  vf: Int32Array,
  vb: Int32Array,
  maxStep: number,
  out: DiffLine[],
): void {
  // Trim common prefix and suffix on every subproblem before searching.
  let prefixEnd = 0;
  while (a0 + prefixEnd < a1 && b0 + prefixEnd < b1 && same(a[a0 + prefixEnd]!, b[b0 + prefixEnd]!)) {
    out.push(makeDiffLine("context", a[a0 + prefixEnd]!));
    prefixEnd += 1;
  }
  a0 += prefixEnd;
  b0 += prefixEnd;

  let suffixLen = 0;
  while (a1 - suffixLen > a0 && b1 - suffixLen > b0 && same(a[a1 - 1 - suffixLen]!, b[b1 - 1 - suffixLen]!)) {
    suffixLen += 1;
  }
  const origA1 = a1;
  a1 -= suffixLen;
  b1 -= suffixLen;

  if (a0 === a1) {
    for (let j = b0; j < b1; j += 1) out.push(makeDiffLine("add", b[j]!));
  } else if (b0 === b1) {
    for (let i = a0; i < a1; i += 1) out.push(makeDiffLine("del", a[i]!));
  } else {
    const split = findMiddleSplit(a, a0, a1, b, b0, b1, vf, vb, maxStep);
    if (split === null) {
      for (let i = a0; i < a1; i += 1) out.push(makeDiffLine("del", a[i]!));
      for (let j = b0; j < b1; j += 1) out.push(makeDiffLine("add", b[j]!));
    } else {
      diffRange(a, a0, a0 + split.leftA, b, b0, b0 + split.leftB, vf, vb, maxStep, out);
      if (split.editBeforeSnake) {
        out.push(
          split.editType === "del"
            ? makeDiffLine("del", a[a0 + split.editIndex]!)
            : makeDiffLine("add", b[b0 + split.editIndex]!),
        );
        for (let s = 0; s < split.snakeLen; s += 1) {
          out.push(makeDiffLine("context", a[a0 + split.snakeA + s]!));
        }
      } else {
        for (let s = 0; s < split.snakeLen; s += 1) {
          out.push(makeDiffLine("context", a[a0 + split.snakeA + s]!));
        }
        out.push(
          split.editType === "del"
            ? makeDiffLine("del", a[a0 + split.editIndex]!)
            : makeDiffLine("add", b[b0 + split.editIndex]!),
        );
      }
      diffRange(a, a0 + split.rightA, a1, b, b0 + split.rightB, b1, vf, vb, maxStep, out);
    }
  }

  for (let i = origA1 - suffixLen; i < origA1; i += 1) {
    out.push(makeDiffLine("context", a[i]!));
  }
}
