// Pretext-free row spacing tokens, static initial height estimates, and group-chat anchor rules.
// Visual rhythm matches cmux's existing design-scale grid tokens (--grid-gap-turn/block/run/footer)
// strictly via CSS padding-bottom on each virtual item — zero JS layout geometry or canvas measurement.
import type { AcpmuxRow } from "../model";
import { SINCE_DIVIDER } from "../model";
import { BACKGROUND_TURN } from "../conversation/backgroundTurns";
import { DATE, NEXT_STEP, RENDER, THINKING, WALKTHROUGH, WORKED, WORKING } from "../conversation/turns";
import { SUBAGENTS } from "../subagents/subagentFold";
import { SUBAGENT_DONE, SUBAGENT_ROW, SUBAGENT_STARTED } from "../subagents/subagentRows";

export type RowGapKind = "none" | "footer" | "run" | "block" | "turn";

function isPromptRow(row: AcpmuxRow): boolean {
  return row.kind === "user" && !row.incoming && !row.received && !row.inboxThread;
}

function isOneLineStatusOrStep(row: AcpmuxRow): boolean {
  return (
    row.kind === "activity" ||
    row.kind === "notice" ||
    row.kind === "compaction" ||
    row.kind === "failover" ||
    row.kind === "moved" ||
    row.kind === "backgroundTask" ||
    row.kind === "sessionStart" ||
    row.kind === "policyUnenforced" ||
    row.kind === WORKED ||
    row.kind === DATE ||
    row.kind === SINCE_DIVIDER ||
    row.kind === BACKGROUND_TURN ||
    row.kind === SUBAGENTS ||
    row.kind === SUBAGENT_ROW ||
    row.kind === SUBAGENT_DONE ||
    row.kind === SUBAGENT_STARTED
  );
}

function isLiveIndicator(row: AcpmuxRow): boolean {
  return row.kind === WORKING || row.kind === THINKING || (row.kind === WORKED && row.turnPhase === "running");
}

function isFooterRow(row: AcpmuxRow): boolean {
  return row.kind === "turnSummary";
}

function isMessageProse(row: AcpmuxRow): boolean {
  return row.kind === "assistant" && (row.text?.length ?? 0) > 0;
}

/** Pure CSS gap token applied as bottom padding after `row` before `next` (mirrors cmux visual rhythm). */
export function rowGapKind(row: AcpmuxRow, next: AcpmuxRow | undefined): RowGapKind {
  if (row.below) return "none";
  if (!next) {
    if (isFooterRow(row)) return "none";
    if (isMessageProse(row)) return "footer";
    return "block";
  }
  if (row.kind === WORKED && next.kind !== "user") return "none";
  if ((isFooterRow(next) || Boolean(next.below)) && (isMessageProse(row) || isOneLineStatusOrStep(row))) {
    return "footer";
  }
  if (isFooterRow(row) && (next.kind === "notice" || next.kind === "backgroundTask" || next.kind === SUBAGENT_DONE)) {
    return "none";
  }
  if (isFooterRow(row) && (next.kind === WORKED || isLiveIndicator(next) || isOneLineStatusOrStep(next))) {
    return "run";
  }
  // Only pure live indicator / below rows use the tighter block gap after a prompt; WORKED keeps the
  // steady turn gap across running -> ended so the header never shifts 8px when a turn completes.
  if (isPromptRow(row) && (next.kind === WORKING || next.kind === THINKING || Boolean(next.below))) return "block";
  if (isPromptRow(row) || isPromptRow(next)) return "turn";
  if (next.kind === WORKED && isOneLineStatusOrStep(row)) return "run";
  if (isOneLineStatusOrStep(row) && isOneLineStatusOrStep(next)) return "none";
  if (isOneLineStatusOrStep(row) && isLiveIndicator(next)) return "run";
  if ((isOneLineStatusOrStep(row) && isMessageProse(next)) || (isMessageProse(row) && isOneLineStatusOrStep(next))) {
    return "run";
  }
  if (row.kind === "editedFiles" || next.kind === "editedFiles") return "run";
  return "block";
}

function estimateProseHeight(text: string | undefined, overhead: number, base: number, max: number): number {
  if (!text) return base;
  let breaks = 0;
  for (let i = 0; i < text.length; i += 1) {
    if (text.charCodeAt(i) === 10) breaks += 1;
  }
  const wrappedLines = Math.ceil(text.length / 72);
  return Math.min(max, Math.max(base, overhead + Math.max(wrappedLines, breaks + 1) * 23));
}

/** Static kind-based first-pass estimate (px) for TanStack Virtual before measureElement reconciles DOM height. */
export function estimateRowHeight(row: AcpmuxRow | undefined): number {
  if (!row) return 64;
  if (isFooterRow(row) || row.below) return 32;
  if (isLiveIndicator(row)) return 36;
  if (isOneLineStatusOrStep(row)) return 36;
  if (isPromptRow(row)) {
    return estimateProseHeight(row.text, 36, 64, 420);
  }
  if (row.kind === "assistant") {
    return estimateProseHeight(row.text, 8, 31, 900);
  }
  if (row.kind === "editedFiles" || row.kind === NEXT_STEP || row.kind === WALKTHROUGH || row.kind === RENDER) {
    return 120;
  }
  if (row.kind === "permission") return 140;
  return 72;
}

/** Role-independent turn/system anchor for shadcn #group-chat anchoring and turn navigation. */
export function isScrollAnchorRow(row: AcpmuxRow): boolean {
  return (
    isPromptRow(row) ||
    row.kind === SINCE_DIVIDER ||
    row.kind === BACKGROUND_TURN ||
    (row.kind === "user" && Boolean(row.incoming || row.inboxThread))
  );
}
