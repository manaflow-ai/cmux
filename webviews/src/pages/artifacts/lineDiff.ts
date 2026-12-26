// A revision's change to a text file as unified hunks: the common prefix and suffix are trimmed at
// the character level via SIMD substring galloping before splitting any lines, the middle is a
// linear-space Myers O((N+M)D) shortest-edit-script diff directly over split strings (no per-line
// wrapper objects and reusable frontier buffers), and each hunk keeps a few lines of context. One
// work budget covers the whole diff: frontier steps (they grow with the square of the edit count)
// and matched-line steps (see `searchLimit` and `WALK_STEPS`). A span still unsolved when either
// runs out gets the exact LCS table when the whole differing middle fits in `MAX_CELLS` (as it did
// before Myers, so the result is never longer), else shows as removed then added.
import { EMPTY_STRINGS, extractFirstLines, extractLastLines, trimCommonLineSpans } from "../../diffTextTrim";

/** `noNewline`: the file ends on this line with no newline after it, as git's "\\ No newline at end of file". */
export type DiffLine = { type: "context" | "add" | "del"; text: string; noNewline?: boolean };
export type DiffHunk = DiffLine[];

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

/** Reusable module-level forward/reverse frontier buffers (64 KiB fixed total). */
const FRONTIER_BUF_LEN = 2 * MAX_HALF_D + 3;
const sharedVf = new Int32Array(FRONTIER_BUF_LEN);
const sharedVb = new Int32Array(FRONTIER_BUF_LEN);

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

function makeDiffLine(type: DiffLine["type"], text: string, noNewline: boolean): DiffLine {
  return noNewline ? { type, text, noNewline: true } : { type, text };
}

/** Steps the snake search spent diffing `before` against `after`, for tests that pin the work bound. */
export function lineDiffWork(before: string, after: string): { search: number; walk: number; cells: number } {
  const budget = newBudget();
  if (before !== after) lineDiffStrings(before, after, budget, 0);
  return { search: budget.search, walk: budget.walk, cells: budget.cells };
}

function lineDiffStrings(before: string, after: string, budget: Budget, keepContext: number): DiffLine[] {
  if (!before) {
    const ends = after.charCodeAt(after.length - 1) === 10;
    const parts = (ends ? after.slice(0, -1) : after).split("\n");
    const out: DiffLine[] = [];
    const last = parts.length - 1;
    for (let j = 0; j < parts.length; j += 1) out.push(makeDiffLine("add", parts[j]!, !ends && j === last));
    return out;
  }
  if (!after) {
    const ends = before.charCodeAt(before.length - 1) === 10;
    const parts = (ends ? before.slice(0, -1) : before).split("\n");
    const out: DiffLine[] = [];
    const last = parts.length - 1;
    for (let i = 0; i < parts.length; i += 1) out.push(makeDiffLine("del", parts[i]!, !ends && i === last));
    return out;
  }

  const trimmed = trimCommonLineSpans(before, after, true, false);
  if (trimmed.identical) return [];

  const out: DiffLine[] = [];
  if (trimmed.prefixEndChar >= 0 && keepContext > 0) {
    const preCtx = extractLastLines(trimmed.prefixSrc, trimmed.prefixEndChar, keepContext);
    for (let i = 0; i < preCtx.length; i += 1) out.push({ type: "context", text: preCtx[i]! });
  }

  const aMidTexts = trimmed.aHasMid ? before.slice(trimmed.aMidStart, trimmed.aMidEnd).split("\n") : EMPTY_STRINGS;
  const bMidTexts = trimmed.bHasMid ? after.slice(trimmed.bMidStart, trimmed.bMidEnd).split("\n") : EMPTY_STRINGS;
  const n = aMidTexts.length;
  const m = bMidTexts.length;
  const aNoNlIdx = trimmed.aHasMid && trimmed.suffixStartChar < 0 && trimmed.aNoNl ? n - 1 : -1;
  const bNoNlIdx = trimmed.bHasMid && trimmed.suffixStartChar < 0 && trimmed.bNoNl ? m - 1 : -1;

  if (n === 0) {
    for (let j = 0; j < m; j += 1) out.push(makeDiffLine("add", bMidTexts[j]!, j === bNoNlIdx));
  } else if (m === 0) {
    for (let i = 0; i < n; i += 1) out.push(makeDiffLine("del", aMidTexts[i]!, i === aNoNlIdx));
  } else {
    budget.cellLimit = (n + 1) * (m + 1) <= MAX_CELLS ? n * m : 0;
    const fallbackSteps =
      budget.cellLimit > 0 ? budget.cellLimit / SEARCH_CELLS_PER_STEP : (n + m) / SEARCH_LINES_PER_STEP;
    budget.searchLimit = Math.min(SEARCH_STEPS, Math.max(SEARCH_MIN, Math.floor(fallbackSteps)));
    budget.walkLimit = WALK_STEPS + WALK_PER_LINE * (n + m);
    const maxStep = Math.min(Math.ceil((n + m) / 2), MAX_HALF_D);
    diffRange(aMidTexts, aNoNlIdx, 0, n, bMidTexts, bNoNlIdx, 0, m, sharedVf, sharedVb, maxStep, budget, out);
  }

  if (trimmed.suffixStartChar >= 0 && keepContext > 0) {
    const { lines: sufCtx, reachedEnd } = extractFirstLines(before, trimmed.suffixStartChar, trimmed.aEnd, keepContext);
    const lastNoNl = reachedEnd && trimmed.aNoNl;
    const last = sufCtx.length - 1;
    for (let i = 0; i < sufCtx.length; i += 1) {
      out.push(makeDiffLine("context", sufCtx[i]!, lastNoNl && i === last));
    }
  }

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
  leftA: number;
  leftB: number;
  rightA: number;
  rightB: number;
  editBeforeSnake: boolean;
  editType: "del" | "add";
  editIndex: number;
  snakeA: number;
  snakeLen: number;
};

/**
 * Myers (1986) §4b middle-snake search: meets forward and reverse edit frontiers in O((N+M)D)
 * time and O(min(N+M, MAX_HALF_D)) space, returning both the diagonal snake and its adjacent edit
 * step so both recursive subproblems strictly shrink in edit distance.
 */
function findMiddleSplit(
  aTexts: readonly string[],
  aNoNlIdx: number,
  a0: number,
  a1: number,
  bTexts: readonly string[],
  bNoNlIdx: number,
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
  const hasNoNl = (aNoNlIdx >= a0 && aNoNlIdx < a1) || (bNoNlIdx >= b0 && bNoNlIdx < b1);
  let found: MiddleSplit | null = null;

  frontiers: for (let d = 0; d <= limit; d += 1) {
    for (let k = -d; k <= d; k += 2) {
      const goDown = k === -d || (k !== d && vf[offset + k - 1]! < vf[offset + k + 1]!);
      const sx = goDown ? vf[offset + k + 1]! : vf[offset + k - 1]! + 1;
      const sy = sx - k;
      let ex = sx;
      let ey = sy;
      if (!hasNoNl) {
        while (ex < n && ey < m && aTexts[a0 + ex] === bTexts[b0 + ey]) {
          ex += 1;
          ey += 1;
        }
      } else {
        while (
          ex < n &&
          ey < m &&
          aTexts[a0 + ex] === bTexts[b0 + ey] &&
          (a0 + ex === aNoNlIdx) === (b0 + ey === bNoNlIdx)
        ) {
          ex += 1;
          ey += 1;
        }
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

    for (let rk = -d; rk <= d; rk += 2) {
      const goUp = rk === -d || (rk !== d && vb[offset + rk - 1]! < vb[offset + rk + 1]!);
      const su = goUp ? vb[offset + rk + 1]! : vb[offset + rk - 1]! + 1;
      const sv = su - rk;
      let eu = su;
      let ev = sv;
      if (!hasNoNl) {
        while (eu < n && ev < m && aTexts[a1 - 1 - eu] === bTexts[b1 - 1 - ev]) {
          eu += 1;
          ev += 1;
        }
      } else {
        while (
          eu < n &&
          ev < m &&
          aTexts[a1 - 1 - eu] === bTexts[b1 - 1 - ev] &&
          (a1 - 1 - eu === aNoNlIdx) === (b1 - 1 - ev === bNoNlIdx)
        ) {
          eu += 1;
          ev += 1;
        }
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
  aTexts: readonly string[],
  aNoNlIdx: number,
  a0: number,
  a1: number,
  bTexts: readonly string[],
  bNoNlIdx: number,
  b0: number,
  b1: number,
  vf: Int32Array,
  vb: Int32Array,
  maxStep: number,
  budget: Budget,
  out: DiffLine[],
): void {
  let prefixEnd = 0;
  while (
    a0 + prefixEnd < a1 &&
    b0 + prefixEnd < b1 &&
    aTexts[a0 + prefixEnd] === bTexts[b0 + prefixEnd] &&
    (a0 + prefixEnd === aNoNlIdx) === (b0 + prefixEnd === bNoNlIdx)
  ) {
    const idx = a0 + prefixEnd;
    out.push(makeDiffLine("context", aTexts[idx]!, idx === aNoNlIdx));
    prefixEnd += 1;
  }
  a0 += prefixEnd;
  b0 += prefixEnd;

  let suffixLen = 0;
  while (
    a1 - suffixLen > a0 &&
    b1 - suffixLen > b0 &&
    aTexts[a1 - 1 - suffixLen] === bTexts[b1 - 1 - suffixLen] &&
    (a1 - 1 - suffixLen === aNoNlIdx) === (b1 - 1 - suffixLen === bNoNlIdx)
  ) {
    suffixLen += 1;
  }
  const origA1 = a1;
  a1 -= suffixLen;
  b1 -= suffixLen;

  if (a0 === a1) {
    for (let j = b0; j < b1; j += 1) out.push(makeDiffLine("add", bTexts[j]!, j === bNoNlIdx));
  } else if (b0 === b1) {
    for (let i = a0; i < a1; i += 1) out.push(makeDiffLine("del", aTexts[i]!, i === aNoNlIdx));
  } else {
    const split = findMiddleSplit(aTexts, aNoNlIdx, a0, a1, bTexts, bNoNlIdx, b0, b1, vf, vb, maxStep, budget);
    if (split === null) {
      const cells = (a1 - a0) * (b1 - b0);
      if (budget.cells + cells <= budget.cellLimit) {
        budget.cells += cells;
        lcsRange(aTexts, aNoNlIdx, a0, a1, bTexts, bNoNlIdx, b0, b1, out);
      } else {
        for (let i = a0; i < a1; i += 1) out.push(makeDiffLine("del", aTexts[i]!, i === aNoNlIdx));
        for (let j = b0; j < b1; j += 1) out.push(makeDiffLine("add", bTexts[j]!, j === bNoNlIdx));
      }
    } else {
      diffRange(
        aTexts,
        aNoNlIdx,
        a0,
        a0 + split.leftA,
        bTexts,
        bNoNlIdx,
        b0,
        b0 + split.leftB,
        vf,
        vb,
        maxStep,
        budget,
        out,
      );
      if (split.editBeforeSnake) {
        if (split.editType === "del") {
          const idx = a0 + split.editIndex;
          out.push(makeDiffLine("del", aTexts[idx]!, idx === aNoNlIdx));
        } else {
          const idx = b0 + split.editIndex;
          out.push(makeDiffLine("add", bTexts[idx]!, idx === bNoNlIdx));
        }
        for (let s = 0; s < split.snakeLen; s += 1) {
          const idx = a0 + split.snakeA + s;
          out.push(makeDiffLine("context", aTexts[idx]!, idx === aNoNlIdx));
        }
      } else {
        for (let s = 0; s < split.snakeLen; s += 1) {
          const idx = a0 + split.snakeA + s;
          out.push(makeDiffLine("context", aTexts[idx]!, idx === aNoNlIdx));
        }
        if (split.editType === "del") {
          const idx = a0 + split.editIndex;
          out.push(makeDiffLine("del", aTexts[idx]!, idx === aNoNlIdx));
        } else {
          const idx = b0 + split.editIndex;
          out.push(makeDiffLine("add", bTexts[idx]!, idx === bNoNlIdx));
        }
      }
      diffRange(
        aTexts,
        aNoNlIdx,
        a0 + split.rightA,
        a1,
        bTexts,
        bNoNlIdx,
        b0 + split.rightB,
        b1,
        vf,
        vb,
        maxStep,
        budget,
        out,
      );
    }
  }

  for (let i = origA1 - suffixLen; i < origA1; i += 1) {
    out.push(makeDiffLine("context", aTexts[i]!, i === aNoNlIdx));
  }
}

/** The exact O(N*M) LCS of one span, for a span the Myers budget left unsolved.
 *  Interns the span's lines to signed 32-bit IDs once so the O(N*M) DP loop compares integers. */
function lcsRange(
  aTexts: readonly string[],
  aNoNlIdx: number,
  a0: number,
  a1: number,
  bTexts: readonly string[],
  bNoNlIdx: number,
  b0: number,
  b1: number,
  out: DiffLine[],
): void {
  const n = a1 - a0;
  const m = b1 - b0;
  const ids = new Map<string, number>();
  const aIds = new Int32Array(n);
  const bIds = new Int32Array(m);
  let nextId = 1;
  for (let i = 0; i < n; i += 1) {
    const idx = a0 + i;
    const text = aTexts[idx]!;
    let id = ids.get(text);
    if (id === undefined) {
      id = nextId++;
      ids.set(text, id);
    }
    aIds[i] = idx === aNoNlIdx ? -id : id;
  }
  for (let j = 0; j < m; j += 1) {
    const idx = b0 + j;
    const id = ids.get(bTexts[idx]!);
    if (idx === bNoNlIdx) {
      bIds[j] = id === undefined ? -nextId : -id;
    } else {
      bIds[j] = id === undefined ? 0 : id;
    }
  }

  // `lcsRange` only runs when `n * m <= MAX_CELLS` (4,000,000), so `min(n, m) <= 2,000 < 65,535`.
  // Monomorphic `Uint16Array` halves table bandwidth and avoids polymorphic typed-array deopts.
  const width = m + 1;
  const lcs = new Uint16Array((n + 1) * width);
  for (let i = n - 1; i >= 0; i -= 1) {
    const ai = aIds[i];
    const rowOff = i * width;
    const nextRowOff = rowOff + width;
    let right = 0;
    let diag = 0;
    for (let j = m - 1; j >= 0; j -= 1) {
      const down = lcs[nextRowOff + j]!;
      if (ai === bIds[j]) {
        right = diag + 1;
      } else if (down > right) {
        right = down;
      }
      lcs[rowOff + j] = right;
      diag = down;
    }
  }
  let i = 0;
  let j = 0;
  while (i < n && j < m) {
    if (aIds[i] === bIds[j]) {
      const idx = a0 + i;
      out.push(makeDiffLine("context", aTexts[idx]!, idx === aNoNlIdx));
      i += 1;
      j += 1;
    } else if (lcs[(i + 1) * width + j]! >= lcs[i * width + j + 1]!) {
      const idx = a0 + i++;
      out.push(makeDiffLine("del", aTexts[idx]!, idx === aNoNlIdx));
    } else {
      const idx = b0 + j++;
      out.push(makeDiffLine("add", bTexts[idx]!, idx === bNoNlIdx));
    }
  }
  while (i < n) {
    const idx = a0 + i++;
    out.push(makeDiffLine("del", aTexts[idx]!, idx === aNoNlIdx));
  }
  while (j < m) {
    const idx = b0 + j++;
    out.push(makeDiffLine("add", bTexts[idx]!, idx === bNoNlIdx));
  }
}
