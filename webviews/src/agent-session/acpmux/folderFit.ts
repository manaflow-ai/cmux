/// One listed row's words and what its row draws beside them (a worktree count, a worktree's
/// indent, a private repository's lock glyph), for the menu's width.
export type FitLine = { text: string; kind: "row" | "count" | "worktree" | "lock" };

/// Inserts `(text, kind)` into `widest` (descending by reach, deduplicated, capped at `keep`)
/// without allocating a `FitLine` when it cannot enter the top `keep`.
export function pushWidestLine(widest: FitLine[], text: string, kind: FitLine["kind"], keep = 6): void {
  if (keep <= 0) return;
  const score = text.length + FIT_KIND_LETTERS[kind];
  const len = widest.length;
  if (len === keep) {
    const last = widest[len - 1]!;
    if (score <= last.text.length + FIT_KIND_LETTERS[last.kind]) return;
  }
  let at = len;
  for (let i = 0; i < len; i += 1) {
    const kept = widest[i]!;
    if (kept.kind === kind && kept.text === text) return;
    if (at === len && kept.text.length + FIT_KIND_LETTERS[kept.kind] < score) at = i;
  }
  widest.splice(at, 0, { text, kind });
  if (widest.length > keep) widest.pop();
}

/// The few lines that can be the widest: the longest by their letters, the room beside them counted
/// in letters too. Thousands of folders stay a handful of measured lines.
export function widestLines(lines: readonly FitLine[], keep = 6): FitLine[] {
  // One pass, the kept few in order: no sort of every folder on each render.
  const widest: FitLine[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i]!;
    pushWidestLine(widest, line.text, line.kind, keep);
  }
  return widest;
}

/// About how many letters wide each kind's extra room is (composerLocation.css gives the real widths).
const FIT_KIND_LETTERS: Record<FitLine["kind"], number> = { row: 0, count: 7, worktree: 3, lock: 3 };
