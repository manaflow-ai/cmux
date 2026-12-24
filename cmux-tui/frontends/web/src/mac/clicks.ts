// Double and triple clicks. A pointer event does not count its clicks, unlike a mouse event.

export interface Clicks {
  /** Milliseconds, of the last press. */
  at: number;
  column: number;
  row: number;
  /** 1 to 3. A fourth click starts again. */
  count: number;
}

const AGAIN_MS = 500;
export const CLICK_UNITS = ["cell", "word", "line"] as const;

export function countClicks(last: Clicks | null, press: Omit<Clicks, "count">): Clicks {
  const again =
    last !== null &&
    press.at - last.at <= AGAIN_MS &&
    press.row === last.row &&
    Math.abs(press.column - last.column) <= 1;
  return { ...press, count: again ? (last.count % CLICK_UNITS.length) + 1 : 1 };
}
