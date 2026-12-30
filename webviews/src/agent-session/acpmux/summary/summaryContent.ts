// Whether the chat's summary has anything to show (the summary column or popover opens only then).
import type { AcpmuxRow } from "../model";
import { chatGallery } from "./chatGallery";
import { RowMemo } from "../../shared/rowMemo";

/// Whether one row puts something in the summary: subagents, a background task, or a tool call
/// the summary lists (an edit, a fetch, a thought, a wakeup or cron job, a background shell, a
/// pull request command).
const SCHEDULED_TOOL_RE = /^(?:ScheduleWakeup|CronCreate)\b/;
const SUMMARY_EXEC_RE = /run_in_background["']?\s*[=:]\s*true|gh\s+pr\s+(?:create|merge|close)/;

function rowShowsInSummary(row: AcpmuxRow): boolean {
  if (row.subagents?.length || row.backgroundTask) return true;
  if (row.kind !== "activity") return false;
  const items = row.items;
  if (!items) return false;
  for (let i = 0; i < items.length; i += 1) {
    const tool = items[i]!.tool;
    if (!tool) continue;
    if (tool.diffs?.length || tool.kind === "fetch" || tool.kind === "think" || tool.background) return true;
    // Wakeups and cron jobs arrive as kind "other", named by their title (the summary's
    // scheduled() list reads them the same way).
    if (tool.status !== "failed" && SCHEDULED_TOOL_RE.test(tool.title)) return true;
    if (tool.kind !== "execute") continue;
    // Claude's raw input arrives as JSON (`"run_in_background":true`).
    if (tool.command && SUMMARY_EXEC_RE.test(tool.command)) return true;
    if (tool.inputSummary && SUMMARY_EXEC_RE.test(tool.inputSummary)) return true;
    if (
      tool.command &&
      tool.inputSummary &&
      (tool.command.includes("gh") || tool.command.includes("run_in_background")) &&
      SUMMARY_EXEC_RE.test(`${tool.command} ${tool.inputSummary}`)
    ) {
      return true;
    }
  }
  return false;
}

/// Each row's answer, kept while the row is the same object. Rows are immutable and a streamed
/// update replaces only the live ones, so a snapshot examines only the rows that changed.
const shown = new RowMemo<AcpmuxRow, boolean>();

/// Whether the summary has content: a row that shows in it, or an item of the chat's gallery.
/// The chat asks on every snapshot; the rows are checked first, from the cache, so the gallery
/// (which reads every row again) runs only for a chat with nothing else to show.
export function chatHasSummaryContent(rows: readonly AcpmuxRow[]): boolean {
  for (const row of rows) {
    let answer = shown.get(row);
    if (answer === undefined) shown.set(row, (answer = rowShowsInSummary(row)));
    if (answer) return true;
  }
  return chatGallery(rows).length > 0;
}
