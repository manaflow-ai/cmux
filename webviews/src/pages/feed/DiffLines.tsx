// A whole diff's lines in the Inbox detail, mounting only those near the viewport (the visible-only
// rule): an attachment's diff has no length cap, and each line used to be a mounted row keyed by its
// index. The lines window (TanStack Virtual) against the detail pane that scrolls them, from where
// they start in it (scrollMargin); about one viewport each side mounts, in the flow between two blocks
// standing in for the rest. Rows are memoized on their text, so a scroll draws only the lines it
// brings in. Lines are one height (one line each, cut with an ellipsis), so the first one measured
// sizes all the others.
//
// Copy: the browser copies only mounted text, so a selection across lines that are not mounted copies
// what the diff says instead, one line each as the browser copies these rows; select-all, whose end
// lands in the block standing in for the lines below the window, copies the whole diff. The lines a
// selection starts and ends on stay mounted, however it was made (a drag, Shift-click, Shift and the
// arrows), so a scroll keeps both of its ends; no other line a press once touched stays mounted.
import { memo, useCallback, useRef, type ReactNode } from "react";
import { useVirtualDiffLines, type DiffLinePoint } from "../../ui/useVirtualDiffLines";

/** What a line shows: an empty line holds a space, so it keeps its height. It copies as itself. */
export const shownLine = (line: string) => line || " ";

/** A place in the lines: a line's index and a character in what it shows. */
export type LinePoint = DiffLinePoint;

/** The text of `lines` from `start` to `end` (its char may pass the line's end): the diff's own text,
 *  so an empty line copies as nothing, not the space it shows. A char in an empty line's space is
 *  past its end, and slices nothing. */
export function copiedText(lines: readonly string[], start: LinePoint, end: LinePoint): string {
  const out: string[] = [];
  for (let at = start.line; at <= end.line && at < lines.length; at++)
    out.push(lines[at]!.slice(at === start.line ? start.char : 0, at === end.line ? end.char : undefined));
  return out.join("\n");
}

/** The key of the block below the lines: one element, mounted however far the lines scroll. */
const END = "gap:end";

export function DiffLines({ lines, tone }: { lines: readonly string[]; tone: (line: string) => string | undefined }) {
  const body = useRef<HTMLDivElement>(null);
  const readCopy = useCallback((start: LinePoint, end: LinePoint) => copiedText(lines, start, end), [lines]);
  const { items, totalSize, scrollMargin, measure, onPointerDown } = useVirtualDiffLines({
    body,
    count: lines.length,
    readCopy,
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
      children.push(<span key={key} aria-hidden="true" data-gap={previous + 1} style={{ height }} />);
  };
  for (const { index, start, end } of items) {
    gap(start - reached);
    reached = end;
    previous = index;
    const line = lines[index]!;
    children.push(
      <DiffRow key={index} index={index} line={line} tone={tone(line)} count={lines.length} measure={measure} />,
    );
  }
  gap(Math.max(0, totalSize + scrollMargin - reached), END);

  return (
    // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- not a ul: blocks standing in for unmounted lines sit between the rows
    <div ref={body} className="feed-diff-lines" role="list" onPointerDown={onPointerDown}>
      {children}
    </div>
  );
}

interface RowProps {
  index: number;
  line: string;
  tone: string | undefined;
  /** Every line's count: a screen reader says where in the diff a line is, mounted or not. */
  count: number;
  measure: (node: HTMLElement | null) => void;
}

const DiffRow = memo(function DiffRow({ index, line, tone, count, measure }: RowProps) {
  return (
    <span
      ref={measure}
      data-index={index}
      data-line=""
      className="feed-diff-line"
      data-tone={tone}
      // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role
      role="listitem"
      aria-posinset={index + 1}
      aria-setsize={count}
    >
      {shownLine(line)}
    </span>
  );
});
