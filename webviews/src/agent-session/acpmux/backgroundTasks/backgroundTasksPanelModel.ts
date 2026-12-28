import { isLive, type BackgroundGroup, type BackgroundTask } from "./backgroundTasks";

/// How many finished tasks a group lists before Show more, and how many more each press adds.
export const FINISHED_PAGE = 8;

export type PanelSection = {
  id: "running" | "finished";
  groups: BackgroundGroup[];
  /// The chat's own commands, each a card of its own at the heading's level (no "This chat" block
  /// around them), as Claude Desktop's panel lists its shells: the running ones under Running, the
  /// ended ones under Finished (Leo, 2026-11-07).
  commands: BackgroundTask[];
};

/// The list under its two headings, as Claude Desktop's panel splits it: "Running N", then
/// "Finished N" (Leo, 2026-11-03, on its "Finished 28"). The groups keep their order
/// (backgroundTasks.ts: running first, oldest first; then ended, latest first); a group that still
/// runs a nested agent is a running one (`isLive`). The chat's own commands (the `commands` group)
/// split by their own state instead. N counts what the heading lists. An empty heading is left out.
/// Estimated row height in CSS px for O(1) virtualized finished rows (matches `--ds-control-primary`).
export const FINISHED_ROW_PX = 32;
/// Small overscan above/below the viewport so expanding keeps mounted rows <= 30 at desktop heights.
export const FINISHED_OVERSCAN = 4;
/// Maximum mounted rows in the virtualized finished viewport window.
export const FINISHED_MAX_WINDOW = 28;
/// How close to the bottom of loaded finished rows to trigger fetching the next daemon page.
export const FINISHED_LOAD_MORE_THRESHOLD = 8;

/// Computes the `[start, end)` window of finished rows to mount for a scroll position and viewport.
export function finishedWindowRange(
  totalLoaded: number,
  scrollTop: number,
  viewportHeight: number,
  sectionOffsetTop = 0,
  focusIndex?: number,
): { start: number; end: number } {
  if (totalLoaded === 0) return { start: 0, end: 0 };
  const relativeScroll = Math.max(0, scrollTop - sectionOffsetTop);
  const viewRows = Math.max(1, Math.ceil(Math.max(200, viewportHeight) / FINISHED_ROW_PX));
  const rawStart = Math.max(0, Math.floor(relativeScroll / FINISHED_ROW_PX) - FINISHED_OVERSCAN);
  const maxSpan = Math.min(FINISHED_MAX_WINDOW, viewRows + FINISHED_OVERSCAN);
  let start = Math.min(rawStart, Math.max(0, totalLoaded - maxSpan));
  let end = Math.min(totalLoaded, start + maxSpan);
  if (focusIndex !== undefined && focusIndex >= 0 && focusIndex < totalLoaded) {
    if (focusIndex < start || focusIndex >= end) {
      start = Math.max(0, focusIndex - Math.floor(maxSpan / 2));
      end = Math.min(totalLoaded, start + maxSpan);
    }
  }
  return { start, end };
}

export function panelSections(groups: readonly BackgroundGroup[], omittedFinished = 0): PanelSection[] {
  const runningGroups: BackgroundGroup[] = [];
  const finishedGroups: BackgroundGroup[] = [];
  const runningCommands: BackgroundTask[] = [];
  const finishedCommands: BackgroundTask[] = [];
  for (let i = 0; i < groups.length; i += 1) {
    const group = groups[i]!;
    if (group.kind === "commands") {
      for (let j = 0; j < group.running.length; j += 1) runningCommands.push(group.running[j]!);
      for (let j = 0; j < group.finished.length; j += 1) finishedCommands.push(group.finished[j]!);
    } else if (isLive(group)) {
      runningGroups.push(group);
    } else {
      finishedGroups.push(group);
    }
  }
  const sections: PanelSection[] = [];
  if (runningGroups.length + runningCommands.length > 0) {
    sections.push({ id: "running", groups: runningGroups, commands: runningCommands });
  }
  if (finishedGroups.length + finishedCommands.length + omittedFinished > 0) {
    sections.push({ id: "finished", groups: finishedGroups, commands: finishedCommands });
  }
  return sections;
}
