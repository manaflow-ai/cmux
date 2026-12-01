// The board's row geometry and row text, apart from BoardPage.tsx so that file exports only
// components (Fast Refresh keeps its state on save: scripts/check-refresh-exports.mjs).
import type { Strings } from "../shared/i18n";
import { isRunning, type BoardRow } from "./model";

/** One row's height in CSS pixels (styles.css `--board-row`). */
export const ROW_HEIGHT = 52;
/** Rows rendered above and below the viewport. */
export const OVERSCAN = 8;

/** The rows a viewport shows: [first, end). */
export function windowOf(scrollTop: number, viewport: number, count: number): [number, number] {
  // A scroll offset past the end (the list just got shorter) shows the last screen.
  const top = Math.max(0, Math.min(scrollTop, count * ROW_HEIGHT - viewport));
  const first = Math.max(0, Math.floor(top / ROW_HEIGHT) - OVERSCAN);
  const end = Math.min(count, Math.ceil((top + viewport) / ROW_HEIGHT) + OVERSCAN);
  return [first, Math.max(first, end)];
}

/** What the machine is doing: its first agent's state and task, else the machine's state. */
export function doingText(row: BoardRow, strings: Strings): string {
  const session = row.sessions[0];
  if (session && isRunning(row.state)) {
    const state = strings.t(`board.session.${session.state}`);
    return session.title ? `${state} · ${session.agent} · ${session.title}` : `${state} · ${session.agent}`;
  }
  if (row.error) return `${strings.t("board.state.failed")} · ${row.error}`;
  return strings.t(`board.state.${row.state}`);
}
