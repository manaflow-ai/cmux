// A revision's change as unified lines, mounting only the lines near the viewport (the visible-only
// rule): a first revision of a long file is every line added, and each one used to be a mounted row.
// The lines window (TanStack Virtual) against the history pane that scrolls them, from where they
// start in it (scrollMargin); about one viewport each side mounts, in the flow between two blocks
// standing in for the rest. Rows are memoized on their line, so a scroll draws only the lines it
// brings in. Lines are one height each (the hunk's dashed rule is drawn over its first line, not
// added to it), so the first one measured sizes all the others.
//
// Copy: the browser copies only mounted text, so a selection across lines that are not mounted copies
// what the model says instead, as the browser would have (sign, text, the no-newline note, one line
// each); select-all, whose end lands in the block standing in for the lines below the window, copies
// the whole change. The lines a selection starts and ends on stay mounted, however it was made (a
// drag, Shift-click, Shift and the arrows), so a scroll keeps both of its ends; no other line a
// press once touched stays mounted.
import { memo, useCallback, useRef, type ReactNode } from "react";
import { useVirtualDiffLines, type DiffLinePoint } from "../../ui/useVirtualDiffLines";
import type { DiffHunk, DiffLine } from "./lineDiff";

/** One diff's lines, flattened once: which ones open a hunk, and the widest line in characters. */
export interface DiffModel {
  lines: DiffLine[];
  /** 1 where a line opens a hunk after the first. */
  hunkStarts: Uint8Array;
  /** The widest line's characters (a tab counts as 8), so the box scrolls sideways the same at any scroll. */
  widest: number;
}

export function diffModel(hunks: readonly DiffHunk[]): DiffModel {
  const lines: DiffLine[] = [];
  const starts: number[] = [];
  let widest = 0;
  for (const hunk of hunks) {
    if (lines.length) starts.push(lines.length);
    for (const line of hunk) {
      lines.push(line);
      let width = line.text.length;
      for (let at = line.text.indexOf("\t"); at >= 0; at = line.text.indexOf("\t", at + 1)) width += 7;
      if (width > widest) widest = width;
    }
  }
  const hunkStarts = new Uint8Array(lines.length);
  for (const start of starts) hunkStarts[start] = 1;
  return { lines, hunkStarts, widest };
}

const signOf = (line: DiffLine) => (line.type === "add" ? "+" : line.type === "del" ? "-" : " ");

/** What a line copies as: what the browser copies from its row. */
const copiedLine = (line: DiffLine, noNewline: string) => signOf(line) + line.text + (line.noNewline ? noNewline : "");

/** A place in the lines: a line's index and a character in what it copies as. */
export type DiffPoint = DiffLinePoint;

/** The text of `lines` from `start` to `end` (its char may pass the line's end), as the browser copies rows. */
export function copiedText(lines: readonly DiffLine[], noNewline: string, start: DiffPoint, end: DiffPoint): string {
  const out: string[] = [];
  for (let at = start.line; at <= end.line && at < lines.length; at++) {
    const text = copiedLine(lines[at]!, noNewline);
    out.push(text.slice(at === start.line ? start.char : 0, at === end.line ? end.char : undefined));
  }
  return out.join("\n");
}

/** The key of the block below the lines: one element, mounted however far the lines scroll. */
const END = "gap:end";

export function DiffLines({ model, noNewline }: { model: DiffModel; noNewline: string }) {
  const { lines, hunkStarts } = model;
  const box = useRef<HTMLDivElement>(null);
  const body = useRef<HTMLDivElement>(null);
  const readCopy = useCallback(
    (start: DiffPoint, end: DiffPoint) => copiedText(lines, noNewline, start, end),
    [lines, noNewline],
  );
  const { items, totalSize, scrollMargin, measure, onPointerDown } = useVirtualDiffLines({
    body,
    count: lines.length,
    readCopy,
    scrollFrom: box,
    cloneCopyRange: true,
  });

  // A block of the lines' height stands in for each run of lines not mounted: `data-gap` is its first
  // line. Each is keyed by the line before it, so the top one stays the same element as lines scroll;
  // the bottom one is keyed as the end and stays mounted, at no height once the last line is, so a
  // select-all ending in it keeps its end there through any scroll (a new element, or none, would
  // move that end out, to the last line mounted then).
  const children: ReactNode[] = [];
  let reached = scrollMargin;
  let previous = -1;
  const gap = (height: number, key = `gap:${previous}`) => {
    if (height > 0 || key === END)
      children.push(<div key={key} aria-hidden="true" data-gap={previous + 1} style={{ height }} />);
  };
  for (const { index, start, end } of items) {
    gap(start - reached);
    reached = end;
    previous = index;
    children.push(
      <DiffRow
        key={index}
        index={index}
        line={lines[index]!}
        hunkStart={hunkStarts[index] === 1}
        count={lines.length}
        noNewline={noNewline}
        measure={measure}
      />,
    );
  }
  gap(Math.max(0, totalSize + scrollMargin - reached), END);

  return (
    <div ref={box} className="artifacts-diff selectable" onPointerDown={onPointerDown}>
      {/* Not an ol: the blocks standing in for unmounted lines sit between the rows, and an li's copy
          text differs by engine. */}
      <div
        ref={body}
        className="artifacts-diff-lines"
        // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role
        role="list"
        style={{ minWidth: `calc(${model.widest + 2}ch + 2 * var(--ds-space-2))` }}
      >
        {children}
      </div>
    </div>
  );
}

interface RowProps {
  index: number;
  line: DiffLine;
  hunkStart: boolean;
  /** Every line's count: a screen reader says where in the change a line is, mounted or not. */
  count: number;
  noNewline: string;
  measure: (node: HTMLElement | null) => void;
}

const DiffRow = memo(function DiffRow({ index, line, hunkStart, count, noNewline, measure }: RowProps) {
  return (
    <div
      ref={measure}
      data-index={index}
      data-line=""
      // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role
      role="listitem"
      aria-posinset={index + 1}
      aria-setsize={count}
      className={`artifacts-line is-${line.type}${hunkStart ? " is-hunk-start" : ""}`}
    >
      <span className="artifacts-sign" aria-hidden="true">
        {signOf(line)}
      </span>
      {line.text}
      {line.noNewline ? <span className="artifacts-no-newline">{noNewline}</span> : null}
    </div>
  );
});
