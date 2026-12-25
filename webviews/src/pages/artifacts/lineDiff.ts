// A revision's change to a text file as unified hunks: the common prefix and suffix are trimmed, the
// rest is a linear-space Myers O((N+M)D) shortest-edit-script diff, and each hunk keeps a few lines
// of context. One work budget covers the whole diff: frontier steps (they grow with the square of the
// edit count) and matched-line steps (see `searchLimit` and `WALK_STEPS`). A span still unsolved when
// either runs out gets the exact LCS table when the whole differing middle fits in `MAX_CELLS` (as it
// did before Myers, so the result is never longer), else shows as removed then added. A large rewrite
// so costs about what the table's fallback did, while sparse edits in large files stay minimal.

/** `noNewline`: the file ends on this line with no newline after it, as git's "\\ No newline at end of file". */
export type DiffLine = { type: "context" | "add" | "del"; text: string; noNewline?: boolean };
export type DiffHunk = DiffLine[];

/** A line of one side: its text, and whether the file ends on it with no newline after it. */
type Line = { text: string; noNewline: boolean };

const CONTEXT = 3;
/** Half-edit-distance bound for Myers divide-and-conquer (max total edits = 2 * MAX_HALF_D = 8,192).
 *  Keeps both scratch frontier buffers under 64 KB total even on 50,000-line files. */
const MAX_HALF_D = 4_096;
/** Frontier steps (diagonals visited) one diff may take: at most `SEARCH_STEPS` (about a 200-edit
 *  script) and at least `SEARCH_MIN` (about 60 edits), else one per `SEARCH_LINES_PER_STEP` differing
 *  lines shown as remove/add or `SEARCH_CELLS_PER_STEP` LCS table cells, whichever fallback the diff
 *  has. A step costs several times a line or cell, so a search that fails adds only a small share. */
const SEARCH_STEPS = 20_000;
const SEARCH_MIN = 2_000;
const SEARCH_LINES_PER_STEP = 8;
const SEARCH_CELLS_PER_STEP = 256;
/** Matched-line steps (snake walking) one diff may take: this many, plus `WALK_PER_LINE` per line of
 *  its differing middle span, since a sparse edit in a large file walks each matched line about twice. */
const WALK_STEPS = 20_000;
const WALK_PER_LINE = 2;
/** Table cells for the exact LCS fallback, offered only when the whole differing middle fits. */
const MAX_CELLS = 4_000_000;

/** Work for one diff: past the search or walk limit, every span not yet solved falls back to the
 *  LCS table while `cells` stays within `cellLimit`, then to remove/add. */
type Budget = {
  search: number;
  searchLimit: number;
  walk: number;
  walkLimit: number;
  cells: number;
  cellLimit: number;
};

const newBudget = (): Budget => ({ search: 0, searchLimit: 0, walk: 0, walkLimit: 0, cells: 0, cellLimit: 0 });

export function lineHunks(before: string, after: string, context = CONTEXT): DiffHunk[] {
  if (before === after) return [];
  const pad = Math.max(0, context);
  const lines = lineDiffStrings(before, after, newBudget(), pad);
  if (lines.length === 0) return [];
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
  for (let index = 0; index < lines.length; index += 1) {
    const line = lines[index]!;
    if (line.type !== "context") {
      if (!hunk) {
        hunk = lines.slice(Math.max(0, index - pad), index);
        hunks.push(hunk);
      }
      hunk.push(line);
      since = 0;
      continue;
    }
    since += 1;
    if (!hunk) continue;
    // Context after a change, then a gap wider than two contexts closes the hunk.
    const nextChange = nextChanges[index]!;
    if (since <= pad || (nextChange !== -1 && nextChange - index <= pad)) hunk.push(line);
    else hunk = undefined;
  }
  return hunks;
}

type SplitLines = { parts: string[]; noNewline: boolean };

/** Its lines; `noNewline` marks when the last line has no trailing newline, so adding or dropping one is a change. */
function splitRaw(text: string): SplitLines {
  if (!text) return { parts: [], noNewline: false };
  const ends = text.charCodeAt(text.length - 1) === 10;
  const parts = (ends ? text.slice(0, -1) : text).split("\n");
  return { parts, noNewline: !ends };
}

function toLine(raw: SplitLines, index: number): Line {
  return { text: raw.parts[index]!, noNewline: raw.noNewline && index === raw.parts.length - 1 };
}

function sameAt(a: SplitLines, ai: number, b: SplitLines, bi: number): boolean {
  return (
    a.parts[ai] === b.parts[bi] &&
    (a.noNewline && ai === a.parts.length - 1) === (b.noNewline && bi === b.parts.length - 1)
  );
}

const same = (a: Line, b: Line) => a.text === b.text && a.noNewline === b.noNewline;

function makeDiffLine(type: DiffLine["type"], { text, noNewline }: Line): DiffLine {
  return noNewline ? { type, text, noNewline } : { type, text };
}

/** Steps the snake search spent diffing `before` against `after`, for tests that pin the work bound. */
export function lineDiffWork(before: string, after: string): { search: number; walk: number; cells: number } {
  const budget = newBudget();
  if (before !== after) lineDiffStrings(before, after, budget, 0);
  return { search: budget.search, walk: budget.walk, cells: budget.cells };
}

function lineDiffStrings(before: string, after: string, budget: Budget, keepContext: number): DiffLine[] {
  const aRaw = splitRaw(before);
  const bRaw = splitRaw(after);
  const aLen = aRaw.parts.length;
  const bLen = bRaw.parts.length;
  let start = 0;
  while (start < aLen && start < bLen && sameAt(aRaw, start, bRaw, start)) start += 1;
  let end = 0;
  while (end < aLen - start && end < bLen - start && sameAt(aRaw, aLen - 1 - end, bRaw, bLen - 1 - end)) end += 1;
  const a1 = aLen - end;
  const b1 = bLen - end;
  const n = a1 - start;
  const m = b1 - start;
  if (n === 0 && m === 0) return [];

  const out: DiffLine[] = [];
  const prefixFrom = Math.max(0, start - keepContext);
  for (let i = prefixFrom; i < start; i += 1) out.push(makeDiffLine("context", toLine(aRaw, i)));
  if (n === 0) {
    for (let j = start; j < b1; j += 1) out.push(makeDiffLine("add", toLine(bRaw, j)));
  } else if (m === 0) {
    for (let i = start; i < a1; i += 1) out.push(makeDiffLine("del", toLine(aRaw, i)));
  } else {
    const aMid: Line[] = [];
    for (let i = 0; i < n; i += 1) aMid.push(toLine(aRaw, start + i));
    const bMid: Line[] = [];
    for (let j = 0; j < m; j += 1) bMid.push(toLine(bRaw, start + j));
    budget.cellLimit = (n + 1) * (m + 1) <= MAX_CELLS ? n * m : 0;
    const fallbackSteps =
      budget.cellLimit > 0 ? budget.cellLimit / SEARCH_CELLS_PER_STEP : (n + m) / SEARCH_LINES_PER_STEP;
    budget.searchLimit = Math.min(SEARCH_STEPS, Math.max(SEARCH_MIN, Math.floor(fallbackSteps)));
    budget.walkLimit = WALK_STEPS + WALK_PER_LINE * (n + m);
    const maxStep = Math.min(Math.ceil((n + m) / 2), MAX_HALF_D);
    const bufLen = 2 * maxStep + 3;
    const vf = new Int32Array(bufLen);
    const vb = new Int32Array(bufLen);
    diffRange(aMid, 0, n, bMid, 0, m, vf, vb, maxStep, budget, out);
  }
  const suffixEnd = Math.min(aLen, a1 + keepContext);
  for (let i = a1; i < suffixEnd; i += 1) out.push(makeDiffLine("context", toLine(aRaw, i)));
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
  budget: Budget,
): MiddleSplit | null {
  if (budget.search >= budget.searchLimit || budget.walk >= budget.walkLimit) return null;
  const n = a1 - a0;
  const m = b1 - b0;
  const delta = n - m;
  const odd = (delta & 1) !== 0;
  const limit = Math.min(Math.ceil((n + m) / 2), maxStep);
  const offset = limit + 1;
  vf[offset + 1] = 0;
  vb[offset + 1] = 0;
  // Counted in locals and stored back once: the frontier loop is the hot path.
  let search = budget.search;
  let walk = budget.walk;
  const searchLimit = budget.searchLimit;
  const walkLimit = budget.walkLimit;
  let found: MiddleSplit | null = null;

  frontiers: for (let d = 0; d <= limit; d += 1) {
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
      search += 1;
      walk += ex - sx;
      if (odd) {
        const rk = delta - k;
        if (rk >= -(d - 1) && rk <= d - 1 && ex + vb[offset + rk]! >= n) {
          found = {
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
          break frontiers;
        }
      }
      if (search >= searchLimit || walk >= walkLimit) break frontiers;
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
      search += 1;
      walk += eu - su;
      if (!odd) {
        const fk = delta - rk;
        if (fk >= -d && fk <= d && vf[offset + fk]! + eu >= n) {
          const snakeA = n - eu;
          const snakeLen = eu - su;
          found = {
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
          break frontiers;
        }
      }
      if (search >= searchLimit || walk >= walkLimit) break frontiers;
    }
  }
  budget.search = search;
  budget.walk = walk;
  return found;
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
  budget: Budget,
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
    const split = findMiddleSplit(a, a0, a1, b, b0, b1, vf, vb, maxStep, budget);
    if (split === null) {
      // Spans left unsolved are disjoint, so their tables together never outgrow the whole middle's.
      const cells = (a1 - a0) * (b1 - b0);
      if (budget.cells + cells <= budget.cellLimit) {
        budget.cells += cells;
        lcsRange(a, a0, a1, b, b0, b1, out);
      } else {
        for (let i = a0; i < a1; i += 1) out.push(makeDiffLine("del", a[i]!));
        for (let j = b0; j < b1; j += 1) out.push(makeDiffLine("add", b[j]!));
      }
    } else {
      diffRange(a, a0, a0 + split.leftA, b, b0, b0 + split.leftB, vf, vb, maxStep, budget, out);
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
      diffRange(a, a0 + split.rightA, a1, b, b0 + split.rightB, b1, vf, vb, maxStep, budget, out);
    }
  }

  for (let i = origA1 - suffixLen; i < origA1; i += 1) {
    out.push(makeDiffLine("context", a[i]!));
  }
}

/** The exact O(N*M) LCS of one span, for a span the Myers budget left unsolved. */
function lcsRange(a: Line[], a0: number, a1: number, b: Line[], b0: number, b1: number, out: DiffLine[]): void {
  const x = a.slice(a0, a1);
  const y = b.slice(b0, b1);
  // lcs[i][j]: the common subsequence length of x[i..] and y[j..], one row per line of x.
  const width = y.length + 1;
  const lcs = new Uint32Array((x.length + 1) * width);
  for (let i = x.length - 1; i >= 0; i--)
    for (let j = y.length - 1; j >= 0; j--)
      lcs[i * width + j] = same(x[i]!, y[j]!)
        ? lcs[(i + 1) * width + j + 1]! + 1
        : Math.max(lcs[(i + 1) * width + j]!, lcs[i * width + j + 1]!);
  let i = 0;
  let j = 0;
  while (i < x.length && j < y.length) {
    if (same(x[i]!, y[j]!)) {
      out.push(makeDiffLine("context", x[i]!));
      i += 1;
      j += 1;
    } else if (lcs[(i + 1) * width + j]! >= lcs[i * width + j + 1]!) out.push(makeDiffLine("del", x[i++]!));
    else out.push(makeDiffLine("add", y[j++]!));
  }
  while (i < x.length) out.push(makeDiffLine("del", x[i++]!));
  while (j < y.length) out.push(makeDiffLine("add", y[j++]!));
}
