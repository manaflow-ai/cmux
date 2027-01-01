// A turn in the transcript: prompt, "Worked for 15s" disclosure (commentary and tool calls), final answer, edited files, footer.
// A pure pass over the client's rows (direct.ts, event order), so the virtualized transcript keeps one row per entry. After the prototype's derive.ts (`deriveTurn`, `formatDuration`).
//
// Stop-gap seam: acpmux owns turn structure (acp-ui.md, OWNERSHIP-PRINCIPLES.md). Once it serves turn-structured rows (`acp.view.subscribe`, `_acpmux/view`), `turnView` maps them field-for-field and nothing else changes.
import {
  isLineRow,
  pathKey,
  SINCE_DIVIDER,
  TURN_RETRY,
  type AcpmuxActivity,
  type AcpmuxFileDiff,
  type AcpmuxRow,
  onlyQuietThoughts,
  sentByPerson,
} from "../model";
import type { Folds } from "./viewFolds";
import { continuesTurn, opensTurn } from "../turnStart";
import { RowMemo } from "../../shared/rowMemo";
import { AFTER_SEND, findRowIndex } from "./chatFind";
import { cutLongRuns } from "./runParts";
import { keptPrefix, keptSuffix, PrefixFilter, noteKeptPrefix, noteKeptSuffix } from "./prefixFlatMap";
import { renderCall } from "./renderCall";
import { compactShortTurnsOn } from "./compactShortTurns";
import { hasTimestamp, showsTimestamp, type TurnTimes } from "./timestamps";
import { isRunGroup, isSubagentGroup, WORKFLOW_CARD, SUBAGENT_DONE, SUBAGENT_STARTED } from "../subagents/subagentRows";
import { STARTED_SESSIONS } from "../started/startedSessions";
import type { LiveWait } from "./liveWait";
import { PLAN_BUILD_KIND } from "../planBuild/planBuild";
import { QUESTION_RECORD } from "../question/record";
import {
  answerOf,
  chosenAnswer,
  nextStepAsk,
  pickedAnswer,
  type NextStepAsk,
  decisionIds,
  decisionOf,
} from "./nextStepAsk";
import { lastWrapUp, withoutWrapUp, execWrapUp, isWrapUp, wrapUpAsk } from "./wrapUp";
import { lastWalkthrough } from "./walkthroughModel";
import type { Translate } from "../i18n";
import { editedPaths, isBareShellName, toolLabel } from "../toolPaths";
import { commandLine, commandSaid, scriptNoun } from "./commandActions";
import { awaitsPermission, isDraftCall, isRunning, toolGroups, countsFailed } from "./toolGroups";
import { toolRunPhrases } from "./toolRunSummary";
import { acpmuxMcpSends } from "./acpmuxMcpSends";
import { acpmuxSendCalls } from "./acpmuxSends";
import { subsessionCall } from "./subsessionCalls";
import { experimentArm } from "../../../experiments/experiment";
import { finishedTaskLook } from "./taskLine.experiment";
import { liveTurnWork } from "./liveTurnWork.experiment";
import { turnFoldReplies } from "./turnFoldReplies.experiment";
import { liveTurnClock } from "./liveTurnClock.experiment";
import { turnFoldSteered } from "./turnFoldSteered.experiment";
import { waitingMessagesOrder } from "./waitingMessagesOrder.experiment";
import { workedLine } from "./workedLine.experiment";
import { workedForMessages } from "./workedForMessages.experiment";
import { bareWorkedTurns } from "./bareWorkedTurns.experiment";
import { inboxCounts } from "./inboxNotice";
import { startedTasks, startsTask, TASK_LINE } from "./taskLines";
import { isWaitingMessage } from "./pendingMessages";
import { appendLaneNotice } from "./laneNoticeBatches";
import { agentMessage } from "./agentMessages";
import { turnCopyParts, turnCopySaid, turnCallParts } from "./turnCopy";
import { turnEndActions } from "./turnEndActions.experiment";
import { turnWork, wallSpan } from "./waterfallSpans";
import { isVisiblyEmptyMessage, isVisiblyEmptyText } from "./visibleMessage";
import { agentCall } from "./agentCalls";
import { hidesEveryCall } from "./mcpPresentation";
import { hasThoughtHeading, isThought, isQuietThought, thoughtDuration } from "./thoughts";
import {
  BACKGROUND_TURN,
  backgroundTurnRowId,
  foldBackgroundTurns,
  foldedBackgroundIds,
  hiddenInBackground,
  openBackgroundTurns,
  endsDrawingRows,
  foldedWithoutWork,
} from "./backgroundTurns";
import {
  foldMessageRuns,
  messageRunFoldFor,
  messageRunRevealKey,
  messageRunRowId,
  openMessageRuns,
} from "./messageRuns";
import {
  backgroundRunFoldFor,
  backgroundRunRowId,
  foldBackgroundRuns,
  openBackgroundRuns,
  harnessWork,
} from "./backgroundRuns";
import { turnFoldStyle, type TurnFoldStyle, CLAUDE_IN_PLACE } from "./turnFoldStyle";
import { resendsAttachments } from "../inlinePrompt";
import { answerClaim, askKey, CLAIM_SLACK_MS } from "./waitingAskStore";
import { canonicalCall } from "../toolNames";
import { currentLanguage, translatorFor } from "../i18n";
import { writeCall } from "./writeLabelModel";
import { oneRowPerCall } from "./oneRowPerCall.experiment";
import { MEMORY_OFFER } from "./memoryInbox";
import { PRESET_APPROVAL } from "./presetApproval";
import { githubConnectNeed } from "./githubConnect";
import {
  captureLiveTurnIncrement,
  continuationStart,
  liveClock,
  tryApplyLiveTurnIncrement,
  type LiveTurnIncrement,
} from "./liveTurnIncremental";
export { continuationStart, liveClock };

/// Row added by this pass: the "Worked for" disclosure of the turn opened by `turnId`.
export const WORKED = "worked";
/// A stopped turn opens by default; this stored choice records the reader closing it.
export const CLOSED_TURN_FOLD = "closed:";
/// Row added by this pass: the timestamp line over a turn (timestamps.ts).
export const DATE = "date";
/// Rows for the running turn: "Thinking" until output, then a ticking "Working for 42s" line, where "Worked for" lands at the end.
export const THINKING = "thinking";
/// The last turn's Thinking line keeps one id from send to first output, so it keeps its place when acpmux echoes the prompt under a new id (cx-ncc.58).
/// The running turn's line, its last row until the turn ends (turnEndFold.ts).
export const LIVE_THINKING = `${THINKING}-live`;
/// Frame of a running turn's line (model.ts `rowFrameKey`): one per prompt, from the prompt's acpmux id (same before and after the echo rename), so the line keeps its element through the turn.
/// A single shared frame carried a /compact's "Compacting conversation" line over as the queued prompt's "Thinking" line, shifting a row of layout (snappy-bench mid_compaction).
export function liveLineFrame(prompt: AcpmuxRow): string {
  const id = prompt.promptId ?? (prompt.id.startsWith("local-") ? prompt.id.slice("local-".length) : prompt.id);
  return `${LIVE_THINKING}:${id}`;
}
/// The older live line at a running turn's bottom (`below`, WorkingFor.tsx). The turn's header is a running-phase WORKED row (`turnHeaderId`), never this kind.
export const WORKING = "working";
/// Row per completed render call (renderCall.ts), above its answer: the render card with the call as its item.
export const RENDER = "render";
/// Row for an ended turn whose answer ends on one tagged ask (nextStepAsk.ts): a card with buttons (NextStepCard.tsx) under the answer, which drops the ask's lines. `nextStep` carries the ask; `settleNextSteps` adds a later prompt's pick or folds it when a later card takes over.
export const NEXT_STEP = "nextStep";
/// Row for an ended turn that ran a browser walkthrough (walkthroughModel.ts, `verifyFlow`): the last one as a pass/fail screenshot strip (Walkthrough.tsx) under the answer, before any next-step card. `walkthrough` carries the steps.
export const WALKTHROUGH = "walkthrough";
/// Id prefix of the footer `supersededFooters` adds where the person came in mid-turn: before a steer, or at the end of a turn a new prompt opened over.
export const SUPERSEDED = "superseded";
/// Activity rows inside an open disclosure are copies under this suffix, so the post-answer edited-files card keeps the original id.
const FOLDED = ":fold";

/// "1m 16s", "42s", "1h 3m"; zero units dropped, under a second is "0s".
export function formatDuration(ms: number): string {
  const total = Math.floor(ms / 1000);
  if (total <= 0) return "0s";
  const h = Math.floor(total / 3600);
  const m = Math.floor((total % 3600) / 60);
  const s = total % 60;
  return [h && `${h}h`, m && `${m}m`, s && `${s}s`].filter(Boolean).join(" ");
}

/// A turn's time on its "Worked for" / "Working for" line: `formatDuration`, so a turn under a second
/// reads "0s" (Leo, 2026-11-27: "let's do not <1 but 0s and revert that situatoin", reverting
/// #56185's "<1s"). The running line still reads "Working for 0s" from its first frame, so its words
/// keep one shape from the prompt to "Worked for", and a quick turn keeps its fold.
export function turnSpan(ms: number): string {
  return formatDuration(ms);
}

/// A finished span's time: "856ms" under a second, else `formatDuration`; undefined when start and end were stamped together (measured nothing), so no row reads a floored "0s" (Leo, 2026-11-05: "it always only shows 0s?").
export function spanDuration(t: Translate, ms: number): string | undefined {
  if (!(ms > 0)) return undefined;
  return ms < 1000 ? t("duration.ms", { n: Math.round(ms) }) : formatDuration(ms);
}

export const toolCalls = (t: Translate, count = 0) => t("turn.toolCalls", { n: count });

/// How a turn's time reads by how it ended: a turn killed by an API error (429, capacity refusal) says so, never "Worked for" (a coordinator looped on 429s for hours and every dead turn read as work). `turnTimeKey` is the same choice for labels that draw the time themselves (TurnRows.tsx WorkedLabel's TimedLabel).
export function turnTimeKey(row: AcpmuxRow): TurnTimeKey {
  // A turn a daemon restart cut off is settled failed (`outcome_unknown`) and goes on by itself.
  if (row.stopCause === "restart") return "turn.interruptedByRestart";
  if (row.status === "failed" || row.status === "error") return "turn.failedAfter";
  if (row.status === "cancelled" || row.status === "interrupted") return stoppedKey(row.stopCause);
  return "turn.worked";
}

export type TurnTimeKey =
  | "turn.failedAfter"
  | "turn.stopped"
  | "turn.stoppedAfter"
  | "turn.interruptedByRestart"
  | "turn.interruptedByQuit"
  | "turn.interruptedByMove"
  | "turn.interruptedByMessage"
  | "turn.worked";

/// A stopped turn's words by what stopped it (`stopCause`, hub/stop_cause.rs). "You stopped after"
/// only for the person's own Stop or Esc (Leo, 2026-12-08: "it shouldnt really say "you stopped""):
/// a restart, a quit, a move or a message says so, and another agent's Stop, a stall, the agent's own
/// end or an older record that names none reads "Stopped after".
export function stoppedKey(cause: string | undefined): TurnTimeKey {
  switch (cause) {
    case "person":
      return "turn.stopped";
    case "restart":
      return "turn.interruptedByRestart";
    case "quit":
      return "turn.interruptedByQuit";
    case "moved":
      return "turn.interruptedByMove";
    case "message":
      return "turn.interruptedByMessage";
    default:
      return "turn.stoppedAfter";
  }
}

const turnTimeLabel = (t: Translate, row: AcpmuxRow, time: string) => t(turnTimeKey(row), { time });

/// The disclosure label: "Worked for 1m 16s", "Failed after 40s", "You stopped after 40s", or "34 previous messages" for a Codex fold mixing messages with work (`foldMixesMessages`). No tool-call count with a time; with no time it counts calls; with neither, nothing, never "0 tool calls" (cmux#54927: "this 0 tool calls thing is a tad bit weird").
export function workedLabel(t: Translate, row: AcpmuxRow): string {
  if (row.previous !== undefined)
    return row.previous === 1 ? t("turn.previous.one") : t("turn.previous.other", { n: row.previous });
  if (row.durationMs === undefined) {
    const messages = workedMessagesText(t, row);
    if (row.toolCount) return toolCalls(t, row.toolCount) + messages;
    return messages.slice(t("toolRun.separator").length);
  }
  const time = turnSpan(row.durationMs);
  return turnTimeLabel(t, row, time) + workedCallsText(t, row) + workedMessagesText(t, row);
}

/// " · 14 tool calls" after a finished turn's time when its family counts them (`workedCalls`), else "".
export function workedCallsText(t: Translate, row: AcpmuxRow): string {
  return row.workedCalls ? t("turn.workedCalls", { calls: toolCalls(t, row.workedCalls) }) : "";
}

/// Settings > Advanced > Experiments switch (`experiments.foldSummaryCounts`, off by default) making a closed "Worked for" say what it hides: "Worked for 36s · ran 4 commands, edited 2 files". Off, time alone.
export const FOLD_COUNTS_SWITCH = "foldSummaryCounts";

/// What a "Worked for" hides (`foldCalls`), as tool-run phrases (toolRunSummary.ts `toolRunPhrases`, lower case, first-done order) joined by the runs' separator, plus the failed-call count (FailedCount.tsx). Undefined when no call is hidden.
export function workedCountsText(t: Translate, row: AcpmuxRow): { text: string; failed: number } | undefined {
  const calls = row.foldCalls;
  if (!calls?.length) return undefined;
  const phrases = toolRunPhrases(t, calls);
  if (!phrases.length) return undefined;
  const failed = calls.filter((item) => countsFailed(item.tool!)).length;
  return { text: phrases.join(t("toolRun.separator")), failed };
}

/// ", sent a message, received 2 messages" after a "Worked for" naming the agent messages it folds (`workedMessages`, workedForMessages.experiment.ts `messages` arm), else "".
export function workedMessagesText(t: Translate, row: AcpmuxRow): string {
  const counts = row.workedMessages;
  if (!counts) return "";
  const phrases = [
    ...(counts.sent
      ? [counts.sent === 1 ? t("messageRun.sent.one") : t("messageRun.sent.other", { n: counts.sent })]
      : []),
    ...(counts.received
      ? [counts.received === 1 ? t("messageRun.received.one") : t("messageRun.received.other", { n: counts.received })]
      : []),
  ];
  return phrases.map((phrase) => t("toolRun.separator") + phrase).join("");
}

/// A turn summary for a turn stopped (Stop, Esc, interruption) and not continued under a prompt sent now (`continued`).
/// A turn that ended on an error (its card, TurnRows.tsx TurnFailure).
export const isFailed = (row: AcpmuxRow) =>
  row.kind === "turnSummary" && (row.status === "failed" || row.status === "error");

export const isStopped = (row: AcpmuxRow) =>
  row.kind === "turnSummary" && (row.status === "cancelled" || row.status === "interrupted") && !row.continued;

/// What a turn's footer says before its buttons, or nothing: a turn whose work folds under "Worked
/// for" says it there, and a turn under a second says nothing, since "Worked for 0s" is no news
/// (Leo, 2026-10-21: "IF WE 0 SECONDS THEN IT DOESNT NEED TO TAKE UP SPACE"). A stopped turn still
/// says it stopped, and a footer without timing (history paged in mid-turn) its count.
export function footerLabel(t: Translate, row: AcpmuxRow): string | undefined {
  return (footerSays(row) && workedLabel(t, row)) || undefined;
}
const footerSays = (row: AcpmuxRow) =>
  !row.folded &&
  (row.previous !== undefined || row.durationMs === undefined || row.durationMs >= 1000 || row.status === "cancelled");

/// A footer with nothing at rest and only hover controls (Pin, Fork, time): no answer to copy or read aloud, and the turn did not fail. A stopped turn resumes from the composer.
/// Its "Worked for" label is the time's tooltip (TurnRows.tsx TurnFooter), so it takes no line (conversation.css `.cv-turn-actions--empty`, model.ts fallbackRowHeight); on hover its controls show over the turn gap, so nothing moves.
///
/// A finished turn that spoke then ended on work, with no reply after its last call, is not empty, prompt after it or not: its Copy row (whole turn, turnCopy.ts) stays, as ChatGPT's does (Leo, 2026-11-02: "the latest copy buttons auto showing when the turn is done like chatgpt"). Keeping it only for the chat's last turn (`retryable`) made the row vanish and the transcript jump when the next prompt went; a turn paged in without its prompt drew none (Leo, 2026-11-14: "the copy sometimes disappears entirely? which causes big shifts. it happens often when scrolling up and stuff loads"). A turn of only calls is not empty either: its row copies them (turnCopy.ts) (G04: it ended on a bare "Worked for", no Copy or done mark). An empty footer never carries Retry; the prompt keeps it (`retryPlacement`).
///
/// A failed turn whose error card expired (`recovered`: the chat went on and a later turn finished)
/// is history: its footer is no longer the failure's always-shown line. One that gave no answer takes
/// no line, its Copy (the tool lines), Fork and Pin over the gap on hover, so no Fork is left standing
/// where the card was (Leo, 2026-12-01, ask-0242614a7c: "the space reserved for them and the fork
/// buttons shold also leav eif they expired").
export const isEmptyFooter = (row: AcpmuxRow) =>
  row.kind === "turnSummary" &&
  // The turn that just ended keeps the live line's slot until it is off screen (turnEndKeep.ts).
  row.turnEndKept !== true &&
  !row.text &&
  !row.githubConnect &&
  (failureExpired(row) || (row.status !== "failed" && row.status !== "error" && !endsOnWork(row)));

/// A failed turn whose card is gone for good (markRecovered): it draws as history, not a live failure.
const failureExpired = (row: AcpmuxRow) =>
  (row.status === "failed" || row.status === "error") && row.recovered === true;

/// The footer offering the person's last prompt again (TurnRows.tsx TurnFooter's Retry): the chat's last turn, or the last prompt-opened turn when later turns came from a notice or reminder (`retryTarget`). transcriptGrid.ts rowMark and model.ts isBlankFooter repeat it inline.
/// An attachment-only prompt's footer has an empty `prompt` (attachments resend via `retryRowId`), so a defined `prompt` is what offers it.
export const offersRetry = (row: AcpmuxRow) =>
  row.retryTarget === true && row.prompt !== undefined && Boolean(row.retryRowId);

/// A prompt row that drew its own Retry on base, before Retry moved to the reply footer (cmux#34779), unchanged: the row UserBubble draws (own prompt: no `incoming`, not a `received` result; App.tsx's registry draws those as message cards), with its footer (not `failed`), not `pending`/sending, with text to send (`resend`, else `text`) or attachments that can all go again (``resendsAttachments``, PromptRetry's `hasAttachment`). Whether the chat can send and the reader may act are ``retryPlacement``'s. Only which row draws Retry moved.
export const isRetryablePrompt = (row: AcpmuxRow) =>
  row.kind === "user" &&
  !row.incoming &&
  row.received === undefined &&
  !row.failed &&
  !row.pending &&
  row.delivery?.state !== "sending" &&
  (Boolean(row.resend ?? row.text) || resendsAttachments(row));

/// The chat's one Retry (cmux#34779): the last prompt that would have drawn its own Retry on base (``isRetryablePrompt``, `promptId`), and its turn's footer when that footer draws Retry (`footerId`). Read by ``retryPlacement``. A steer's footer resends the turn's opener, not the steer, so a steer keeps Retry under its bubble (held while it waits).
export type RetryTarget = { promptId?: string; footerId?: string };
export const NO_RETRY_TARGET: RetryTarget = {};

export function retryTargetIn(rows: readonly AcpmuxRow[]): RetryTarget {
  for (let at = rows.length - 1; at >= 0; at -= 1) {
    const row = rows[at]!;
    if (!isRetryablePrompt(row)) continue;
    // Its footer is the first summary after it. With none (history without a turn result, or still running) the scan reaches the next turn's summary, which resends another prompt: then the prompt keeps Retry.
    for (let next = at + 1; next < rows.length; next += 1) {
      const footer = rows[next]!;
      if (footer.kind !== "turnSummary") continue;
      return offersRetry(footer) && footer.retryRowId === row.id && !isEmptyFooter(footer)
        ? { promptId: row.id, footerId: footer.id }
        : { promptId: row.id };
    }
    return { promptId: row.id };
  }
  return NO_RETRY_TARGET;
}

/// One `retryTargetIn` scan, kept for the next snapshot's (`retryScanOf`): the rows read, the index of their last retryable prompt (-1: none) and of the first turn summary after it (-1: none).
export type RetryScan = {
  readonly rows: readonly AcpmuxRow[];
  readonly prompt: number;
  readonly footer: number;
  readonly target: RetryTarget;
};

function retryScanFrom(rows: readonly AcpmuxRow[], prompt: number, footer: number, last?: RetryScan): RetryScan {
  let target = NO_RETRY_TARGET;
  if (prompt >= 0) {
    const row = rows[prompt]!;
    const summary = footer >= 0 ? rows[footer]! : undefined;
    const footerId =
      summary && offersRetry(summary) && summary.retryRowId === row.id && !isEmptyFooter(summary)
        ? summary.id
        : undefined;
    // Same ids return the last target, so keyed consumers see no change.
    target =
      last && last.target.promptId === row.id && last.target.footerId === footerId
        ? last.target
        : footerId
          ? { promptId: row.id, footerId }
          : { promptId: row.id };
  }
  return { rows, prompt, footer, target };
}

const firstSummaryFrom = (rows: readonly AcpmuxRow[], from: number) => {
  for (let at = from; at < rows.length; at += 1) if (rows[at]!.kind === "turnSummary") return at;
  return -1;
};

/// `retryTargetIn(rows)` (oracle: test/retry-target-scan.test.ts), reading only rows after those `rows` kept of `last.rows` (prefixFlatMap.ts `keptPrefix`). `retryTargetIn` ran on every rows change, streamed tokens too, and walked the whole chat when nothing was retryable (another agent's chat, long work after the prompt): 0.6 ms at 100k rows, 5 to 10 ms at 1M, per frame. Now a token costs only the changed rows. Only an edit removing the last retryable prompt walks back from the change.
export function retryScanOf(rows: readonly AcpmuxRow[], last?: RetryScan): RetryScan {
  if (last && last.rows === rows) return last;
  const kept = last ? keptPrefix(last.rows, rows) : 0;
  if (last && kept === 0) {
    const suffix = keptSuffix(last.rows, rows);
    const delta = rows.length - last.rows.length;
    if (suffix > 0 && delta > 0) {
      const prevSuffixStart = last.rows.length - suffix;
      if (last.prompt >= prevSuffixStart) {
        const nextPrompt = last.prompt + delta;
        const nextFooter = last.footer >= prevSuffixStart ? last.footer + delta : -1;
        return retryScanFrom(rows, nextPrompt, nextFooter, last);
      }
      if (last.prompt < 0) {
        const prependEnd = rows.length - suffix;
        for (let at = prependEnd - 1; at >= 0; at -= 1)
          if (isRetryablePrompt(rows[at]!)) return retryScanFrom(rows, at, firstSummaryFrom(rows, at + 1), last);
        return retryScanFrom(rows, -1, -1, last);
      }
    }
  }
  // A retryable prompt in the new rows is the last one; its footer is past it too.
  for (let at = rows.length - 1; at >= kept; at -= 1)
    if (isRetryablePrompt(rows[at]!)) return retryScanFrom(rows, at, firstSummaryFrom(rows, at + 1), last);
  if (!last || last.prompt >= kept) {
    // No prior scan, or its prompt was in the changed rows: walk back from the change.
    for (let at = kept - 1; at >= 0; at -= 1)
      if (isRetryablePrompt(rows[at]!)) return retryScanFrom(rows, at, firstSummaryFrom(rows, at + 1), last);
    return retryScanFrom(rows, -1, -1, last);
  }
  // The last scan's prompt is kept and still last. Its footer is the same row while kept; else no summary lies between the prompt and the kept end, so it is the first after.
  if (last.prompt < 0) return retryScanFrom(rows, -1, -1, last);
  const footer = last.footer >= 0 && last.footer < kept ? last.footer : firstSummaryFrom(rows, kept);
  return retryScanFrom(rows, last.prompt, footer, last);
}

/// Where the transcript draws its one Retry: on the reply footer when it shows and offers it (last prompt's turn ended with a footer that has something at rest, or failed), else under the prompt, as before Retry moved to the footer, so it never vanishes (tool-call-only turn with an empty footer; history with no turn result; a running turn). Nowhere when the reader may not act (read only) or the chat cannot send (no `retry`, e.g. disconnected). The Messages view, with no footer for a turn that ended well, keeps Retry under its prompts.
export type RetryPlace = "footer" | "prompt" | "none";
export function retryPlacement(
  target: RetryTarget,
  ctx: { canRetry: boolean; readOnly: boolean; messages: boolean },
): RetryPlace {
  if (!target.promptId || !ctx.canRetry || ctx.readOnly) return "none";
  if (ctx.messages || !target.footerId) return "prompt";
  return "footer";
}

/// The turn whose footer may offer Retry: the last prompt-opened turn that would have drawn its own Retry on base (``isRetryablePrompt``), whatever came after (notice, reminder, other agent's or task-result turn), since that prompt kept Retry under it before the move (cmux#34779). -1: none.
function retryTargetAt(rows: readonly AcpmuxRow[], starts: readonly number[]): number {
  for (let at = starts.length - 1; at >= 0; at -= 1) if (isRetryablePrompt(rows[starts[at]!]!)) return at;
  return -1;
}

/// A turn's footer when the turn spoke and ended on work (`isEmptyFooter` above), last turn or not. transcriptGrid.ts rowMark and model.ts isBlankFooter repeat it inline (they cannot import this module).
export const endsOnWork = (row: AcpmuxRow) => (row.turnCopy?.length ?? 0) > 0;

const isEditTool = (tool: { kind?: string } | undefined) => tool?.kind === "edit" || tool?.kind === "fileChange";
const isEdit = (row: AcpmuxRow) => row.kind === "activity" && (row.items ?? []).some((item) => isEditTool(item.tool));

/// A completed whole-file tool diff proves a change only when both before and after text are known.
/// Path-only or unknown-old writes can be no-ops, so they stay neutral for the Retry hint. Comparing
/// first before to final after keeps a within-turn revert (A -> B -> A) neutral. Fragment edits are
/// excluded: their net contents are unavailable here.
const turnChangedFiles = (rows: readonly AcpmuxRow[]) => {
  const byPath = new Map<string, { diffs: AcpmuxFileDiff[]; uncertain: boolean }>();
  const keysByBasename = new Map<string, Set<string>>();
  for (const row of rows) {
    if (row.kind !== "activity") continue;
    for (const item of row.items ?? []) {
      const tool = item.tool;
      if (tool?.status !== "completed" || !isEditTool(tool)) continue;
      for (const diff of tool.diffs ?? []) {
        const key = pathKey(diff);
        const entry = byPath.get(key) ?? { diffs: [], uncertain: false };
        // An unknown-old or fragment write can hide a no-op or later revert: mark the path uncertain
        // rather than claim a net change from the remaining diffs.
        if (diff.fragment === true || diff.oldText === undefined) entry.uncertain = true;
        else entry.diffs.push(diff);
        byPath.set(key, entry);
        const basename = diff.path.slice(diff.path.lastIndexOf("/") + 1);
        const keys = keysByBasename.get(basename) ?? new Set<string>();
        keys.add(key);
        keysByBasename.set(basename, keys);
      }
    }
  }
  // A path can gain its canonical spelling later (`file.ts` then `/repo/file.ts`). Multiple path keys
  // for one basename stay neutral: the chain cannot be proven without a path resolver.
  for (const keys of keysByBasename.values()) {
    if (keys.size < 2) continue;
    for (const key of keys) {
      const entry = byPath.get(key);
      if (entry) entry.uncertain = true;
    }
  }
  return [...byPath.values()].some(({ diffs, uncertain }) => {
    if (uncertain) return false;
    const first = diffs[0];
    const last = diffs[diffs.length - 1];
    if (!first || !last || first.oldText === undefined) return false;
    // A missing chain link means this snapshot doesn't prove the file's net contents.
    for (let index = 1; index < diffs.length; index++)
      if (diffs[index]!.oldText !== diffs[index - 1]!.newText) return false;
    return first.oldText !== last.newText;
  });
};

/// The rows to draw. `expanded`: ids of open disclosures; `working`: last turn still running (snapshot
/// `isWorking`); `now` dates turns (timestamps.ts); `clockOffset` (`clockOffsetMs`) moves the running
/// turn's start onto this clock so "Working for" counts from the prompt. `turnStartedAtMs` is the live
/// turn's own start, which differs from the prompt when a resumed turn opens with an older prompt.
export function turnView(
  rows: readonly AcpmuxRow[],
  expanded: Folds,
  options: {
    now?: number;
    working?: boolean;
    clockOffset?: number;
    turnStartedAtMs?: number;
    /** Latest daemon time acpmux heard the model answer in the running turn (`turn_alive` / `turn_heard`). */
    turnModelHeardAtMs?: number;
    /** The session's harness family; picks how a finished turn folds (turnFoldStyle.ts). */
    agentFamily?: string;
    /** The running turn's foreground subagents the running tray took out of `rows`. */
    trayAgents?: number;
  } = {},
): AcpmuxRow[] {
  return turnViewFrom(rows, expanded, options).rows;
}

/// A turn view (``turnViewFrom``) plus its source rows, for the next snapshot to build on.
export type TurnView = {
  source: readonly AcpmuxRow[];
  expanded: Folds;
  clockOffset: number;
  turnStartedAtMs?: number;
  turnModelHeardAtMs?: number;
  agentFamily?: string;
  working: boolean;
  messageBreaks: readonly number[];
  trayAgents?: number;
  /// Unchanged display prefix, minus its last row, whose fold boundary can change.
  reusedRows?: number;
  /// Waiting steers (snapshot `waitingSteers`); a new list redraws the running turn.
  waitingSteers?: readonly string[];
  /// Other sessions' unread messages in the last turn; not drawn here, they go in the waiting group
  /// (pendingMessages.ts).
  pending: readonly AcpmuxRow[];
  /// Index of the first prompt; rows before it draw as they are.
  lead: number;
  /// The turn whose footer offers Retry (`retryTargetAt`), -1 for none.
  retryAt: number;
  /// Per turn: prompt index in `source`, times, whether dated, and drawn-row count up to its end.
  starts: number[];
  times: TurnTimes[];
  dated: boolean[];
  firstVisible?: number;
  /// Background owners whose closed lines hide rows across prompt boundaries.
  foldedBackground: ReadonlySet<string>;
  /// Each boundary keeps its count and last row (`before`) so the next prompt can extend a fold: a
  /// joined "Worked for" ends on its last turn's footer, so a join replaces both. `openRun`: an opened
  /// joined "Worked for" (`joinBareWorked`) whose turns continue past this one.
  ends: {
    count: number;
    row: AcpmuxRow | undefined;
    before?: AcpmuxRow;
    visible?: number;
    openRun?: string;
    /// `lastWentOn` after this turn, which a reuse of the turns up to it starts from.
    wentOn: number;
  }[];
  /// Position of each next-step card in `rows`, with the row as its turn shaped it (`settleNextSteps`).
  nextSteps: NextStepAt[];
  /// Position of each failed turn's summary in `rows` (`markRecovered`).
  failures: number[];
  /// Positions of rows where the chat switched harnesses (`forked` / `failover`), with the harness
  /// that ran before each boundary (`markFailureHarnesses`).
  harnessSwitches: HarnessSwitch[];
  rows: AcpmuxRow[];
  /// Incremental tail state when the last turn is a clean running turn (liveTurnIncremental.ts).
  _live?: LiveTurnIncrement;
};

type HarnessSwitch = { at: number; from: string };

const harnessSwitchOf = (row: AcpmuxRow): string | undefined =>
  row.kind === "notice" ? row.forkFromHarness : row.kind === "failover" ? row.failover?.from : undefined;

/// ``turnView`` building on `previous`: turns before the first row that differs from
/// `previous.source` (by object) keep their drawn rows, so a snapshot shapes only the last turns.
export const NO_MESSAGE_BREAKS: readonly number[] = [];
const NO_PENDING: readonly AcpmuxRow[] = [];

const sameIds = (a: ReadonlySet<string>, b: ReadonlySet<string>) =>
  a.size === b.size && [...a].every((id) => b.has(id));

/// A refresh can publish a tool row before an assistant body already on screen. Keep that body in the
/// source until a later snapshot carries it, so a visible reply never becomes a tool-only "Worked for"
/// line. Kept replies are `previous`'s visible assistant rows from the first changed row on, read from
/// those rows: no per-update set of every reply id (thousands of replies made each streamed token cost
/// more the longer the chat, CMUX-571).
///
/// A reply older than `heldFromAt` (oldest record held) is not a gap: the chat shed it with its records
/// (direct.ts `shedOlderHeld`). Kept, a never-ending running turn re-added every reply it streamed, as
/// each source held the last one's kept replies (chat-100k-flat running_x1: 34,000 drawn rows over a
/// chat of 1,300, plus every row's caches).
const retainVisibleReplies = (
  rows: readonly AcpmuxRow[],
  previous: readonly AcpmuxRow[] | undefined,
  supersededReplyIds: ReadonlySet<string> | undefined,
  heldFromAt = Number.NEGATIVE_INFINITY,
): readonly AcpmuxRow[] => {
  if (!previous) return rows;
  if (rows.length >= previous.length && keptSuffix(previous, rows) === previous.length) return rows;
  const changedAt = Math.max(0, keptPrefix(previous, rows) - 1);
  let hasActivity = false;
  for (let index = changedAt; index < rows.length; index += 1) {
    if (rows[index]!.kind === "activity") {
      hasActivity = true;
      break;
    }
  }
  if (!hasActivity) return rows;
  const missingReplyIds = new Set<string>();
  for (let index = changedAt; index < previous.length; index += 1) {
    const row = previous[index]!;
    if (
      row.kind === "assistant" &&
      row.at >= heldFromAt &&
      !supersededReplyIds?.has(row.id) &&
      !isVisiblyEmptyMessage(row)
    )
      missingReplyIds.add(row.id);
  }
  for (let index = changedAt; index < rows.length; index += 1) {
    const row = rows[index]!;
    if (row.kind === "assistant" && !isVisiblyEmptyMessage(row)) missingReplyIds.delete(row.id);
  }
  if (missingReplyIds.size === 0) return rows;
  const currentIds = new Set<string>();
  for (let index = changedAt; index < rows.length; index += 1) currentIds.add(rows[index]!.id);
  const firstAt = rows[changedAt]?.at ?? Number.POSITIVE_INFINITY;
  let start = 0;
  let high = previous.length;
  // ends: binary search: each pass halves high - start
  while (start < high) {
    const middle = (start + high) >> 1;
    if (previous[middle]!.at < firstAt) start = middle + 1;
    else high = middle;
  }
  // ends: `start` falls by one each pass, to 0 at most
  while (start > 0 && previous[start - 1]!.kind !== "user") start -= 1;
  const relevant = previous.slice(start);
  const previousById = new Map<string, AcpmuxRow>();
  for (let index = 0; index < relevant.length; index += 1) {
    const row = relevant[index]!;
    previousById.set(row.id, row);
  }
  let hasEmptyReplacement = false;
  for (let index = changedAt; index < rows.length; index += 1) {
    const row = rows[index]!;
    if (row.kind === "assistant" && isVisiblyEmptyMessage(row)) {
      const prior = previousById.get(row.id);
      if (prior?.kind === "assistant" && !isVisiblyEmptyMessage(prior)) {
        hasEmptyReplacement = true;
        break;
      }
    }
  }
  if (missingReplyIds.size === 0 && !hasEmptyReplacement) return rows;
  const retainIds = new Set<string>();
  const retainedOrder = new Map<string, number>();
  let segmentStart = 0;
  let anchored = false;
  const finishSegment = (end: number) => {
    if (anchored)
      for (let index = segmentStart; index < end; index += 1) {
        const row = relevant[index]!;
        if (row.kind === "assistant" && missingReplyIds.has(row.id)) {
          retainIds.add(row.id);
          retainedOrder.set(row.id, index);
        }
      }
  };
  for (let index = 0; index <= relevant.length; index += 1) {
    const row = relevant[index];
    if (index === relevant.length || (row?.kind === "user" && index !== segmentStart)) {
      finishSegment(index);
      segmentStart = index;
      anchored = false;
    }
    if (row && row.kind !== "assistant" && currentIds.has(row.id)) anchored = true;
  }
  let changed = false;
  const replacedIds = new Set<string>();
  const next = rows.map((row) => {
    const prior = previousById.get(row.id);
    if (
      row.kind === "assistant" &&
      prior?.kind === "assistant" &&
      !isVisiblyEmptyMessage(prior) &&
      isVisiblyEmptyMessage(row) &&
      retainIds.has(row.id)
    ) {
      changed = true;
      replacedIds.add(row.id);
      return prior;
    }
    return row;
  });
  for (const row of relevant) {
    if (row.kind === "assistant" && retainIds.has(row.id) && !replacedIds.has(row.id)) {
      next.push(row);
      changed = true;
    }
  }
  if (!changed) return rows;
  return next.sort(
    (a, b) =>
      a.at - b.at ||
      (retainedOrder.get(a.id) ?? Number.POSITIVE_INFINITY) - (retainedOrder.get(b.id) ?? Number.POSITIVE_INFINITY),
  );
};

const firstDateUnchanged = (view: TurnView, now: number) =>
  view.firstVisible === undefined ||
  showsTimestamp(view.times[view.firstVisible]!, undefined, now, view.lead === 0) === view.dated[view.firstVisible];

export function turnViewFrom(
  rows: readonly AcpmuxRow[],
  expanded: Folds,
  {
    now = Date.now(),
    working = false,
    clockOffset = 0,
    turnStartedAtMs,
    turnModelHeardAtMs,
    agentFamily,
    waitingSteers,
    messageBreaks = NO_MESSAGE_BREAKS,
    trayAgents = 0,
    supersededReplyIds,
    heldFromAt,
  }: {
    now?: number;
    working?: boolean;
    clockOffset?: number;
    turnStartedAtMs?: number;
    turnModelHeardAtMs?: number;
    agentFamily?: string;
    /// Steers the agent has not read (snapshot `waitingSteers`); one array while they hold.
    waitingSteers?: readonly string[];
    /// Sorted insertion times of synthetic rows that separate received message runs.
    messageBreaks?: readonly number[];
    /// Foreground subagents still running, counted by the caller when the running tray took their groups
    /// out of `rows` (runningTray.ts `withSubagentLines`), so the live line reads "Waiting on 2 subagents"
    /// (``trayWaitAgents``).
    trayAgents?: number;
    /// Reply row ids removed by a message_superseded event; refresh retention must not resurrect them.
    supersededReplyIds?: ReadonlySet<string>;
    /// Time of the oldest record the chat holds (snapshot `heldFromAt`); retention keeps no older reply.
    heldFromAt?: number;
  } = {},
  previous?: TurnView,
  /// At most this many of `previous`'s turns are reused (a Retry moved onto or off one of them).
  reuseAtMost = Number.POSITIVE_INFINITY,
): TurnView {
  if (
    previous &&
    previous.source === rows &&
    previous.expanded === expanded &&
    previous.clockOffset === clockOffset &&
    previous.turnStartedAtMs === turnStartedAtMs &&
    previous.turnModelHeardAtMs === turnModelHeardAtMs &&
    previous.agentFamily === agentFamily &&
    previous.messageBreaks === messageBreaks &&
    previous.working === working &&
    previous.waitingSteers === waitingSteers &&
    previous.trayAgents === trayAgents &&
    firstDateUnchanged(previous, now)
  )
    return previous;
  if (
    previous?._live &&
    working &&
    previous.working &&
    previous.expanded === expanded &&
    previous.clockOffset === clockOffset &&
    previous.turnStartedAtMs === turnStartedAtMs &&
    previous.turnModelHeardAtMs === turnModelHeardAtMs &&
    previous.agentFamily === agentFamily &&
    previous.messageBreaks === messageBreaks &&
    previous.waitingSteers === waitingSteers &&
    previous.trayAgents === trayAgents &&
    reuseAtMost >= previous.starts.length &&
    firstDateUnchanged(previous, now)
  ) {
    const inc = tryApplyLiveTurnIncrement({
      rows,
      prevSource: previous.source,
      prevOut: previous.rows,
      prevLive: previous._live,
      prevTimes: previous.times,
      prevEnds: previous.ends,
      clockOffset,
      turnStartedAtMs,
      turnModelHeardAtMs,
      trayAgents,
      workedKind: WORKED,
      thinkingKind: THINKING,
      liveThinkingId: LIVE_THINKING,
      liveLineFrame,
      liveWaitForLast: (last, heardAt) => liveWait([last], last, heardAt),
      steadyRow: steadySingleLiveRow,
      commitSteadyDrawn: commitSteadyLiveDrawn,
      noteLazyLiveShape: (prompt, allRows, turnStart, outRows, headerOutIdx) =>
        setLazyLiveShape(
          prompt,
          allRows,
          turnStart,
          outRows,
          headerOutIdx,
          [clockOffset, trayAgents, turnStartedAtMs, false, false, turnModelHeardAtMs],
          drawnTurn(expanded, true),
        ),
    });
    if (inc) {
      return {
        source: rows,
        expanded,
        clockOffset,
        turnStartedAtMs,
        turnModelHeardAtMs,
        agentFamily,
        working,
        messageBreaks,
        trayAgents,
        reusedRows: inc.reusedRows,
        ...(waitingSteers ? { waitingSteers } : {}),
        pending: previous.pending,
        lead: previous.lead,
        retryAt: previous.retryAt,
        starts: previous.starts,
        times: inc.times,
        dated: previous.dated,
        firstVisible: previous.firstVisible,
        foldedBackground: previous.foldedBackground,
        ends: inc.ends,
        nextSteps: previous.nextSteps,
        failures: previous.failures,
        harnessSwitches: previous.harnessSwitches,
        rows: inc.out,
        _live: inc.liveTurn,
      };
    }
  }
  const retainedRows = retainVisibleReplies(rows, previous?.source, supersededReplyIds, heldFromAt);
  if (retainedRows !== rows)
    return turnViewFrom(
      retainedRows,
      expanded,
      {
        now,
        working,
        clockOffset,
        turnStartedAtMs,
        turnModelHeardAtMs,
        agentFamily,
        waitingSteers,
        messageBreaks,
        trayAgents,
        supersededReplyIds,
        heldFromAt,
      },
      previous,
    );
  // Shape from the turn holding the first changed row: the turn before it may have ended there, and
  // the last turn draws differently once another follows.
  const reuseFoldedBackground = previous?.source === rows && previous.expanded === expanded;
  // Read over background turns alone, from a pass that reads only changed rows (prefixFlatMap.ts):
  // reading every row of a long chat per event was too costly.
  const foldedBackground = reuseFoldedBackground
    ? previous!.foldedBackground
    : foldedBackgroundIds(backgroundTurnRows.read(rows).items, expanded);
  let reuse = 0;
  if (
    previous &&
    previous.expanded === expanded &&
    previous.clockOffset === clockOffset &&
    previous.agentFamily === agentFamily &&
    previous.messageBreaks === messageBreaks &&
    previous.starts.length
  ) {
    const shared = previous.source;
    if (rows === shared) reuse = previous.starts.length;
    else {
      const from = keptPrefix(shared, rows);
      // Turns starting before it (`starts` ascends); a long chat holds thousands.
      let high = previous.starts.length;
      // ends: binary search: each pass halves high - reuse
      while (reuse < high) {
        const middle = (reuse + high) >> 1;
        if (previous.starts[middle]! < from) reuse = middle + 1;
        else high = middle;
      }
    }
    reuse = Math.max(0, reuse - 1);
  }
  reuse = Math.min(reuse, reuseAtMost);
  // The first visible turn's line depends on `now`.
  if (reuse > 0 && !firstDateUnchanged(previous!, now)) reuse = 0;
  let reusedRows = 0;
  let index: number;
  let lead: number;
  let out: AcpmuxRow[];
  let starts: number[];
  let times: TurnTimes[];
  let dated: boolean[];
  let ends: TurnView["ends"];
  let nextSteps: NextStepAt[];
  let failures: number[];
  let harnessSwitches: HarnessSwitch[];
  let lastWentOn: number;
  if (reuse > 0) {
    lead = previous!.lead;
    index = previous!.starts[reuse]!;
    const boundary = previous!.ends[reuse - 1];
    reusedRows = Math.max(0, (boundary?.count ?? 0) - 1);
    out = previous!.rows.slice(0, boundary?.count);
    if (boundary?.row && out.length) out[out.length - 1] = boundary.row;
    if (boundary?.before && out.length > 1) out[out.length - 2] = boundary.before;
    starts = previous!.starts.slice(0, reuse);
    times = previous!.times.slice(0, reuse);
    dated = previous!.dated.slice(0, reuse);
    ends = previous!.ends.slice(0, reuse);
    nextSteps = previous!.nextSteps.filter((card) => card.at < out.length);
    failures = previous!.failures.filter((at) => at < out.length);
    harnessSwitches = previous!.harnessSwitches.filter((entry) => entry.at < out.length);
    lastWentOn = boundary?.wentOn ?? -1;
  } else {
    out = [];
    index = 0;
    // Rows before the first prompt (a greeting, or history paged in mid-turn) draw as they are; a quiet
    // self-run turn folds to its line (backgroundTurns.ts).
    // ends: `index` rises by one each pass, to rows.length
    while (index < rows.length && rows[index]!.kind !== "user") {
      const row = rows[index++]!;
      if (!isVisiblyEmptyMessage(row)) out.push(row);
    }
    // A turn paged in without its prompt ends on acpmux's bare summary, with no answer: give its footer
    // the reply and turn to copy that `shapeTurn` gives once the prompt pages in, so paging the prompt in
    // moves nothing (Leo, 2026-11-14: "it happens often when scrolling up and stuff loads").
    const end = out.findIndex((row) => row.kind === "turnSummary");
    const turnId = out[end]?.turnId;
    if (turnId && out.some((row, at) => at < end && row.kind === "activity" && row.inBackground === undefined)) {
      const anchor: AcpmuxRow = {
        id: `row-${turnId}`,
        turnId,
        version: 1,
        at: out[end]?.turnStartedAtMs ?? out[0]!.at,
        kind: "user",
      };
      const body = shapeTurn(
        anchor,
        out.slice(0, end + 1),
        expanded,
        expanded.has(turnHeaderId(anchor.id)),
        false,
        end === rows.length - 1,
        false,
        false,
        clockOffset,
        agentFamily,
      );
      out = [...body, ...withRenderRows(out.slice(end + 1))];
    } else out = withRenderRows(out);
    out = foldBackgroundRuns(foldBackgroundTurns(withTailAnswers(out, NO_ENDED_BACKGROUND), expanded), expanded);
    lead = index;
    starts = [];
    times = [];
    dated = [];
    ends = [];
    nextSteps = [];
    // A failed turn paged in without its prompt is tracked too, so a later turn recovers it.
    failures = [];
    harnessSwitches = [];
    lastWentOn = -1;
    out.forEach((row, at) => {
      if (isFailed(row)) failures.push(at);
      else if (wentOn(row)) lastWentOn = at;
      const from = harnessSwitchOf(row);
      if (from) harnessSwitches.push({ at, from });
    });
  }
  // A chat with no prompt so far (first record a compaction) draws a running one as the live line too.
  if (index >= rows.length && reuse === 0) out = idleCompactingLine(out, clockOffset);
  const first = starts.length;
  // Cards before the last reused one keep their state; what follows each, up to the next card, is
  // reused too.
  const keptCards = nextSteps.length;
  let firstVisible =
    previous?.firstVisible !== undefined && previous.firstVisible < first ? previous.firstVisible : undefined;
  let visible = ends.at(-1)?.visible;
  let openRun = ends.at(-1)?.openRun;
  const bareArm = experimentArm(bareWorkedTurns);
  const arms = turnArms(agentFamily);
  const fromStart = lead === 0;
  const pending: AcpmuxRow[] = [];
  // Unread messages from other agents go to the end group only in its arm; in `arrival` they draw at
  // their `seq` like the person's steer.
  const groupWaiting = experimentArm(waitingMessagesOrder) === "group";
  // Check if this is an older-page prepend preserving a trailing suffix of `previous.source`.
  // When static options match and `reuse === 0`, we only scan and shape the prepended turns up to
  // the first clean suffix boundary, then splice the untouched suffix turns in O(suffixTurns)
  // without re-running `shapeTurn` / `foldSegments` / `afterSends` over already-loaded history.
  let suffixPrependDelta = 0;
  let suffixPrevTurn0 = -1;
  let suffixNewSourceStart = -1;
  let suffixTurnOffset = -1;
  const canReuseSuffix =
    reuse === 0 &&
    previous !== undefined &&
    previous.starts.length >= 2 &&
    previous.expanded === expanded &&
    previous.clockOffset === clockOffset &&
    previous.turnStartedAtMs === turnStartedAtMs &&
    previous.turnModelHeardAtMs === turnModelHeardAtMs &&
    previous.agentFamily === agentFamily &&
    previous.messageBreaks === messageBreaks &&
    previous.working === working &&
    previous.waitingSteers === waitingSteers &&
    previous.trayAgents === trayAgents &&
    sameIds(foldedBackground, previous.foldedBackground);
  if (canReuseSuffix) {
    const suffixLen = keptSuffix(previous!.source, rows);
    const delta = rows.length - previous!.source.length;
    if (suffixLen > 0 && delta > 0) {
      const prevSuffixStart = previous!.source.length - suffixLen;
      let lo = 0;
      let hi = previous!.starts.length;
      while (lo < hi) {
        const mid = (lo + hi) >>> 1;
        if (previous!.starts[mid]! < prevSuffixStart) lo = mid + 1;
        else hi = mid;
      }
      if (lo < previous!.starts.length) {
        suffixPrependDelta = delta;
        suffixPrevTurn0 = lo;
        suffixNewSourceStart = previous!.starts[lo]! + delta;
      }
    }
  }

  // A turn runs from its prompt's index to the next accepted prompt. Unaccepted prompts (sent mid-turn,
  // or refused) sort among its rows by send time and neither end nor fold into it. A steer stays with
  // its turn (``continuesTurn``). Indexes, not arrays: a snapshot copies only changed turns' rows
  // (shapedTurn).
  // ends: each pass takes `index` up by one at least (`start = index++`), to rows.length
  while (index < rows.length) {
    if (suffixPrevTurn0 >= 0 && index === suffixNewSourceStart) {
      suffixTurnOffset = starts.length - suffixPrevTurn0;
      const prevStarts = previous!.starts;
      const prevTimes = previous!.times;
      for (let t = suffixPrevTurn0; t < prevStarts.length; t += 1) {
        starts.push(prevStarts[t]! + suffixPrependDelta);
        times.push(prevTimes[t]!);
      }
      index = rows.length;
      break;
    }
    const start = index++;
    let answerAt: number | undefined;
    // ends: `index` rises by one each pass, to rows.length
    while (
      index < rows.length &&
      (rows[index]!.kind !== "user" || isUnsent(rows[index]!) || continuesTurn(rows[index]!))
    ) {
      if (isAnswer(rows[index]!)) answerAt = rows[index]!.at;
      index += 1;
    }
    starts.push(start);
    const turn = { promptAt: rows[start]!.at, answerAt };
    times.push(turn);
  }
  const retryAt = retryTargetAt(rows, starts);
  // Reused turns were drawn with the previous view's folds. A later row can change which background
  // turns fold (cmux#30535), so a different set redraws every turn. A Retry moving off or onto a reused
  // turn (`retryTargetAt`) redraws it and the ones after.
  const retryMoved =
    reuse > 0 && retryAt !== previous!.retryAt && [retryAt, previous!.retryAt].some((at) => at >= 0 && at < first);
  if (reuse > 0 && !sameIds(foldedBackground, previous!.foldedBackground))
    return turnViewFrom(rows, expanded, {
      now,
      working,
      clockOffset,
      turnStartedAtMs,
      turnModelHeardAtMs,
      agentFamily,
      waitingSteers,
      messageBreaks,
      trayAgents,
      supersededReplyIds,
    });
  // A moved Retry reshapes from the turn it moved onto or off, not the whole chat: each prompt after
  // another agent's turn (which offers none) moves it off the turn before.
  if (retryMoved)
    return turnViewFrom(
      rows,
      expanded,
      {
        now,
        working,
        clockOffset,
        turnStartedAtMs,
        turnModelHeardAtMs,
        agentFamily,
        waitingSteers,
        messageBreaks,
        trayAgents,
        supersededReplyIds,
      },
      previous,
      Math.min(...[retryAt, previous!.retryAt].filter((at) => at >= 0 && at < first)),
    );
  // Track where a kept suffix of `previous.rows` was spliced into `out` so we can publish `noteKeptSuffix`.
  let splicedSuffixOutStart = -1;
  let lastTurnLive = false;
  let lastTurnOutStart = 0;
  let lastTurnFoldedEmpty = true;
  let splicedSuffixPrevStart = -1;
  const suffixRetryMatches =
    suffixTurnOffset >= 0 && (retryAt < 0 ? previous!.retryAt < 0 : retryAt === previous!.retryAt + suffixTurnOffset);
  const endsWithBareWorked = (row: AcpmuxRow | undefined, before: AcpmuxRow | undefined) =>
    (row?.workedRun !== undefined && !row.foldOpen) ||
    (row?.kind === "turnSummary" && before?.workedRun !== undefined && !before.foldOpen);

  for (let at = first; at < starts.length; at += 1) {
    if (suffixRetryMatches && at >= suffixTurnOffset + Math.max(1, suffixPrevTurn0)) {
      const prevTurn = at - suffixTurnOffset;
      const prevBoundary = previous!.ends[prevTurn - 1];
      const prevOwnEnd = previous!.ends[prevTurn];
      if (
        prevBoundary !== undefined &&
        prevOwnEnd !== undefined &&
        prevOwnEnd.visible === prevTurn &&
        openRun === prevBoundary.openRun &&
        !endsWithBareWorked(out.at(-1), out.at(-2)) &&
        !endsWithBareWorked(prevBoundary.row, prevBoundary.before) &&
        previous!.dated[prevTurn] ===
          showsTimestamp(times[at]!, visible === undefined ? undefined : times[visible], now, fromStart)
      ) {
        const prevOutStart = prevBoundary.count;
        const outOffset = out.length - prevOutStart;
        splicedSuffixOutStart = out.length;
        splicedSuffixPrevStart = prevOutStart;
        const prevRows = previous!.rows;
        for (let r = prevOutStart; r < prevRows.length; r += 1) out.push(prevRows[r]!);
        for (let t = prevTurn; t < previous!.dated.length; t += 1) dated[t + suffixTurnOffset] = previous!.dated[t]!;
        let carriedWentOn = lastWentOn;
        for (let t = prevTurn; t < previous!.ends.length; t += 1) {
          const e = previous!.ends[t]!;
          if (e.wentOn >= 0) carriedWentOn = Math.max(carriedWentOn, e.wentOn + outOffset);
          ends.push({
            count: e.count + outOffset,
            row: e.row,
            before: e.before,
            visible: e.visible !== undefined ? e.visible + suffixTurnOffset : undefined,
            ...(e.openRun && { openRun: e.openRun }),
            wentOn: carriedWentOn,
          });
        }
        lastWentOn = carriedWentOn;
        firstVisible ??= at;
        visible = ends.at(-1)?.visible;
        openRun = ends.at(-1)?.openRun;
        for (const card of previous!.nextSteps) {
          if (card.at >= prevOutStart) nextSteps.push({ ...card, at: card.at + outOffset });
        }
        for (const failAt of previous!.failures) {
          if (failAt >= prevOutStart) failures.push(failAt + outOffset);
        }
        for (const sw of previous!.harnessSwitches) {
          if (sw.at >= prevOutStart) harnessSwitches.push({ at: sw.at + outOffset, from: sw.from });
        }
        if (previous!.pending.length > 0) {
          for (const pRow of previous!.pending) pending.push(pRow);
        }
        break;
      }
    }
    const start = starts[at]!;
    const end = at + 1 < starts.length ? starts[at + 1]! : rows.length;
    // Only the last turn can still be running. When an optimistic follow-up prompt sits at the tail
    // (pending, not a steer into a running turn) after a turn that already ended, `working` and
    // `turnStartedAtMs` belong to that follow-up prompt rather than the completed turn before it.
    const last = at === starts.length - 1;
    const live = working && last && !hasEndedBeforePendingFollowUp(rows, start, end);
    // The model thought or called a tool (most of what tap.rs `from_the_model` counts): earlier failures are history.
    if (failures.length && modelSpoke(rows, start + 1, end)) lastWentOn = Math.max(lastWentOn, out.length);
    dated[at] = showsTimestamp(times[at]!, visible === undefined ? undefined : times[visible], now, fromStart);
    // A quiet background turn that draws work keeps its answer in sight (`foldedWithoutWork`).
    const turnFolded = foldedWithoutWork(rows, start + 1, end, foldedBackground);
    if (last) {
      lastTurnLive = live;
      lastTurnOutStart = out.length;
      lastTurnFoldedEmpty = turnFolded.size === 0;
    }
    const shaped = shapedTurn(
      rows,
      start,
      end,
      expanded,
      live,
      last,
      clockOffset,
      dated[at]!,
      agentFamily,
      turnFolded,
      live ? trayAgents : 0,
      at === retryAt,
      live ? turnStartedAtMs : undefined,
      arms,
      live ? turnModelHeardAtMs : undefined,
    );
    // Other sessions' messages the agent read stay as their own lines (IncomingMessageCard.tsx). An
    // unread one (a steer waiting for its step) goes to the end group of waiting messages
    // (pendingMessages.ts), unless it keeps its arrival place (waitingMessagesOrder.experiment.ts
    // `arrival`). Reuse batches while tokens change: only a new notice computes a descriptor. A batch
    // ends at this turn's boundary, unrelated rows, or report/inbox kind changes.
    let drawn: AcpmuxRow[] = [];
    for (const row of shaped) {
      // A late done line may have its background owner in a prior prompt; that original background line
      // still controls disclosure of the completion.
      if (hiddenInBackground(row, turnFolded)) continue;
      if (last && groupWaiting && isWaitingMessage(row)) pending.push(row);
      else appendLaneNotice(drawn, row);
    }
    if (last) drawn = idleCompactingLine(drawn, clockOffset);
    // A turn drawing only its closed "Worked for" (a wake or other agent's message answered with tools
    // alone) joins the previous turn's bare line: five such turns read as one "Worked for" (Austin's chat,
    // 2026-11-17; Leo: "we sometimes have weird ui like this"). Opened, each turn draws its own open
    // line, all closing together. A calls-only turn ends on its footer (Copy, G04); the joined line keeps
    // the last such footer, so the run ends on one row.
    const bareTurn = bareArm === "separate" ? undefined : bareWorked(drawn, arms.steeredArm === "header");
    const bare = bareTurn?.worked;
    if (bare && bareArm === "hidden") {
      ends.push({
        count: out.length,
        row: out.at(-1),
        before: out.at(-2),
        visible,
        wentOn: lastWentOn,
      });
      continue;
    }
    const run = openRun;
    openRun = undefined;
    if (bare && run) {
      const own = `${WORKED}-${rows[start]!.id}`;
      const opened: Folds = {
        has: (key) => key === bare.id || key === own || expanded.has(key),
        size: expanded.size + 1,
      };
      drawn = [];
      const shapedOpen = shapedTurn(
        rows,
        start,
        end,
        opened,
        live,
        last,
        clockOffset,
        dated[at]!,
        agentFamily,
        turnFolded,
        0,
        at === retryAt,
        undefined,
        arms,
      );
      for (const row of shapedOpen) {
        if (hiddenInBackground(row, turnFolded)) continue;
        if (last && groupWaiting && isWaitingMessage(row)) pending.push(row);
        else appendLaneNotice(drawn, row.kind === WORKED && row.foldOpen ? inWorkedRun(row, [run], run) : row);
      }
      openRun = run;
    } else if (bare) {
      // The joined line, or it plus the footer of its last turn.
      const footed = out.at(-1)?.kind === "turnSummary" && out.at(-2)?.workedRun !== undefined ? 1 : 0;
      const tail = out.at(-1 - footed);
      if (tail?.workedRun && !tail.foldOpen && out.length === (ends.at(-1)?.count ?? -1)) {
        const footer = bareTurn.footer ?? (footed ? out.at(-1) : undefined);
        out.splice(out.length - 1 - footed, 1 + footed, joinedBareWorked(tail, bare), ...(footer ? [footer] : []));
        ends.push({
          count: out.length,
          row: out.at(-1),
          before: out.at(-2),
          visible: at,
          wentOn: lastWentOn,
        });
        visible = at;
        firstVisible ??= at;
        continue;
      }
      drawn = [inWorkedRun(bare, [bare.id]), ...(bareTurn.footer ? [bareTurn.footer] : [])];
    } else if (expanded.size > 0) {
      const head = drawn.findIndex(
        (row) => row.kind === WORKED && row.foldOpen && expanded.has(workedRunOpenKey(row.id)),
      );
      if (head >= 0) {
        openRun = drawn[head]!.id;
        drawn = drawn.map((row, index) => (index === head ? inWorkedRun(row, [row.id]) : row));
      }
    }
    // Invisible turns cannot consume a gap or the first visible turn's age threshold. Store the
    // preceding visible turn at each reusable boundary to avoid a per-token history scan.
    if (drawn.some((row) => row.kind !== DATE && !isVisiblyEmptyMessage(row))) {
      firstVisible ??= at;
      visible = at;
    } else dated[at] = false;
    for (const row of drawn) {
      if (row.kind === NEXT_STEP && row.nextStep) nextSteps.push({ at: out.length, row });
      else if (isFailed(row)) failures.push(out.length);
      else if (wentOn(row)) lastWentOn = out.length;
      const from = harnessSwitchOf(row);
      if (from) harnessSwitches.push({ at: out.length, from });
      out.push(row);
    }
    ends.push({
      count: out.length,
      row: out.at(-1),
      before: out.at(-2),
      visible,
      ...(openRun && { openRun }),
      wentOn: lastWentOn,
    });
  }
  // A reused card a later one now supersedes changed: the unchanged prefix ends before it.
  // From the last kept card, back over the cards not settled for good or answered out of order: a
  // click on an older pinned card, a later prompt naming its decision id, or a later asking of the
  // same decision settles it, so that run is settled again.
  let settleFrom = Math.max(0, keptCards - 1);
  // ends: `settleFrom` falls by one each pass, to 0 at most
  while (settleFrom > 0 && (!nextSteps[settleFrom - 1]!.settled || nextSteps[settleFrom - 1]!.outOfOrder))
    settleFrom -= 1;
  reusedRows = Math.min(reusedRows, settleNextSteps(out, nextSteps, settleFrom));
  reusedRows = Math.min(reusedRows, markFailureHarnesses(out, failures, harnessSwitches));
  reusedRows = Math.min(reusedRows, markRecovered(out, failures, lastWentOn));
  // Drawn rows start with `previous.rows`' first `reusedRows`, except the two the reused boundary put
  // back (a later joined "Worked for" may have replaced them): say so, so later passes (layout, rail,
  // Find) read only the rows after them.
  if (reuse > 0 && reusedRows > 0) {
    let kept = reusedRows;
    for (let at = Math.max(0, kept - 2); at < kept; at += 1)
      if (out[at] !== previous!.rows[at]) {
        kept = at;
        break;
      }
    noteKeptPrefix(out, previous!.rows, kept);
  } else if (splicedSuffixOutStart >= 0 && previous) {
    let keptStart = splicedSuffixOutStart;
    const outOffset = splicedSuffixOutStart - splicedSuffixPrevStart;
    for (const card of nextSteps) {
      if (card.at >= keptStart && out[card.at] !== previous.rows[card.at - outOffset]) keptStart = card.at + 1;
    }
    for (const failAt of failures) {
      if (failAt >= keptStart && out[failAt] !== previous.rows[failAt - outOffset]) keptStart = failAt + 1;
    }
    const suffixCount = out.length - keptStart;
    if (suffixCount > 0) noteKeptSuffix(out, previous.rows, suffixCount);
  }
  const liveTurn = captureLiveTurnIncrement({
    rows,
    out,
    expanded,
    working,
    clockOffset,
    turnStartedAtMs,
    starts,
    times,
    dated,
    ends,
    pending,
    foldedBackground,
    nextSteps,
    failures,
    lastTurnLive,
    lastTurnOutStart,
    lastTurnFoldedEmpty,
    workedKind: WORKED,
    thinkingKind: THINKING,
    liveThinkingId: LIVE_THINKING,
    turnHeaderId,
  });
  return {
    source: rows,
    expanded,
    clockOffset,
    turnStartedAtMs,
    turnModelHeardAtMs,
    agentFamily,
    working,
    messageBreaks,
    trayAgents,
    reusedRows,
    ...(waitingSteers ? { waitingSteers } : {}),
    pending: pending.length ? pending : NO_PENDING,
    lead,
    retryAt,
    starts,
    times,
    dated,
    firstVisible,
    foldedBackground,
    ends,
    nextSteps,
    failures,
    harnessSwitches,
    rows: out,
    ...(liveTurn && { _live: liveTurn }),
  };
}

/// Stamps an inferred `harness` on each failed summary that lacks its own (`turn_result.harness`)
/// when a later cross-harness fork or failover names what ran before it. Runs before
/// `markRecovered` in O(failures + switches) and caches wrapped rows so unchanged prefixes keep
/// object identity and bump version cleanly when a switch arrives after the failure was drawn.
function markFailureHarnesses(
  out: AcpmuxRow[],
  failures: readonly number[],
  switches: readonly HarnessSwitch[],
): number {
  let changed = Number.POSITIVE_INFINITY;
  let switchAt = 0;
  for (const at of failures) {
    // ends: `switchAt` rises by one each pass, to switches.length
    while (switchAt < switches.length && switches[switchAt]!.at <= at) switchAt += 1;
    const inferred = switchAt < switches.length ? switches[switchAt]!.from : undefined;
    const row = out[at]!;
    // A row whose harness came from `turn_result` itself (not inferred) keeps it forever.
    const base = inferredHarnessBase.get(row);
    if (!base && row.harness) continue;
    const root = base ?? row;
    if (row.harness === inferred) continue;
    let next: AcpmuxRow;
    if (!inferred) {
      next = root;
    } else {
      let byHarness = inferredHarnessRows.get(root);
      if (!byHarness) {
        byHarness = new Map();
        inferredHarnessRows.set(root, byHarness);
      }
      let cached = byHarness.get(inferred);
      if (!cached) {
        cached = {
          ...root,
          harness: inferred,
          version: root.version + 4 * VERSION_SPAN + harnessVersionTag(inferred),
        };
        byHarness.set(inferred, cached);
        inferredHarnessBase.set(cached, root);
      }
      next = cached;
    }
    out[at] = next;
    changed = Math.min(changed, at);
  }
  return changed;
}

function harnessVersionTag(harness: string): number {
  let hash = 0;
  for (let index = 0; index < harness.length; index += 1)
    hash = (hash * 31 + harness.charCodeAt(index)) % (VERSION_SPAN - 1);
  return hash + 1;
}

const inferredHarnessRows = new WeakMap<AcpmuxRow, Map<string, AcpmuxRow>>();
const inferredHarnessBase = new WeakMap<AcpmuxRow, AcpmuxRow>();

/// A row that shows the chat went on past an earlier failure: a completed turn, or the agent's answer
/// in a later turn, finished or still running. An answer means whatever cut the failed turn (no
/// capacity, a rate limit, the gateway, the connection, a sign-in) is gone, so its card is stale
/// from then, not from that later turn's end (Lawrence, 2026-12-07: "we have capacity now but the
/// error message still exists… applies to all our error messages").
const wentOn = (row: AcpmuxRow) =>
  (row.kind === "turnSummary" && row.status === "completed") || (isAnswer(row) && Boolean(row.text?.trim()));

/// A call or a thought with text: the model answering (a late result held for an unseen call is not).
const spoke = (item: AcpmuxActivity) => (item.tool ? !item.tool.awaitingCall : /\S/.test(item.text ?? ""));
function modelSpoke(rows: readonly AcpmuxRow[], from: number, to: number) {
  for (let at = from; at < to; at += 1) if (rows[at]!.kind === "activity" && rows[at]!.items?.some(spoke)) return true;
  return false;
}

/// Marks `recovered` each failed summary the chat went on past (`wentOn`): Continue, acpmux's own
/// continuation, a fork or a new message got an answer, so its error card (or capacity wait) is
/// history and no longer draws; its "Failed after …" line stays (cmux#48434: "if i somehow continue
/// the chat ... and it works i shouldnt see this dialog again"). Returns the first changed index, or
/// Infinity.
function markRecovered(out: AcpmuxRow[], failures: readonly number[], lastWentOn: number): number {
  let changed = Number.POSITIVE_INFINITY;
  for (const at of failures) {
    const row = out[at]!;
    const recovered = at < lastWentOn;
    if (recovered === (row.recovered === true)) continue;
    // A reused row marked in an earlier view whose later completed turn is gone draws its card again.
    let next: AcpmuxRow | undefined;
    if (!recovered) {
      const { recovered: _, ...failed } = row;
      next = failedRows.get(row) ?? {
        ...failed,
        version: row.version - 2 * VERSION_SPAN,
      };
    } else {
      next = recoveredRows.get(row);
      if (!next) {
        next = {
          ...row,
          recovered: true,
          version: row.version + 2 * VERSION_SPAN,
        };
        recoveredRows.set(row, next);
        failedRows.set(next, row);
      }
    }
    out[at] = next;
    changed = Math.min(changed, at);
  }
  return changed;
}

/// Each failed summary's recovered row and back, kept while the summary holds, so the memo and
/// height cache keep it.
const recoveredRows = new WeakMap<AcpmuxRow, AcpmuxRow>();
const failedRows = new WeakMap<AcpmuxRow, AcpmuxRow>();

/// A next-step card in a turn view: its index in the drawn rows, the row as its turn shaped it,
/// whether the person said anything after it before the next card, whether the answer clicked
/// on it came after a later card, and whether it is settled for good: answered, or a recap a later
/// card follows (`settleNextSteps`). A card not settled for good is settled again on each change.
type NextStepAt = {
  at: number;
  row: AcpmuxRow;
  spoke?: boolean;
  outOfOrder?: boolean;
  settled?: boolean;
};

/// What makes two cards one decision: the decision id their answers carry (nextStepAsk.ts
/// `decisionOf`), else the question itself, case and spacing aside. Undefined for a recap.
const TURNS_WS_RE = /\s+/g;

function decisionKey(ask: NextStepAsk): string | undefined {
  if (!ask.question) return undefined;
  const id = decisionOf(ask);
  return id ? `id:${id}` : `q:${ask.question.toLowerCase().replace(TURNS_WS_RE, " ").trim()}`;
}

/// A card's version spans its shaped version and its settled state (none, answered, superseded,
/// both), so its memo and height cache redraw when it settles.
const SETTLED_STATES = 4;
/// Each shaped card's settled row, kept while its state holds, for the memo and height cache.
const settledCards = new WeakMap<AcpmuxRow, { answer?: string; superseded: boolean; row: AcpmuxRow }>();

/// The person's own prompt, sent or in flight: what can answer a card. A prompt that failed to send
/// answered nothing.
const personPrompt = (row: AcpmuxRow) =>
  row.kind === "user" && !row.incoming && !row.received && !row.failed && row.text ? row.text : undefined;

/// Each next-step card in `out` from `cards[from]` on, settled by what follows it. Another prompt
/// leaves a card answerable (Leo, 2026-11-05, on Claude desktop's box: "after i sent a prompt
/// icouldn't select the thing... we can make a better thing in cmux-next for y'all to call"): a
/// prompt after it that picks one of its answers settles it with that answer, and a later card
/// (the agent's next wrap-up or tagged ask) supersedes it once the person said something between
/// them, showing what they said. Turns other agents' messages started answer nothing, so a card they
/// follow, a later card's of another question included, stays a question waiting on the person (Leo,
/// 2026-11-06). Until then its buttons still send, whatever came between.
///
/// One decision asked again settles as one (Leo, 2026-11-29, on a card he had answered by typing:
/// why is this card still showing): a typed answer that quotes another asking of it, or
/// none, still picks its answer (`pickedAnswer`); a person's prompt anywhere after it that names its
/// decision id answers it; a prompt before it that picks one of its answers by its decision id
/// answers it too (the agent asked an answered decision again); and a later asking of the same decision (`decisionKey`) takes it over,
/// with the answer that later asking got. Each card's `spoke` records whether the person said
/// anything before the next card. Returns the first index whose row it changed, `out.length` for
/// none.
function settleNextSteps(out: AcpmuxRow[], cards: NextStepAt[], from: number): number {
  let changed = out.length;
  const put = (at: number, row: AcpmuxRow) => {
    if (out[at] !== row) changed = Math.min(changed, at);
    out[at] = row;
  };
  // An answer clicked on a card (waitingAskStore.ts `claimAnswer`) belongs to that card: with several
  // questions waiting, "Yes" on an older card is not the newest's. The first prompt of the claimed
  // words sent since the click is it, by drawn-row index.
  const claimed = new Map<number, number>();
  const own = new Map<number, number>();
  for (let index = from; index < cards.length; index += 1) {
    const { at, row } = cards[index]!;
    if (!row.nextStep!.ask.question) continue;
    const claim = answerClaim(askKey(row));
    if (!claim) continue;
    const { question } = row.nextStep!.ask;
    for (let later = at + 1; later < out.length; later += 1) {
      if (claimed.has(later)) continue;
      // The click sent the answer quoting the ask (nextStepAsk.ts `answerPrompt`).
      const said = personPrompt(out[later]!);
      if (said === undefined || answerOf(question, said) !== claim.text) continue;
      if (out[later]!.at < claim.at - CLAIM_SLACK_MS) continue;
      claimed.set(later, index);
      own.set(index, later);
      break;
    }
  }
  // Each decision's cards from `from` on, and the person's prompts after the first of them that
  // name a decision id one of them carries: what answers a card anywhere after it.
  const keys: (string | undefined)[] = [];
  const ids = new Set<string>();
  for (let index = from; index < cards.length; index += 1) {
    const ask = cards[index]!.row.nextStep!.ask;
    keys[index] = decisionKey(ask);
    const id = decisionOf(ask);
    if (id) ids.add(id);
  }
  // Every prompt naming one of those ids, wherever in the chat: before a card, too, since the agent
  // may ask a decision again after the person answered it (`earlierAnswer`).
  const named = new Map<string, number[]>();
  if (ids.size && from < cards.length)
    for (let later = 0; later < out.length; later += 1) {
      const said = personPrompt(out[later]!);
      if (said === undefined) continue;
      for (const id of decisionIds(said)) {
        if (!ids.has(id)) continue;
        const list = named.get(id);
        if (list) list.push(later);
        else named.set(id, [later]);
      }
    }
  // The answer a prompt before card `index` gave its decision: the newest that picks one of its
  // answers. Leo, 2026-11-29 02:03Z, clicked "Approve ... · d-7ba2b722d3"; the turn that click
  // started asked d-7ba2b722d3 again ("Still waiting on you: ..."), and that card stayed a waiting
  // "Needs your input" card: "why is this showing up still". A prompt that only mentions
  // the id, picking none of its answers, leaves it waiting.
  const earlierAnswer = (ask: NextStepAsk, id: string, at: number): string | undefined => {
    const before = named.get(id) ?? [];
    for (let k = before.length - 1; k >= 0; k -= 1) {
      if (before[k]! >= at) continue;
      const picked = pickedAnswer(ask, personPrompt(out[before[k]!]!)!);
      if (picked !== undefined) return picked;
    }
    return undefined;
  };
  // Newest first, so a card asked again knows its later asking's answer.
  const answered = new Map<string, string | undefined>();
  for (let index = cards.length - 1; index >= from; index -= 1) {
    const { at, row } = cards[index]!;
    const { ask } = row.nextStep!;
    const next = index + 1 < cards.length ? cards[index + 1]!.at : out.length;
    const key = keys[index];
    const id = decisionOf(ask);
    const mine = own.get(index);
    let answer: string | undefined;
    if (mine !== undefined) {
      const said = personPrompt(out[mine]!)!;
      answer = pickedAnswer(ask, said) ?? answerOf(ask.question, said);
    }
    let first: string | undefined;
    if (ask.question)
      for (let later = at + 1; later < next && (answer === undefined || first === undefined); later += 1) {
        // Another card's clicked answer is not the person speaking to this one.
        const by = claimed.get(later);
        if (by !== undefined && by !== index) continue;
        const said = personPrompt(out[later]!);
        if (said === undefined) continue;
        first ??= said;
        answer ??= pickedAnswer(ask, said);
      }
    // A prompt after it that names its decision id answers it, wherever it came.
    if (answer === undefined && id) {
      const by = named.get(id)?.find((later) => later > at && !(claimed.has(later) && claimed.get(later) !== index));
      if (by !== undefined) answer = chosenAnswer(ask, personPrompt(out[by]!)!);
    }
    // Asked again after the person answered it: already answered.
    if (answer === undefined && id) answer = earlierAnswer(ask, id, at);
    // Asked again later: the later asking stands for it, with that asking's answer.
    const askedAgain = key !== undefined && answered.has(key);
    if (answer === undefined && askedAgain) answer = answered.get(key!);
    const superseded = (index + 1 < cards.length && (first !== undefined || !ask.question)) || askedAgain;
    if (answer === undefined && superseded && first !== undefined) answer = chosenAnswer(ask, first);
    if (key !== undefined && (!answered.has(key) || answered.get(key) === undefined)) answered.set(key, answer);
    cards[index] = {
      at,
      row,
      spoke: first !== undefined,
      ...(mine !== undefined && mine >= next && { outOfOrder: true }),
      ...((answer !== undefined || (superseded && !ask.question)) && { settled: true }),
    };
    if (answer === undefined && !superseded) {
      put(at, row);
      continue;
    }
    const kept = settledCards.get(row);
    if (kept && kept.answer === answer && kept.superseded === superseded) {
      put(at, kept.row);
      continue;
    }
    const settled: AcpmuxRow = {
      ...row,
      version: row.version + (answer === undefined ? 0 : 1) + (superseded ? 2 : 0),
      nextStep: {
        ask,
        ...(answer !== undefined && { answer }),
        ...(superseded && { superseded }),
      },
    };
    settledCards.set(row, { answer, superseded, row: settled });
    put(at, settled);
  }
  return changed;
}

/// The card pinned above the composer (PendingAsks.tsx), as a list of at most one: the agent's newest
/// question, while it is unanswered, nothing was said after it, and a later turn exists (else the composer hat holds it).
///
/// One pending question at a time (https://github.com/manaflow-ai/cmux/issues/52766): an agent woken repeatedly by
/// other agents ends each turn on the same or a reworded question, and each was its own card, so they stacked.
/// The newest stands for the older ones, which stay answerable in the transcript, never pinned. Reads back only to the
/// newest card with a question, so cost scales with the cards after it, not chat length.
export function waitingAsks(view: Pick<TurnView, "nextSteps" | "rows">): readonly AcpmuxRow[] {
  const { nextSteps, rows } = view;
  for (let index = nextSteps.length - 1; index >= 0; index -= 1) {
    const { at, spoke } = nextSteps[index]!;
    const card = rows[at];
    const step = card?.nextStep;
    if (!card || !step) continue;
    // A recap with nothing to decide asks nothing: the newest question is before it. Read before
    // `superseded`, which settleNextSteps sets on every recap a later card follows.
    if (!step.ask.question) continue;
    if (step.superseded) return NO_ASKS;
    // Answered, or the person spoke after it: nothing pins; its card stays answerable.
    if (step.answer !== undefined || spoke) return NO_ASKS;
    // The newest card counts only once a turn came after it: before that it is the chat's last row.
    if (index === nextSteps.length - 1) {
      let hasLaterUser = false;
      for (let i = at + 1; i < rows.length; i += 1) {
        if (rows[i]!.kind === "user") {
          hasLaterUser = true;
          break;
        }
      }
      if (!hasLaterUser) return NO_ASKS;
    }
    return [card];
  }
  return NO_ASKS;
}
const NO_ASKS: readonly AcpmuxRow[] = [];

/// A turn as drawn, kept while its rows (by identity) and shaping inputs stay the same: a long chat's
/// snapshot rebuilds only changed turns, so unchanged turns keep the same row objects for the row memos and height cache.
type ShapedTurn = {
  /// The turn's rows after its prompt, held prompts included, as last shaped.
  source: readonly AcpmuxRow[];
  /// Which of its folds are open (`openFolds`).
  open: string;
  /// Which background turns' lines are open (backgroundTurns.ts `openBackgroundTurns`).
  background: string;
  /// Which message runs' lines are open (messageRuns.ts `openMessageRuns`).
  messageRuns: string;
  /// Which background-task runs' lines are open (backgroundRuns.ts `openBackgroundRuns`).
  backgroundRuns: string;
  last: boolean;
  /// Whether its footer offers Retry (`retryTargetAt`).
  retryTarget: boolean;
  clockOffset: number;
  dated: boolean;
  agentFamily?: string;
  /// The family's fold style as read for this shape (turnFoldStyle.ts): its opt-in can change without the family, so the cached turn must refold.
  foldStyle: TurnFoldStyle;
  /// How its closed fold draws the work around kept replies (turnFoldReplies.experiment.ts).
  repliesArm: string;
  /// How a steered turn folds (turnFoldSteered.experiment.ts).
  steeredArm: string;
  /// How "Worked for" counts folded messages (workedForMessages.experiment.ts).
  messagesArm: string;
  /// What its closed "Worked for" says besides time (workedLine.experiment.ts).
  lineArm: string;
  /// Whether shaped with the compact short-turn summary on (compactShortTurns.ts).
  compact: boolean;
  /// The person's own prompt opened the next turn (`supersededFooters`).
  endedByPerson: boolean;
  rows: AcpmuxRow[];
};
const shapedTurns = new RowMemo<AcpmuxRow, ShapedTurn>();

/// A completed turn has one disclosure, keyed by its original prompt. Live rows ignore it, so a remembered open
/// state never changes a running turn. A history page can start at a landed steer; accept that provisional key until
/// the older prompt arrives, so loading history keeps an explicit open choice.
/// Split in order (`foldsInOrder`), each fold opens on its own: the key is each fold's state in order ("1" for one
/// fold stays "1"), and shapeTurn reads each fold's own.
function openFolds(rows: readonly AcpmuxRow[], start: number, end: number, expanded: Folds): string {
  if (expanded.size === 0) return "";
  if (foldsInOrder()) {
    // A fold is open under its own key or a provisional one: a received message a history page started at
    // (it splits nothing, so its key names no fold once the prompt loads).
    const bounds = [start, ...foldStarts(rows, start, end), end];
    let open = "";
    for (let fold = 0; fold + 1 < bounds.length; fold += 1) {
      let shown = false;
      let closed = false;
      for (let at = bounds[fold]!; at < bounds[fold + 1]!; at += 1) {
        const row = rows[at]!;
        if (at !== bounds[fold] && !(row.kind === "user" && continuesTurn(row))) continue;
        const key = `${WORKED}-${row.id}`;
        shown ||= expanded.has(key);
        closed ||= expanded.has(closedTurnFoldKey(key));
      }
      open += shown ? "1" : closed ? "2" : "0";
    }
    return open.includes("1") || open.includes("2") ? open : "";
  }
  if (expanded.has(`${WORKED}-${rows[start]!.id}`)) return "1";
  if (expanded.has(closedTurnFoldKey(`${WORKED}-${rows[start]!.id}`))) return "0";
  for (let index = start + 1; index < end; index += 1) {
    const row = rows[index]!;
    if (row.kind === "user" && continuesTurn(row) && expanded.has(`${WORKED}-${row.id}`)) return "1";
  }
  return "";
}

/// The person's own steers moved to the top of a turn's drawn rows, under the prompt, in order
/// (turnFoldSteered.experiment.ts `stacked`). Other rows keep their order. Returns the same rows when there are none.
function stackSteers(rows: AcpmuxRow[]): AcpmuxRow[] {
  const steer = (row: AcpmuxRow) => row.kind === "user" && continuesTurn(row) && isOwnSteer(row) && !isUnsent(row);
  if (!rows.some(steer)) return rows;
  return [...rows.filter(steer), ...rows.filter((row) => !steer(row))];
}

/// `rows` with each agent reply of a lone "." marked `answersPerson` when `user` is the person's own
/// prompt, so it still draws (visibleMessage.ts): a reply to the person is theirs to see, however
/// short (Leo, 2026-11-03, on hiding punctuation-only replies: "well there are cases (rare) that you
/// would want to see it..."). The "." answering another agent's message stays hidden: the walk stops
/// at the turn's summary, the first background row or another agent's steered message, since what
/// follows is not an answer to the person. Only a bare reply is copied; without one, `rows` itself.
function answeringPerson(user: AcpmuxRow, rows: AcpmuxRow[]): AcpmuxRow[] {
  if (user.kind !== "user" || user.incoming || user.received || user.inBackground !== undefined) return rows;
  let out: AcpmuxRow[] | undefined;
  for (let at = 0; at < rows.length; at += 1) {
    const row = rows[at]!;
    if (row.kind === "turnSummary" || row.kind === BACKGROUND_TURN || row.kind === "backgroundTask") break;
    // Another agent's message steered in: what follows answers it.
    if (row.kind === "user" && row.incoming) break;
    if (row.kind !== "assistant" || row.inBackground !== undefined || row.answersPerson) continue;
    if (!isVisiblyEmptyMessage(row) || isVisiblyEmptyMessage({ ...row, answersPerson: true })) continue;
    out ??= rows.slice();
    out[at] = { ...row, answersPerson: true };
  }
  return out ?? rows;
}

/// The fold style and experiment arms a turn is shaped with, part of its cache key. Read once per turn view, not per
/// turn: each read parses stored overrides (experiment.ts), and views shaped without reuse asked on every turn of a long chat.
type TurnArms = {
  foldStyle: TurnFoldStyle;
  repliesArm: string;
  steeredArm: string;
  messagesArm: string;
  lineArm: string;
  compact: boolean;
};
const turnArms = (agentFamily: string | undefined): TurnArms => ({
  foldStyle: turnFoldStyle(agentFamily),
  repliesArm: experimentArm(turnFoldReplies),
  steeredArm: experimentArm(turnFoldSteered),
  messagesArm: experimentArm(workedForMessages),
  lineArm: experimentArm(workedLine),
  compact: compactShortTurnsOn(),
});

/// The drawn rows of the turn at `rows[start]` (its prompt) up to `end`, then its held prompts.
function shapedTurn(
  rows: readonly AcpmuxRow[],
  start: number,
  end: number,
  expanded: Folds,
  live: boolean,
  last: boolean,
  clockOffset: number,
  dated: boolean,
  agentFamily?: string,
  foldedBackground: ReadonlySet<string> = new Set(),
  trayAgents = 0,
  retryTarget = false,
  turnStartedAtMs?: number,
  { foldStyle, repliesArm, steeredArm, messagesArm, lineArm, compact }: TurnArms = turnArms(agentFamily),
  turnModelHeardAtMs?: number,
): AcpmuxRow[] {
  const user = rows[start]!;
  // A running turn changes with every event: never cached, so it needs no open-fold key and a streamed token does no work for it.
  const open = live ? "" : openFolds(rows, start, end, expanded);
  const background = live ? "" : openBackgroundTurns(rows, start + 1, end, expanded);
  const messageRuns = live ? "" : openMessageRuns(rows, start + 1, end, expanded);
  const backgroundRuns = live ? "" : openBackgroundRuns(rows, start + 1, end, expanded);
  const source =
    foldedBackground.size === 0
      ? rows.slice(start + 1, end)
      : rows.slice(start + 1, end).filter((row) => !hiddenInBackground(row, foldedBackground));
  // The person's own prompt opened the next turn: a turn with no summary ended there (`supersededFooters`).
  // Part of the cache key, since that prompt is not in `source`.
  const opener = rows[end];
  const endedByPerson = !live && !last && opener?.kind === "user" && !opener.incoming && !opener.received;
  const cached = live ? undefined : shapedTurns.get(user);
  if (
    cached &&
    cached.open === open &&
    cached.background === background &&
    cached.messageRuns === messageRuns &&
    cached.backgroundRuns === backgroundRuns &&
    cached.last === last &&
    cached.retryTarget === retryTarget &&
    cached.clockOffset === clockOffset &&
    cached.dated === dated &&
    cached.agentFamily === agentFamily &&
    cached.foldStyle === foldStyle &&
    cached.repliesArm === repliesArm &&
    cached.steeredArm === steeredArm &&
    cached.messagesArm === messagesArm &&
    cached.lineArm === lineArm &&
    cached.compact === compact &&
    cached.endedByPerson === endedByPerson &&
    cached.source.length === source.length
  ) {
    let same = true;
    for (let index = 0; same && index < source.length; index += 1) same = cached.source[index] === source[index];
    if (same) return cached.rows;
  }
  // A steer draws where it entered the turn; bookkeeping draws nothing (incomingMessage.ts). The summary of a turn
  // a new prompt just stopped is not a Stop: the turn continues, so it neither ends nor times it. Likewise while it is
  // the last summary before the steer's own record, else it would read "You stopped after" briefly.
  // The person's in-flight steer (the pane's row, before acpmux's record) draws where sent, as the record will: rows
  // that came in after the send draw under it, never over it (Leo, 2026-11-22: "Why did it display nothing then copy buttons then you sent stuff then my
  // STEER WENT UNDER IT"). Held after the body, it sat under every earlier row.
  const kept: AcpmuxRow[] = [];
  const held: AcpmuxRow[] = [];
  for (let at = 0; at < source.length; at += 1) {
    const row = source[at]!;
    if (row.kind === "user") {
      if ((live && sentSteer(row)) || (continuesTurn(row) && row.incoming?.kind !== "hidden")) kept.push(row);
      else if (!continuesTurn(row) && !(live && sentSteer(row))) held.push(row);
    } else if (!(row.kind === "turnSummary" && row.continued && hidesContinuedSummary(source, at, last))) {
      kept.push(row);
    }
  }
  // A turn the agent ran on its own after this one ended (no prompt) draws in its tail: a quiet or running one as one line (backgroundTurns.ts).
  // A harness burst after a stretch ended, starting no turn, is that stretch's work (`harnessIntoStretches`), held by a "Worked for":
  // a family drawing runs in place has no fold, so it draws where it came.
  const intoStretches = !live && foldStyle.conclusion;
  const answering = foldBackgroundTurns(
    answeringPerson(user, intoStretches ? harnessIntoStretches(kept) : kept),
    expanded,
  );
  // Ended (summary in, even before the session reads ready), a steer the agent was finishing draws over the answer (`lateSteersLast`); running, rows draw as they came.
  const turn = lateSteersLast(answering, live);
  const visibleTurn =
    !isVisiblyEmptyMessage(user) || turn.some((row) => row.kind !== "turnSummary" && !isVisiblyEmptyMessage(row));
  const date = dated && visibleTurn ? [{ id: `${DATE}-${user.id}`, version: 1, at: user.at, kind: DATE }] : [];
  // Keep the logical prompt boundary for turn consumers; an invisible prompt draws null and measures zero. Only a wholly invisible completed turn is omitted below.
  const drawnUser = user.incoming?.kind === "hidden" ? [] : [user];
  // A sent prompt awaiting its turn draws the Thinking line already, even while the agent starts (harnessSwitch): no "Starting Claude Code…" or Cancel (Leo,
  // 2026-11-01: "i hate the "Starting Claude Code... cancel" thing that it starts with"; the composer's Stop takes the prompt back).
  // The line never jumps from under the bubble to the turn's status row, nor vanishes for a frame (cx-ncc.58).
  const waiting = !live && last && user.pending && !user.failed && turn.length === 0 && held.length === 0;
  let shaped: AcpmuxRow[];
  if (waiting) {
    const line: AcpmuxRow = {
      id: LIVE_THINKING,
      version: 1,
      at: user.at,
      kind: THINKING,
      verbKey: user.id,
      frame: liveLineFrame(user),
      // The running turn's slot from the send (`LIVE_SLOT`): the turn opening never resizes the line.
      ...LIVE_SLOT,
    };
    // Held behind the agent's start: the line draws the start look (agentStart.experiment.ts), untimed. The sent prompt's row is stamped when it goes, so a time here would jump from "Thinking 20s" to 0s when the turn opens (cmux#30642).
    if (user.queued) Object.assign(line, { queued: user.queued, untimed: true });
    shaped = [...date, ...drawnUser, ...sentHeader(user, line, expanded), line];
  } else {
    const unstacked = shapeTurn(
      user,
      turn,
      expanded,
      !foldsInOrder() && open === "1",
      live,
      last,
      last && held.length === 0,
      retryTarget && (!last || held.length === 0),
      clockOffset,
      agentFamily,
      trayAgents,
      endedBackgroundTurns(source),
      turnStartedAtMs,
      undefined,
      undefined,
      turnModelHeardAtMs,
    );
    // The `stacked` arm draws the person's steers right under the prompt, live and ended (turnFoldSteered.experiment.ts): they never move on fold.
    const stacked = steeredArm === "stacked" && foldStyle.conclusion;
    const shapedBody = stacked ? stackSteers(unstacked) : unstacked;
    // Where runs fold, a run carrying messages between agents folds under one line (messageRuns.ts; Leo, 2026-11-01: "this should be collapsible").
    // A run of background-task notifications folds under one line (backgroundRuns.ts; Leo, 2026-11-02: "why do you still do these"), done first so a message run doesn't take them as received messages ("5 task notifications").
    const grouped = foldBackgroundRuns(shapedBody, expanded, live);
    const messaged = foldMessageRuns(grouped, expanded, live);
    // A stretch the person came in after ends there, with the end-of-turn footer (`supersededFooters`).
    // While running it arrives with the sent prompt, in the prompt's frame (over a waiting steer, at the body's end), so the prompt never moves under it (Leo, 2026-11-09: "i hate the way when i send off a message it seems to move
    // up and under your current running tool call or whatever").
    const runs = messaged;
    // The person's in-flight steer draws in place in the body (`sentHere`); its stretch's footer arrives in the frame it is drawn, as for a recorded one.
    const footed = supersededFooters(runs, turn, endedByPerson, user.at, live, stacked);
    const body = sinceAboveWorked(footed, source.at(-1)?.kind === SINCE_DIVIDER);
    // A running turn's line drawn below stays its last row, under held prompts (a waiting steer, a failed send).
    // Not a compaction's line over prompts waiting for its end: its note takes its place, so they never
    // move down under it (Leo, 2026-11-29: "when you press enter, the stuff should just start playing").
    const overWaiting = body.at(-1)?.liveState === "compacting" && held.length > 0 && held.every(waitsForCompaction);
    const liveLine = held.length && body.at(-1)?.below && !overWaiting ? body.splice(-1) : [];
    // A prompt sent after the latest turn ended, not yet written by acpmux (record and turn arrive over the event stream, seconds later on a busy daemon), draws the Thinking line already, like the chat's first prompt (`waiting`): from the send the chat reads as working (Leo, 2026-11-04: "WHY DOES
    // IT LOOK KLIKE YOU'RE NOT RESPONDING HERE???", "this is bad. it looks like you're not working.").
    // The line is the first prompt's (`waiting`), by id, so the opening turn continues with it.
    const sent = last && liveLine.length === 0 && !overWaiting ? sentAfterTurn(held) : undefined;
    const sentRow = sent ? sentLine(sent) : undefined;
    const line = sent && sentRow ? [...sentHeader(sent, sentRow, expanded), sentRow] : liveLine;
    // Its date line arrives in the send's frame too, as the turn it opens draws it (`showsTimestamp` against this turn's answer); drawn only after the turn opened, it came a frame late and moved the prompt down.
    if (sent && sentDated(sent, user, rows, start, end)) {
      held.splice(held.length - 1, 0, { id: `${DATE}-${sent.id}`, version: 1, at: sent.at, kind: DATE });
    }
    // Other agents' messages that started a finished turn are its "Worked for"'s first entries (``isAgentPrompt``): hidden while closed, under its line while open, in time order before the work. While running, or with nothing to fold (a lone reply), they stay visible as its prompt.
    const worked = !live && foldStyle.conclusion && isAgentPrompt(user) ? fold(body, user) : -1;
    if (worked >= 0) {
      if (body[worked]!.foldOpen) body.splice(worked + 1, 0, user);
      drawnUser.length = 0;
    }
    // While such a turn runs, its message draws where the open fold will hold it: under the "Working for" line standing in for the fold (`shapeLiveTurn`). The line and message keep one place from arrival to the fold.
    const working = live && foldStyle.conclusion && isAgentPrompt(user) ? body.findIndex(isRunningHeader(user)) : -1;
    if (working >= 0 && drawnUser.length) {
      body.splice(working + 1, 0, user);
      drawnUser.length = 0;
    }
    const emptyCompleted =
      isVisiblyEmptyMessage(user) &&
      body.length === 0 &&
      turn.some((row) => row.kind === "turnSummary" && row.status === "completed");
    shaped = [
      ...date,
      // Bookkeeping alone starts a turn but draws nothing (incomingMessage.ts).
      ...(emptyCompleted ? [] : drawnUser),
      ...body,
      ...held,
      ...line,
    ];
    // Whatever was still going when the person sent into the running turn draws after the prompt.
    // A run keeping many cards in sight (a coordinator's Agent calls) draws as rows of a few, so only those near the window mount (runParts.ts).
    // Both sides cut, so rows keep the same ids to the end: `captureTurnEnd`'s `kept` set matches by id, and a merely re-grouped row would read as one gone and one arrived. The cut moves nothing (runParts.ts) and windows an ended long run as a live one.
    shaped = cutLongRuns(live ? afterSends(shaped, clockOffset) : shaped);
    // Legacy/history turns can end without a turn_result. Keep the normal turn rhythm at the composer for the latest completed turn, without a permanent runway under every turn. The row estimator and CSS read the marker only for this terminal row.
    if (last && !live && held.length === 0 && !turn.some((row) => row.kind === "turnSummary")) {
      let final = shaped.length - 1;
      // ends: `final` falls by one each pass, to -1 at most
      while (final >= 0 && (shaped[final]!.kind === DATE || shaped[final]!.kind === "user")) final -= 1;
      if (final >= 0) shaped[final] = { ...shaped[final]!, lastTurn: true };
    }
  }
  // When shaped anew (running, or a finished turn whose cache key moved), each row equal to its last drawn one keeps that object.
  shaped = steadyRows(user, shaped);
  if (!live)
    shapedTurns.set(user, {
      source,
      open,
      background,
      messageRuns,
      backgroundRuns,
      last,
      retryTarget,
      clockOffset,
      dated,
      agentFamily,
      foldStyle,
      repliesArm,
      steeredArm,
      messagesArm,
      lineArm,
      compact,
      endedByPerson,
      rows: shaped,
    });
  return shaped;
}

/// A turn's drawn rows from its last shaping, by id. The running turn is reshaped on every record (`shapedTurn` doesn't cache it), and a finished one whenever its cache key moves; folds, groups, "Worked for" and footer
/// come back as new objects even if unchanged. Everything downstream keys on row identity: layout (`layoutConversation`), the height cache (a WeakMap by row), and row re-renders. A coordinator's running turn holds
/// thousands of rows, so each streamed token re-laid, re-measured and re-rendered all of them (Leo's long chat: 110% renderer CPU, frames every 283 ms). A row equal to its last drawn one keeps that object, so a token costs only changed rows.
const drawnTurnRows = new WeakMap<
  AcpmuxRow,
  { byId: Map<string, AcpmuxRow>; drawn: readonly AcpmuxRow[]; offset: number }
>();

function steadySingleLiveRow(user: AcpmuxRow, row: AcpmuxRow, turnOutLen: number): AcpmuxRow | undefined {
  const entry = drawnTurnRows.get(user);
  if (!entry) return undefined;
  const byId = entry.byId;
  const prior = byId.get(row.id);
  if (prior === row) return row;
  if (prior !== undefined && sameShape(prior, row, ROW_COMPARE_DEPTH)) return prior;
  if (byId.size + 1 > 2 * turnOutLen + LIVE_ROWS_SLACK) return undefined;
  byId.set(row.id, row);
  return row;
}

function commitSteadyLiveDrawn(user: AcpmuxRow, out: readonly AcpmuxRow[], turnOutStart: number): void {
  const entry = drawnTurnRows.get(user);
  if (entry) {
    entry.drawn = out;
    entry.offset = turnOutStart;
  }
}

function steadyRows(user: AcpmuxRow, shaped: AcpmuxRow[]): AcpmuxRow[] {
  const before = drawnTurnRows.get(user);
  // One map for the turn's life, written only where a row changed: a record into a turn of
  // thousands of rows compares only the rows handed over as new objects, never rebuilding the map.
  // An id that left keeps its last row (it only stands in for an equal one) until the departed
  // ids outnumber the rows drawn (below).
  let byId = before?.byId ?? new Map<string, AcpmuxRow>();
  const drawn = before?.drawn;
  const offset = before?.offset ?? 0;
  let out: AcpmuxRow[] | undefined;
  for (let at = 0; at < shaped.length; at += 1) {
    const row = shaped[at]!;
    if (drawn?.[at + offset] === row) continue;
    const prior = byId.get(row.id);
    if (prior === row) continue;
    const kept = prior !== undefined && sameShape(prior, row, ROW_COMPARE_DEPTH) ? prior : row;
    if (kept !== row) (out ??= shaped.slice())[at] = kept;
    else byId.set(row.id, row);
  }
  const result = out ?? shaped;
  // A never-ending turn (a coordinator's) sheds its oldest records (direct.ts `shedOlderHeld`), and their rows
  // leave the drawn ones. Kept here, each row's entries in the row/tool-keyed caches (messageRuns.ts,
  // acpmuxMcpSends.ts, toolNames.ts ...) stayed alive: a 100k-record running turn held ~40 MB of renderer heap
  // no row used (chat-100k-flat running_x1). Once the map holds twice the rows drawn it is rebuilt from them:
  // O(1) amortized a record, bounded at twice the held rows.
  if (byId.size > 2 * result.length + LIVE_ROWS_SLACK) {
    byId = new Map();
    for (let i = 0; i < result.length; i += 1) {
      const row = result[i]!;
      byId.set(row.id, row);
    }
  }
  drawnTurnRows.set(user, { byId, drawn: result, offset: 0 });
  return result;
}

/// Ids that left the running turn's drawn rows that its map keeps before a rebuild (`steadyLiveRows`).
const LIVE_ROWS_SLACK = 64;

/// How deep `sameShape` compares: a row, its fields' objects and arrays, and theirs. Deeper values must be the same object.
const ROW_COMPARE_DEPTH = 4;

/// `a` and `b` hold the same values: the same object, or plain objects/arrays equal down to `depth` levels. Equal values draw the same, so the older object can stand in.
export function sameShape(a: unknown, b: unknown, depth: number): boolean {
  if (a === b) return true;
  if (depth <= 0 || typeof a !== "object" || typeof b !== "object" || a === null || b === null) return false;
  if (Array.isArray(a)) {
    if (!Array.isArray(b) || a.length !== b.length) return false;
    for (let at = 0; at < a.length; at += 1) if (!sameShape(a[at], b[at], depth - 1)) return false;
    return true;
  }
  if (
    Array.isArray(b) ||
    Object.getPrototypeOf(a) !== Object.prototype ||
    Object.getPrototypeOf(b) !== Object.prototype
  )
    return false;
  const keys = Object.keys(a);
  if (keys.length !== Object.keys(b).length) return false;
  for (const key of keys) {
    if (!Object.prototype.hasOwnProperty.call(b, key)) return false;
    if (!sameShape((a as Record<string, unknown>)[key], (b as Record<string, unknown>)[key], depth - 1)) return false;
  }
  return true;
}

/// "New since you looked" rides the turn's closest "Worked for", drawn above it, wherever the person's
/// place falls (before the work, inside it, at its end, between their steers and replies): a line
/// before or after it, whichever is fewer rows away (earlier on a tie). Leo, 2026-11-29: "ok i just saw "8 new messages" settle in between two of my
/// steered messages instead of going on the closest worked for. new or old, doesn't matter".
/// With no "Worked for" the divider stays put. `readWhole`: the line follows every row of the turn (the
/// person read all of it), and a reply in sight above it keeps it there: riding up over that reply drew
/// the turn they had read as new, one turn early on each such return (4f74ed0459f0 dropped this stop of
/// 4bbb9ed9d074's along with the steers'; cmux-next, 2026-12-06).
function sinceAboveWorked(body: AcpmuxRow[], readWhole: boolean): AcpmuxRow[] {
  const at = body.findIndex((row) => row.kind === SINCE_DIVIDER);
  if (at < 0) return body;
  let before = at - 1;
  // ends: `before` falls by one each pass, stopping at a Worked line or below 0.
  for (; before >= 0 && body[before]!.kind !== WORKED; before -= 1)
    if (readWhole && isReply(body[before]!) && !body[before]!.foldedReply) return body;
  let after = at + 1;
  // ends: `after` rises by one each pass, stopping at a Worked line or the body's end.
  while (after < body.length && body[after]!.kind !== WORKED) after += 1;
  const worked =
    before >= 0 && (after >= body.length || at - before <= after - at) ? before : after < body.length ? after : -1;
  if (worked < 0 || worked === at + 1) return body;
  const rest = [...body.slice(0, at), ...body.slice(at + 1)];
  const to = worked < at ? worked : worked - 1;
  return [...rest.slice(0, to), body[at]!, ...rest.slice(to)];
}

/// The agent's replies and the person's own steers: what a turn draws as it ran, with no work to fold.
const isDialogue = (row: AcpmuxRow) =>
  (row.kind === "user" && !row.incoming) || (isAnswer(row) && row.assistantPhase === undefined);

/// A turn's rows hold no work to fold: only what a fold leaves in sight, and dialogue.
const repliesOnly = (rows: readonly AcpmuxRow[]) =>
  rows.every((row) => isFinalAnswer(row) || staysOut(row) || isDialogue(row));

/// A turn folds under "Worked for" only when it hides something worth hiding: at least `FOLD_MIN_ROWS`
/// work rows (calls, rows the harness or another agent wrote) or `FOLD_MIN_MS` of thinking and tools.
/// Otherwise rows draw flat, and a turn under `FLOOR_MS` has no header (Leo, 2026-11-24, on a wake's "Report from
/// Subagent" under "Worked for 0s": "honestly in these cases should we just... not do our folding
/// situation? this edge case? cuz otherwise it's so weird"). A failed or stopped turn keeps its line. An unknown time leaves it to the rows.
export const FOLD_MIN_ROWS = 3;
export const FOLD_MIN_MS = 5_000; // motion-allow: the work time that folds a turn, not a motion
export const FLOOR_MS = 1_000; // motion-allow: the shortest turn that folds, not a motion

/// The rows a fold would hide: each tool call and each row another agent wrote (the turn's prompt among them). Thinking counts by time.
export function workRowCount(user: AcpmuxRow, body: readonly AcpmuxRow[]): number {
  let count = foldsAsWork(user) ? 1 : 0;
  for (const row of body) {
    if (row.kind === "activity") count += (row.items ?? []).filter((item) => item.tool).length;
    else if (row.kind === "user" && foldsAsWork(row)) count += 1;
  }
  return count;
}

export function worthFolding(rows: number, durationMs: number | undefined): boolean {
  if (durationMs === undefined) return rows >= FOLD_MIN_ROWS;
  if (durationMs < FLOOR_MS) return false;
  return rows >= FOLD_MIN_ROWS || durationMs >= FOLD_MIN_MS;
}

function foldsTurn(
  user: AcpmuxRow,
  body: readonly AcpmuxRow[],
  summary: AcpmuxRow,
  turnStartedAtMs: number | undefined,
): boolean {
  if (summary.status !== "completed") return true;
  // The harness's own measure counts too: a wake after the answer moves the clock's start, so the clock alone reads 0.
  const clock = turnClock(user, body, turnStartedAtMs, summary).durationMs;
  // A span stamped at one moment (`spanDuration`), such as a background turn's synthesized end, reads 0: no time known, so rows decide.
  const measured = Math.max(clock ?? 0, summary.durationMs ?? 0);
  return worthFolding(workRowCount(user, body), measured > 0 ? measured : undefined);
}

/// Where `body` draws the "Worked for" of the turn `user` opened, or -1.
const fold = (body: readonly AcpmuxRow[], user: AcpmuxRow) =>
  body.findIndex((row) => row.kind === WORKED && row.id === `${WORKED}-${user.id}`);

/// Whether `sent`, held after the turn at `rows[start]` (`sentAfterTurn`), shows the date line the
/// turn it opens will show (`dated` in ``turnView``), with this turn as the one before it.
function sentDated(sent: AcpmuxRow, user: AcpmuxRow, rows: readonly AcpmuxRow[], start: number, end: number): boolean {
  let answerAt: number | undefined;
  for (let at = start + 1; at < end; at += 1) if (isAnswer(rows[at]!)) answerAt = rows[at]!.at;
  // `now` only counts for a chat's first turn, which this is not.
  return showsTimestamp({ promptAt: sent.at }, { promptAt: user.at, answerAt }, 0, false);
}

function sentAfterTurn(held: readonly AcpmuxRow[]): AcpmuxRow | undefined {
  const sent = held.at(-1);
  return sent?.pending && !sent.failed && !sent.incoming && !sent.received ? sent : undefined;
}

/// The Thinking line under `sent` (``sentAfterTurn``), drawn like the chat's first prompt's (`waiting` in
/// ``shapedTurn``): same id so the opening turn continues it; one held behind its agent's start draws the
/// start look with no time (agentStart.experiment.ts, cmux#30642).
function sentLine(sent: AcpmuxRow): AcpmuxRow {
  const line: AcpmuxRow = {
    id: LIVE_THINKING,
    version: 1,
    at: sent.at,
    kind: THINKING,
    verbKey: sent.id,
    frame: liveLineFrame(sent),
    ...LIVE_SLOT,
  };
  if (sent.queued) Object.assign(line, { queued: sent.queued, untimed: true });
  return line;
}

/// The slot a sent prompt's Thinking line takes before its turn opens: the running turn's last row, the
/// footer's slot (model.ts `fallbackRowHeight`). As a plain status row it was 28 px, then 32 on turn open,
/// shifting every row above mid-send (Leo, 2026-11-05: "there's the gap
/// between when you send off a message versus otherwise, like it's like there's a one-two
/// discontinuity. That's not good.").
const LIVE_SLOT: Partial<AcpmuxRow> = { below: true };

/// The "Working for" over a prompt the person sent that acpmux has not opened its turn for yet (`waiting`,
/// `sentLine`): the turn's header (`shapeLiveRows`) under the same id, in the frame the bubble lands, so the
/// turn opening (its echo, its first call) adds no row between the bubble and its Thinking line and moves
/// nothing (Leo, 2026-11-25: "when i send a message in gui, the space below should automatically start
/// accomodating for the working and the thinking already"). Its line under it reads only "Thinking", as the
/// headed live turn's does. None where the running turn would draw no header (`livesUnderHeader`).
function sentHeader(sent: AcpmuxRow, line: AcpmuxRow, expanded: Folds): AcpmuxRow[] {
  if (experimentArm(liveTurnClock) !== "top" || !headsOwnTurn(sent)) return [];
  line.untimed = true;
  line.headed = true;
  const header: AcpmuxRow = { id: turnHeaderId(sent.id), version: 1, at: sent.at, kind: WORKED, turnPhase: "running" };
  // No turn yet, so no work under it to open.
  if (experimentArm(liveTurnWork) === "folded")
    Object.assign(header, { foldOpen: expanded.has(turnHeaderId(sent.id)), foldEmpty: true });
  return [header];
}

const isAnswer = (row: AcpmuxRow) => row.kind === "assistant";

/// A tool call after a turn's last text: the turn ended on work, so that text was narration. Edits join
/// the turn's card and render calls are their own cards, so neither counts; a step that edited then ran something does.
const isWork = (row: AcpmuxRow) =>
  row.kind === "activity" &&
  (row.items ?? []).some((item) => item.tool && !isEditTool(item.tool) && !renderCall(item.tool));

/// Explicit phases select the final answer and footer; unphased turns fall back to the last takeaway or
/// nonempty reply after the final tool call. A closed fold keeps only it in sight under the default `answer` arm
/// (turnFoldReplies.experiment.ts).
/// A turn the agent ran on its own can start before the prompt's turn result is written (acpmux clears the
/// turn, then waits before `turn_result`), so its rows sit among the prompt's. Its reply is never that turn's
/// answer, nor its calls work after it: the turn's own reply drew as a folded note under the background
/// turn's words (transcript-oddities.md T3).
function answerAt(rows: readonly AcpmuxRow[]): number {
  const own = rows.some((row) => row.inBackground === undefined && isReply(row));
  const others = (row: AcpmuxRow) => own && row.inBackground !== undefined;
  if (rows.some((row) => row.kind === "assistant" && row.assistantPhase !== undefined)) {
    for (let at = rows.length - 1; at >= 0; at -= 1) if (!others(rows[at]!) && isFinalAnswer(rows[at]!)) return at;
    return -1;
  }
  let stepped = false;
  for (let at = rows.length - 1; at >= 0; at -= 1) {
    const row = rows[at]!;
    if (others(row)) continue;
    if (isReply(row) && (isTakeaway(row) || !stepped)) return at;
    if (isWork(row)) stepped = true;
  }
  return -1;
}

/// An ended turn's rows with late steers, then its answer, at its end: a steer after which the agent
/// started no new call (it came while finishing) draws under all the work and over the answer, the turn's
/// last word (Leo, 2026-11-25: "there are situations in which i steer RIGHT before you finish a turn but your
/// completed sent message goes above mine bc your turn started before and there's some folding
/// stuff... worked for above my message and then yours and then boom that's it"). Work after it folds into the
/// Worked for above at the turn's end (Leo, ~09:20Z:
/// "the final ultra fold simply... takes it all away"); steer and answer never fold. A steer the agent kept
/// working after keeps its place (RFD 0085). While running, rows draw as they came. Only the turn's own rows
/// up to its summary move; `rows` itself when none do.
export function lateSteersLast(rows: AcpmuxRow[], _live = false): AcpmuxRow[] {
  const end = rows.findIndex((row) => row.kind === "turnSummary" && row.inBackground === undefined);
  // Only an ended turn (with its own turnSummary) reorders a late steer above the closing answer;
  // a running turn or an unended retained-tail snapshot keeps rows in chronological order.
  if (end < 0) return rows;
  // The earliest late steer: from the end back, while neither a call nor an assistant reply
  // occurred between an earlier steer and a later one. Stopping at a reply above an already-found
  // late steer prevents multi-steer text exchanges from jamming every user bubble together above
  // all replies.
  let late = -1;
  let lastCall = -Infinity;
  let replyBeforeLate = false;
  for (let at = end - 1; at >= 0; at -= 1) {
    const row = rows[at]!;
    if (isLateSteer(row)) {
      if (lastCall >= row.at || replyBeforeLate) break;
      late = at;
    } else if (late >= 0 && isReply(row) && row.inBackground === undefined) {
      replyBeforeLate = true;
    } else if (row.kind === "activity" && row.inBackground === undefined) {
      for (const item of row.items ?? []) if (item.tool) lastCall = Math.max(lastCall, item.tool.startedAt ?? row.at);
    }
    // A subagent the turn started is a call too, at its start line's time (the earliest of its group,
    // runningTray.ts): its own Agent call may draw no row, and the steer before it read as late, so
    // the start line drew over the steer once the turn ended (leo-0522-midturn-inbox, d-steer-order).
    else if (row.kind === "subagentStarted" && row.inBackground === undefined) lastCall = Math.max(lastCall, row.at);
  }
  if (late < 0) return rows;
  const answerIndex = answerAt(rows.slice(0, end));
  // The agent's text just over the first late steer moves with the answer: the reply it was writing when the
  // steer came, held open over the steer while unread, so the bubble draws over the whole reply (#56293,
  // agent-pane-steer-split.test.ts, `steerOverReply`). A reply that ended before the steer, or that acpmux
  // said the agent read the steer under (direct.ts `steer_read`), stays over it when the answer is already under it
  // (Leo, 2026-11-17: "the message you sent after my steer... shot up.
  // instead of landing after my steer prompt"; carriedSteerOrder.test.ts,
  // transcript-completed-fold.test.ts).
  let from = late;
  // ends: `from` walks back to the first row or the preceding change of author.
  if (answerIndex < late || rows[late]!.steerOverReply) while (from > 0 && isOwnText(rows[from - 1]!)) from -= 1;
  const region = rows.slice(from, end);
  const steers = region.filter(isLateSteer);
  const said = region.filter(isOwnText);
  // Nothing to move without an answer among the movers, or when it already reads in this order.
  const answer = rows[answerIndex];
  if (!answer || !said.includes(answer)) return rows;
  const work = region.filter((row) => !isLateSteer(row) && !isOwnText(row));
  const reordered = [...work, ...steers, ...said];
  if (reordered.every((row, at) => row === region[at])) return rows;
  return [...rows.slice(0, from), ...reordered, ...rows.slice(end)];
}

const isLateSteer = (row: AcpmuxRow) => row.kind === "user" && continuesTurn(row) && sentByPerson(row);
const isOwnText = (row: AcpmuxRow) => row.kind === "assistant" && row.inBackground === undefined;

/// A reply with something to read: an empty text segment is never a takeaway.
const isReply = (row: AcpmuxRow) => isAnswer(row) && !isVisiblyEmptyText(row.text);
const isFinalAnswer = (row: AcpmuxRow) => isReply(row) && row.assistantPhase === "final_answer";

/// A fold holds a mix when the agent's messages sit between its work (Codex's "N previous
/// messages"); work alone is one stretch, its "Worked for".
const foldMixesMessages = (work: readonly AcpmuxRow[]) =>
  work.some(isReply) && work.some((row) => row.kind !== "assistant" && !(row.kind === "user" && !row.incoming));
/// The fold's messages, as Codex counts them: each agent message, call or thought, and report received.
const foldedMessages = (work: readonly AcpmuxRow[]) =>
  work.reduce(
    (n, row) =>
      n +
      (row.kind === "activity"
        ? Math.max(1, row.items?.length ?? 0)
        : isReply(row) || row.kind !== "assistant"
          ? 1
          : 0),
    0,
  );

/// One disclosure of a finished turn; the final one holds its answer and the work after it.
/// `until`: when the stretch ended, at the next incoming message; undefined for the last.
export type FoldSegment = {
  anchor: AcpmuxRow;
  rows: AcpmuxRow[];
  takeaway?: AcpmuxRow;
  after?: AcpmuxRow[];
  until?: number;
};

/// A message into the running turn that splits its fold (`inOrder`): the person's steer, or another
/// agent's message the turn answered. A hidden one or one drawing nothing (a lone ".", dropped by
/// shapeTurn) splits nothing, so the fold keys from raw rows (`foldStarts`) split where the drawn turn does.
const splitsFold = (row: AcpmuxRow) =>
  row.kind === "user" && continuesTurn(row) && row.incoming?.kind !== "hidden" && !isVisiblyEmptyMessage(row);
/// The person's own steer, which stays in sight; another agent's message folds like work.
const isOwnSteer = (row: AcpmuxRow) => !row.incoming && !row.received;
/// Whether `row` starts a new fold, `replied`: a reply to the person drew since the last start.
/// The person's steer always does: it and the reply before stay in sight under every arm. Another agent's
/// message does only after a reply that stays in sight beside the closed fold; otherwise the fold above
/// would close onto the next with nothing between, so it folds into the nearest fold. The default
/// `answer` arm keeps one work disclosure across received messages; only a personal steer splits it.
/// Under `umbrella` the person's steer splits only after such a reply too (`umbrellaSteers`).
const startsFold = (row: AcpmuxRow, replied: boolean) =>
  splitsFold(row) &&
  (isOwnSteer(row) ? replied || !umbrellaSteers() : replied && experimentArm(turnFoldReplies) !== "answer");
/// A reply that lets another agent's message start a fold (`startsFold`), read the same off the drawn
/// body (foldSegments) and raw rows (`foldStarts`): one the turn draws (a bare "." only where it
/// answers the person, `answeringPerson`), not a background turn's.
const repliesInFold = (row: AcpmuxRow) => isReply(row) && row.inBackground === undefined && !isVisiblyEmptyMessage(row);

/// Indexes of rows in `rows` (from `start`, the prompt, to `end`) that start a fold once the turn is split
/// in order: the rows foldSegments splits at, read off the unshaped transcript for the fold keys
/// (`openFolds`, `turnFoldFor`). A bare "." counts as a reply only where drawn: when it answers the
/// person's prompt (`answeringPerson`); shapeTurn drops it elsewhere.
function foldStarts(rows: readonly AcpmuxRow[], start: number, end: number): number[] {
  const starts: number[] = [];
  const body = answeringPerson(rows[start]!, rows.slice(start + 1, end));
  let replied = false;
  for (let at = 0; at < body.length; at += 1) {
    const row = body[at]!;
    if (startsFold(row, replied)) {
      starts.push(start + 1 + at);
      replied = false;
    } else if (repliesInFold(row)) replied = true;
  }
  return starts;
}

/// Once the turn finishes, its intermediate dialogue and received reports fold. The original prompt stays
/// the first disclosure's stable anchor even if the answer or a steer's row changes.
/// `inOrder` (turnFoldSteered.experiment.ts): each mid-turn message ends a disclosure, and later work folds
/// under its own, anchored at that message, so no row draws above a message it came after. The person's
/// steer closes the stretch before it, in sight; another agent's message after a reply opens the next stretch
/// as its first entry (Leo, 2026-11-07, on received messages: "fold ... into the worked for as well? Like the nearest one?").
export function foldSegments(opener: AcpmuxRow, rows: readonly AcpmuxRow[], inOrder = false): FoldSegment[] {
  const drawn = rows.filter((row) => row.kind !== "typing");
  const pieces: { anchor: AcpmuxRow; rows: AcpmuxRow[]; hasReply: boolean }[] = [
    { anchor: opener, rows: [], hasReply: false },
  ];
  for (const row of drawn) {
    const piece = pieces.at(-1)!;
    // A compaction that ended under the person's steer (direct.ts puts its note where its live line stood)
    // stays with the stretch the steer closed, in sight above the steer's Worked for (Leo, 2026-11-25: "the worked for collapsing the
    // compaction and then the next worked for + thinking is weird").
    const parent = pieces.at(-2);
    if (inOrder && parent && row.kind === "compaction" && !piece.rows.length && isOwnSteer(piece.anchor)) {
      parent.rows.push(row);
      if (!parent.hasReply && repliesInFold(row)) parent.hasReply = true;
      continue;
    }
    if (!inOrder || !startsFold(row, piece.hasReply)) {
      piece.rows.push(row);
      if (inOrder && !piece.hasReply && repliesInFold(row)) piece.hasReply = true;
    } else if (isOwnSteer(row)) {
      piece.rows.push(row);
      if (!piece.hasReply && repliesInFold(row)) piece.hasReply = true;
      pieces.push({ anchor: row, rows: [], hasReply: false });
    } else {
      pieces.push({ anchor: row, rows: [row], hasReply: repliesInFold(row) });
    }
  }
  // The turn's answer is read over the whole turn, as one fold reads it: the fold holding it ends on
  // it, and later work in that fold folds with the earlier work.
  const answer = drawn[answerAt(drawn)];
  return pieces.map((piece, index) => {
    const next = pieces[index + 1];
    const final = answer ? piece.rows.indexOf(answer) : -1;
    return {
      anchor: piece.anchor,
      rows: final < 0 ? piece.rows : piece.rows.slice(0, final),
      ...(final >= 0 && {
        takeaway: answer,
        after: piece.rows.slice(final + 1),
      }),
      ...(next && { until: next.anchor.at }),
    };
  });
}

/// Work that is only a compaction's note (the person's steers aside): a steered /compact.
export const onlyCompaction = (rows: readonly AcpmuxRow[]) => {
  const own = rows.filter((row) => row.kind !== "user");
  return own.length > 0 && own.every((row) => row.kind === "compaction");
};

/// The calls `rows` made, as a fold's line counts them.
function callsIn(rows: readonly AcpmuxRow[]): number {
  let count = 0;
  for (let i = 0; i < rows.length; i += 1) {
    const row = withoutDraftsRow(rows[i]!);
    if (!row || row.kind !== "activity" || !row.items) continue;
    for (let j = 0; j < row.items.length; j += 1) {
      if (row.items[j]!.tool) count += 1;
    }
  }
  return count;
}

/// Names of the subagents `body` draws a row for (groups, started and done lines).
function shownAgentNames(body: readonly AcpmuxRow[]): ReadonlySet<string> {
  const names = new Set<string>();
  for (let i = 0; i < body.length; i += 1) {
    const row = body[i]!;
    if (!(isSubagentGroup(row) || row.kind === SUBAGENT_STARTED || row.kind === SUBAGENT_DONE)) continue;
    const subagents = row.subagents;
    if (!subagents) continue;
    for (let j = 0; j < subagents.length; j += 1) names.add(subagents[j]!.name.trim());
  }
  return names;
}

/// An activity row whose items are all Agent calls (agentCalls.ts) for a subagent `shown` already draws
/// a row for, matched by call name. An Agent call with no subagent row (failed before acpmux named one) never counts.
const onlySpawnsShownAgents = (row: AcpmuxRow, shown: ReadonlySet<string>) =>
  row.kind === "activity" &&
  (row.items?.length ?? 0) > 0 &&
  row.items!.every((item) => {
    const call = item.tool && agentCall(item.tool);
    return call !== undefined && shown.has(call.description.trim());
  });

/// A segment's work that is only subagents: their rows and the Agent calls that spawned them
/// (`onlySpawnsShownAgents`). Started and failed lines stay beside the fold (`staysOut`), so the work may hold only the call.
function subagentsOnly(work: readonly AcpmuxRow[], shown: ReadonlySet<string>): boolean {
  let sawAny = false;
  for (let i = 0; i < work.length; i += 1) {
    const row = withoutDraftsRow(work[i]!);
    if (!row) continue;
    sawAny = true;
    if (
      !(
        isSubagentGroup(row) ||
        row.kind === SUBAGENT_STARTED ||
        row.kind === SUBAGENT_DONE ||
        onlySpawnsShownAgents(row, shown)
      )
    ) {
      return false;
    }
  }
  return sawAny;
}

const isUnsent = (row: AcpmuxRow) => Boolean(row.pending || row.failed);

/// Whether the last turn `[start, end)` already ended and only carries an optimistic follow-up
/// prompt at its tail (`pending: true`, not a steer into a running turn). While `working` flips
/// `true` before acpmux echoes `user_message` and clears `pending`, the completed turn before that
/// follow-up must stay settled (`!live`) so its folded tool groups, duration, and footer do not
/// unfold or pick up the new turn's `turnStartedAtMs`.
function hasEndedBeforePendingFollowUp(rows: readonly AcpmuxRow[], start: number, end: number): boolean {
  let pendingAt = -1;
  let pendingIsSteer = false;
  for (let at = end - 1; at > start; at -= 1) {
    const row = rows[at]!;
    if (row.kind === DATE || row.kind === SINCE_DIVIDER) continue;
    if (row.kind === "user") {
      if (row.pending === true && !row.failed && !row.incoming && !row.received && !continuesTurn(row)) {
        pendingAt = at;
        pendingIsSteer = sentSteer(row);
        break;
      }
      if (row.failed) continue;
      return false;
    }
    // Work rows after a pending prompt mean the earlier turn is still actively running
    // (a queued prompt sitting behind in-flight work), not an ended turn followed by a new send.
    return false;
  }
  if (pendingAt < 0) return false;
  for (let at = pendingAt - 1; at > start; at -= 1) {
    const row = rows[at]!;
    if (row.kind === "compaction" && row.compaction?.state === "running") return false;
    if (row.kind === BACKGROUND_TURN && row.background?.running === true) return false;
    if (row.kind === "assistant" && row.streaming === true) return false;
    if (row.kind === "activity") {
      if (
        (row.items ?? []).some(
          (item) =>
            item.tool &&
            (item.tool.status === "in_progress" || item.tool.status === "running" || item.tool.status === "pending"),
        )
      ) {
        return false;
      }
    }
    if (row.kind === "turnSummary") {
      if (row.continued && hidesContinuedSummary(rows.slice(start + 1, end), at - (start + 1), true)) return false;
      return true;
    }
    // If the pending row carries `delivery.queued` (`sentSteer`), any non-decorative row between it
    // and an earlier `turnSummary` indicates a live self-started stretch after that summary rather
    // than a fresh follow-up after an idle completed turn.
    if (pendingIsSteer && row.kind !== DATE && row.kind !== SINCE_DIVIDER) return false;
  }
  return false;
}

/// The tagged ask (nextStepAsk.ts) of the reply just before a non-person message (another agent's, a
/// notice) steered into the turn, with that reply: the newest such, if the person said nothing after it.
/// Each steer's reply is the last words before it (`repliesIn`); a cut-off reply stays in sight (`keptOut`).
function steeredAsk(body: readonly AcpmuxRow[]): { reply: AcpmuxRow; ask: NextStepAsk } | undefined {
  let steered = false;
  for (let at = body.length - 1; at >= 0; at -= 1) {
    const row = body[at]!;
    if (row.kind === "user") {
      // The person's own steer replies to what came before it.
      if (!row.incoming && !row.received) return undefined;
      steered = true;
      continue;
    }
    if (!steered || !isReply(row)) continue;
    const ask = nextStepAsk(row.text);
    if (ask?.question) return { reply: row, ask };
    steered = false;
  }
  return undefined;
}

/// Ids of a finished turn's replies to the person, which keep their action row inside the open fold
/// (model.ts hasReplyActions): each takeaway and the last words before each steer or received message.
/// Short narration between steps stays quiet.
function repliesIn(body: readonly AcpmuxRow[]): Set<string> {
  const replies = new Set<string>();
  let stepped = false;
  let answered = false;
  for (let at = body.length - 1; at >= 0; at -= 1) {
    const row = body[at]!;
    if (row.kind === "user") {
      stepped = answered = false;
      continue;
    }
    if (isReply(row) && (isTakeaway(row) || (row.assistantPhase === undefined && !stepped && !answered))) {
      replies.add(row.id);
      answered = true;
    }
    if (isWork(row)) stepped = true;
  }
  return replies;
}

/// The rows a closed "Worked for" draws for `rows`: rows `out` keeps in sight as `outside` draws them,
/// and each stretch of hidden work between them as closed run lines, one per stretch (`groups`) or per
/// run (`runs`). A line counts calls only; short notes go with it as quiet lines; an edit stays on the
/// edits card and its step's other calls go on the line (`lineWork`); another agent's message beside a
/// run stays as its line (`isReceivedLine`) and folds with that run (messageRuns.ts); anything else
/// hidden stays under "Worked for". A line keeps its first run's id, so opening the fold keeps it in
/// place rather than fading it out and redrawing.
/// Leo, 2026-11-07, on a closed turn whose received message and calls had gone: "some of the tool calls, like, literally just get swallowed."
function aroundReplies(
  rows: readonly AcpmuxRow[],
  out: (row: AcpmuxRow) => boolean,
  outside: (rows: readonly AcpmuxRow[]) => AcpmuxRow[],
  arm: "groups" | "runs",
  keep: ReadonlySet<string>,
  edits: boolean,
): AcpmuxRow[] {
  const shaped: AcpmuxRow[] = [];
  let stretch: AcpmuxRow[] = [];
  const line = (run: AcpmuxRow): AcpmuxRow => ({
    ...run,
    settled: true,
    foldRun: true,
    version: run.version * RUN_STATES + 3,
  });
  const flush = () => {
    // A call with no input draws as nothing, as in the open fold (withoutDrafts, after mergeShortNotes),
    // so a draft-only row still ends a run there.
    const all: AcpmuxRow[] = [];
    for (let i = 0; i < stretch.length; i += 1) {
      const row = stretch[i]!;
      if (isEdit(row)) {
        const extra = lineWork(row);
        if (extra) all.push(extra);
      } else {
        all.push(row);
      }
    }
    stretch = [];
    // Another agent's message keeps its line only beside a run, which it folds with (messageRuns.ts);
    // messages alone fold under Worked for, as work does.
    if (arm === "runs") {
      const merged = mergeShortNotes(all, keep, edits);
      const drawn: AcpmuxRow[] = [];
      let hasRun = false;
      for (let i = 0; i < merged.length; i += 1) {
        const row = withoutDraftsRow(merged[i]!);
        if (!row) continue;
        drawn.push(row);
        if (isRun(row)) hasRun = true;
      }
      if (!hasRun) return;
      for (let i = 0; i < drawn.length; i += 1) {
        const row = drawn[i]!;
        if (isRun(row)) shaped.push(line(row));
        else if (isReceivedLine(row)) shaped.push(row);
      }
      return;
    }
    const work: AcpmuxRow[] = [];
    let from = -1;
    let to = -1;
    let toolCount = 0;
    for (let i = 0; i < all.length; i += 1) {
      const row = withoutDraftsRow(all[i]!);
      if (!row) continue;
      const idx = work.length;
      work.push(row);
      if (isRun(row)) {
        if (from === -1) from = idx;
        to = idx;
        toolCount += row.toolCount ?? 0;
      }
    }
    if (from === -1) return;
    const receivedBefore: AcpmuxRow[] = [];
    const receivedAfter: AcpmuxRow[] = [];
    const items: AcpmuxActivity[] = [];
    const joined: string[] = [];
    let version = 0;
    for (let i = 0; i < work.length; i += 1) {
      const row = work[i]!;
      if (i >= from && i <= to && (isRun(row) || isShortNote(row))) {
        if (isRun(row)) {
          const rowItems = row.items;
          if (rowItems) {
            for (let j = 0; j < rowItems.length; j += 1) items.push(rowItems[j]!);
          }
        } else {
          items.push({ kind: "note", text: row.text!.trim() });
        }
        joined.push(row.id);
        version = mixVersion(version, row.version);
      }
      if (isReceivedLine(row)) {
        if (i < from) receivedBefore.push(row);
        else if (i > from) receivedAfter.push(row);
      }
    }
    for (let i = 0; i < receivedBefore.length; i += 1) shaped.push(receivedBefore[i]!);
    shaped.push(
      line({
        ...work[from]!,
        items,
        toolCount,
        joined,
        version,
      }),
    );
    for (let i = 0; i < receivedAfter.length; i += 1) shaped.push(receivedAfter[i]!);
  };
  for (const row of rows) {
    if (out(row)) {
      flush();
      shaped.push(...outside([row]));
    } else {
      stretch.push(row);
      // A render card keeps its place among the replies.
      shaped.push(...outside([row]));
    }
  }
  flush();
  return shaped;
}

/// Another agent's message in a finished turn, drawn as one line (IncomingMessageCard.tsx).
const isReceivedLine = (row: AcpmuxRow) => row.kind === "user" && isLineRow(row) && !isWaitingMessage(row);

/// A turn prompt made of other agents' messages, not the person's: acpmux's inbox notice or one
/// agent's message. A finished turn's "Worked for" folds it as its first entries (``shapeTurn``,
/// ``shapedTurn``). A tool's fire stays in sight, as in a message run.
export const isAgentPrompt = (row: AcpmuxRow) =>
  isReceivedLine(row) &&
  !row.received &&
  (row.incoming?.kind === "inbox" ||
    (row.incoming?.kind === "message" &&
      !row.incoming.message.fromPerson &&
      row.incoming.message.notice?.severity !== "fire"));

/// A turn prompt that is acpmux's own or tooling-labeled (incomingMessage.ts `tooling`: surge digest,
/// turn cap, inbox digest): treated as a call, so the turn joins the bare "Worked for" around it. Leo,
/// 2026-11-29: "this becomes literally empty worked for 0s because of the "held during a message surge" … if it's our own tooling we need to make it count as/look liek a tool call … so then instead of worked for 0s with this it just goes into the lower 17".
const isToolingPrompt = (row: AcpmuxRow) => row.incoming?.kind === "message" && row.incoming.message.tooling === true;

/// A row that starts a turn and folds into its "Worked for" as the first entry: another agent's
/// message (``isAgentPrompt``) or a harness-written row (backgroundRuns.ts `harnessWork`).
const foldsAsWork = (row: AcpmuxRow) => isAgentPrompt(row) || harnessWork(row) !== undefined;

/// A harness-written row that is work of the stretch it arrived in, as a call's end is: a
/// ``harnessWork`` row, a subagent's end, a background command's end. A failed one is not: it stays in sight for Retry.
const harnessEnd = (row: AcpmuxRow) =>
  harnessWork(row) !== undefined ||
  (row.kind === SUBAGENT_DONE && isEndState(row.subagents?.[0]?.state)) ||
  (row.kind === "backgroundTask" &&
    (row.backgroundTask?.state === "completed" || row.backgroundTask?.state === "stopped"));
const isEndState = (state: string | undefined) =>
  state === "completed" || state === "cancelled" || state === "disconnected";
export const liveFoldedWork = (row: AcpmuxRow) =>
  (row.kind === SUBAGENT_DONE && isEndState(row.subagents?.[0]?.state)) ||
  (row.kind === "backgroundTask" &&
    (row.backgroundTask?.state === "completed" || row.backgroundTask?.state === "stopped")) ||
  (row.kind === "user" && row.incoming?.kind === "message" && row.incoming.message.lineOrigin === "subagent");

/// `turn` (an ended turn's rows) with each harness-written burst moved into the stretch it followed,
/// before the ending summary, so it folds under that stretch's "Worked for" like a call after the answer
/// (Leo, 2026-11-24: "we can indeed treat them as tool calls, even though they're bursted at the end/start of turns. thereby we can have them be folded properly too."). A burst counts when only such rows and replies drawing nothing lie between that summary and the next (or the turn's end); a quiet turn they start joins the stretch before it. A burst starting a turn with something to show starts that turn's fold (`foldTailTurn`). The person's steer, a reply and a failure never move. Without a burst, `turn` itself.
function harnessIntoStretches(turn: AcpmuxRow[]): AcpmuxRow[] {
  const stretches: AcpmuxRow[][] = [[]];
  for (const row of turn) {
    stretches.at(-1)!.push(row);
    if (row.kind === "turnSummary") stretches.push([]);
  }
  if (stretches.length < 2) return turn;
  let moved = false;
  // A quiet burst joins the nearest earlier stretch that is not itself quiet.
  let into = 0;
  for (let at = 1; at < stretches.length; at += 1) {
    const stretch = stretches[at]!;
    const rows = stretch.filter((row) => row.kind !== "turnSummary");
    const burst = rows.filter(harnessEnd);
    const quiet = burst.length > 0 && rows.every((row) => harnessEnd(row) || isVisiblyEmptyMessage(row));
    if (!quiet) {
      into = at;
      continue;
    }
    const target = stretches[into]!;
    const end = target.at(-1)?.kind === "turnSummary" ? target.length - 1 : target.length;
    target.splice(end, 0, ...burst);
    stretches[at] = stretch.filter((row) => !harnessEnd(row));
    moved = true;
  }
  return moved ? stretches.flat() : turn;
}

/// Count of messages from other agents in `rows`; an inbox notice counts the messages it brought (as messageRuns.ts does).
function receivedAgentMessages(rows: readonly AcpmuxRow[]): number {
  let received = 0;
  for (const row of rows)
    if (isReceivedLine(row) && row.kind === "user")
      received += row.incoming?.kind === "inbox" ? Math.max(1, inboxCounts(row.incoming.notice).messages) : 1;
    // A subagent's "Report from" line a background turn's fold holds as its first entry counts as one.
    else if (harnessWork(row) === "report") received += 1;
  return received;
}

/// Count of messages `rows` sent to other agents, from their calls. Grouping every step's calls
/// (toolGroups.ts) is costly at a chat's open, so a fold label asks only when it reads it (`shapeTurn`);
/// the default `calls` arm counts received messages only.
function sentAgentMessages(rows: readonly AcpmuxRow[]): number {
  let sent = 0;
  for (const row of rows) if (row.kind === "activity" && row.items?.length) sent += sentMessages(row.items);
  return sent;
}

/// Messages one step's calls sent, cached by its immutable items array: a running turn's "Worked for"
/// is reshaped on every record, and regrouping earlier steps (toolGroups.ts) was most of that cost
/// (bench/replay-under-load.bench.ts --profile).
const sentCounts = new WeakMap<readonly AcpmuxActivity[], number>();
function sentMessages(items: readonly AcpmuxActivity[]): number {
  const kept = sentCounts.get(items);
  if (kept !== undefined) return kept;
  let sent = 0;
  for (const group of toolGroups(items))
    sent +=
      group.type === "sendGroup"
        ? group.entries.length
        : group.type === "message" ||
            group.type === "send" ||
            (group.type === "subsession" && group.call.tool === "send")
          ? 1
          : 0;
  sentCounts.set(items, sent);
  return sent;
}

/// A step's calls other than its edits (which the edits card draws): they stay on the closed fold's
/// line under the step's open-fold id (`FOLDED`), so the card keeps the step's id. `partial`: a Find
/// match (chatFind.ts isFindRow) in an edit's diff opens the fold to the whole step. Undefined when the step only edited.
function lineWork(row: AcpmuxRow): AcpmuxRow | undefined {
  const items = (row.items ?? []).filter((item) => !isEditTool(item.tool));
  const calls = items.filter((item) => item.tool).length;
  return calls
    ? {
        ...row,
        id: `${row.id}${FOLDED}`,
        items,
        toolCount: calls,
        partial: true,
      }
    : undefined;
}

function shapeTurn(
  user: AcpmuxRow,
  turn: AcpmuxRow[],
  expanded: Folds,
  foldOpen: boolean,
  live: boolean,
  last: boolean,
  retryable: boolean,
  retryTarget: boolean,
  clockOffset = 0,
  agentFamily?: string,
  trayAgents = 0,
  endedBackground: ReadonlySet<string> = new Set(),
  turnStartedAtMs?: number,
  // The conclusion is knowable before `turn_result`: the final answer is marked and the summary is the
  // provisional one below. Rows only an ended turn draws are drawn now, in place, so the end swaps
  // nothing under the reader (Leo, 2026-11-22: "Stop adding dingleberries of tool calls and nonsense that shifts poorly").
  concluding = false,
  // The pass is already noted as the running turn's shape (`notedLiveShape`): note no other.
  noted = false,
  turnModelHeardAtMs?: number,
): AcpmuxRow[] {
  const end = turn.findIndex((row) => row.kind === "turnSummary");
  if (end < 0) {
    // The person steered into the running turn: earlier work is a finished stretch and the turn goes on
    // under it (cmux#66217, `steeredLiveTurn`).
    if (live && !concluding) {
      const steered = steeredLiveTurn(
        user,
        turn,
        expanded,
        foldOpen,
        last,
        clockOffset,
        agentFamily,
        trayAgents,
        endedBackground,
        turnStartedAtMs,
        turnModelHeardAtMs,
      );
      if (steered) return steered;
    }
    const final = turn.find(isFinalAnswer);
    if (final) {
      // The final answer starts the folded presentation before turn_result: reuse the settled projection,
      // drop its footer, keep the live status below the answer.
      const concluding = (rows: AcpmuxRow[]): AcpmuxRow[] => {
        const answer = rows.find(isFinalAnswer) ?? final;
        const provisional: AcpmuxRow = {
          id: `concluding-${user.id}`,
          version: 1,
          at: answer.at,
          kind: "turnSummary",
          status: "completed",
          // The running header's start as it read it (`turnClock`): the turn's own, else its rows'.
          ...(turnStartedAtMs !== undefined && { turnStartedAtMs }),
          durationMs: Math.max(0, answer.at - (turnStartedAtMs ?? user.at)),
        };
        const body = shapeTurn(
          user,
          [...rows, provisional],
          expanded,
          foldOpen,
          true,
          last,
          false,
          false,
          clockOffset,
          agentFamily,
          trayAgents,
          endedBackground,
          turnStartedAtMs,
          true,
        ).filter((row) => row.id !== provisional.id);
        if (!live) return body;
        const line = liveTurn(
          user,
          rows,
          clockOffset,
          trayAgents,
          turnStartedAtMs,
          false,
          false,
          turnModelHeardAtMs,
        ).at(-1);
        return line ? [...body, line] : body;
      };
      // The pane's bypass compares what it drew with this pass's shape (`notedLiveShape`).
      return live ? notedLiveShape(user, turn, concluding, drawnTurn(expanded, live)) : concluding(turn);
    }
  }
  // A running turn shows work live under its status; a non-running one without a summary draws as it came.
  if (end < 0)
    return live
      ? shapedLiveTurn(
          user,
          turn,
          [
            clockOffset,
            trayAgents,
            turnStartedAtMs,
            turnFoldStyle(agentFamily).conclusion && isAgentPrompt(user),
            expanded.has(`${WORKED}-${user.id}`),
            turnModelHeardAtMs,
          ],
          drawnTurn(expanded, live),
        )
      : last
        ? withRenderRows(turn.flatMap(withoutDrafts))
        : settledWithoutSummary(turn);
  // A live pass of an ended turn draws the agent's own tail (`liveTurn` below), and the pane's bypass
  // compares its drawing with this shape. Without noting it, the shape was the running prompt's ("Working
  // for" vs drawn "Worked for"), so each later call redrew the pane: 109 of 2161 records in a replay
  // window under load (replay-under-load RENDERS=1, `drewShaped/differs:worked`).
  if (live && !concluding && !noted)
    return notedLiveShape(
      user,
      turn,
      (rows) =>
        shapeTurn(
          user,
          rows,
          expanded,
          foldOpen,
          live,
          last,
          retryable,
          retryTarget,
          clockOffset,
          agentFamily,
          trayAgents,
          endedBackground,
          turnStartedAtMs,
          false,
          true,
          turnModelHeardAtMs,
        ),
      drawnTurn(expanded, live),
    );
  const summary = turn[end]!;
  // The agent's wrap-up call (wrapUp.ts) is the card, not a work row.
  const worked = turn.slice(0, end);
  const wrapUp = summary.status === "completed" ? lastWrapUp(worked) : undefined;
  // A run of only hidden discovery (ToolSearch) is no work: no "Worked for". Nor is a step that draws
  // no row once the turn ends (`drawsNoWork`): a turn dying on an API error after an omitted thought
  // folded to an empty "Worked for" (c-763204aef8).
  const body = withoutWrapUp(worked).filter(
    (row) => !isVisiblyEmptyMessage(row) && !hidesEveryCall(row) && !drawsNoWork(row),
  );
  // Each harness family ends a turn as its own app does (Leo, 2026-11-01: "separate it per
  // harness/model family. claude gets claude behaviour, codex gets codex"). Codex and ChatGPT fold
  // the whole turn's work under one "Worked for". Claude, as Claude desktop: no "Worked for"; each
  // run of calls, the short notes inside it with it, folds into its own summary line, and a longer
  // message between runs stays in place (Leo, 2026-11-04: "you can't do it for Claude ... it's just
  // too lossy if you do it for Claude"); its whole-turn "Worked for" is an opt-in only.
  // The family's row of the one table (turnFoldStyle.ts) says how: Codex and ChatGPT under one
  // "Worked for", Claude, Gemini and Muse with no turn fold.
  // A turn with little to hide draws flat, as the in-place family does (`foldsTurn`).
  const family = turnFoldStyle(agentFamily);
  // Flat: the family folds turns but this one has little to hide. Replies stay plain (no `settled`, no
  // `foldedReply`), so every answer reads as drawn (replyAlwaysVisible.test.ts), unlike `runs`, whose
  // earlier replies draw as folded notes.
  const flat =
    family.conclusion && compactShortTurnsOn() && !foldsTurn(user, body, summary, live ? turnStartedAtMs : undefined);
  const style = flat ? CLAUDE_IN_PLACE : family;
  // Other agents' messages that started the turn fold into its "Worked for" once it ends, as its
  // first entries (Leo, 2026-11-07: "fold the receiving and sending messages into the worked for as
  // well? Like the nearest one?"); shapedTurn draws them there.
  // A row the harness wrote that started the turn (a task notification, a peer's message, an inbox
  // relay, a subagent's "Report from" line) is the turn's first call, folded the same way
  // (`foldsAsWork`; Leo, 2026-11-24: "we can initiate the Worked for with these background tasks as
  // actual tool calls").
  const foldsPrompt = !live && style.conclusion && foldsAsWork(user);
  // Notification turns can hold an empty assistant segment and a bookkeeping summary. With no visible
  // prompt or work, omit the whole turn and its footer.
  if (isVisiblyEmptyMessage(user) && body.length === 0 && summary.status === "completed") return [];
  // Each mid-turn message ends a fold of its own (`inOrder`, foldSegments), so later work folds below
  // it and nothing draws above a message it came after.
  const inOrder = style.conclusion && foldsInOrder();
  const segments = foldSegments(user, body, inOrder);
  const answer = segments.find((segment) => segment.takeaway)?.takeaway;
  // The turn's one clock (`turnClock`): "Worked for" reads what "Working for" read, same start and end.
  // Timed work is read once: the clock reads its spans and the footer's Timeline draws them.
  const timedWork = turnWork(body);
  const workedDurationMs = turnClock(user, body, live ? turnStartedAtMs : undefined, summary, timedWork).durationMs;
  // A tagged ask the answer ends on (nextStepAsk.ts) draws as a card under it, answerable until a
  // later prompt picks one of its answers or the person moves on past a later card
  // (`settleNextSteps`), whatever turns come between. Read once per ended turn, never while the turn
  // runs. A turn that stopped or failed keeps the ask in its prose.
  // The agent's wrap-up question goes before a tagged ask in its prose. A wrap-up with no question
  // is still the turn's card, drawn as nothing (NextStepCard.tsx): it takes back an earlier question
  // and settles older cards, but the agent's recap is its answer's own prose.
  // Another agent's message that opens the next turn answers nothing: the question was the person's
  // to answer, and it stays theirs (Leo, 2026-11-06, on a question the next agent's message took
  // back: "we want to keep these things rendered, and perhaps persistent at the bottom").
  // The concluding projection runs while the answer's text is still arriving, and a half-written ask
  // parses differently with every delta: for a "Should ...?" ask the question alone reads as
  // yes-or-no (Yes / Not now), its first listed answer as no answer list at all, the second as the
  // list. Drawing each reading in turn would put the card on screen, take it away and bring it back
  // under a reader whose bottom is pinned -- the shift Leo named (ask-2447b44f40) -- and would offer
  // answers the agent never wrote. So the ask is read only once the answer's own completion signal
  // says its text is whole: `textComplete` (direct.ts, Codex's `item/completed`), or a row that is no
  // longer streaming. An ended turn (`!live`) reads it as before.
  const answerComplete = answer === undefined || answer.textComplete === true || answer.streaming !== true;
  const tagged =
    (!live || concluding) && answerComplete && !wrapUp && summary.status === "completed"
      ? nextStepAsk(answer?.text)
      : undefined;
  // A tagged ask another message cut off: another agent's message steered into the turn, the agent
  // answered that instead, so the ask is no longer the last word. It is still the person's question
  // (Leo, 2026-11-06: "It was about you asking a question to me that had a question-answer response and then another message from another agent interrupted you and then there's nothing now"): its card draws under the reply that asked it.
  const cutOff =
    (!live || concluding) && answerComplete && !wrapUp && !tagged && summary.status === "completed"
      ? steeredAsk(body)
      : undefined;
  const nextStep = live && !concluding ? undefined : (wrapUp ?? tagged ?? cutOff?.ask);
  // The turn's last browser walkthrough, read once the turn has ended; drawn once.
  const walked = live && !concluding ? undefined : lastWalkthrough(worked);
  let walkedDrawn = false;
  // The next-step card draws once per turn.
  let cardDrawn = false;
  const shaped: AcpmuxRow[] = [];
  // A derived row's version must change whenever what it draws does: memoized rows and the height
  // cache compare versions only. Answer versions stay far below VERSION_SPAN.
  const version = summary.version * VERSION_SPAN + (answer?.version ?? 0);
  const edits: AcpmuxRow[] = [];
  const replies = repliesIn(body);
  // How the closed fold treats earlier replies (turnFoldReplies.experiment.ts). Default `answer` arm:
  // only the final answer stays beside the closed fold; earlier messages fold with the work and read
  // in order once opened, `replies` marking each so it keeps its action row (Lawrence, 2026-11-19:
  // "in collapsed, literally everything but final assistant message should be collapsed"). A reply
  // whose question another agent's message cut off stays out (`cutOff`). A turn with no answer (a
  // Codex turn failed before `final_answer`) keeps its last reply out so the fold never hides everything.
  const repliesArm = experimentArm(turnFoldReplies);
  let lastWords: AcpmuxRow | undefined;
  if (!answer) {
    for (let i = body.length - 1; i >= 0; i -= 1) {
      const row = body[i]!;
      if (replies.has(row.id) && row.inBackground === undefined) {
        lastWords = row;
        break;
      }
    }
  }
  // Under every arm, the fold never hides a reply the person is meant to read (`answerProse`): Lawrence's
  // "everything but final assistant message" is the narration and work around it, not an answer written
  // before a call (Leo: "bro the text getting overly hidden bug is here again", over a closed "Worked for
  // 16s" that hid a bulleted answer sent on by SendMessage, only its one-line receipt beside it).
  let keptByArm: ReadonlySet<string>;
  if (repliesArm === "answer") {
    const keptSet = new Set<string>(answerProse(body, answer));
    if (cutOff) keptSet.add(cutOff.reply.id);
    if (lastWords) keptSet.add(lastWords.id);
    keptByArm = keptSet;
  } else {
    keptByArm = replies;
  }
  const allSteerDialogue = steerDialogueIn(body);
  // The `stacked` and `inline` arms (turnFoldSteered.experiment.ts) fold the whole turn under one
  // Worked for: `stacked` keeps steers under the prompt (`stackSteers`), `inline` folds them in place.
  const steerLayout = style.conclusion && allSteerDialogue.size ? experimentArm(turnFoldSteered) : undefined;
  const foldsSteerReplies = steerLayout === "stacked" || steerLayout === "inline";
  let steerReplies: Set<string> | undefined;
  if (foldsSteerReplies) {
    steerReplies = new Set();
    for (let i = 0; i < body.length; i += 1) {
      const row = body[i]!;
      if (row.kind !== "user" && allSteerDialogue.has(row.id)) steerReplies.add(row.id);
    }
  }
  let keptOut: ReadonlySet<string> = keptByArm;
  if (steerReplies) {
    const filtered = new Set<string>();
    const cutOffId = cutOff?.reply.id;
    for (const id of keptByArm) {
      if (!steerReplies.has(id) || id === cutOffId) filtered.add(id);
    }
    keptOut = filtered;
  }
  let steerDialogue: ReadonlySet<string>;
  if (steerLayout === "inline") {
    steerDialogue = EMPTY_STRING_SET;
  } else if (steerReplies) {
    const filtered = new Set<string>();
    for (const id of allSteerDialogue) {
      if (!steerReplies.has(id)) filtered.add(id);
    }
    steerDialogue = filtered;
  } else {
    steerDialogue = allSteerDialogue;
  }
  // A steered turn still has one fold (Leo, 2026-11-07, on a closed "Worked for 5m 15s" with "Finished 2 background tasks and ran 8 commands" beside it: "this could have been, like, tucked inside the worked for"). The reply before the steer and the steer stay in sight (`steerDialogue`); the work around them stays under Worked for. Opened, run lines draw open, "as if you just expanded the whole worked for entirely" (turnFoldSteered.experiment.ts).
  const steeredArm = !inOrder && style.conclusion && allSteerDialogue.size ? experimentArm(turnFoldSteered) : undefined;
  const nested = steeredArm !== undefined && steeredArm !== "split";
  const runsOpen = nested && steeredArm !== "nested";
  let folded = false;
  // Where sub-sessions a folded turn started stay in sight (taskLine.experiment.ts).
  const taskLook = style.conclusion ? experimentArm(finishedTaskLook) : undefined;
  // A completed turn gets one fold for its work; personal steers keep their dialogue visible. Row
  // boundaries stay opensTurn/continuesTurn: an unrelated incoming prompt starts a separate turn.
  for (const segment of segments) {
    const said = segment.takeaway;
    const first = segment.anchor === user;
    // The turn's last disclosure ends with it: its status is the turn's.
    const final = segment.until === undefined;
    const before = segment.rows;
    const after = segment.after ?? [];
    // Work after the last answer folds with earlier work, so the answer stays last. Edits after it
    // join the card, so its Undo covers the whole turn.
    const id = `${WORKED}-${segment.anchor.id}`;
    // A turn started by another agent's message that only replied still ends on "Worked for": its
    // "Working for" stood over the message from the first frame (shapeLiveTurn `foldsPrompt`), and
    // losing the header would pull the message up. It holds the message alone, open until clicked
    // closed (`repliesOnly`); replies draw as they ran.
    const promptOnly = foldsPrompt && first && segments.length === 1 && repliesOnly([...before, ...after]);
    // A family with no turn fold draws as an open "Worked for" without the line.
    // Split in order, a received message in a fold that a history page started keeps its provisional
    // key (openFolds); a steer closing it anchors the next fold.
    const open =
      !style.conclusion ||
      foldOpen ||
      expanded.has(id) ||
      // A fold over another agent's message alone stays open (`promptOnly`); one over a harness row
      // closes like a call's.
      ((isStopped(summary) || (promptOnly && isAgentPrompt(user) && !isToolingPrompt(user))) &&
        !expanded.has(closedTurnFoldKey(id))) ||
      (inOrder &&
        [...before, ...after].some(
          (row) =>
            row.kind === "user" &&
            continuesTurn(row) &&
            expanded.has(`${WORKED}-${row.id}`) &&
            !segments.some((other) => other.anchor === row),
        ));
    // A call awaiting permission stays in sight: beside the closed fold, and in its run once opened
    // (TurnRows.tsx `staysInSight`).
    // The final answer always draws beside the closed line. Under `answer`, earlier replies fold with
    // the work (`keptOut`, Lawrence, 2026-11-19); other arms keep each reply in place (`aroundReplies`;
    // Leo, 2026-11-06: "your intermediate message got lost. that can never happen").
    // A `final_answer` before another agent's message counts as earlier: under `answer` only `said`
    // stays beside the fold. A turn that only replied to another agent (`promptOnly`) draws all replies.
    const outWhen = (opened: boolean) => (row: AcpmuxRow) =>
      ((repliesArm !== "answer" || promptOnly) && isFinalAnswer(row)) ||
      staysOut(row) ||
      (!opened && taskLook === "card" && startsTask(row)) ||
      (!opened &&
        (steerDialogue.has(row.id) ||
          keptOut.has(row.id) ||
          (row.kind === "activity" && (row.items ?? []).some((item) => awaitsPermission(item.tool)))));
    const out = outWhen(open);
    const work: AcpmuxRow[] = [];
    for (let i = 0; i < before.length; i += 1) {
      const row = before[i]!;
      if (!out(row)) work.push(row);
    }
    for (let i = 0; i < after.length; i += 1) {
      const row = after[i]!;
      if (!out(row)) work.push(row);
    }
    // A row drawn beside the closed fold is not in the card: the card takes its first row's id.
    // A file change with no input changed nothing (toolGroups.ts `isDraftCall`).
    for (let i = 0; i < work.length; i += 1) {
      const drawn = withoutDraftsRow(work[i]!);
      if (drawn && isEdit(drawn)) edits.push(drawn);
    }
    // A turn of only the agent's replies and the person's steers did no work to fold: it draws as it
    // ran (agent-pane-steer-split.test.ts). Reports from other agents fold like work.
    const dialogue = work.every(isDialogue);
    // Opened, a steer after the answer draws in the fold in its place, and the answer stays above it,
    // never moved under (Leo, 2026-11-12: "in this case you didnt respond to me at all..."). A card or
    // strip under it keeps it last. Only where the fold draws its work.
    const inPlace =
      open &&
      work.length > 0 &&
      !dialogue &&
      said !== undefined &&
      !(nextStep && !cutOff && said === answer) &&
      !(walked && said === answer && !walkedDrawn) &&
      after.some((row) => row.kind === "user" && steerDialogue.has(row.id));
    // Tasks this fold hides, one line each beside it (TaskLine.tsx).
    const tasks = !open && taskLook && taskLook !== "card" && work.length && !dialogue ? startedTasks(work) : [];
    const taskLine: AcpmuxRow | undefined = tasks.length
      ? {
          id: `${TASK_LINE}-${segment.anchor.id}`,
          version,
          at: segment.anchor.at,
          kind: TASK_LINE,
          tasks,
        }
      : undefined;
    // The label counts the fold's messages (`previous`), which can change while the summary's and
    // answer's versions don't: the count joins the version so the memoized row redraws.
    // A reply kept beside the fold (`keptOut`) is never counted. Messages from other agents that
    // started the turn fold in as its first entries (`foldsPrompt`).
    const hidden = promptOnly
      ? [user]
      : [...(foldsPrompt && first ? [user] : []), ...work.filter((row) => !keptOut.has(row.id))];
    const previous = style.countsMessages && foldMixesMessages(hidden) ? foldedMessages(hidden) : undefined;
    // Messages between agents count as calls by default (workedForMessages.experiment.ts). Received
    // ones are counted here; sent ones only where the label reads them (`sent`).
    const received = receivedAgentMessages(hidden);
    let sentCount: number | undefined;
    const sent = () => (sentCount ??= sentAgentMessages(hidden));
    const messagesArm = experimentArm(workedForMessages);
    // A turn split in order counts each fold's own calls; one fold counts the turn's.
    const calls = segments.length > 1 ? callsIn(work) : summary.toolCount;
    const toolCount = messagesArm === "calls" && calls !== undefined ? calls + received : calls;
    const named = messagesArm === "messages" && sent() + received > 0;
    // Unknown stays unknown (the label counts calls): a turn whose prompt is in an older page starts
    // at a row inside it, and the time since that row is too short.
    const durationMs =
      segments.length === 1
        ? workedDurationMs
        : first && user.kind !== "user"
          ? undefined
          : // The last fold ends at its own final answer: the turn's first one, before a steer, read
            // "Worked for 0s" under the steer (cmux#66217).
            Math.max(
              0,
              (segment.until ??
                body.find((row) => isFinalAnswer(row) && row.at >= segment.anchor.at)?.at ??
                summary.at) - segment.anchor.at,
            );
    // A fold with no time and nothing counted would read "0 tool calls" over, say, a lone subagent end:
    // it draws no fold, rows in place (`outside`); likewise a subagents-only turn with no time. A quick
    // one keeps "Worked for 0s" (`turnSpan`): its "Working for" stood while it ran, so the end swaps no
    // line for loose rows (Leo, 2026-11-25: "i think it was replacing the "worked for" as it went", after cmux#55191 dropped its fold).
    const shown = shownAgentNames(body);
    // Only with no reply of its own: a reply's turn folds a subagent's end under Worked for, as a call
    // (Leo, 2026-11-24: "we can indeed treat them as tool calls").
    const lone = said === undefined && subagentsOnly(work, shown);
    // A stretch before a steer whose only work was compacting the conversation draws no "Worked
    // for" of its own: its note stays in place, and the turn's one fold is the work after the steer
    // (Leo, 2026-11-25: "the worked for for collapsing the compaction and then the next worked for
    // + thinking is weird. layout shifts and awkward looking animations"). A /compact alone ends the
    // same way: its note ("Compacted · 152k → 18k") stays in the place its live "Compacting" line
    // held, never shut inside a "Worked for 1s" that hides what it did. A turn stopped mid-compaction
    // keeps its "You stopped after" line: the stop is news, and a stopped turn's fold opens, so the
    // note stays in sight under it (agent-pane-steer.test.ts, a forced Stop reads as a plain stop).
    const compactOnly = said === undefined && onlyCompaction(work) && !(final && isStopped(summary));
    const unlabeled =
      compactOnly ||
      (previous === undefined &&
        ((durationMs === undefined && !toolCount && callsIn(work) === 0) || (durationMs === undefined && lone)) &&
        sent() + received === 0);
    // A person-sent turn that only replied (no calls, no steers) still ends on "Worked for": its
    // "Working for" stood over the reply from the first frame (shapeLiveTurn), and losing the header
    // would pull the reply up. The closed line holds no rows.
    const holdsHeader =
      !foldsPrompt &&
      first &&
      segments.length === 1 &&
      style.conclusion &&
      headsOwnTurn(user) &&
      summary.status === "completed" &&
      body.some((row) => row.kind === "assistant") &&
      steerDialogue.size === 0 &&
      dialogue;
    // Such a line with nothing under it when closed reads as words alone, "Worked for 3s" with no
    // chevron and no toggle (`foldEmpty`, TurnRows.tsx `WorkedFor`), as a failed turn's does: a
    // chevron over nothing promises rows the line never opens to.
    let holdsNothing = false;
    if (holdsHeader) {
      const outClosed = outWhen(false);
      holdsNothing = true;
      for (let i = 0; i < before.length; i += 1) {
        const row = before[i]!;
        if (!outClosed(row) && withoutDraftsRow(row) !== undefined) {
          holdsNothing = false;
          break;
        }
      }
      if (holdsNothing) {
        for (let i = 0; i < after.length; i += 1) {
          const row = after[i]!;
          if (!outClosed(row) && withoutDraftsRow(row) !== undefined) {
            holdsNothing = false;
            break;
          }
        }
      }
    }
    if ((work.length && !dialogue && !unlabeled) || promptOnly || holdsHeader) {
      if (!promptOnly) folded = style.conclusion;
    } else if (lone) {
      // Its footer says no count or time under the subagent's row either (`footerSays`).
      folded = style.conclusion;
    }
    if ((work.length && !dialogue && !unlabeled) || promptOnly || holdsHeader) {
      const from = segment.anchor.at;
      // The `header` arm names the work on the line ("Worked for 5m 15s · Finished 2 background tasks
      // and ran 8 commands"), as every workedLine arm but `time` does. Its arms count edits too, so
      // they read every call the fold holds.
      const lineArm = experimentArm(workedLine);
      const collectWorkedRuns = steeredArm === "header" || lineArm !== "time";
      const workedRuns: AcpmuxActivity[] = [];
      // The calls the fold hides, for the line's counts when Settings > Advanced > Experiments > Fold
      // Summary Counts is on (`workedCountsText`): the switch is read at draw, so flipping it redraws.
      const foldCalls: AcpmuxActivity[] = [];
      for (let i = 0; i < hidden.length; i += 1) {
        const row = withoutDraftsRow(hidden[i]!);
        if (!row) continue;
        const isActivity = row.kind === "activity";
        const includeInWorked = collectWorkedRuns && (isRun(row) || (lineArm !== "time" && isActivity));
        if (!isActivity && !includeInWorked) continue;
        const rowItems = row.items;
        if (!rowItems) continue;
        for (let j = 0; j < rowItems.length; j += 1) {
          const item = rowItems[j]!;
          if (!item.tool) continue;
          if (includeInWorked) workedRuns.push(item);
          if (isActivity) foldCalls.push(item);
        }
      }
      const labelVersion = mixVersion(
        (version * 2 + (open ? 1 : 0)) * PREVIOUS_SPAN + Math.min(PREVIOUS_SPAN - 1, previous ?? 0),
        named ? sent() * 1_000 + received + 1 : 0,
      );
      const runsVersion = workedRuns.length ? mixVersion(labelVersion, workKey(workedRuns)) : labelVersion;
      const worked: AcpmuxRow = {
        id,
        // What the label names (`named`, the `header` arm's work, the counted calls, each by `workKey`)
        // is part of the version too.
        version: foldCalls.length ? mixVersion(runsVersion, workKey(foldCalls)) : runsVersion,
        at: from,
        kind: WORKED,
        foldOpen: open,
        status: final ? summary.status : "completed",
        toolCount,
        ...(named && { workedMessages: { sent: sent(), received } }),
        // The turn's one outer count, over runs that count their own (Leo, 2026-11-07: "do you think we should distinguish the absolute top level one versus the inner ones").
        ...(style.countsCalls && (calls ?? 0) > 0 ? { workedCalls: calls } : {}),
        // A turn that said nothing after its work: no reply for the line's rule to set off (TurnRows.tsx).
        ...(!said && { workedAlone: true as const }),
        ...(holdsNothing && { foldEmpty: true as const }),
        // Stands for the folded prompt as the turn's start, so the minimap keeps the tick when the closed
        // fold draws no prompt (threadMinimap/model.ts minimapTurns).
        ...(foldsPrompt && first && { foldedPrompt: user }),
        // The turn's tokens stay on its first fold, keyed by its prompt.
        ...(first && { tokens: summary.tokens }),
        durationMs,
        // Codex's header (Leo, 2026-11-02: "i assume the x previous messages are when there's a mix and the worked for is if it's one contiguous thing ... let's follow those"): work with the agent's own messages between reads "N previous messages"; one stretch alone reads "Worked for".
        ...(previous !== undefined && { previous }),
        ...(workedRuns.length && { workedRuns }),
        ...(foldCalls.length && { foldCalls }),
      };
      if (style.conclusion) shaped.push(worked);
      if (taskLine && taskLook === "after-fold") shaped.push(taskLine);
      // Open, each run of work folds into a summary line between the commentary, as in a running turn
      // (codexRuns). A run that edited folds too: its edits stay in sight between summary lines
      // (TurnRows.tsx `runStretches`). A steer's reply never joins a run.
      const merge = (rows: readonly AcpmuxRow[]) =>
        mergeShortNotes(
          rows.filter((row) => !out(row)),
          steerDialogue,
          style.runs,
          !style.conclusion,
        );
      if (open && !promptOnly)
        shaped.push(
          // The answer between `before` and `after` is a seam: runs on either side stay apart.
          ...[...merge(before), ...(inPlace ? [said] : []), ...merge(after)].flatMap(withoutDrafts).map((row) => ({
            ...row,
            id: isEdit(row) ? `${row.id}${FOLDED}` : row.id,
            ...(!(flat && replies.has(row.id)) && { settled: true }),
            // A finished turn's earlier replies fold here too; each keeps its action row, a short note stays
            // quiet (Leo, 2026-10-29: replies keep their action row).
            ...(replies.has(row.id) && row !== said && !flat && { foldedReply: true }),
            // A folded run draws otherwise, so its version moves (memos compare versions).
            // A call row the turn's end keeps (turnEndKeep.ts) draws as the live turn drew it until off screen.
            ...(row.kind === "activity" &&
              row.turnEndKept !== true && {
                foldRun: true,
                version: row.version * RUN_STATES + 3,
              }),
            // A steered turn's run lines open with its Worked for (`runsOpen`): the open fold's state doubled,
            // so the run redraws without a sixth `RUN_STATES` (`OPEN_RUN_STATES`).
            ...(runsOpen &&
              row.kind === "activity" && {
                runOpen: true as const,
                version: (row.version * RUN_STATES + 3) * OPEN_RUN_STATES + 1,
              }),
          })),
        );
    }
    // Context and actionable rows stay beside the fold. Render cards keep source order, before or
    // after the answer where the call happened.
    const outside = (rows: readonly AcpmuxRow[]) =>
      rows.flatMap((row) =>
        out(row)
          ? // A start line beside the fold says they finished once every one did: "started working"
            // stood under "Worked for 9s" after the subagent had ended (Leo, 2026-11-25: "dot on left
            // weird"). Open or closed alike: opening the fold changed its words to "started working"
            // and its faces' spacing, and closing it changed them back (Lucas, 2026-11-28).
            !unlabeled && row.kind === SUBAGENT_STARTED && row.startedAllEnded
            ? [{ ...row, startedEndedLine: true as const, version: row.version * 2 + 1 }]
            : [row]
          : dialogue
            ? // A reply-only Worked for already draws these rows when open. A second copy
              // gives the scroll anchor two positions for the same row ID.
              holdsHeader
              ? []
              : [row]
            : // An unfolded segment's rows draw as they ran; its edits draw in the card (`editsCard`),
              // and an Agent call whose subagent's row is in sight draws as that row alone.
              unlabeled
              ? withRenderRows(
                  withoutDrafts(row).filter((part) => !isEdit(part) && !onlySpawnsShownAgents(part, shown)),
                )
              : renderRows(row),
      );
    // Closed over a turn that spoke before its answer, `answer` folds those replies with the work;
    // `replies` keeps them in order under Worked for, as chatgpt.com does: no tool call shows beside a
    // closed fold. Other arms fold work into lines around each reply (turnFoldReplies.experiment.ts).
    // A steered turn's one fold keeps every run under Worked for (`nested`): only replies draw.
    const around = open || repliesArm === "answer" ? undefined : nested ? "replies" : repliesArm;
    const between =
      around !== undefined && around !== "replies" && before.some((row) => replies.has(row.id) && out(row))
        ? (rows: readonly AcpmuxRow[]) => aroundReplies(rows, out, outside, around, steerDialogue, style.runs)
        : outside;
    shaped.push(...between(before));
    // Waiting as shaped: `settleNextSteps` decides whether a later prompt answered it.
    const card = (at: number): AcpmuxRow => ({
      id: `${NEXT_STEP}-${segment.anchor.id}`,
      version: version * SETTLED_STATES,
      at,
      kind: NEXT_STEP,
      nextStep: { ask: nextStep! },
    });
    const strip = (at: number): AcpmuxRow => {
      walkedDrawn = true;
      return {
        id: `${WALKTHROUGH}-${user.id}`,
        version,
        at,
        kind: WALKTHROUGH,
        walkthrough: walked,
      };
    };
    const underAnswer = Boolean(said && nextStep && !cutOff && said === answer);
    const stripUnder = Boolean(walked && said && said === answer && !walkedDrawn);
    if (underAnswer) {
      // A wrap-up's answer stays whole. A tagged ask's answer drops the ask's lines, which the card
      // draws; a new version redraws the memo.
      if (wrapUp) shaped.push(said!);
      else if (nextStep!.rest)
        shaped.push({
          ...said!,
          text: nextStep!.rest,
          version: said!.version * 2 + 1,
        });
      if (stripUnder) shaped.push(strip(said!.at));
      shaped.push(card(said!.at));
      cardDrawn = true;
    } else if (said && !inPlace) {
      shaped.push(said);
      if (stripUnder) shaped.push(strip(said.at));
    }
    shaped.push(...between(after));
    // A wrap-up in a turn with no answer to hang under goes after the last row, under its
    // walkthrough: the strip always draws before the card.
    if (nextStep && wrapUp && !cardDrawn && final) {
      if (walked && !walkedDrawn) shaped.push(strip(summary.at));
      shaped.push(card(summary.at));
    }
    // A cut-off ask goes under the reply that asked it, dropping the ask's lines. If that reply is
    // hidden in a closed fold, the whole reply goes after the turn's last row. Runs once, after the last fold.
    if (cutOff && final) {
      const asked = shaped.findIndex((row) => row.id === cutOff.reply.id);
      if (asked < 0) shaped.push(card(summary.at));
      else {
        const reply = shaped[asked]!;
        const rest = cutOff.ask.rest
          ? [
              {
                ...reply,
                text: cutOff.ask.rest,
                version: reply.version * 2 + 1,
              },
            ]
          : [];
        shaped.splice(asked, 1, ...rest, card(reply.at));
      }
    }
    if (taskLine && taskLook === "after-reply" && !unlabeled) shaped.push(taskLine);
  }
  // A walkthrough in a turn with no answer goes after the turn's last row.
  if (walked && !walkedDrawn)
    shaped.push({
      id: `${WALKTHROUGH}-${user.id}`,
      version,
      at: summary.at,
      kind: WALKTHROUGH,
      walkthrough: walked,
    });
  shaped.push(...editsCard(edits));
  // The footer copies the answer's text. The last turn's footer also retries its prompt, until a later
  // prompt goes (or waits to). A last turn the reader stopped also offers Continue (as Codex does)
  // until a prompt follows or it runs again. After a self-started turn (later summary in the tail),
  // that turn's summary offers it, if the reader stopped that one.
  let lastSummary = -1;
  for (let at = turn.length - 1; at > end && lastSummary < 0; at -= 1)
    if (turn[at]!.kind === "turnSummary") lastSummary = at - end - 1;
  const offers = retryable && !live;
  // A late/replayed result can sit beside the stopped turn. Only a summary with this turn's identity
  // may authorize Continue; legacy records without ids keep the old behavior.
  const summaryBelongsToTurn =
    summary.turnId === undefined || user.turnId === undefined || summary.turnId === user.turnId;
  const resumable = offers && lastSummary < 0 && summaryBelongsToTurn && isStopped(summary);
  // A failed last turn gets Continue when it did work or has no prompt to resend; one where nothing
  // ran gets Retry (errorRecovery.ts). A notice-started turn has no prompt, so it gets Continue;
  // acpmux's own retry attempt (hidden prompt row) where nothing ran stays Retry.
  const noticeStarted = user.incoming?.kind === "notice" || user.incoming?.kind === "inbox";
  // acpmux's next attempt of a failed prompt is `P~resume-n` (hub/auto_resume.rs SUFFIX); one that
  // failed too says so on its card (cmux#34369).
  // A chat.rows turn end carries it from the daemon (rows/adapter.ts `turnSummary`); only a turn end
  // folded from v1 records on the page is still worked out here.
  const failedAgain = summary.failedAgain === true || (isFailed(summary) && /~resume-\d+$/.test(user.promptId ?? ""));
  const continuable =
    offers && lastSummary < 0 && isFailed(summary) && (noticeStarted || body.some((row) => row.kind !== "user"));
  // The hint renders only for a settled retry target; skip scanning the body per live token.
  const changedFiles = (retryable || retryTarget) && !live ? turnChangedFiles(body) : false;
  // The summary is in, so the body's work is settled. A turn still `live` is the last one with a prompt
  // just sent (not yet accepted, so it sorts here) or a background run in its tail: its footer keeps
  // its Timeline. Dropping it then restoring it on accept moved Read aloud by a button on every send.
  // One pass over the body, as turnCopyParts below.
  const work = timedWork;
  const copyParts = turnCopyParts(body);
  const stoppedQuietly = isStopped(summary) && !turnCopySaid(copyParts);
  // The chat's last, ended turn whose GitHub call found no connection: its footer draws one Connect
  // GitHub card (githubConnect.ts), gone once a prompt follows.
  const githubConnect = offers ? githubConnectNeed(body) : undefined;
  // A failed turn with nothing to fold still says how long it ran ("Failed after 6s"), as a turn with
  // work does (Leo, 2026-11-29: "these failed things probably still need some kind
  // of worked for otherwise the empty thing is weird"). The line holds nothing (`foldEmpty`): no
  // chevron, opens to nothing (c-763204aef8). It takes the running header's id, so "Working for" swaps
  // words in place at the end.
  const failedTime = workedDurationMs ?? summary.durationMs;
  if (isFailed(summary) && failedTime !== undefined && !shaped.some((row) => row.kind === WORKED))
    shaped.unshift({
      id: turnHeaderId(user.id),
      version,
      at: user.at,
      kind: WORKED,
      status: summary.status,
      durationMs: failedTime,
      foldEmpty: true,
      workedAlone: true,
    });
  shaped.push({
    ...summary,
    folded,
    text: answer?.text ?? summary.text,
    // The footer's Copy copies the whole turn (turnCopy.ts). A stopped turn that only ran calls keeps
    // no band: it resumes from the composer (ContinueAfterStop).
    turnCopy: stoppedQuietly ? undefined : copyParts,
    // Its timed calls, for the footer's Timeline (waterfallSpans.ts).
    ...(work && { turnWork: work }),
    ...(resumable && { resumable }),
    ...(retryable && { retryable }),
    ...(retryTarget && { retryTarget }),
    ...(continuable && { continuable }),
    ...(failedAgain && { failedAgain: true as const }),
    ...(changedFiles && { changedFiles: true as const }),
    ...(githubConnect && { githubConnect }),
    ...(answer && { answerId: answer.id }),
    // Retry sends the prompt as the agent got it, with its sender. A notification or acpmux inbox notice
    // is not a prompt to resend (incomingMessage.ts). Set for the retry target's prompt
    // (`isRetryablePrompt`) or the last turn's for a failed Retry (TurnFooter `failedRetry`). An
    // attachment-only target has an empty `prompt`; Retry resends its attachments by `retryRowId`.
    // Failed turns keep this metadata for attachment-aware recovery when the daemon can't retry.
    ...((retryable || retryTarget) &&
      user.incoming?.kind !== "notice" &&
      user.incoming?.kind !== "inbox" &&
      ((user.resend ?? user.text) || (retryTarget && resendsAttachments(user))) && {
        prompt: (user.resend ?? user.text) || "",
        retryRowId: user.id,
        retryAttachments: user.retryAttachments,
      }),
    // A turn is stopped or failed, so Continue's bit serves both.
    version:
      version * 16 +
      (retryable ? 1 : 0) +
      (resumable || continuable ? 2 : 0) +
      (retryTarget ? 4 : 0) +
      (changedFiles ? 8 : 0),
  });
  // Anything after the summary (late tool updates, or a self-started turn) draws as it came.
  // A self-started turn still working, once it runs tools, draws as a running turn in the Codex layout
  // (Leo 2026-10-21: four bare command rows stacked under "Worked for 1s"): finished runs folded, the
  // call in flight on the live line, timed from the summary.
  const tail = turn.slice(end + 1);
  // Its version moves past any acpmux gives the row (VERSION_SPAN), so the memoized footer redraws.
  const tailSummary = tail[lastSummary];
  // A tail summary is a self-started turn, so it names another turn than the prompt's. One naming the
  // prompt's turn (or this summary's) is a replayed result: no Continue.
  const tailIsItsOwnTurn =
    tailSummary?.turnId === undefined || (tailSummary.turnId !== user.turnId && tailSummary.turnId !== summary.turnId);
  if (offers && lastSummary >= 0 && tailIsItsOwnTurn && isStopped(tailSummary)) {
    const stopped = tailSummary;
    tail[lastSummary] = {
      ...stopped,
      resumable: true,
      version: stopped.version + VERSION_SPAN,
    };
  }
  // A failed self-started turn has no prompt to resend: Continue.
  if (offers && lastSummary >= 0 && isFailed(tail[lastSummary]!)) {
    const failed = tail[lastSummary]!;
    tail[lastSummary] = {
      ...failed,
      continuable: true,
      version: failed.version + VERSION_SPAN,
    };
  }
  // Its clock runs from the running turn's first row, after the last self-ended turn, never from the
  // prompt's turn end: a chat that woke itself all night read "Thinking 11h" (Leo, 2026-10-29: "why
  // are you still depicted as thinking for 11 hours?").
  const ended = tail[lastSummary]?.at ?? summary.at;
  const since = Math.max(ended, tail[lastSummary + 1]?.at ?? ended);
  // Each self-started turn ends like a prompt's: its reply's footer is a row with the reply to copy,
  // in the slot its live line held, so its end moves nothing (design/transcript-spacing.md "Reply footer").
  const answered = withTailAnswers(tail, endedBackground, summary.seq);
  // Each ended self-started turn folds like a prompt's: work under one closed "Worked for", reply and
  // footer in sight (cmux#49592: "sometimes we are still
  // showing too much tool calls and stuff, it's not fully collapsed"). While a later one runs, only
  // rows after the last ended one belong to the running turn.
  let settledEnd = answered.length;
  if (live) {
    settledEnd = 0;
    for (let at = answered.length - 1; at >= 0; at -= 1)
      if (answered[at]!.kind === "turnSummary") {
        settledEnd = at + 1;
        break;
      }
  }
  const settled = foldTailTurns(answered.slice(0, settledEnd), expanded, endedBackground, clockOffset, agentFamily);
  // While the chat still works after the last ended turn, the live line takes its footer's slot and the
  // footer returns at the end (liveLineTakesFooterSlot.test.ts); a failed or stopped one keeps its summary.
  const footer = settled.at(-1);
  if (live && settledEnd === answered.length && footer?.kind === "turnSummary" && footer.status === "completed")
    settled.pop();
  shaped.push(...settled);
  const rest = settledEnd === 0 ? answered : answered.slice(settledEnd);
  // A running background turn (a wake, a task's end) stands under its own line, as its end folds under it
  // (`foldTailTurn`): "Working for" over its work from the first call, in the row its "Worked for" takes
  // (one id, `tailWorkedId`). Under the old summary it drew no header (Leo, 2026-11-30: "this isn't
  // showing a Working for?", over "Running 3 commands").
  // Inline (backgroundTurnLook.experiment.ts) the line is not drawn, so its rows name it (`inBackground`)
  // and the anchor is the line `foldTailTurn` keys the fold by.
  const lineAt = live
    ? rest.findIndex(
        (row) =>
          (row.kind === BACKGROUND_TURN && row.background?.running === true) ||
          (row.inBackground !== undefined && !endedBackground.has(row.inBackground)),
      )
    : -1;
  const first = lineAt >= 0 ? rest[lineAt]! : undefined;
  const drawsLine = first?.kind === BACKGROUND_TURN;
  const anchor: AcpmuxRow | undefined = drawsLine
    ? first
    : first && { id: backgroundTurnRowId(first.inBackground!), version: 1, at: first.at, kind: BACKGROUND_TURN };
  const running = drawsLine ? rest.slice(lineAt + 1) : rest.slice(Math.max(lineAt, 0));
  if (anchor && running.some((row) => row.kind === "activity")) {
    shaped.push(...rest.slice(0, drawsLine ? lineAt + 1 : lineAt));
    const workOpen = expanded.has(turnHeaderId(anchor.id));
    shaped.push(
      ...liveTurn(anchor, running, clockOffset, trayAgents, turnStartedAtMs, false, workOpen, turnModelHeardAtMs),
    );
  } else if (live && (tail.some((row) => row.kind === "activity") || tail.slice(lastSummary + 1).some(isReply)))
    shaped.push(
      ...liveTurn(
        { ...summary, at: since },
        rest,
        clockOffset,
        trayAgents,
        turnStartedAtMs,
        false,
        false,
        turnModelHeardAtMs,
      ),
    );
  else shaped.push(...(live ? rest : endedTail(rest)));
  return shaped;
}

/// Fold key of the "Worked for" over an ended self-run turn (`foldTailTurns`): its background line's
/// id under the turn fold's prefix.
const tailWorkedId = (background: string) => `${WORKED}-${backgroundTurnRowId(background)}`;

/// The background turn whose "Worked for" fold is `id` (`tailWorkedId`), else undefined.
const tailWorkedBackground = (id: string) => {
  const prefix = `${WORKED}-${backgroundTurnRowId("")}`;
  return id.startsWith(prefix) ? id.slice(prefix.length) : undefined;
};

/// The ended self-run turns in a turn's tail (each through its summary), shaped as `shapeTurn` does,
/// anchored at its background line: the line, one "Worked for" (closed until the reader or Find opens
/// it), its reply and footer. Without this a coordinator woken by background tasks all day showed
/// every call (cmux#49592). A stretch naming no ended background turn (`endedBackground`) draws via
/// `endedTail`.
function foldTailTurns(
  rows: readonly AcpmuxRow[],
  expanded: Folds,
  endedBackground: ReadonlySet<string>,
  clockOffset: number,
  agentFamily: string | undefined,
): AcpmuxRow[] {
  if (rows.length === 0) return [];
  const out: AcpmuxRow[] = [];
  let from = 0;
  // Background turns already folded here: one's late row after another turn's (a subagent done later)
  // draws as it came under that fold, never a second "Worked for" of the same id.
  const folded = new Set<string>();
  const flush = (to: number) => {
    out.push(...foldTailTurn(rows.slice(from, to), expanded, endedBackground, clockOffset, agentFamily, folded));
    from = to;
  };
  // The background turn the stretch from `from` belongs to, once a row names it.
  let owner: string | undefined;
  for (let at = 0; at < rows.length; at += 1) {
    const row = rows[at]!;
    const id = row.kind === BACKGROUND_TURN ? row.background?.id : row.inBackground;
    // A turn that ended on no row of its own (turnEndActions.experiment.ts) ends where the next starts.
    if (id !== undefined && owner !== undefined && id !== owner) flush(at);
    if (id !== undefined && from === at) owner = id;
    else owner ??= id;
    if (row.kind === "turnSummary") {
      flush(at + 1);
      owner = undefined;
    }
  }
  // Only ended turns reach here, so the rest folds too.
  if (from < rows.length) flush(rows.length);
  return out;
}

function foldTailTurn(
  stretch: AcpmuxRow[],
  expanded: Folds,
  endedBackground: ReadonlySet<string>,
  clockOffset: number,
  agentFamily: string | undefined,
  folded: Set<string> = new Set(),
): AcpmuxRow[] {
  const lineAt = stretch.findIndex((row) => row.kind === BACKGROUND_TURN && row.background !== undefined);
  const line = lineAt >= 0 ? stretch[lineAt] : undefined;
  const background = line?.background?.id ?? stretch.find((row) => row.inBackground !== undefined)?.inBackground;
  // Where a "Worked for" holds the work, harness-written rows that start a turn are its first calls;
  // a family that draws runs in place draws them where they came.
  const folds = turnFoldStyle(agentFamily).conclusion;
  if (background === undefined || !endedBackground.has(background))
    return folds
      ? harnessStartedTail(stretch, expanded, endedBackground, clockOffset, agentFamily)
      : endedTail(stretch);
  // A late row of an already-folded turn (a subagent done after the next turn began) draws as it
  // came: a second fold would draw "Worked for" twice under one id (replay-lane-session, d-shift: the
  // first jumped 334px).
  if (!line && folded.has(background)) return endedTail(stretch);
  folded.add(background);
  // Rows before its line (a late update of an earlier call) draw as they came; harness rows that start
  // it are its first calls (`harnessEnd`).
  const ahead = line ? stretch.slice(0, lineAt) : [];
  const leads = (row: AcpmuxRow) => folds && harnessEnd(row);
  const before = ahead.filter((row) => !leads(row));
  const drawn = [...ahead.filter(leads), ...(line ? stretch.slice(lineAt + 1) : stretch)];
  if (drawn.length === 0) return endedTail(stretch);
  // One that ended on no row of its own still folds, under a summary that draws nothing.
  const provisional: AcpmuxRow | undefined =
    drawn.at(-1)!.kind === "turnSummary"
      ? undefined
      : {
          id: `${BACKGROUND_END}-${background}${FOLDED}`,
          version: 1,
          at: drawn.at(-1)!.at,
          kind: "turnSummary",
          status: "completed",
          durationMs: Math.max(0, drawn.at(-1)!.at - drawn[0]!.at),
        };
  const body = provisional ? [...drawn, provisional] : drawn;
  // A background line drawn nowhere still keys the fold (`tailWorkedId`), which Find opens for a row
  // inside it (`turnFoldFor`).
  const anchor: AcpmuxRow = line ?? {
    id: backgroundTurnRowId(background),
    version: 1,
    at: body[0]!.at,
    kind: BACKGROUND_TURN,
  };
  const shaped = shapeTurn(
    anchor,
    body,
    expanded,
    false,
    false,
    false,
    false,
    false,
    clockOffset,
    agentFamily,
    0,
    endedBackground,
  );
  // Its footer keeps what `backgroundFooters` gave it: a calls-only turn copies its calls
  // (`turnCallParts`), which shapeTurn, reading replies, would drop.
  const footer = body.at(-1)!;
  // A quiet turn has nothing to tell (acpmux's word): its wrap-up folds with its work, no card.
  const quiet = line?.background?.quiet === true;
  // A subagent's "Report from" line is the turn's first call (`foldsAsWork`): its "Worked for" holds
  // it, under the line while open, hidden while closed.
  const worked = line && foldsAsWork(line) ? fold(shaped, line) : -1;
  if (worked >= 0 && shaped[worked]!.foldOpen) shaped.splice(worked + 1, 0, line!);
  return [
    ...endedTail(before),
    ...(line && worked < 0 ? [line] : []),
    ...shaped.flatMap((row) =>
      (quiet && row.kind === NEXT_STEP) || row.id === provisional?.id
        ? []
        : row.kind === "turnSummary" && row.id === footer.id && !row.turnCopy && footer.turnCopy
          ? [
              {
                ...row,
                turnCopy: footer.turnCopy,
                ...(footer.turnWork && !row.turnWork && { turnWork: footer.turnWork }),
              },
            ]
          : [row],
    ),
  ];
}

/// A tail stretch set going by a harness-written row, with no background turn of its own (Claude Code
/// answering a task notification or steered peer message), shaped as `shapeTurn` does: the burst is
/// its "Worked for"'s first calls, reply and footer in sight. Others draw via `endedTail`.
function harnessStartedTail(
  stretch: AcpmuxRow[],
  expanded: Folds,
  endedBackground: ReadonlySet<string>,
  clockOffset: number,
  agentFamily: string | undefined,
): AcpmuxRow[] {
  const anchor = stretch[0];
  if (!anchor || anchor.kind !== "user" || !harnessEnd(anchor) || stretch.length < 2) return endedTail(stretch);
  if (stretch.at(-1)!.kind !== "turnSummary") return endedTail(stretch);
  const shaped = shapeTurn(
    anchor,
    stretch.slice(1),
    expanded,
    false,
    false,
    false,
    false,
    false,
    clockOffset,
    agentFamily,
    0,
    endedBackground,
  );
  const worked = fold(shaped, anchor);
  if (worked < 0) return [anchor, ...shaped];
  if (shaped[worked]!.foldOpen) shaped.splice(worked + 1, 0, anchor);
  return shaped;
}

/// An ended tail (self-run turns after the prompt's turn, none running) shaped as the running turn
/// draws its ended part (`codexRuns`): each run folded into its summary line. Once the chat stopped,
/// runs drew unfolded and refolded when the next background turn started, so a coordinator woken
/// every few seconds saw turns collapse and expand, rows jump and the end fold draw copies over them
/// (cmux#45943: "content loads/unloads and blinks while the agent writes or thinks"). A run whose own
/// row stays (a change awaiting permission, a call keeping its row while it runs) stays as
/// `codexRuns` keeps it.
function endedTail(rows: readonly AcpmuxRow[]): AcpmuxRow[] {
  const out: AcpmuxRow[] = [];
  for (const row of rows) {
    const items = row.items ?? [];
    // A row with no calls (a background turn's bare activity) has no run to fold and draws as it came.
    const folds =
      row.kind === "activity" &&
      items.length > 0 &&
      !items.some((item) => awaitsPermission(item.tool) || (keepsOwnRow(item.tool) && isRunning(item.tool!)));
    for (const drawn of folds ? earlierRun(row, undefined) : withoutDrafts(row)) out.push(drawn);
    if (row.kind === "activity") out.push(...renderRows(row));
  }
  return out;
}

/// `tail` with each summary carrying the reply of the turn it ends and the turn to copy, as
/// `shapeTurn` does for the prompt's summary: a turn that said anything gets a 32 row footer of its
/// own (transcriptGrid.ts MARK_FOOTER_ROW). A summary after a silent turn stays as it came.
function withTailAnswers(tail: AcpmuxRow[], endedBackground: ReadonlySet<string>, seq?: number): AcpmuxRow[] {
  let from = 0;
  let out: AcpmuxRow[] | undefined;
  for (let at = 0; at < tail.length; at += 1) {
    const row = tail[at]!;
    if (row.kind !== "turnSummary") continue;
    const body = tail.slice(from, at);
    from = at + 1;
    if (row.text) continue;
    const answer = body[answerAt(body)];
    const parts = turnCopyParts(body);
    if (!answer && !parts) continue;
    out ??= [...tail];
    const key = body.reduce((sum, each) => (sum * 31 + each.version) % VERSION_SPAN, body.length);
    out[at] = {
      ...row,
      ...(answer && { text: answer.text, answerId: answer.id }),
      turnCopy: parts,
      ...withWork(body),
      version: row.version * VERSION_SPAN + key,
    };
  }
  return backgroundFooters(out ?? tail, endedBackground, seq);
}
const NO_ENDED_BACKGROUND: ReadonlySet<string> = new Set();

/// A finished stretch's timed work, for its footer's Timeline (waterfallSpans.ts), if any.
function withWork(rows: readonly AcpmuxRow[]): Pick<AcpmuxRow, "turnWork"> {
  const work = turnWork(rows);
  return work ? { turnWork: work } : {};
}

/// Id prefix of the footer `backgroundFooters` adds under a self-run turn.
export const BACKGROUND_END = "backgroundEnd";

/// Ids of self-run turns in `rows` that ended and draw their rows: ones that ended with something to
/// say (backgroundTurns.ts `foldsBackground`), and inline quiet ones whose calls draw where they ran
/// (`hiddenInBackground`) but not their reply. Running turns and quiet ones folded to their line draw none.
function endedBackgroundTurns(rows: readonly AcpmuxRow[]): ReadonlySet<string> {
  let ended: Set<string> | undefined;
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (row.kind === BACKGROUND_TURN && endsDrawingRows(row)) (ended ??= new Set()).add(row.background!.id);
  }
  return ended ?? NO_ENDED_BACKGROUND;
}

/// `tail` with a footer (copy, fork, pin, read aloud, time) under the reply of each self-run turn (a
/// background task notification, a scheduled wakeup) that ended with something to say (Leo,
/// 2026-11-04: "also i want to be able to copy/voice/fork/whatever at
/// the very bottom... it feels like idk sometimes we're not counting your turns and enabling stuff").
/// acpmux ends such a Claude turn with a `background_turn` ended record, never a `turn_result`
/// (hub/background_turn.rs), so it had no summary to carry a footer. Copy copies that turn's rows
/// (turnCopy.ts); Fork goes through the last turn acpmux ended before it (`seq`, or a later one in
/// `tail`), as acpmux forks only there (fork_through.rs). A turn a summary already ends gets none.
///
/// A quiet turn (calls, no reply; calls draw where they ran) ends on its row too, with its calls to
/// copy (`turnCallParts`): otherwise the chat's last rows had no buttons (Leo, 2026-11-21: "there's no
/// buttons at the bottom even thuogh you have visibly stopped
/// doing things"). Its row has no text, so Read aloud reads nothing undrawn.
/// turnEndActions.experiment.ts holds the arms: every such turn (default), only the last, none.
function backgroundFooters(tail: AcpmuxRow[], endedBackground: ReadonlySet<string>, seq?: number): AcpmuxRow[] {
  if (endedBackground.size === 0) return tail;
  const bodies = new Map<string, { rows: AcpmuxRow[]; last: number }>();
  tail.forEach((row, at) => {
    const id = row.inBackground;
    if (id === undefined || !endedBackground.has(id)) return;
    const body = bodies.get(id) ?? { rows: [], last: at };
    body.rows.push(row);
    body.last = at;
    bodies.set(id, body);
  });
  if (bodies.size === 0) return tail;
  const callsArm = experimentArm(turnEndActions);
  // The tail's last turn ending on calls alone, which may end on its row in the `last` arm.
  let lastBody: { rows: AcpmuxRow[]; last: number } | undefined;
  for (const body of bodies.values()) if (!lastBody || body.last > lastBody.last) lastBody = body;
  const out: AcpmuxRow[] = [];
  let through = seq;
  tail.forEach((row, at) => {
    out.push(row);
    if (row.kind === "turnSummary" && row.seq !== undefined) through = row.seq;
    const id = row.inBackground;
    const body = id === undefined ? undefined : bodies.get(id);
    if (!body || body.last !== at || tail[at + 1]?.kind === "turnSummary") return;
    if (body.rows.some((each) => each.kind === "turnSummary")) return;
    const answer = body.rows[answerAt(body.rows)];
    if (answer?.streaming) return;
    const callsAlone = !answer && (callsArm === "every" || (callsArm === "last" && body === lastBody));
    const parts = answer ? turnCopyParts(body.rows) : callsAlone ? turnCallParts(body.rows) : undefined;
    if (!parts) return;
    out.push({
      id: `${BACKGROUND_END}-${id}`,
      kind: "turnSummary",
      // The memoized footer redraws when its turn's rows do.
      version: body.rows.reduce((sum, each) => (sum * 31 + each.version) % 2_147_483_647, body.rows.length),
      at: row.at,
      status: "completed",
      durationMs: Math.max(0, row.at - body.rows[0]!.at),
      ...(answer && { text: answer.text, answerId: answer.id }),
      turnCopy: parts,
      ...withWork(body.rows),
      ...(through !== undefined && { seq: through }),
    });
  });
  return out;
}

const VERSION_SPAN = 1_000_000;
/// Room in a Worked for row's version for its fold's message count (`previous`).
const PREVIOUS_SPAN = 4096;
/// Range of the key a Worked for row's version mixes in for its `header` arm's work (`workKey`).
const WORK_SPAN = 256;

/// The `header` arm line's work (toolRunSummary.ts: each call's kind, title, state, background state,
/// files) as one number in 1..WORK_SPAN-1, 0 for none. A late background end or changed path/category
/// changes the text, so it changes the version and the memoized row (WorkedRow.tsx) redraws (cmux#37710).
function workKey(runs: readonly AcpmuxActivity[]): number {
  if (!runs.length) return 0;
  // FNV-1a over the fields the summary reads.
  let hash = 0x811c9dc5;
  const mix = (text: string) => {
    for (let at = 0; at < text.length; at += 1) hash = Math.imul(hash ^ text.charCodeAt(at), 0x01000193);
    hash = Math.imul(hash ^ 0x1f, 0x01000193);
  };
  for (const { tool } of runs) {
    if (!tool) continue;
    mix(tool.id ?? "");
    mix(tool.kind ?? "");
    mix(tool.title ?? "");
    mix(tool.status ?? "");
    mix(String(tool.exitCode ?? ""));
    mix(tool.background?.state ?? "");
    for (const location of tool.locations ?? []) mix(pathKey(location));
    for (const diff of tool.diffs ?? []) mix(pathKey(diff));
  }
  return 1 + ((hash >>> 0) % (WORK_SPAN - 1));
}

// A live turn can revisit the same long run on every token. Keep its cards (including an
// empty result) with the immutable activity row, independent of how its work is folded.
const cardsByActivity = new WeakMap<AcpmuxRow, AcpmuxRow[]>();
function renderRows(row: AcpmuxRow): AcpmuxRow[] {
  if (row.kind !== "activity") return [];
  const cached = cardsByActivity.get(row);
  if (cached) return cached;
  const cards: AcpmuxRow[] = [];
  row.items?.forEach((item, index) => {
    if (!item.tool || !renderCall(item.tool)) return;
    cards.push({
      id: `${RENDER}-${item.tool.id || `${row.id}-${index}`}`,
      version: row.version,
      at: row.at,
      kind: RENDER,
      items: [item],
    });
  });
  cardsByActivity.set(row, cards);
  return cards;
}

function withRenderRows(rows: AcpmuxRow[]): AcpmuxRow[] {
  let out: AcpmuxRow[] | undefined;
  for (let at = 0; at < rows.length; at++) {
    const row = rows[at]!;
    out?.push(row);
    if (row.kind !== "activity") continue;
    const cards = renderRows(row);
    if (cards.length) (out ??= rows.slice(0, at + 1)).push(...cards);
  }
  return out ?? rows;
}

/// One edited-files card per ended turn: its edit rows merged into the first (keeps its id so View
/// changes finds the turn), all items in order. It is `ended` (offers Undo); its version is odd so the
/// card the live edit row became redraws.
function editsCard(edits: AcpmuxRow[]): AcpmuxRow[] {
  if (edits.length === 0) return [];
  const [first] = edits as [AcpmuxRow, ...AcpmuxRow[]];
  let versionSum = 0;
  let toolCountSum = 0;
  const items: NonNullable<AcpmuxRow["items"]> = [];
  const merged: string[] = [];
  for (let i = 0; i < edits.length; i += 1) {
    const row = edits[i]!;
    versionSum += row.version;
    toolCountSum += row.toolCount ?? 0;
    merged.push(row.id);
    if (row.items) {
      for (let j = 0; j < row.items.length; j += 1) items.push(row.items[j]!);
    }
  }
  return [
    {
      ...first,
      version: versionSum * 2 + 1,
      items,
      toolCount: toolCountSum,
      ended: true,
      merged,
    },
  ];
}

/// Rows drawn under a finished turn's fold line, not inside it: subagent groups, the turn's todo list
/// (cx-ncc.80; its last state is what got done), and the notes below. Subagent starts stay readable.
/// A subagent's end is a harness event, work of the turn like a tool call's end, so bursts fold under
/// "Worked for" and group as "12 subagents stopped" (backgroundRuns.ts; Leo, 2026-11-24: "we can
/// indeed treat them as tool calls, even though they're bursted at the end/start of turns").
/// A failed one stays in sight, like a failed shell: it waits on a Retry.
const staysOut = (row: AcpmuxRow) =>
  isSubagentGroup(row) ||
  row.kind === SUBAGENT_STARTED ||
  (row.kind === SUBAGENT_DONE && row.subagents?.[0]?.state === "failed") ||
  // A finished or stopped background command is the turn's work and folds with its call (Leo,
  // 2026-11-11: "Background command completed. Do those not count as the f-ing works for?"). A failed
  // one stays in sight (backgroundRuns.ts).
  (row.kind === "backgroundTask" && row.backgroundTask?.state === "failed") ||
  // An error or refusal the pane noted, and an ask still waiting on the person.
  row.kind === "notice" ||
  row.kind === "permission" ||
  // A move to the fallback harness changes who answers; folded, nobody would see it.
  row.kind === "failover" ||
  // A machine / Cloud handoff divider marks where execution moved; never fold it into a turn.
  row.kind === "moved" ||
  // A recap is about the whole chat, not the turn above it.
  row.kind === "recap" ||
  // So is where the person left off (SinceDivider.tsx).
  row.kind === SINCE_DIVIDER ||
  // A memory offer awaits Accept or Dismiss (MemoryOfferCard.tsx).
  row.kind === MEMORY_OFFER ||
  // A preset approval awaits Approve or Not now (PresetApprovalCard.tsx).
  row.kind === PRESET_APPROVAL ||
  // A policy the harness cannot keep: the agent runs without the asks the person chose.
  row.kind === "policyUnenforced" ||
  // A paused agent pair waits for the person's Resume.
  row.kind === "agentPair" ||
  // Where the session started: what it runs on.
  row.kind === "sessionStart" ||
  // A session offer waits for the person's Start or Dismiss.
  row.kind === "sessionOffer" ||
  // A chat the turn started keeps its card in sight (started/startedSessions.ts).
  row.kind === STARTED_SESSIONS ||
  // So do builds a plan approval started (planBuild/PlanBuildCard.tsx).
  row.kind === PLAN_BUILD_KIND ||
  // So does a Claude workflow it started (Labs, summary/WorkflowCard.tsx).
  row.kind === WORKFLOW_CARD ||
  // The person's answer to an agent's question, which shaped the rest of the turn.
  row.kind === QUESTION_RECORD;

/// The background turns' lines of a transcript (turnViewFrom's `foldedBackground`).
const backgroundTurnRows = new PrefixFilter<AcpmuxRow>((row) => row.kind === BACKGROUND_TURN);

/// A turn that ended without a summary: a later prompt came first (another agent's message split it)
/// or it predates acpmux summaries. It draws as it came, nothing folded that the person did not fold
/// (Leo, 2026-10-20: never auto-collapse messages into "N previous
/// messages"). Its edits still close as one card with Undo.
function settledWithoutSummary(turn: AcpmuxRow[]): AcpmuxRow[] {
  const nonEdits: AcpmuxRow[] = [];
  const edits: AcpmuxRow[] = [];
  for (let i = 0; i < turn.length; i += 1) {
    const row = turn[i]!;
    if (row.kind === "typing") continue;
    if (isEdit(row)) {
      edits.push(row);
    } else {
      const drawn = withoutDraftsRow(row);
      if (drawn) nonEdits.push(drawn);
    }
  }
  const rendered = withRenderRows(nonEdits);
  const cards = editsCard(edits);
  if (cards.length === 0) return rendered;
  if (rendered.length === 0) return cards;
  return [...rendered, ...cards];
}

/// The person's own message into a running turn that the agent took (a landed steer, or one sent
/// now): the stretch before it ends there on its own footer (``supersededFooters``). Another agent's
/// message or a still-waiting steer ends nothing.
const personCameIn = (row: AcpmuxRow) =>
  row.kind === "user" && !row.incoming && !row.received && continuesTurn(row) && row.steer !== "waiting";

/// `drawn` with an end-of-turn footer (copy, pin, read aloud, time) under each stretch the person came
/// in on: replies and work before a landed steer, and the end of a no-summary turn a new prompt opened
/// over (`endedByPerson`). Those count as ended, as Claude Code desktop draws them (Leo, 2026-11-03: "i also
/// think a lot of these should've been counted as "ended"-ish turns that allow me to copy/paste your
/// stuff / cuz look claude code lets that happen if the user comes in"). Copy copies the stretch
/// (turnCopy.ts). A stretch that said nothing (except a no-summary turn's end running calls alone,
/// G04), whose reply still streams, or that already ends on a footer gets none. `turn` is its rows
/// before shaping; `startedAt` its prompt time. Each footer's tooltip says how long the stretch worked,
/// from the prompt (or prior steer) to where he came in (Leo, 2026-11-08: "I wasn't able to hover over your timestamp
/// to see, like, this was in and out or whatever. Was it because it's, like, technically inside of a
/// turn and, like, I steered it?").
function supersededFooters(
  drawn: AcpmuxRow[],
  turn: readonly AcpmuxRow[],
  endedByPerson: boolean,
  startedAt: number,
  live: boolean,
  stacked: boolean,
): AcpmuxRow[] {
  let out: AcpmuxRow[] | undefined;
  let from = 0;
  // A running turn's live line stays last: a footer over a waiting steer goes above it.
  const bodyEnd = () => {
    const list = out ?? drawn;
    return list.at(-1)?.below ? list.length - 1 : list.length;
  };
  // Settles whether a footer goes over the stretch ending at `to`.
  // `ended`: the turn ended there (no summary, next prompt opened over it), so calls alone get a footer
  // with Copy too (G04).
  const close = (to: number, at: number | undefined, key: string, ended = false): boolean => {
    const stretch = turn.slice(from, to).filter((row) => row.kind !== "turnSummary");
    const began = from > 0 ? turn[from - 1]!.at : startedAt;
    from = to + 1;
    // Its last reply, even with work after it: the stretch ended where the person came in.
    let answer: AcpmuxRow | undefined;
    for (let back = stretch.length - 1; back >= 0 && !answer; back -= 1)
      if (isReply(stretch[back]!)) answer = stretch[back];
    const list = out ?? drawn;
    const place = at ?? list.length;
    if ((answer ? answer.streaming : !ended) || list[place - 1]?.kind === "turnSummary") return false;
    const parts = turnCopyParts(stretch);
    if (!parts) return false;
    out ??= [...drawn];
    out.splice(place, 0, {
      id: `${SUPERSEDED}-${key}`,
      kind: "turnSummary",
      // The memoized footer redraws when its stretch does.
      version: stretch.reduce((sum, row) => (sum * 31 + row.version) % 2_147_483_647, stretch.length),
      at: stretch.at(-1)!.at,
      status: "completed",
      superseded: true,
      ...workedSpan(began, turn[to]?.at ?? stretch.at(-1)!.at),
      ...(answer && { text: answer.text, answerId: answer.id }),
      turnCopy: parts,
      ...withWork(stretch),
    });
    return true;
  };
  // The person's last message into the turn whose stretch ended on its footer. A message right after
  // it keeps it: the check below reads everything said since.
  let lastSteer = -1;
  // Stacked steers share the turn footer; the whole turn stays available to Copy, including
  // when the next prompt ends it without a summary.
  for (let index = 0; (!stacked || live) && index < turn.length; index += 1) {
    const row = turn[index]!;
    if (row.kind !== "user") continue;
    // A waiting steer is the person's too: while the turn runs its footer comes with it. Unread means
    // acpmux's record (`waiting`) or the pane's own row still in flight (`sentSteer`).
    const unread = row.steer === "waiting" ? personCameIn({ ...row, steer: "landed" }) : live && sentSteer(row);
    if (!personCameIn(row) && !unread) continue;
    // A recorded steer is already stacked. A local send draws inline until its record arrives, with
    // Copy for the stretch since the last recorded steer.
    if (stacked && continuesTurn(row)) {
      from = index + 1;
      continue;
    }
    const at = (out ?? drawn).findIndex((each) => each.id === row.id);
    if (unread) {
      // While running, the footer goes right above where the steer is drawn (or where held rows start).
      if (live && sentByPerson(row) && !row.failed) close(index, at < 0 ? bodyEnd() : at, steerKey(row));
      continue;
    }
    if (at < 0) from = index + 1;
    else if (close(index, at, steerKey(row))) lastSteer = index;
  }
  if (endedByPerson && !turn.some((row) => row.kind === "turnSummary"))
    close(turn.length, undefined, turn.at(-1)?.id ?? "end", true);
  // The turn's own footer under that message, when nothing was said or run after it: it would copy
  // the same as his message's footer, so it draws no row at rest (``isEmptyFooter``). Leo, 2026-11-12: "COPY SHOULDN'T DO ANYTHING IF ALL THAT CHANGED WAS I SENT
  // A MESSAGE THERE'S NO POINT HAVING THE SECOND BUTTON ROW AFTER MY MESSAGE". acpmux ends a Claude
  // turn a message came into and carries it to the next. A turn that answered after it keeps its row.
  if (lastSteer >= 0) {
    const end = turn.findIndex((row, index) => index > lastSteer && row.kind === "turnSummary");
    if (end > lastSteer && !turnCopyParts(turn.slice(lastSteer + 1, end))) {
      const list = out ?? drawn;
      const at = list.findIndex((row) => row.id === turn[end]!.id);
      const footer = list[at];
      if (footer && (footer.text || footer.turnCopy)) {
        out ??= [...drawn];
        const { text: _text, turnCopy: _turnCopy, answerId: _answerId, ...rest } = footer;
        // New version, so the memoized footer and its measured height redraw.
        out[at] = { ...rest, version: footer.version * 2 + 1 };
      }
    }
  }
  return out ?? drawn;
}

/// A stretch's worked time, `began` to `ended`; none if a clock is missing or runs backwards
/// (another computer's clock), so the tooltip never lies. It carries where it ended so the Timeline's
/// axis starts where the stretch did (waterfallSpans.ts `waterfall`).
function workedSpan(began: number, ended: number): Pick<AcpmuxRow, "durationMs" | "workEndedAt"> {
  if (!hasTimestamp(began) || !hasTimestamp(ended) || ended <= began) return {};
  return { durationMs: ended - began, workEndedAt: ended };
}

/// An activity row minus calls with nothing to show yet (toolGroups.ts `isDraftCall`), or no row if
/// that was all, so bare "Running a command" rows never stack (Leo,
/// 2026-10-21: they should replace each other, as Thinking does). A running turn's live line names
/// the newest (codexLiveTurn); an ended turn's never got input. The version stands: dropped calls follow from items.
function withoutDraftsRow(row: AcpmuxRow): AcpmuxRow | undefined {
  if (isVisiblyEmptyMessage(row)) return undefined;
  if (row.kind !== "activity") return row;
  const items = row.items;
  if (!items || items.length === 0) return row;
  let hasDraft = false;
  for (let i = 0; i < items.length; i += 1) {
    const tool = items[i]!.tool;
    if (tool && isDraftCall(tool)) {
      hasDraft = true;
      break;
    }
  }
  if (!hasDraft) return row;
  const kept: AcpmuxActivity[] = [];
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    if (!(item.tool && isDraftCall(item.tool))) kept.push(item);
  }
  return kept.length ? { ...row, items: kept } : undefined;
}

function withoutDrafts(row: AcpmuxRow): AcpmuxRow[] {
  const kept = withoutDraftsRow(row);
  return kept ? [kept] : [];
}

/// The live status: the turn's last row from send to end, as Claude desktop draws it: what the agent
/// is doing now ("Thinking", the call in flight) and the turn's ticking time, so a running chat's
/// bottom always moves. It keeps the id of the prompt's Thinking line (LIVE_THINKING) so the row never
/// leaves. Each finished call stays on its own line until the turn ends (``codexRuns``, live-turn-work
/// `open`). It replaces the client's empty "typing" placeholder.
function liveTurn(
  user: AcpmuxRow,
  turn: AcpmuxRow[],
  clockOffset: number,
  trayAgents = 0,
  turnStartedAtMs?: number,
  foldsPrompt = false,
  workOpen = false,
  turnModelHeardAtMs?: number,
): AcpmuxRow[] {
  return withRetry(
    turn,
    shapeLiveTurn(user, turn, clockOffset, trayAgents, turnStartedAtMs, foldsPrompt, workOpen, turnModelHeardAtMs),
    clockOffset,
  );
}

/// What `liveTurn` shapes the running turn's rows from, besides the turn.
type LiveTurnArgs = readonly [
  clockOffset: number,
  trayAgents: number,
  turnStartedAtMs: number | undefined,
  foldsPrompt: boolean,
  workOpen: boolean,
  turnModelHeardAtMs?: number,
];

/// The running turn's rows as a `turnViewFrom` pass last shaped them (`shaped`, live line last), their
/// inputs, and the pane draw they followed (`stamp`). The pane's hidden-call bypass (liveCallLine.ts)
/// reshapes with one row changed and keeps the snapshot when only the line moved.
export type LiveTurnShape = {
  readonly user: AcpmuxRow;
  readonly turn: readonly AcpmuxRow[];
  /// The pass that shaped `shaped`, for another `turn`: the running turn's (`liveTurn`), or once the
  /// final answer came, the concluding one (`shapeTurn` under a provisional summary).
  readonly shapeOf: (turn: AcpmuxRow[]) => AcpmuxRow[];
  readonly shaped: readonly AcpmuxRow[];
  readonly stamp: number;
};

let liveShape: LiveTurnShape | undefined;
let liveStamp = 0;

/// `liveTurn` for the running turn's own pass, noted as `liveTurnShapes.last()`.
function shapedLiveTurn(
  user: AcpmuxRow,
  turn: AcpmuxRow[],
  args: LiveTurnArgs,
  drawnOf: (shaped: AcpmuxRow[]) => AcpmuxRow[],
): AcpmuxRow[] {
  return notedLiveShape(user, turn, (rows) => liveTurn(user, rows, ...args), drawnOf);
}

/// The running turn's pass as the transcript draws it: its caller folds message runs and background
/// ends (`foldMessageRuns`, `foldBackgroundRuns`), then `cutLongRuns` (as `shapedTurn` does). Before,
/// the noted shape held the whole run where the pane drew its first part, so each call past a part's
/// size redrew the pane: ~70 records a replay window under load
/// (replay-under-load RENDERS=1, `drewShaped/differs:activity`, v=-25:355, n=12:16).
const drawnTurn =
  (expanded: Folds, live: boolean) =>
  (shaped: AcpmuxRow[]): AcpmuxRow[] =>
    cutLongRuns(foldBackgroundRuns(foldMessageRuns(shaped, expanded, live), expanded));

/// `shapeOf(turn)`, noted as the running turn's newest shape. Every pass that draws the turn notes
/// its own: before, the concluding pass (final answer before `turn_result`) noted none, so the
/// bypass compared the earlier running shape ("Working for" vs drawn "Worked for"), redrawing the
/// pane on each later call: 60 of 2167 records a replay window under load
/// (replay-under-load RENDERS=1, `drewShaped/differs:worked`).
///
/// `drawnOf` is the caller's step before drawing (`drawnTurn`: folds message and background-end runs),
/// so the noted shape holds the drawn rows. Before, a tail ending two subagents noted two ends where
/// the pane drew one run line: 154 of 2278 records a replay
/// window under load (replay-under-load RENDERS=1, `drewShaped/absent:subagentDone`).
function notedLiveShape(
  user: AcpmuxRow,
  turn: AcpmuxRow[],
  shapeOf: (turn: AcpmuxRow[]) => AcpmuxRow[],
  drawnOf: (shaped: AcpmuxRow[]) => AcpmuxRow[],
): AcpmuxRow[] {
  const shaped = shapeOf(turn);
  const snapshot = shaped.slice();
  let drawn: readonly AcpmuxRow[] | undefined;
  liveShape = {
    user,
    turn: turn.slice(),
    shapeOf: (rows) => drawnOf(shapeOf(rows)),
    get shaped(): readonly AcpmuxRow[] {
      return (drawn ??= drawnOf(snapshot));
    },
    stamp: liveStamp,
  };
  return shaped;
}

function setLazyLiveShape(
  user: AcpmuxRow,
  rows: readonly AcpmuxRow[],
  turnStart: number,
  out: readonly AcpmuxRow[],
  headerOutIdx: number,
  args: LiveTurnArgs,
  drawnOf: (shaped: AcpmuxRow[]) => AcpmuxRow[],
): void {
  let turnCopy: AcpmuxRow[] | undefined;
  let drawnCopy: readonly AcpmuxRow[] | undefined;
  liveShape = {
    user,
    get turn(): readonly AcpmuxRow[] {
      return (turnCopy ??= rows.slice(turnStart + 1));
    },
    shapeOf: (nextTurn) => drawnOf(liveTurn(user, nextTurn, ...args)),
    get shaped(): readonly AcpmuxRow[] {
      return (drawnCopy ??= out.slice(headerOutIdx));
    },
    stamp: liveStamp,
  };
}

/// For a chat shaped ahead whose last turn runs (pane/useTurnActions.ts `shapeAhead`): shapes its live
/// turn once in the idle slot, keeping nothing, so the switch's first live pass runs warm code
/// (settled-page bench, chat_switch stream: ~0.8 ms cold). Returns those rows for the caller to
/// measure ahead (App.tsx `shapeAheadFrom`); none without a prompt.
export function warmLiveTurn(rows: readonly AcpmuxRow[]): readonly AcpmuxRow[] {
  let at = rows.length - 1;
  // ends: `at` falls by one each pass, stopping at the last prompt or below 0.
  while (at >= 0 && rows[at]!.kind !== "user") at -= 1;
  if (at < 0) return [];
  return liveTurn(rows[at]!, rows.slice(at + 1), 0);
}

export const liveTurnShapes = {
  /// The running turn as the newest pass shaped it, or undefined before one.
  last: (): LiveTurnShape | undefined => liveShape,
  /// The pane drew another snapshot (`stamp`): later shapes carry it.
  stamp(stamp: number): void {
    liveStamp = stamp;
  },
  /// `shape`'s turn shaped again from `turn`, same arguments. Notes nothing.
  reshape: (shape: LiveTurnShape, turn: readonly AcpmuxRow[]): AcpmuxRow[] => shape.shapeOf(turn as AcpmuxRow[]),
  /// Forgets the newest shape (tests).
  reset(): void {
    liveShape = undefined;
  },
};

/// The running turn's retries (client `TURN_RETRY` row, direct.ts) on its "Thinking" line: while the
/// harness retries a failed model request the line says the model cannot be reached, never "Thinking"
/// (Leo, 2026-11-03, on "Thinking 7m 49s" with the gateway down:
/// "i feel like this mac session just keeps "thinking""). Once the model answers, the retry time leaves
/// the "Thinking" clock, which before first output times from the prompt. The line keeps `retryAt` so
/// "Can't reach the model" waits out the shared bound from then (Thinking.tsx). A fresh object, so the
/// memoized row redraws.
export function withRetry(turn: readonly AcpmuxRow[], shaped: AcpmuxRow[], clockOffset = 0): AcpmuxRow[] {
  const retryRow = turn.find((row) => row.id === TURN_RETRY);
  if (!retryRow?.retry && !retryRow?.retriedMs) return shaped;
  const at = shaped.length - 1;
  const line = shaped[at];
  if (line?.kind !== THINKING) return shaped;
  // A line with nothing after its prompt yet (`codexLiveTurn`'s `!last` branch, heardKey "0:…") has
  // a silence clock timed from the prompt, so it reads "Thinking", never "Waiting on the model's
  // first reply" for the retries' time.
  const fresh = line.turnTotal === true && line.heardKey?.startsWith("0:") === true;
  const timedFromPrompt = line.doing === undefined && line.liveState === undefined && (!line.turnTotal || fresh);
  const retried = !retryRow.retry && retryRow.retriedMs && timedFromPrompt ? retryRow.retriedMs : 0;
  const answeredAt = retryRow.at + retried + clockOffset;
  const next: AcpmuxRow = {
    ...line,
    ...(retryRow.retry && { retry: retryRow.retry, retryAt: retryRow.at + clockOffset }),
    ...(retried > 0 && { at: line.at + retried }),
    ...(retried > 0 &&
      fresh && {
        ...(line.phaseAt !== undefined && { phaseAt: line.phaseAt + retried }),
        ...(line.heardAt !== undefined && { heardAt: Math.max(line.heardAt, answeredAt) }),
      }),
  };
  return [...shaped.slice(0, at), next];
}

/// The running turn without the work the open read (`readAtOpen`, direct.ts `noteReadWork`) found,
/// which its fold will hold: calls, thoughts and short narration, as `shapeTurn` folds them under
/// "Worked for". A chat reloaded mid-turn draws that work folded from the first frame, as the row
/// store sends an open turn's (acpmux-book `open_fold`), never drawn then folded away (Leo: "i see this
/// rush and barrage of tool calls and message on a sort of "renewed-load" of chats. but they get
/// folded/hidden anyways"). Later work draws as a watched turn does (liveTurnWork). A call still
/// running or awaiting permission stays, as the fold keeps it.
export function withoutReadWork(rows: AcpmuxRow[]): AcpmuxRow[] {
  if (!rows.some((row) => row.readAtOpen !== undefined)) return rows;
  const replies = repliesIn(rows);
  const out: AcpmuxRow[] = [];
  for (const row of rows) {
    const read = row.readAtOpen;
    if (read === undefined || row.kind === "user" || staysOut(row) || isFinalAnswer(row) || replies.has(row.id)) {
      out.push(row);
    } else if (row.kind === "activity") {
      const items = row.items ?? [];
      const shown = items.filter((_, at) => !heldAsRead(row, at));
      if (shown.length === items.length) out.push(row);
      // Its own version: the memoized row and its measured height follow what it draws.
      else if (shown.length) out.push({ ...row, items: shown, version: row.version * 2 + 1 });
    } else if (!isReply(row)) out.push(row);
  }
  return out;
}

/// Whether `withoutReadWork` leaves item `at` of the running turn's activity `row` out: the open read
/// found it (`readAtOpen`), so the fold holds it and nothing draws while the turn runs, however it
/// grows (a thought still streaming at open). A call running or awaiting permission stays.
/// liveThought.ts `thoughtOnly` reads the same rule.
export function heldAsRead(row: AcpmuxRow, at: number): boolean {
  const read = row.readAtOpen;
  if (read === undefined || at >= read) return false;
  const tool = row.items?.[at]?.tool;
  return !(tool !== undefined && (isRunning(tool) || awaitsPermission(tool)));
}

function shapeLiveTurn(
  user: AcpmuxRow,
  turn: AcpmuxRow[],
  clockOffset: number,
  trayAgents = 0,
  turnStartedAtMs?: number,
  foldsPrompt = false,
  workOpen = false,
  turnModelHeardAtMs?: number,
): AcpmuxRow[] {
  const all: AcpmuxRow[] = [];
  let worked = false;
  for (let i = 0; i < turn.length; i += 1) {
    const row = turn[i]!;
    const kind = row.kind;
    if (kind === "typing") continue;
    if (kind === "activity") {
      if (hidesEveryCall(row)) continue;
      if (!worked && row.inBackground === undefined) worked = true;
    } else if ((kind === "assistant" || kind === "user" || kind === "questionRecord") && isVisiblyEmptyMessage(row)) {
      continue;
    }
    all.push(row);
  }
  // Cards are output, even when reopening hides the calls read at attach. Project them
  // before that filter and the live work fold, using the same keys as the settled turn.
  const kept = withoutReadWork(withRenderRows(all));
  // The agent's wrap-up call draws as its card the moment the call returns, not once the turn ends:
  // the turn ends only after one more model request (6 s and more), and the card waited that long
  // (Leo, 2026-11-19, on the Needs your input cards: "plus it's not instant yet"). Same id as the
  // ended turn's card (`card` in shapedTurn), so the row stays when the turn ends.
  // Find the wrap-up in the complete turn before hiding the work read at open. The completed
  // call still owns the question card even when that call belongs to the hidden prefix.
  const wrapUp = liveWrapUp(all);
  const drawn = wrapUp ? withoutLiveWrapUp(kept, wrapUp) : kept;
  // The clock reads the whole turn: calls the open read hid still show the agent at work.
  const shaped = shapeLiveRows(
    user,
    drawn,
    clockOffset,
    trayAgents,
    turnStartedAtMs,
    foldsPrompt,
    worked,
    workOpen,
    all,
    turnModelHeardAtMs,
  );
  if (!wrapUp) return shaped;
  const card: AcpmuxRow = {
    id: `${NEXT_STEP}-${user.id}`,
    // Another wrap-up, or an updated call, is another version: the row's memo compares id and version.
    version: wrapUp.version * SETTLED_STATES,
    at: wrapUp.at,
    kind: NEXT_STEP,
    nextStep: { ask: wrapUp.ask },
  };
  // If the person steered in after the last reply, the card goes under that reply, above the steers,
  // as the ended turn draws it (`underAnswer` in shapedTurn) (Leo, 2026-11-22: "you need to simulate
  // tons of situations exemplified by various situations and steers coming in at various times").
  // ES2022 has no findLastIndex (tsconfig `lib`).
  let reply = shaped.length - 1;
  // ends: reply walks back to a reply or falls below zero
  while (reply >= 0 && !isReply(shaped[reply]!)) reply -= 1;
  if (reply >= 0 && shaped.slice(reply + 1).some(personCameIn))
    return [...shaped.slice(0, reply + 1), card, ...shaped.slice(reply + 1)];
  // Over the live line, which stays the turn's last row.
  const line = shaped.at(-1);
  return line && line.kind === THINKING ? [...shaped.slice(0, -1), card, line] : [...shaped, card];
}

/// The wrap-up call that is the turn's newest call, once returned, read as its card with its return
/// time. The wrap-up is the last step, so only the newest call is read: a record into a long turn
/// rereads no earlier call. A later call returns the card to the turn's end (`lastWrapUp`).
function liveWrapUp(rows: readonly AcpmuxRow[]): LiveWrapUp | undefined {
  for (let at = rows.length - 1; at >= 0; at -= 1) {
    const row = rows[at]!;
    if (row.kind !== "activity") continue;
    // The newest call: a thought after it is no call.
    const items = row.items ?? [];
    let index = items.length - 1;
    // ends: `index` falls by one each pass and stops below 0
    while (index >= 0 && !items[index]!.tool) index -= 1;
    if (index < 0) continue;
    const tool = items[index]!.tool;
    if (tool?.status !== "completed") return undefined;
    const exec = isWrapUp(tool) ? undefined : execWrapUp(tool);
    if (!exec && !isWrapUp(tool)) return undefined;
    const ask = wrapUpAsk(tool);
    if (!ask) return undefined;
    // A script that did more than the wrap-up keeps its row, as `withoutWrapUp` does.
    const drop = exec?.only === false ? undefined : { id: tool.id };
    return {
      ask,
      at: row.at,
      version: callVersion(tool.id, row.version),
      drop,
    };
  }
  return undefined;
}

type LiveWrapUp = {
  ask: NextStepAsk;
  at: number;
  version: number;
  drop?: { id: string };
};

/// The live turn's rows without the call its card draws: that call's row loses the item, and goes if
/// empty. No other call is reread, so a record into a long turn parses one call; an earlier wrap-up
/// keeps its row until the turn ends (`withoutWrapUp`).
function withoutLiveWrapUp(rows: AcpmuxRow[], wrapUp: LiveWrapUp): AcpmuxRow[] {
  if (!wrapUp.drop) return rows;
  const id = wrapUp.drop.id;
  const out: AcpmuxRow[] = [];
  for (const row of rows) {
    if (row.kind !== "activity") {
      out.push(row);
      continue;
    }
    const items = row.items ?? [];
    const kept = items.filter((item) => item.tool?.id !== id);
    if (kept.length === items.length) out.push(row);
    else if (kept.length) out.push({ ...row, items: kept });
  }
  return out;
}

/// Version of call `id`'s live card in a row at `rowVersion`: FNV-1a of the id (32 bits) plus the
/// row version, so another call or an update changes it.
function callVersion(id: string, rowVersion: number): number {
  let hash = 0x811c9dc5;
  for (let index = 0; index < id.length; index++) hash = Math.imul(hash ^ id.charCodeAt(index), 0x01000193);
  return (hash >>> 0) + rowVersion;
}

function shapeLiveRows(
  user: AcpmuxRow,
  drawn: AcpmuxRow[],
  clockOffset: number,
  trayAgents: number,
  turnStartedAtMs: number | undefined,
  foldsPrompt: boolean,
  worked = drawn.some((row) => row.kind === "activity" && row.inBackground === undefined),
  workOpen = false,
  clockRows: readonly AcpmuxRow[] = drawn,
  turnModelHeardAtMs?: number,
): AcpmuxRow[] {
  // A started chat or render card is output, not the latest step. That step is read before the
  // Codex-style runs fold, since its call is what the live line names.
  let last: AcpmuxRow | undefined;
  for (let index = drawn.length - 1; index >= 0 && !last; index -= 1)
    if (drawn[index]!.kind !== STARTED_SESSIONS && drawn[index]!.kind !== RENDER) last = drawn[index];
  // The Codex-style live line names the call in flight; a command still running in an earlier run
  // (a parallel `cp`) leaves its run for the line too.
  const named = last ? lineCall(drawn, last) : undefined;
  // Consecutive calls form a run; every commentary paragraph ends it. The default `folded` draws like
  // `line`, the one live line, under a closed "Working for" that opens it (#50987); `open` keeps each
  // finished call on its own line, `runs` folds each finished run into a closed line, `line` hides
  // finished runs (liveTurnWork.experiment.ts). A reader who opened the "Working for" (`workOpen`,
  // the fold key its "Worked for" will have) sees every call. Only `folded` has the toggle.
  const picked = experimentArm(liveTurnWork);
  const folds = picked === "folded";
  const chosen = folds ? (workOpen ? "open" : "line") : picked;
  // The status ticks on this computer's clock, from the live turn's start moved onto it. A resumed
  // turn can still open with an older prompt, so the prompt's time (`user.at`) is only the fallback.
  // A notice that set the agent going again after it had replied (a background task's end, another
  // agent's message) starts a new stretch: the turn's clock counts from it, never from the person's
  // prompt it already answered (Leo, 2026-11-12, on "turn 19m 44s" for a coordinator whose turn
  // stayed open while notices kept arriving: "I feel like this is way too long for a turn").
  // A notice that opens the rows drawn here starts its stretch too, when the harness's turn began
  // before it.
  // One start and one formula with the ended turn's "Worked for" (`turnClock`).
  const clock = turnClock(user, clockRows, turnStartedAtMs);
  const start = clock.start;
  const at = start + clockOffset;
  const shapeAs = (arm: string): AcpmuxRow[] => {
    const lineOnly = arm === "line";
    // A call still running before the latest run keeps its own row.
    const carried = lineOnly ? undefined : runningBeforeLastRun(drawn);
    const rows = codexRuns(drawn, named?.tool.id, lineOnly, carried, arm === "open");
    return codexLiveTurn(user, drawn, rows, last, named, at, clockOffset, trayAgents, start, turnModelHeardAtMs);
  };
  let shaped = shapeAs(chosen);
  // `folded` hides work only under a "Working for" that opens it: a turn with no such line
  // (`livesUnderHeader`) keeps every call in sight, as `open` does.
  const headed = livesUnderHeader(user, drawn, shaped, foldsPrompt, worked);
  if (!headed && folds && chosen === "line") shaped = shapeAs("open");
  // The line is the turn's last row, made fresh here.
  if (named?.earlier) shaped.at(-1)!.linedCall = named.tool.id;
  if (!headed) return shaped;
  // As the Codex app and T3 Code draw a running turn: "Working for 32s" over its work, under the
  // prompt, where "Worked for" lands (liveTurnClock.experiment.ts); the bottom line says only what
  // the agent does now, "Thinking", with no clock.
  const line = shaped.at(-1);
  if (line?.kind === THINKING) Object.assign(line, { untimed: true, headed: true });
  // The turn's header in its running phase: the row its end draws "Worked for" in (one id, kind and
  // element throughout; only phase and words change). Once the answer came, its clock holds there; the
  // ended line reads that or more, so it never runs backwards. Under `folded` it toggles the work under
  // its own id, the key "Worked for" opens with, so open state carries through the end (#50987).
  const header: AcpmuxRow = {
    id: turnHeaderId(user.id),
    version: 1,
    at,
    kind: WORKED,
    turnPhase: "running",
    ...(clock.durationMs !== undefined && clock.answered && { durationMs: clock.durationMs }),
  };
  if (folds) {
    header.foldOpen = workOpen;
    if (!liveFoldHidesWork(drawn, named?.tool.id)) header.foldEmpty = true;
  }
  // A /compact the person steered into: the stretch before the steer is the compaction alone, which the
  // ended turn draws with no fold (`compactOnly`, shapedTurn), so the line stands under the steer, where
  // the one "Worked for" lands, and never moves there at the end (Leo, 2026-11-25: "the worked for for
  // collapsing the compaction and then the next worked for + thinking is weird").
  const steer = compactedSteer(drawn);
  if (steer) {
    let below = shaped.findIndex((row) => row.id === steer.id);
    // A compaction note that ended under the steer stays over the header, as the ended turn draws it.
    // ends: `below` rises each pass, stopping at the first non-compaction row past the end.
    while (below >= 0 && shaped[below + 1]?.kind === "compaction") below += 1;
    if (below >= 0) {
      header.id = `${WORKED}-${steer.id}`;
      header.at = steer.at + clockOffset;
      delete header.durationMs;
      return [...shaped.slice(0, below + 1), header, ...shaped.slice(below + 1)];
    }
  }
  return [header, ...shaped];
}

/// The person's last steer into the running turn when all before it is compaction notes and steers:
/// its "Working for" goes under it (`shapeLiveRows`).
function compactedSteer(drawn: readonly AcpmuxRow[]): AcpmuxRow | undefined {
  let steer: AcpmuxRow | undefined;
  let compacted = false;
  for (const row of drawn) {
    if (row.kind === "compaction") compacted = true;
    else if (personCameIn(row)) steer = row;
    else if (row.kind === STARTED_SESSIONS) continue;
    else return compacted ? steer : undefined;
  }
  return compacted ? steer : undefined;
}

/// The person's own message into the running turn, where its fold splits (`foldSegments` `inOrder`):
/// a steer acpmux recorded, landed or waiting, or the pane's own row of one in flight (`sentSteer`).
const ownSteerIn = (row: AcpmuxRow) =>
  row.kind === "user" &&
  isOwnSteer(row) &&
  !row.failed &&
  row.incoming?.kind !== "hidden" &&
  !isVisiblyEmptyMessage(row) &&
  (continuesTurn(row) || sentSteer(row));

/// Index in `turn` of the last steer splitting its fold under the `umbrella` arm: one the agent
/// replied before, since the last split (`startsFold`). -1 when every steer came into silence, so
/// the turn draws whole under one "Working for".
function lastSplittingSteer(turn: readonly AcpmuxRow[]): number {
  let at = -1;
  let replied = false;
  for (let index = 0; index < turn.length; index += 1) {
    const row = turn[index]!;
    if (ownSteerIn(row) && replied) {
      at = index;
      replied = false;
    } else if (repliesInFold(row)) replied = true;
  }
  return at;
}

/// A running turn with a message sent into it, drawn as it will end (cmux#66217). The ended turn
/// folds in order (turnFoldSteered.experiment.ts `in-order`): a closed "Worked for" over the work
/// before the message, the reply, the message, then later work under its own "Worked for". Drawn as
/// one running turn, it showed "Worked for 0s" under the message while the agent went on, and the
/// pane's own unsent-message row vanished ("is it normal to have this here as well"). So the stretch
/// before the latest message is shaped as the ended turn shapes it, and what came after runs as its
/// own turn: "Working for" under the message, timed from it, same row (`turnHeaderId` of the message)
/// as its "Worked for". Undefined when nothing was sent into the turn, the family draws no "Worked
/// for", another arm folds it, or the final answer came after the message (the concluding
/// projection draws that whole).
function steeredLiveTurn(
  user: AcpmuxRow,
  turn: AcpmuxRow[],
  expanded: Folds,
  foldOpen: boolean,
  last: boolean,
  clockOffset: number,
  agentFamily: string | undefined,
  trayAgents: number,
  endedBackground: ReadonlySet<string>,
  turnStartedAtMs: number | undefined,
  turnModelHeardAtMs?: number,
): AcpmuxRow[] | undefined {
  if (!turnFoldStyle(agentFamily).conclusion || !foldsInOrder()) return undefined;
  let at = -1;
  // ES2022 has no findLastIndex (tsconfig `lib`).
  if (umbrellaSteers()) at = lastSplittingSteer(turn);
  else for (let index = turn.length - 1; index >= 0 && at < 0; index -= 1) if (ownSteerIn(turn[index]!)) at = index;
  if (at < 0) return undefined;
  // A call still going at the send stays in the stretch it started in, folded as the ended turn keeps
  // it: moved under the message (`afterSends`), it would jump back at the end.
  const rows = turn;
  if (rows.slice(at + 1).some(isFinalAnswer)) return undefined;
  const steer = rows[at]!;
  // A compaction that ended under the message stays over its "Working for" (`compactedSteer`).
  let resumes = at + 1;
  // ends: `resumes` rises by one each pass, to rows.length at most.
  while (resumes < rows.length && rows[resumes]!.kind === "compaction") resumes += 1;
  const sentAt = sentTime(steer, clockOffset);
  const before = rows.slice(0, at);
  // The ended turn's answer (`foldSegments`): its card goes under it, keyed by its stretch.
  const takeaway = foldSegments(user, rows, true).find((segment) => segment.takeaway);
  let ended: AcpmuxRow[] = [];
  if (before.length) {
    // The stretch ends at the message: a provisional summary there, as the concluding projection puts one
    // at the final answer, and its footer goes (`supersededFooters`). Its time is the ended turn's first
    // fold's, prompt to message (`segment.until`).
    const provisional: AcpmuxRow = {
      id: `concluding-${user.id}`,
      version: 1,
      at: steer.at,
      kind: "turnSummary",
      status: "completed",
      ...(turnStartedAtMs !== undefined && { turnStartedAtMs }),
      durationMs: Math.max(0, steer.at - user.at),
    };
    // The turn itself has not ended: drop the provisional summary and the ended-turn edited-files
    // card (`editsCard`, `ended: true`) that `shapeTurn` appends after the stretch, so the card
    // never lands above a steer (or under an earlier steer) mid-turn and only appears once at the
    // end of the turn.
    ended = shapeTurn(
      user,
      [...before, provisional],
      expanded,
      foldOpen,
      true,
      last,
      false,
      false,
      clockOffset,
      agentFamily,
      trayAgents,
      endedBackground,
      turnStartedAtMs,
      before.some(isFinalAnswer),
    ).filter((row) => row.id !== provisional.id && !row.ended);
    // Its "Worked for" reads the ended turn's first fold, prompt to message (`segment.until`): widening
    // the clock to a call running past the send read longer live than at the end (24s, 35s, then 24s).
    const header = ended.findIndex((row) => row.id === turnHeaderId(user.id) && row.durationMs !== undefined);
    if (header >= 0 && user.kind === "user")
      ended[header] = { ...ended[header]!, durationMs: Math.max(0, steer.at - user.at) };
  }
  // A copy: the shape `liveTurnShapes` notes stays as the live pass drew it.
  const going = [
    ...shapedLiveTurn(
      steer,
      rows.slice(resumes),
      [clockOffset, trayAgents, sentAt, false, expanded.has(turnHeaderId(steer.id)), turnModelHeardAtMs],
      drawnTurn(expanded, true),
    ),
  ];
  // The wrap-up card draws as the ended turn draws it: under the answer, keyed by its stretch. An answer
  // before the message takes it up there, so the end carries it past no steer.
  const card = going.findIndex((row) => row.kind === NEXT_STEP);
  const answer = takeaway?.takeaway;
  const under = card >= 0 && answer && takeaway.anchor !== steer ? ended.findIndex((row) => row.id === answer.id) : -1;
  if (under >= 0) {
    ended.splice(under + 1, 0, { ...going[card]!, id: `${NEXT_STEP}-${takeaway!.anchor.id}` });
    going.splice(card, 1);
  }
  return [...ended, steer, ...rows.slice(at + 1, resumes), ...going];
}

/// Whether the running turn draws "Working for" over its work (`shapeLiveRows`). Only once the turn
/// has work, which its end folds under "Worked for" here: a reply-only turn ends with no fold line, so
/// a line drawn over it would leave and move the reply up. Work the agent started on its own after an
/// ended stretch with no background line has no prompt to stand under; a background turn stands under its line.
function livesUnderHeader(
  user: AcpmuxRow,
  drawn: readonly AcpmuxRow[],
  shaped: readonly AcpmuxRow[],
  foldsPrompt: boolean,
  worked: boolean,
): boolean {
  if (experimentArm(liveTurnClock) !== "top") return false;
  // A running background turn's work stands under its line's "Working for" (the tail in `shapeTurn`).
  if (user.kind === BACKGROUND_TURN) return drawn.some((row) => row.kind === "activity");
  if (drawn.some((row) => row.kind === "turnSummary" || row.kind === BACKGROUND_TURN)) return false;
  // Another agent's message that started the turn folds under its "Worked for" when it ends
  // (`foldsPrompt`, shapedTurn), so its "Working for" stands from the start, in that place: the line
  // never comes in over the message at the first call, and the turn's end only swaps its words (Leo,
  // 2026-11-17: "the jostles and shifts and spacing are still bad here").
  // The person's own prompt holds its slot too, from the turn's first row: the heading standing late (at the
  // first call) or going at the end moves what is under it (Leo, 2026-11-22: "accounting for space for the
  // worked for/working heading should always be there anyways so it disappearing means there's multiple
  // problems"). Its end draws the "Worked for" in the same place (shapedTurn `holdsHeader`).
  // Work the open read folded counts too (`worked`, shapeLiveTurn): the line stands over it as over work it watched.
  // The person's message into the running turn holds no slot of its own: the ended turn draws a
  // "Worked for" under it only over work (`holdsHeader` is the prompt's), so with only a reply after it
  // a line drawn from the send would go at the end and pull the reply up (cmux#66217).
  return foldsPrompt || (headsOwnTurn(user) && !ownSteerIn(user)) || worked;
}

/// A turn's header (`shapeLiveTurn`, `shapeTurn`), keyed by its prompt: "Working for" while it runs,
/// "Worked for" once ended, one row.
export const turnHeaderId = (promptId: string) => `${WORKED}-${promptId}`;
const isRunningHeader = (user: AcpmuxRow) => (row: AcpmuxRow) =>
  row.id === turnHeaderId(user.id) && row.turnPhase === "running";

/// A turn's clock: one start and one formula for both the running "Working for" and the ended "Worked
/// for". Start is the harness's record (ended `summary`, running `liveStart`, else the latest row
/// carrying it; else end less duration, else the prompt), or `continuationStart` after another
/// agent's message or a notice that set the agent going again. End is the turn's end (`summary`) or
/// the last of its timed work's ends, whichever is later. Ended, it never reads less than the footer's
/// Timeline total (waterfallSpans.ts `wallSpan`; Leo, 2026-11-27: "but shouldn't the worked for
/// count the timelines of the tool calls"). It doesn't stop at the first final answer (#42247 did,
/// so a call outlasting the answer made the Timeline read longer than the turn). Running, it ticks
/// until the answer, then holds until the turn ends. `work` is `turnWork(rows)` if the caller has it.
export function turnClock(
  user: AcpmuxRow,
  rows: readonly AcpmuxRow[],
  liveStart?: number,
  summary?: AcpmuxRow,
  work: readonly AcpmuxActivity[] | undefined = summary ? turnWork(rows) : undefined,
): { start: number; durationMs?: number; answered: boolean } {
  let recorded = summary?.turnStartedAtMs ?? liveStart;
  for (let index = rows.length - 1; recorded === undefined && index >= 0; index -= 1)
    recorded = rows[index]!.turnStartedAtMs;
  const opened = recorded ?? (summary?.durationMs !== undefined ? summary.at - summary.durationMs : user.at);
  const start = continuationStart(
    rows,
    !sentByPerson(user) && hasTimestamp(user.at) && user.at > opened ? user.at : opened,
  );
  // Running, the clock holds at the answer so it never runs backwards at the end (the ended clock reads
  // at least as much).
  // An answer followed by a person's message is not the turn's last word; holding there read as a
  // frozen "Working for" (cmux#66217).
  if (!summary) {
    const answered = rows.findIndex((row) => isFinalAnswer(row) && row.at >= start);
    const answer = answered >= 0 && !rows.slice(answered + 1).some(ownSteerIn) ? rows[answered] : undefined;

    return answer ? { start, durationMs: Math.max(0, answer.at - start), answered: true } : { start, answered: false };
  }
  const timed = summary.durationMs !== undefined;
  // Unknown stays unknown: a turn whose prompt is in an older page, with no recorded start or answer,
  // starts at a row inside it, and the time since that row is too short.
  if (!(start === opened && timed) && user.kind !== "user" && recorded === undefined)
    if (!rows.some((row) => isFinalAnswer(row) && row.at >= start)) return { start, answered: false };
  const ended = summary.workEndedAt ?? summary.at;
  // The footer's Timeline axis (waterfallSpans.ts `waterfall`): the harness's measure, widened to every
  // timed span.
  const panel =
    work || timed
      ? wallSpan(timed ? ended - summary.durationMs! : undefined, timed ? ended : undefined, work)
      : undefined;
  const panelMs = panel && panel.end > panel.start ? panel.end - panel.start : 0;
  // The harness's measure when nothing moved the start; else start to the turn's last event.
  const own =
    start === opened && timed ? summary.durationMs! : Math.max(0, wallSpan(undefined, summary.at, work).end - start);
  // The Timeline axis is the harness's whole turn: it bounds the line only when the line counts that
  // same turn. A stretch a notice started (`continuationStart`) counts from the notice.
  return {
    start,
    durationMs: start === opened ? Math.max(own, panelMs) : own,
    answered: false,
  };
}

/// A turn footer holding only its buttons (copy, fork, pin, read aloud, time): no failure, stop,
/// resume or continue.
const isButtonFooter = (row: AcpmuxRow | undefined): row is AcpmuxRow =>
  row?.kind === "turnSummary" && !isFailed(row) && !isStopped(row) && !row.resumable && !row.continuable;

/// A running turn as the Codex app draws it: each finished run folded into its summary line between the paragraphs
/// (codexRuns), and at the bottom the turn's one live block, a line that each step replaces in place
/// (Leo 2026-10-20: "Thinking (shimmer) -> Running <short label> -> Thinking"): "Thinking 18s"
/// (the turn's time) while the agent thinks, "Running <what the call does> 13s" while a call runs.
/// Nothing draws over the turn's work (Leo 2026-10-21: a "Working for" there sat far above the
/// line, past his steers). The line keeps the Thinking line's id from send to the turn's end, so it never leaves and
/// comes back. While text streams it stays and reads "Writing" (`quietKey`, Thinking.tsx).
function codexLiveTurn(
  user: AcpmuxRow,
  drawn: AcpmuxRow[],
  runs: AcpmuxRow[],
  last: AcpmuxRow | undefined,
  named: LineCall | undefined,
  at: number,
  clockOffset: number,
  trayAgents = 0,
  start = user.at,
  turnModelHeardAtMs?: number,
): AcpmuxRow[] {
  // A stretch already ended with its footer (an agent-run turn, reply buttons drawn) while the chat
  // still works: the line takes the footer's slot and the footer returns when the work ends, so nothing
  // stacks or moves (Leo, 2026-11-08: "the bottom buttons appear and then there's thinking then thinking
  // disappears then there's a jolt. but the thinking should essentially take the same spot as the bottom
  // buttons"). Only a button footer: a failed or stopped summary carries its error, recovery or
  // Continue, which stay in sight under the line.
  let rows = isButtonFooter(runs.at(-1)) ? runs.slice(0, -1) : runs;
  // The one live block sits at the turn's bottom, as the ChatGPT and Codex apps draw it: no
  // "Working for" over the turn (with steers it stood above all of them, far from the line; Leo,
  // 2026-10-21). Between steps it reads "Thinking 18s", timed from the prompt.
  const line: AcpmuxRow = {
    id: LIVE_THINKING,
    frame: liveLineFrame(user),
    version: 1,
    at,
    kind: THINKING,
    below: true,
    verbKey: user.id,
  };
  // A /compact (typed, a Compact button's, the cache timer's) compacts from its send: the line reads
  // "Compacting conversation" from the first frame, never "Thinking" (Leo, 2026-11-25: "the compaction
  // starting from idle should not go from thinking to idle potentially. just the compacting
  // conversation to start with so it skips the unnecesssary animation").
  if (!last) {
    if (compactPrompt(user)) {
      line.liveState = "compacting";
      line.doingAt = sentTime(user, clockOffset) + clockOffset;
    } else if (trayAgents > 0) {
      // Foreground subagents running in the tray (extracted from `drawn`): the turn waits on them,
      // never on the model's first reply.
      Object.assign(line, {
        turnTotal: true,
        liveState: "subagents",
        liveAgents: trayAgents,
        liveAgentNames: [],
        waitAt: liveClock([user], start, clockOffset, turnModelHeardAtMs).heardAt,
      });
    } else {
      // Nothing yet after the prompt (a fresh send, or a steer that landed in the running turn): the
      // line still gets the silence clock, from the prompt, so past SILENT_MS with nothing heard it
      // names its wait ("Waiting on the model's first reply 2m"), never a bare "Thinking" that stays
      // for good. Without it a turn whose daemon went quiet right after a steer read "Thinking" for
      // 20 minutes (Leo, 2026-11-27: "mango has been "thinking" for an inordinate amount of time. i
      // think they're bugged and we need to fix this bug").
      const heardSuffix = turnModelHeardAtMs !== undefined ? `:h${turnModelHeardAtMs}` : "";
      Object.assign(line, liveClock([user], start, clockOffset, turnModelHeardAtMs), {
        turnTotal: true,
        heardKey: `0:${user.id}:${user.version}${heardSuffix}`,
        liveWait: liveWait(drawn, user, turnModelHeardAtMs),
      });
    }
    return [...rows, line];
  }
  const compactingRow = named ? undefined : liveCompaction(drawn);
  if (named) {
    const call = named.tool;
    // A command reads its working step, whole: the line's CSS ellipsis cuts it at its edge, not a fixed
    // count (Leo, 2026-11-07: "stretch across the line"). One with no line yet reads its title ("Run make"). While
    // Claude still writes its input (a pending "Bash" with no command, often 20s for a long
    // script) it reads "Writing a command", never "Running" a command that has not started.
    const summary = liveShellLabel(call);
    const shell = call.kind === "execute" && !summary && (Boolean(call.command) || isBareShellName(call, call.title));
    line.doing = summary ?? (shell ? (call.command ? liveCommand(call.command) : "") : runningLabel(call, ""));
    line.doingShell = shell;
    if (call.kind) line.doingKind = call.kind;
    if (shell && !call.command && call.status === "pending") line.doingDraft = true;
    // A started command shows "⌃B to run in background" on the line, never on a transcript row
    // (Thinking.tsx; Leo, 2026-10-22: "this cmd b to run in background ... it should prob go down").
    if (call.kind === "execute" && !line.doingDraft && call.background === undefined) line.doingCommand = true;
    Object.assign(line, sendingTo(call));
    line.doingAt = (call.startedAt ?? named.at) + clockOffset;
    // The call the line names: its words change in place from pending to done (Thinking.tsx).
    line.doingCall = call.id;
  } else if (compactingRow) {
    // A running compaction is the line's state, timed from its own start: no model thinks then, so the
    // line never reads "Thinking" or counts tokens, and the compaction row folds into it (Leo,
    // 2026-11-07: "when you're compacting the conversation, just show it as you're compacting ... You're
    // not thinking during this time ... That should replace the thinking area"). Once it ends its note
    // lands in the transcript and the line reads "Thinking" again.
    rows = rows.filter((row) => row.id !== compactingRow.id);
    line.liveState = "compacting";
    line.liveCompaction = compactingRow.compaction;
    line.doingAt = compactingRow.at + clockOffset;
  } else if (last.kind === "assistant") {
    line.quietKey = `${last.id}:${last.version}`;
    // When that reply was written, so a chat opened long after a pause reads "Thinking" at once, not
    // "Writing" for WRITING_MS (Thinking.tsx).
    line.quietAt = last.at + clockOffset;
    line.liveState = "writing";
  }
  // Past the turn's first step its clock reads as the turn's whole time ("2s · 4m" after a step's own time, else "4m" beside the label), so a long wait
  // never reads as that long a think, call or step (Leo, 2026-11-03: "i think the "thinking"
  // accounting is also off pretty frequently", on "Thinking 1h 24m 7s" for a turn that waited on
  // its subagents).
  line.turnTotal = true;
  const answering = last.kind === "assistant";
  // No call in flight and no answer streaming while foreground subagents run: the agent waits on them
  // ("Waiting on 2 subagents"), whatever its last row was.
  const compacting = line.liveState === "compacting";
  const agents = named || answering || compacting ? 0 : foregroundAgents(drawn) + trayAgents;
  // The wait began when the turn's rows last did anything (call, thought, subagent start): the time
  // beside "Waiting on 1 subagent" is that wait's, not the turn's (Leo, 2026-11-20: "why are you also,
  // like, waiting on, allegedly waiting on one sub-agent for seven minutes and 39 seconds?").
  if (agents > 0)
    Object.assign(line, {
      liveState: "subagents",
      liveAgents: agents,
      liveAgentNames: foregroundAgentNames(drawn),
      waitAt: liveClock(drawn, start, clockOffset, turnModelHeardAtMs).heardAt,
    });
  // Between calls the line reads "Thinking" the moment a call completes, in one in-place roll: it
  // never holds the finished step with its frozen time (Leo, 2026-11-07: "if we can genuinely
  // determine that there's no more seconds ticking, then why are we still showing it? Why don't
  // we just immediately switch to the thinking? I feel like this hangs on for a bit too much").
  // Takes back the held step of 2026-11-01 ("this should be replacing the thinking area and its
  // shimmer across things"); the finished call stays in its run.
  // Still "Thinking" after the first step: the time beside it is this stretch of thinking, ticking
  // from when it began (`phaseAt`), never a frozen sum of the thoughts' spans (Leo, 2026-11-12, on
  // "Thinking 683ms · turn 15m 15s": "the whatever ms gets stuck and becomes false really
  // quickly"). When the turn last heard anything (`heardAt`, `heardKey`) lets the line say
  // "Waiting" once SILENT_MS pass with nothing, never a stale "Thinking" (Thinking.tsx). The calls,
  // waits and queue time before it are not thinking (Leo's "Thinking 7m 34s · ↓ 4.5K out",
  // 2026-11-03); the turn's whole time is the total after it.
  // A reply that paused ("writing") gets the silence clock too: past WRITING_MS it reads "Thinking",
  // and past SILENT_MS with nothing more it reads "Waiting", never a "Thinking" that stays forever.
  if (line.doing === undefined && (line.liveState === undefined || line.liveState === "writing")) {
    const heardSuffix = turnModelHeardAtMs !== undefined ? `:h${turnModelHeardAtMs}` : "";
    Object.assign(line, liveClock(drawn, start, clockOffset, turnModelHeardAtMs), {
      heardKey: `${drawn.length}:${last.id}:${last.version}${heardSuffix}`,
      // Past SILENT_MS of nothing the line names what it waits on, never a bare "Waiting".
      liveWait: liveWait(drawn, last, turnModelHeardAtMs),
    });
  }
  return [...rows, line];
}

/// The turn's compaction still running, with nothing from the agent since: no reply or call after
/// it. A note after it (a failover, a background task's end) leaves it running, and so does a prompt
/// the person sent while it runs: the compaction stays the live line, under that prompt, never a
/// row above it (Leo, 2026-11-09: "im still seeing compacting not be at the bottom"). Once it ends,
/// its note is a row and the line reads "Thinking" at once, as after any finished step.
function liveCompaction(drawn: readonly AcpmuxRow[]): AcpmuxRow | undefined {
  for (let index = drawn.length - 1; index >= 0; index -= 1) {
    const row = drawn[index]!;
    if (row.kind === "compaction") return row.compaction?.state === "running" ? row : undefined;
    if (row.kind === "assistant" || row.kind === "activity" || (row.kind === "user" && !sentByPerson(row)))
      return undefined;
  }
  return undefined;
}

/// A compaction running at the chat's end with no live turn (an auto compaction after a turn, the cache
/// timer's, a chat whose first record is one): the same icon-less shimmer line as `codexLiveTurn`'s,
/// never the note's spinner row (Leo, 2026-11-29: "this is some sort of weird special compact that
/// occurs out-of turn that doesnt have the same appearance as the usual non-icon glimmer"). Once it
/// ends its note takes the line's place.
export function idleCompactingLine(drawn: AcpmuxRow[], clockOffset: number): AcpmuxRow[] {
  const row = drawn.at(-1);
  if (row?.kind !== "compaction" || row.compaction?.state !== "running") return drawn;
  // A live turn already draws its own line: one line at most.
  if (drawn.some((other) => other.id === LIVE_THINKING)) return drawn;
  const line: AcpmuxRow = {
    id: LIVE_THINKING,
    frame: `${LIVE_THINKING}:${row.id}`,
    version: 1,
    at: row.at + clockOffset,
    kind: THINKING,
    below: true,
    verbKey: row.id,
    liveState: "compacting",
    liveCompaction: row.compaction,
    doingAt: row.at + clockOffset,
  };
  return [...drawn.slice(0, -1), line];
}

/// A prompt that is the harness's /compact, with or without instructions ("/compact keep the plan"):
/// its turn compacts first. ``isCacheCompaction``'s timer sends the same text.
export const compactPrompt = (row: AcpmuxRow) =>
  row.kind === "user" && !row.incoming && !row.received && /^\/compact(?:\s|$)/.test((row.text ?? "").trimStart());

/// The person's own prompt that holds its turn's "Working for" from the send (`sentHeader`,
/// `livesUnderHeader`, `holdsHeader`). Not a /compact: its header goes under a steer sent while it
/// compacts (`compactedSteer`, #57527), so a header held over it would land above that steer, then move.
const headsOwnTurn = (row: AcpmuxRow) => sentByPerson(row) && !compactPrompt(row);

/// The pane's own row for a steer sent into the running turn, before acpmux's record of it.
const sentSteer = (row: AcpmuxRow) =>
  row.kind === "user" && row.pending === true && row.delivery?.queued === true && sentByPerson(row) && !row.failed;

/// Key of a steer's stretch footer: its prompt, shared by the pane's row and acpmux's record, so the
/// footer stays one row from the send on (`superseded-<key>`).
const steerKey = (row: AcpmuxRow) => row.promptId ?? row.delivery?.promptId ?? row.id;

/// When the person sent `row`, on the events' clock (a call's `endedAt`): the pane's send time moved
/// by `clockOffset` (snapshot's `clockOffsetMs`; events' time + offset = this computer's), else its
/// record's.
const sentTime = (row: AcpmuxRow, clockOffset: number) =>
  row.delivery?.sentAt !== undefined ? row.delivery.sentAt - clockOffset : row.at;

/// Whether `item` was still going at `sentAt`: a call running or ended after it, or a thought
/// streaming past it.
function goingAt(item: NonNullable<AcpmuxRow["items"]>[number], sentAt: number): boolean {
  if (item.tool) return isRunning(item.tool) || (item.tool.endedAt !== undefined && item.tool.endedAt > sentAt);
  return item.kind === "thought" && item.endedAt !== undefined && item.endedAt > sentAt;
}

/// Id suffix of the part of a run that ended after a person's prompt (`afterSends`; chatFind.ts holds
/// it, as Find reads the split).
export { AFTER_SEND };

/// A running turn's drawn rows with what was still going when the person sent a prompt drawn after
/// that prompt: the transcript only appends, and nothing above the prompt moves once it is drawn
/// (Leo, 2026-11-09: "i hate the way when i send off a message it seems to move up and under your
/// current running tool call or whatever"; "these animations all slosh around ... i previously sent
/// the claude code one, just look at how they do it"). A call that ran at the send leaves its run
/// for a run of its own right under the prompt (`AFTER_SEND`), so it lands below the prompt when it
/// ends instead of in its run above it. One pass over the turn's rows per prompt the person sent
/// into it (a few); a turn with none is returned as it is.
///
/// A background task's end noted mid-call (`bgtask-`, direct.ts) is drawn the same way: the command
/// the live line named when the note came (the newest foreground shell still going then) lands under
/// the note, never back in its run above it. In Leo's chat (coord-tool-burst, +48 s) a `task-wait`
/// that Claude Code moved to the background left the line for its run above an earlier task's note,
/// and the run grew a line: every row above the note moved 22 px (Leo, 2026-11-22: "the content
/// within neeeds to be settling night instantly without extraneous movement").
/// Only that one command moves: every other call going then is drawn in its run already, and taking
/// it out would move the rows above as much.
type ActivityItem = NonNullable<AcpmuxRow["items"]>[number];

type ActivitySlot = {
  /// Logical order in the post-splice list: `i * 2` for original row `i`, `i * 2 + 1` for
  /// the synthetic `AFTER_SEND` row inserted directly after send `i`.
  readonly order: number;
  row: AcpmuxRow;
  /// Max end time across `row.items` (`Infinity` if any tool is still running, `-Infinity` if none).
  maxEnd: number;
  /// True when any item in `row.items` is a running tool (handles non-finite `sentAt` edge cases).
  hasRunning: boolean;
  /// Max end time across eligible foreground-shell items in `row.items` (tracked when a note exists).
  shellMaxEnd: number;
  shellHasRunning: boolean;
};

function isSendRow(row: AcpmuxRow): boolean {
  return row.kind === "backgroundTask" || (row.kind === "user" && sentByPerson(row) && !row.failed);
}

function isForegroundShell(item: ActivityItem): boolean {
  const tool = item.tool;
  return (
    tool !== undefined && tool.kind === "execute" && !isDraftCall(tool) && !awaitsPermission(tool) && !keepsOwnRow(tool)
  );
}

function itemEndTime(item: ActivityItem): number {
  if (item.tool)
    return isRunning(item.tool) ? Number.POSITIVE_INFINITY : (item.tool.endedAt ?? Number.NEGATIVE_INFINITY);
  return item.kind === "thought" ? (item.endedAt ?? Number.NEGATIVE_INFINITY) : Number.NEGATIVE_INFINITY;
}

function slotGoingAt(maxEnd: number, hasRunning: boolean, sentAt: number): boolean {
  return maxEnd > sentAt || (hasRunning && sentAt === Number.POSITIVE_INFINITY);
}

/// Binary max-heap ordered by `maxEnd` descending (with `hasRunning` above finite values).
function heapGreater(a: ActivitySlot, b: ActivitySlot): boolean {
  if (a.hasRunning !== b.hasRunning) return a.hasRunning;
  return a.maxEnd > b.maxEnd;
}

function heapPush(heap: ActivitySlot[], slot: ActivitySlot): void {
  let idx = heap.length;
  heap.push(slot);
  while (idx > 0) {
    const parent = (idx - 1) >> 1;
    const p = heap[parent]!;
    if (!heapGreater(slot, p)) break;
    heap[idx] = p;
    idx = parent;
  }
  heap[idx] = slot;
}

function heapPop(heap: ActivitySlot[]): ActivitySlot {
  const top = heap[0]!;
  const last = heap.pop()!;
  const len = heap.length;
  if (len > 0) {
    let idx = 0;
    const half = len >> 1;
    while (idx < half) {
      let child = (idx << 1) + 1;
      const right = child + 1;
      if (right < len && heapGreater(heap[right]!, heap[child]!)) child = right;
      const c = heap[child]!;
      if (!heapGreater(c, last)) break;
      heap[idx] = c;
      idx = child;
    }
    heap[idx] = last;
  }
  return top;
}

function summarizeActivity(
  order: number,
  row: AcpmuxRow,
  trackShells: boolean,
  minSent: number,
  minNote: number,
): ActivitySlot | undefined {
  const items = row.items;
  if (!items || items.length === 0) return undefined;
  let maxEnd = Number.NEGATIVE_INFINITY;
  let hasRunning = false;
  let shellMaxEnd = Number.NEGATIVE_INFINITY;
  let shellHasRunning = false;
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    const end = itemEndTime(item);
    const running = item.tool !== undefined && isRunning(item.tool);
    if (running) hasRunning = true;
    if (end > maxEnd) maxEnd = end;
    if (trackShells && isForegroundShell(item)) {
      if (running) shellHasRunning = true;
      if (end > shellMaxEnd) shellMaxEnd = end;
    }
  }
  if (
    !slotGoingAt(maxEnd, hasRunning, minSent) &&
    (!trackShells || !slotGoingAt(shellMaxEnd, shellHasRunning, minNote))
  ) {
    return undefined;
  }
  return { order, row, maxEnd, hasRunning, shellMaxEnd, shellHasRunning };
}

/// Finds the newest eligible foreground shell still going at `sentAt` among the active shell slots
/// since the last non-incoming user row (`shellSlots` is maintained in ascending `slot.order`).
function findLinedShell(shellSlots: readonly ActivitySlot[], sentAt: number): ActivityItem | undefined {
  for (let s = shellSlots.length - 1; s >= 0; s -= 1) {
    const slot = shellSlots[s]!;
    if (!slotGoingAt(slot.shellMaxEnd, slot.shellHasRunning, sentAt)) continue;
    const items = slot.row.items;
    if (!items) continue;
    for (let index = items.length - 1; index >= 0; index -= 1) {
      const item = items[index]!;
      if (!isForegroundShell(item)) continue;
      if (goingAt(item, sentAt)) return item;
    }
  }
  return undefined;
}

export function afterSends(rows: AcpmuxRow[], clockOffset = 0): AcpmuxRow[] {
  const n = rows.length;
  if (n < 2) return rows;

  // Fast pass: detect whether any send row exists at all (zero allocations on the common no-send path).
  let lastSend = -1;
  let hasNote = false;
  for (let i = 1; i < n; i += 1) {
    const row = rows[i]!;
    if (row.kind === "backgroundTask") {
      lastSend = i;
      hasNote = true;
    } else if (row.kind === "user" && sentByPerson(row) && !row.failed) {
      lastSend = i;
    }
  }
  if (lastSend < 0) return rows;

  // Suffix-min sent timestamps prune finished activity rows from ever entering or staying in the
  // max-heap while staying 100% exact even under non-monotonic / clock-skewed send timestamps.
  const limit = lastSend + 1;
  const suffixMinSentAt = new Float64Array(limit + 1);
  suffixMinSentAt[limit] = Number.POSITIVE_INFINITY;
  const suffixMinNoteAt = hasNote ? new Float64Array(limit + 1) : undefined;
  if (suffixMinNoteAt) suffixMinNoteAt[limit] = Number.POSITIVE_INFINITY;
  let minSent = Number.POSITIVE_INFINITY;
  let minNote = Number.POSITIVE_INFINITY;
  for (let i = lastSend; i >= 1; i -= 1) {
    const row = rows[i]!;
    if (isSendRow(row)) {
      const t = sentTime(row, clockOffset);
      if (t < minSent) minSent = t;
      if (suffixMinNoteAt && row.kind === "backgroundTask" && t < minNote) minNote = t;
    }
    suffixMinSentAt[i] = minSent;
    if (suffixMinNoteAt) suffixMinNoteAt[i] = minNote;
  }
  suffixMinSentAt[0] = minSent;
  if (suffixMinNoteAt) suffixMinNoteAt[0] = minNote;

  const heap: ActivitySlot[] = [];
  const shellSlots: ActivitySlot[] = [];
  const popped: ActivitySlot[] = [];
  const modified = new Map<number, AcpmuxRow>();
  const insertedAfter = new Map<number, AcpmuxRow>();
  const emptiedSlots = new Set<number>();

  // Seed slot 0 (`at` starts at 1 in the reference loop, so row 0 is only ever a `before` row).
  const firstRow = rows[0]!;
  if (firstRow.kind === "activity") {
    const slot = summarizeActivity(
      0,
      firstRow,
      hasNote,
      suffixMinSentAt[1]!,
      suffixMinNoteAt ? suffixMinNoteAt[1]! : Number.POSITIVE_INFINITY,
    );
    if (slot) {
      if (slotGoingAt(slot.maxEnd, slot.hasRunning, suffixMinSentAt[1]!)) heapPush(heap, slot);
      if (suffixMinNoteAt && slotGoingAt(slot.shellMaxEnd, slot.shellHasRunning, suffixMinNoteAt[1]!)) {
        shellSlots.push(slot);
      }
    }
  }

  for (let i = 1; i <= lastSend; i += 1) {
    const sent = rows[i]!;
    const note = sent.kind === "backgroundTask";
    const isSend = note || (sent.kind === "user" && sentByPerson(sent) && !sent.failed);
    const nextMinSent = suffixMinSentAt[i + 1]!;
    const nextMinNote = suffixMinNoteAt ? suffixMinNoteAt[i + 1]! : Number.POSITIVE_INFINITY;

    let syntheticSlot: ActivitySlot | undefined;
    if (isSend && heap.length > 0) {
      const sentAt = sentTime(sent, clockOffset);
      const lined = note ? findLinedShell(shellSlots, sentAt) : undefined;
      if (!note || lined !== undefined) {
        popped.length = 0;
        while (heap.length > 0 && slotGoingAt(heap[0]!.maxEnd, heap[0]!.hasRunning, sentAt)) {
          popped.push(heapPop(heap));
        }
        if (popped.length > 1) popped.sort((a, b) => a.order - b.order);

        let moved: ActivityItem[] | undefined;
        let source: AcpmuxRow | undefined;
        const members: string[] = [];
        let memberSet: Set<string> | undefined;
        let version = 0;
        let movedToolCount = 0;
        let synMaxEnd = Number.NEGATIVE_INFINITY;
        let synHasRunning = false;
        let synShellMaxEnd = Number.NEGATIVE_INFINITY;
        let synShellHasRunning = false;

        for (let p = 0; p < popped.length; p += 1) {
          const slot = popped[p]!;
          const items = slot.row.items;
          if (!items || items.length === 0) continue;

          // Single-pass scan to check if any item moves before allocating `stays`.
          let anyMoved = false;
          if (lined !== undefined) {
            for (let k = 0; k < items.length; k += 1) {
              if (items[k] === lined) {
                anyMoved = true;
                break;
              }
            }
          } else {
            for (let k = 0; k < items.length; k += 1) {
              if (goingAt(items[k]!, sentAt)) {
                anyMoved = true;
                break;
              }
            }
          }

          if (!anyMoved) {
            if (slotGoingAt(slot.maxEnd, slot.hasRunning, nextMinSent)) heapPush(heap, slot);
            continue;
          }

          const stays: ActivityItem[] = [];
          moved ??= [];
          let staysMaxEnd = Number.NEGATIVE_INFINITY;
          let staysHasRunning = false;
          let staysShellMaxEnd = Number.NEGATIVE_INFINITY;
          let staysShellHasRunning = false;
          let staysHasToolOrThought = false;

          for (let k = 0; k < items.length; k += 1) {
            const item = items[k]!;
            const goes = lined !== undefined ? item === lined : goingAt(item, sentAt);
            const end = itemEndTime(item);
            const running = item.tool !== undefined && isRunning(item.tool);
            if (goes) {
              moved.push(item);
              if (item.tool) movedToolCount += 1;
              if (running) synHasRunning = true;
              if (end > synMaxEnd) synMaxEnd = end;
              if (hasNote && isForegroundShell(item)) {
                if (running) synShellHasRunning = true;
                if (end > synShellMaxEnd) synShellMaxEnd = end;
              }
            } else {
              stays.push(item);
              if (item.tool || item.kind === "thought") staysHasToolOrThought = true;
              if (running) staysHasRunning = true;
              if (end > staysMaxEnd) staysMaxEnd = end;
              if (hasNote && isForegroundShell(item)) {
                if (running) staysShellHasRunning = true;
                if (end > staysShellMaxEnd) staysShellMaxEnd = end;
              }
            }
          }

          source ??= slot.row;
          const rowMembers = slot.row.joined;
          if (rowMembers) {
            for (let m = 0; m < rowMembers.length; m += 1) {
              const id = rowMembers[m]!;
              if (memberSet) {
                if (!memberSet.has(id)) {
                  memberSet.add(id);
                  members.push(id);
                }
              } else if (!members.includes(id)) {
                members.push(id);
                if (members.length === 8) memberSet = new Set(members);
              }
            }
          } else {
            const id = slot.row.id;
            if (memberSet) {
              if (!memberSet.has(id)) {
                memberSet.add(id);
                members.push(id);
              }
            } else if (!members.includes(id)) {
              members.push(id);
              if (members.length === 8) memberSet = new Set(members);
            }
          }

          version = mixVersion(version, slot.row.version);
          const kept: AcpmuxRow = {
            ...slot.row,
            items: stays,
            version: mixVersion(slot.row.version, stays.length),
          };
          const rowIdx = slot.order >> 1;
          if ((slot.order & 1) === 0) modified.set(rowIdx, kept);
          else insertedAfter.set(rowIdx, kept);
          if (!staysHasToolOrThought) emptiedSlots.add(slot.order);

          slot.row = kept;
          slot.maxEnd = staysMaxEnd;
          slot.hasRunning = staysHasRunning;
          slot.shellMaxEnd = staysShellMaxEnd;
          slot.shellHasRunning = staysShellHasRunning;
          if (slotGoingAt(staysMaxEnd, staysHasRunning, nextMinSent)) heapPush(heap, slot);
        }

        if (source && moved) {
          const splitAt = source.id.indexOf(AFTER_SEND);
          const baseId = splitAt >= 0 ? source.id.slice(0, splitAt) : source.id;
          const synthetic: AcpmuxRow = {
            ...source,
            id: `${baseId}${AFTER_SEND}${sent.id}`,
            joined: members,
            items: moved,
            version: mixVersion(version, moved.length),
            ...(source.toolCount !== undefined && { toolCount: movedToolCount }),
          };
          insertedAfter.set(i, synthetic);
          syntheticSlot = {
            order: (i << 1) | 1,
            row: synthetic,
            maxEnd: synMaxEnd,
            hasRunning: synHasRunning,
            shellMaxEnd: synShellMaxEnd,
            shellHasRunning: synShellHasRunning,
          };
        }
      }
    }

    // A non-incoming user row acts as a barrier for `linedAt` of later backgroundTask notes;
    // any synthetic `AFTER_SEND` row inserted after it sits below the barrier.
    if (hasNote && sent.kind === "user" && !sent.incoming) {
      shellSlots.length = 0;
    }
    if (syntheticSlot) {
      if (slotGoingAt(syntheticSlot.maxEnd, syntheticSlot.hasRunning, nextMinSent)) {
        heapPush(heap, syntheticSlot);
      }
      if (hasNote && slotGoingAt(syntheticSlot.shellMaxEnd, syntheticSlot.shellHasRunning, nextMinNote)) {
        shellSlots.push(syntheticSlot);
      }
    }
    if (sent.kind === "activity") {
      const slot = summarizeActivity(i << 1, sent, hasNote, nextMinSent, nextMinNote);
      if (slot) {
        if (slotGoingAt(slot.maxEnd, slot.hasRunning, nextMinSent)) heapPush(heap, slot);
        if (hasNote && slotGoingAt(slot.shellMaxEnd, slot.shellHasRunning, nextMinNote)) {
          shellSlots.push(slot);
        }
      }
    }
  }

  if (insertedAfter.size === 0) return rows;

  const result: AcpmuxRow[] = [];
  for (let i = 0; i < n; i += 1) {
    if (!emptiedSlots.has(i << 1)) result.push(modified.get(i) ?? rows[i]!);
    const ins = insertedAfter.get(i);
    if (ins !== undefined && !emptiedSlots.has((i << 1) | 1)) result.push(ins);
  }
  return result;
}

/// Foreground subagents still running in the latest prompt's turn, read from the rows before the
/// running tray takes their groups out (App.tsx passes it to ``turnViewFrom`` as `trayAgents`): the
/// ones the agent waits on. A `background` one outlives the turn, so it is no wait. Groups before
/// that prompt are an earlier turn's, which a cancel may have left running; a prompt still waiting
/// to send opens no turn. A shell call's agent keeps its card in the rows (runningTray.ts), where
/// the line counts it already.
export function trayWaitAgents(rows: readonly AcpmuxRow[]): number {
  let from = rows.length;
  // ends: `from` falls by one each pass, to 0 at most
  while (from > 0 && !(opensTurn(rows[from - 1]!) && !isUnsent(rows[from - 1]!))) from -= 1;
  return from === 0 ? 0 : foregroundAgents(rows.slice(from).filter((row) => !isRunGroup(row)));
}
function foregroundAgents(rows: readonly AcpmuxRow[]): number {
  let count = 0;
  for (const row of rows)
    if (isSubagentGroup(row))
      for (const agent of row.subagents ?? []) if (agent.state === "running" && !agent.background) count += 1;
  return count;
}
/// Running foreground subagents' names, in start order: the subagent wait's words.
function foregroundAgentNames(rows: readonly AcpmuxRow[]): string[] {
  const names: string[] = [];
  for (const row of rows)
    if (isSubagentGroup(row))
      for (const agent of row.subagents ?? [])
        if (agent.state === "running" && !agent.background && agent.name.trim()) names.push(agent.name.trim());
  return names;
}

/// What a silent live line waits on (liveWait.ts), from the turn's latest row: the model reading a
/// returned call, its first reply to the prompt or another agent's message, the person's queued
/// message, or its next step after a thought or reply.
export function liveWait(drawn: readonly AcpmuxRow[], last: AcpmuxRow, modelHeardAtMs?: number): LiveWait {
  if (drawn.some((row) => row.kind === "user" && row.steer === "waiting")) return { kind: "queued" };
  if (last.kind === "user") {
    if (modelHeardAtMs !== undefined && hasTimestamp(modelHeardAtMs) && modelHeardAtMs >= last.at)
      return { kind: "next" };
    const from = last.incoming?.kind === "message" ? last.incoming.message.name.trim() : "";
    return from ? { kind: "message", from } : { kind: "prompt" };
  }
  if (last.kind !== "activity") return { kind: "next" };
  const item = last.items?.at(-1);
  const tool = item?.tool;
  if (!item || !tool || isThought(item)) return { kind: "next" };
  const summary = liveShellLabel(tool);
  const shell = tool.kind === "execute" && !summary && (Boolean(tool.command) || isBareShellName(tool, tool.title));
  const t = translatorFor(currentLanguage());
  const step = shell
    ? tool.command
      ? t("tools.ranCommand", { command: liveCommand(tool.command) })
      : t("tools.ranUnnamed")
    : (summary ?? runningLabel(tool, item.text ?? ""));
  const words = step.trim();
  // The step as the step row says it ("Ran bun test"); the label sets it after a colon in every
  // language, so the verb keeps the row's capital.
  return words ? { kind: "step", step: words } : { kind: "next" };
}

/// The `row` arm of `oneRowPerCall`: a file change keeps its own row from pending to done.
const keepsOwnRow = (call: AcpmuxActivity["tool"]) => isEditTool(call) && experimentArm(oneRowPerCall) === "row";

/// The newest call still running in a live turn's latest row.
function runningCall(
  row: AcpmuxRow,
  matches: (tool: NonNullable<AcpmuxActivity["tool"]>) => boolean = () => true,
): NonNullable<AcpmuxRow["items"]>[number]["tool"] | undefined {
  if (row.kind !== "activity") return undefined;
  const items = row.items ?? [];
  for (let index = items.length - 1; index >= 0; index--) {
    const tool = items[index]?.tool;
    if (tool && isRunning(tool) && matches(tool)) return tool;
  }
  return undefined;
}

/// `earlier`: the command runs in an earlier run, which leaves it out for the line (`codexRuns`).
type LineCall = {
  tool: NonNullable<ReturnType<typeof runningCall>>;
  at: number;
  earlier?: true;
};

const isRunningLineCommand = (call: NonNullable<AcpmuxActivity["tool"]>) =>
  call.kind === "execute" && !call.background && !isDraftCall(call);

/// The call the Codex-style live line names: the newest running in the turn's latest step, else the
/// newest running command anywhere in the turn, so a command never runs under "Thinking"
/// (Leo, 2026-10-22: "the ran thing basiclly replcaes the thinking usually").
function lineCall(drawn: readonly AcpmuxRow[], last: AcpmuxRow): LineCall | undefined {
  // A call whose own row stays in its run (awaiting permission, or the `row` arm's file changes) is
  // never drawn on the line too.
  const rowPerCall = experimentArm(oneRowPerCall) === "row";
  const lineable = (call: NonNullable<AcpmuxActivity["tool"]>) =>
    !awaitsPermission(call) && !(rowPerCall && isEditTool(call));
  const latest = runningCall(last, lineable);
  if (latest) return { tool: latest, at: last.at };
  // The person sent into the turn while a call ran: the call stays on the line under the prompt,
  // never jumping into its run's row above it (Leo, 2026-11-09: "i hate the way when i send off a
  // message it seems to move up and under your current running tool call"). Its row follows the
  // prompt once it ends (`afterSends`).
  if (sentByPerson(last))
    for (let index = drawn.length - 1; index >= 0; index -= 1) {
      const row = drawn[index]!;
      if (row.kind === "user") continue;
      const tool = runningCall(row, lineable);
      if (tool) return { tool, at: row.at, earlier: true };
      break;
    }
  for (let index = drawn.length - 1; index >= 0; index -= 1) {
    const row = drawn[index]!;
    if (row.kind !== "activity") continue;
    const tool = runningCall(row, isRunningLineCommand);
    if (tool) return { tool, at: row.at, earlier: true };
  }
  return undefined;
}

/// The message a call in flight sends, for the live line: "Sending message to tests", never the
/// raw `acpmux send …` line (Leo 2026-10-24: "sending message or sent message to X or Y").
function sendingTo(tool: NonNullable<AcpmuxActivity["tool"]>): Pick<AcpmuxRow, "doingSendTo" | "doingSendSession"> {
  if (tool.description?.trim()) return {};
  const sends = acpmuxSendCalls(tool) ?? acpmuxMcpSends(tool);
  // Only a send still going counts: a background failure is not "Sending". A batch names the first
  // one still going out.
  if (sends) {
    const going = sends.find((send) => send.state === "sending");
    return going ? { doingSendTo: going.target } : {};
  }
  if (tool.kind === "execute" && tool.command) return {};
  const call = subsessionCall(tool);
  const short = (id: string) => (id.length > 12 ? `${id.slice(0, 8)}…` : id);
  if (call?.tool === "send")
    return {
      doingSendTo: short(call.sessionId),
      doingSendSession: call.sessionId,
    };
  // A harness's own message tool (Claude's SendMessage, Antigravity's send_message) leaves its
  // run while running, so the line names it.
  const sent = !call && isRunning(tool) ? agentMessage(tool) : undefined;
  if (sent?.toName) return { doingSendTo: sent.toName };
  if (sent?.to) return { doingSendTo: short(sent.to), doingSendSession: sent.to };
  return {};
}

function liveShellLabel(tool: NonNullable<AcpmuxActivity["tool"]>): string | undefined {
  return tool.kind === "execute" ? commandSaid(translatorFor(currentLanguage()), tool) : undefined;
}

/// A command on the live line: its working step whole (the line's CSS ellipsis cuts it), or a
/// script its interpreter reads from a heredoc as "a Python script on als.json", never its
/// `<<'EOF'` marker (Leo, 2026-11-07: "it's just weird, um, that it just says EOF").
function liveCommand(command: string): string {
  return scriptNoun(translatorFor(currentLanguage()), command) ?? commandLine(command, "command", false);
}

/// A running call in one short line: a command as itself ("Ran …" would say finished), a file call
/// by file name ("Edit ProductGrid.module.css").
function runningLabel(tool: Parameters<typeof toolLabel>[0], text: string): string {
  const description = tool.description?.trim();
  if (description) return description;
  // A file write reads as its row does (WriteLabel.tsx): "Writing a file", "Writing gen.py", then
  // "Wrote gen.py", never the bare "Write".
  const write = writeCall(tool);
  if (write) {
    const t = translatorFor(currentLanguage());
    const done = tool.status === "completed";
    const file = write.path && (write.path.split("/").pop() || write.path);
    if (!file) return t(done ? "tools.wrote.unnamed" : "tools.writing.unnamed");
    return t(done ? "tools.wrote.file" : "tools.writing.file", { file });
  }
  const label = toolLabel(tool, text, (command) => command);
  const path = editedPaths(tool)[0];
  if (!path || tool.kind === "execute") return label;
  if (isEditTool(tool) && tool.status === "completed" && editedPaths(tool).length === 1)
    return translatorFor(currentLanguage())("tools.edited.file", {
      file: pathBaseName(path),
    });
  // A search names its pattern, not its folder (toolNames.ts).
  const canonical = canonicalCall(tool)?.tool;
  if (canonical === "search" || canonical === "glob" || canonical === "fetch" || canonical === "websearch")
    return label;
  let ws = -1;
  for (let i = 0; i < label.length; i += 1) {
    if (label.charCodeAt(i) <= 32) {
      ws = i;
      break;
    }
  }
  const verb = ws >= 0 ? label.slice(0, ws) : label;
  return `${verb} ${pathBaseName(path)}`;
}

/// Drawn states of one Codex-style run, each a version offset so a memoized row redraws on change
/// (App.tsx compares versions): 0 kept on its own row, 1 live latest run, 2 earlier run, 3 ended
/// turn's open fold, 4 earlier run whose running command the live line holds. Under live-turn-work
/// `open`, states 1, 2 and 4 draw unfolded (`foldRun` false); the arm is read once per page
/// (experiments/experiment.ts), so a row never moves between copies of one state.
const RUN_STATES = 5;
/// How long a running turn's run-opening thought streams before it draws (`codexRuns`): a few
/// chunks, so its row never lands in the same frame as its run and the Working line.
const FIRST_THOUGHT_MS = 100;
/// A steered turn's open fold (run lines start open, `runOpen`) differs from the closed one. Not a
/// sixth `RUN_STATES`: the minimap's edit-card versions are pinned to five.
const OPEN_RUN_STATES = 2;

/// A running turn's runs as the Codex desktop app draws them (cx-ncc.108; Lucas, 2026-11-11): each
/// run folds into a summary line ("Read 6 files, ran 4 commands"), the latest too as calls finish,
/// and opens on click. The call in flight is not in the run: the live line names it (WorkingFor.tsx
/// `doing`). A thought still coming is, once not quiet (below). A call running in an earlier run (a
/// background shell) stays there, except the command the live line names (`named`, `lineCall`).
/// Each derived row's version moves with its drawn state. With `lineOnly` a finished run of the
/// running stretch draws no row (liveTurnWork). A stretch already ended with its summary keeps its
/// runs, so that end moves nothing (liveLineTakesFooterSlot.test.ts). With `open` no run of the
/// running stretch folds (`foldRun` false), so a steer or reply ending a run changes nothing above
/// it; the work folds when the turn ends (`shapeTurn`). Calls still running in every run but the
/// last (`shapeLiveTurn`): a merge joining such a run to the latest must not hand them to the live
/// line, which names one call.
function runningBeforeLastRun(rows: readonly AcpmuxRow[]): Set<string> | undefined {
  let last = -1;
  for (let at = rows.length - 1; at >= 0 && last < 0; at -= 1) if (rows[at]!.kind === "activity") last = at;
  let running: Set<string> | undefined;
  for (let at = 0; at < last; at += 1)
    for (const item of rows[at]!.items ?? [])
      if (item.tool && isRunning(item.tool)) (running ??= new Set()).add(item.tool.id);
  return running;
}

/// What `codexRuns` made of a non-latest activity row, by that row. The running turn is reshaped on
/// every record and each earlier run came back as a new object, so everything reading runs by
/// object (messageRuns.ts `member`, layout, row memos) redid its work per run per record
/// (bench/live-turn-rows.bench.ts: 28 ms a record at 10,000 records). An earlier run depends only
/// on its row and on whether the live line names one of its calls, so its rows are kept while both
/// hold. `named`: the named call, when it is the row's. `fold`: whether its rows fold (`foldRun`),
/// false for a running-stretch run under live-turn-work `open`.
type EarlierRun = {
  named: string | undefined;
  fold: boolean;
  out: AcpmuxRow[];
};
const earlierRuns = new WeakMap<AcpmuxRow, EarlierRun>();
/// The rows `codexRuns` makes of a run that keeps its own row (a change awaiting permission, a
/// running call that keeps its row), by that row.
const keptRuns = new WeakMap<AcpmuxRow, AcpmuxRow>();

/// `named` when the live line names one of `row`'s calls, else undefined: all an earlier run reads
/// of the line.
function namedIn(row: AcpmuxRow, named: string | undefined): string | undefined {
  if (named === undefined) return undefined;
  for (const item of row.items ?? []) if (item.tool?.id === named) return named;
  return undefined;
}

/// An earlier run's rows (`codexRuns`): `row`'s calls minus those with nothing to show yet and the
/// one the live line names.
function earlierRun(row: AcpmuxRow, named: string | undefined, fold = true): AcpmuxRow[] {
  const own = namedIn(row, named);
  const kept = earlierRuns.get(row);
  if (kept && kept.named === own && kept.fold === fold) return kept.out;
  const drawn = withoutDraftsRow(row);
  let out: AcpmuxRow[] = [];
  if (drawn) {
    const items = drawn.items ?? [];
    let shown: AcpmuxActivity[];
    if (own === undefined) {
      shown = items;
    } else {
      shown = [];
      for (let i = 0; i < items.length; i += 1) {
        const item = items[i]!;
        if (item.tool?.id !== own) shown.push(item);
      }
    }
    if (shown.length > 0) {
      // Its version says whether the line holds its command, which moves without the row's, and differs
      // from every other `RUN_STATES` state.
      const lined = shown.length !== items.length;
      out = [
        {
          ...drawn,
          items: shown,
          settled: true,
          foldRun: fold,
          version: row.version * RUN_STATES + (lined ? 4 : 2),
        },
      ];
    }
  }
  earlierRuns.set(row, { named: own, fold, out });
  return out;
}

/// Whether the `folded` arm's "Working for" has work to open: a row `open` draws of the running
/// stretch that `line` leaves out, with a step the transcript shows (`hidesEveryCall`: discovery
/// calls alone draw nothing). False before the first step or while the only step is the call the
/// live line names, so the header shows no chevron opening nothing. Reads from the end back to the
/// stretch's summary, as `codexRuns` does, stopping at the first row that shows: O(newest run).
function liveFoldHidesWork(rows: AcpmuxRow[], named: string | undefined): boolean {
  let latest = rows.length - 1;
  // ends: `latest` falls by one each pass, to 0 at most
  while (latest > 0 && rows[latest]!.kind === STARTED_SESSIONS) latest -= 1;
  const rowPerCall = experimentArm(oneRowPerCall) === "row";
  const shows = (row: AcpmuxRow) => !hidesEveryCall(row);
  for (let index = rows.length - 1; index >= 0; index -= 1) {
    const row = rows[index]!;
    if (row.kind === "turnSummary") return false;
    if (liveFoldedWork(row)) return true;
    if (row.kind !== "activity" || keepsRowWith(row, rowPerCall)) continue;
    if (index !== latest) {
      if (earlierRun(row, named, false).some(shows)) return true;
      continue;
    }
    const all = row.items ?? [];
    // Calls running in earlier runs matter only to a running call of this run.
    const carried = all.some((item) => item.tool && item.tool.id !== named && isRunning(item.tool))
      ? runningBeforeLastRun(rows)
      : undefined;
    const items = latestRunSteps(all, named, carried);
    if (items.length && shows({ ...row, items })) return true;
  }
  return false;
}

/// A run with a file change awaiting permission, or a call that keeps its own row while running:
/// `codexRuns` leaves it as is under every arm. `rowPerCall` is `experimentArm(oneRowPerCall) === "row"`,
/// hoisted out of per-row loops.
function keepsRowWith(row: AcpmuxRow, rowPerCall: boolean): boolean {
  const items = row.items;
  if (!items) return false;
  for (let i = 0; i < items.length; i += 1) {
    const tool = items[i]!.tool;
    if (!tool) continue;
    if (awaitsPermission(tool) || (rowPerCall && isEditTool(tool) && isRunning(tool))) return true;
  }
  return false;
}

/// The latest run's steps (`codexRuns`): what is happening now goes to the live line, so the run
/// holds only finished steps and never stacks live rows (Leo 2026-10-20: "rows pile up instead of
/// replacing each other").
function latestRunSteps(
  all: readonly AcpmuxActivity[],
  named: string | undefined,
  carried: ReadonlySet<string> | undefined,
): AcpmuxActivity[] {
  // A thought still coming stays in the run from its first words, not only once the next step
  // ends it (Leo, 2026-11-09: "we can be a bit more optimistic with, like, the displaying of the
  // thinking ... I only started seeing your thinking bit, like, seven seconds in"). It draws as it
  // will once done, its folded line (ThoughtRow, not `streaming`: the row is not `live`), so the
  // row neither grows under the reader as it streams nor shrinks when it ends (Leo, 2026-11-07:
  // "the jumps are jarring. We want to minimize the jumps"); the live line under it says
  // Thinking. Not while it is still quiet by
  // the rule a finished thought draws by (thoughts.ts `isQuietThought`): its text and its time only
  // grow, so one shown here never leaves when it ends, and a short thought that has run a second
  // shows now, as it does once the turn ends or the chat reloads (Leo, 2026-11-09: "oh i guess the
  // service or something must have crashed in between cuz now i see it").
  const tail = all.at(-1);
  const steps = (shows: boolean) =>
    all.filter((item, at) =>
      item.tool
        ? !isRunning(item.tool) || (carried?.has(item.tool.id) === true && item.tool.id !== named)
        : !(at === all.length - 1 && item.kind !== "tool" && !shows),
    );
  const thinking =
    tail !== undefined &&
    isThought(tail) &&
    !isQuietThought(tail) &&
    // A thought that is the run's first step waits out its first chunks (FIRST_THOUGHT_MS, by their
    // own times): its run arrives with the Working line (`shapeLiveTurn`) and the reply's last text,
    // and both rows landing in one frame moved rows above by 29 px (test/turn-transition-jumps.test.ts
    // burst-thought). One step later it arrives alone. A single-chunk structured thought summary
    // (Gemini's `**Heading**` emitted in one chunk, duration 0) arrives complete and draws at once.
    (steps(false).length > 0 ||
      (thoughtDuration(tail) ?? FIRST_THOUGHT_MS) >= FIRST_THOUGHT_MS ||
      (thoughtDuration(tail) === 0 && hasThoughtHeading(tail.text)));
  return steps(thinking);
}

function codexRuns(
  rows: AcpmuxRow[],
  named?: string,
  lineOnly = false,
  carried?: ReadonlySet<string>,
  open = false,
): AcpmuxRow[] {
  // A started chats' card after the run is not a step: the run before it is still in flight.
  let latest = rows.length - 1;
  // ends: `latest` falls by one each pass, to 0 at most
  while (latest > 0 && rows[latest]!.kind === STARTED_SESSIONS) latest -= 1;
  let ended = -1;
  if (lineOnly || open)
    for (let at = rows.length - 1; at >= 0 && ended < 0; at -= 1) if (rows[at]!.kind === "turnSummary") ended = at;
  const rowPerCall = experimentArm(oneRowPerCall) === "row";
  // One pass that pushes directly, avoiding per-row closures and single-element arrays.
  const out: AcpmuxRow[] = [];
  for (let index = 0; index < rows.length; index += 1) {
    const row = rows[index]!;
    if (row.kind !== "activity") {
      if (!(lineOnly && index > ended && liveFoldedWork(row))) out.push(row);
      continue;
    }
    // A run that edited is shaped like the others; the edited-files card lists its edits when the turn
    // ends. One with a file change awaiting permission stays as is, keeping the change in sight (an
    // ended turn's folded run too: TurnRows.tsx `staysInSight`).
    if (keepsRowWith(row, rowPerCall)) {
      let own = keptRuns.get(row);
      if (!own) keptRuns.set(row, (own = { ...row, foldRun: false, version: row.version * RUN_STATES }));
      out.push(own);
      continue;
    }
    if (lineOnly && index > ended) continue;
    // Under `open` a run of the running stretch keeps every call on its own line.
    const fold = !open || index <= ended;
    if (index !== latest) {
      const earlier = earlierRun(row, named, fold);
      for (let i = 0; i < earlier.length; i += 1) out.push(earlier[i]!);
      continue;
    }
    const items = latestRunSteps(row.items ?? [], named, carried);
    if (!items.length) continue;
    // Whether it shows its thought is the row's own (text and chunk times, not the clock), so the
    // version says it: state 1 either way, never an ended fold's 3.
    out.push({
      ...row,
      items,
      settled: true,
      foldRun: fold,
      version: row.version * RUN_STATES + 1,
    });
  }
  return out;
}

/// Narration short enough to fold into the work around it: under about three lines at pane width.
export const SHORT_NOTE_CHARS = 160;
const TAKEAWAY_LINES = 3;
/// A reply that reads as a takeaway, not narration of the work: over about three lines, more than
/// about two sentences, or with a question, a list, a link, a code block or a second paragraph (Leo,
/// 2026-10-21). Inline code alone
/// does not make one: narration names files and calls ("Reading `client.ts` next."), and that is
/// the work Lawrence asked to collapse; a short note keeps the fold it had before. Another agent's words
/// always are. Shared by the finished turn's final answer and the running turn's runs
/// (``mergeShortNotes``).
export function isTakeaway(row: AcpmuxRow): boolean {
  if (row.kind !== "assistant") return false;
  const text = (row.text ?? "").trim();
  if (!text) return false;
  return (
    isFinalAnswer(row) ||
    Boolean(row.incoming) ||
    text.length > SHORT_NOTE_CHARS ||
    text.split("\n").length > TAKEAWAY_LINES ||
    /\?|```|~~~|\n\s*\n|^\s*(?:[-*+]|\d+[.)])\s|\]\(|https?:\/\//m.test(text) ||
    !isWorkNarration(text)
  );
}

/// A reply a person is meant to read, which no closed fold hides: structured markdown (a heading, a
/// list, a table, a code block), a second paragraph, or more than about two lines, unless it is
/// recognizable progress narration ("Let me check the logs."). Stricter than `isTakeaway`: a one-line
/// note still folds with the work under the `answer` arm (Lawrence, 2026-11-19), but an answer written
/// before a call never does, whatever phase the harness gave it (#42279; regressed by #47642).
export function isSubstantiveReply(row: AcpmuxRow): boolean {
  if (!isReply(row) || row.incoming || row.inBackground !== undefined) return false;
  const text = (row.text ?? "").trim();
  if (isWorkNarration(text)) return false;
  return (
    text.length > 2 * SHORT_NOTE_CHARS ||
    /^\s{0,3}#{1,6}\s|^\s*(?:[-*+]|\d+[.)])\s|^\s*\|.*\|\s*$|```|~~~/m.test(text) ||
    (/\n\s*\n/.test(text) && text.length > SHORT_NOTE_CHARS)
  );
}

/// A step whose every call sends a message to another agent or session (SendMessage, a send group):
/// delivering words already written, not work that makes the reply before it narration.
function onlySends(row: AcpmuxRow): boolean {
  if (row.kind !== "activity" || !row.items?.length) return false;
  const calls = row.items.filter((item) => item.tool).length;
  return calls > 0 && sentMessages(row.items) >= calls;
}

/// The replies in a finished turn's body that stay beside its closed fold besides its answer: each
/// substantive one (`isSubstantiveReply`), and a reply followed only by message sends before the
/// turn's last reply, which is the answer those sends carry (the last reply being their receipt).
function answerProse(body: readonly AcpmuxRow[], answer: AcpmuxRow | undefined): string[] {
  const kept: string[] = [];
  for (const row of body) if (row !== answer && isSubstantiveReply(row)) kept.push(row.id);
  let last = body.length - 1;
  while (last >= 0 && !(isReply(body[last]!) && body[last]!.inBackground === undefined)) last -= 1;
  let at = last - 1;
  let sends = 0;
  for (; at >= 0; at -= 1) {
    const row = body[at]!;
    if (onlySends(row)) sends += 1;
    // A step of thinking alone sits between too; anything else is the work the reply narrated.
    else if (!(row.kind === "activity" && !isWork(row))) break;
  }
  const before = body[at];
  if (
    sends > 0 &&
    before &&
    before !== answer &&
    isReply(before) &&
    !before.incoming &&
    before.inBackground === undefined
  )
    kept.push(before.id);
  return kept;
}

/// Only recognizable short progress narration belongs to the work. Unknown prose can be a brief
/// answer: a later tool and "I sent it" do not replace it (Leo, 2026-11-13). Check every sentence
/// so "Let me check. The cache is stale." keeps its finding; structural takeaways win above.
const EMPTY_STRING_SET: ReadonlySet<string> = new Set();
const ELLIPSIS_RE = /\.{3,}|…/g;
const SENTENCE_BREAK_RE = /[.!?](?:\s+|$)/;
const STILL_RUNNING_RE = /^(?:both|the|all) [^,;:|]+\b(?:still running|still pending|are running|are pending)$/i;
const NARRATION_ACTION_RE =
  /^(?:(?:let me|i['’]ll|i will) (?:check|read|look|inspect|search|run|test|review|verify|wait)|(?:i['’]m |i am )?(?:checking|reading|looking|inspecting|searching|running|testing|reviewing|verifying|waiting))\b/i;
const NARRATION_CLAUSE_RE =
  /[,;:|]|\b(?:am|is|are|was|were|has|have|had|can|could|should|would|will|because|but|however|therefore|means?|shows?|reveals?|than)\b/i;
const NON_WORD_CHAR_RE = /[^\p{L}'’-]/gu;
const PAST_TENSE_ED_RE = /^[\p{L}]{2,}ed$/u;
const EED_OR_NEED_RE = /(?:eed|need)$/i;

function pathBaseName(path: string): string {
  const slash = path.lastIndexOf("/");
  if (slash < 0) return path;
  const tail = path.slice(slash + 1);
  return tail || path;
}

function isWorkNarration(text: string): boolean {
  const rawParts = text.replace(ELLIPSIS_RE, ".").split(SENTENCE_BREAK_RE);
  let count = 0;
  for (let i = 0; i < rawParts.length; i += 1) {
    const note = rawParts[i]!.trim();
    if (!note) continue;
    count += 1;
    if (count > 2) return false;
    if (STILL_RUNNING_RE.test(note)) continue;
    const action = NARRATION_ACTION_RE.exec(note);
    if (!action) return false;
    // An action prefix alone is not a progress note: "Running two tasks is faster" and "Let me check;
    // the cache is stale" contain answers. Ambiguous clauses stay visible.
    const rest = note.slice(action[0].length);
    if (NARRATION_CLAUSE_RE.test(rest) || hasFiniteVerb(rest)) return false;
  }
  return count > 0;
}

/// Words before which an "-ed" word is an adjective ("the failed jobs"), not a verb.
const ED_ADJECTIVE_AFTER =
  /^(?:the|a|an|its|this|that|these|those|each|every|all|any|my|your|our|their|some|both|for|of|in|on|from|with|to|at|by|and|or|newly|recently)$/i;
/// Verbs a gerund subject takes to report a result ("Checking the cache found no errors."), making
/// the sentence a finding, not narration (#42279 follow-up F1).
const FINDING_VERBS =
  /^(?:found|took|made|gave|got|came|went|ran|saw|left|broke|said|told|kept|held|brought|knew|lost|won|beat|fell|grew|stood|meant|cost|finds|takes|makes|gives|gets|works|fails|passes|helps|saves|costs|beats|wins|needs|breaks|returns|stays|matches|fixes|causes|leads|keeps|hides|drops|skips|hangs|crashes|seems|looks|turns|proves|confirms)$/i;
/// Whether the words after a narration's action hold a finite verb: the action was a gerund
/// subject and the sentence says what it found. The first word is the action's object, never a verb.
function hasFiniteVerb(rest: string): boolean {
  const trimmed = rest.trim();
  if (!trimmed) return false;
  const tokens = trimmed.split(TURNS_WS_RE);
  let prev = tokens[0]!.replace(NON_WORD_CHAR_RE, "");
  for (let at = 1; at < tokens.length; at += 1) {
    const word = tokens[at]!.replace(NON_WORD_CHAR_RE, "");
    if (
      FINDING_VERBS.test(word) ||
      (PAST_TENSE_ED_RE.test(word) && !EED_OR_NEED_RE.test(word) && !ED_ADJECTIVE_AFTER.test(prev))
    ) {
      return true;
    }
    prev = word;
  }
  return false;
}
/// A personal steer closes the reply before it for the reader, though the harness continues the same
/// turn (Leo, 2026-10-31: "the delineation is between end-of-turn-that-had-a-steer-between vs
/// otherwise"). The steer and the last reply before it stay visible: outside a closed "Worked for",
/// and never folded as a quiet note in running Codex-style runs, an opened fold, or Claude groups.
/// Other interim chatter still folds.
export function steerDialogueIn(rows: readonly AcpmuxRow[]): Set<string> {
  const ids = new Set<string>();
  let precedingReply: AcpmuxRow | undefined;
  for (const row of rows) {
    if (isReply(row)) precedingReply = row;
    if (row.kind !== "user") continue;
    if (!row.incoming && continuesTurn(row)) {
      ids.add(row.id);
      if (precedingReply) ids.add(precedingReply.id);
    }
    precedingReply = undefined;
  }
  return ids;
}
const isShortNote = (row: AcpmuxRow | undefined) => row !== undefined && isReply(row) && !isTakeaway(row);
const isRun = (row: AcpmuxRow | undefined) => row?.kind === "activity" && !isEdit(row);

/// Two runs with only a short interim note between them ("Relay the decisions, then answer.") are
/// one stretch of work (Leo 2026-10-20: "it can consolidate a ton of these tool calls"): they draw
/// as one run, the note folded in among its calls as a quiet line (`note` item, TurnRows.tsx). The
/// merged row keeps the first run's id; its version moves with each part's.
/// `keep`: notes that never join a run (a reply before a steer, `steerDialogueIn`). `edits`: a run
/// that edited takes notes too, as Claude desktop's groups do ("Edited 2 files, ran 3 commands").
/// A seam the reader never sees never splits a run either (Leo, 2026-11-12, ask-bc2af01f6e: "how come
/// these aren't folded? they were missed in the logic?"): two runs with nothing between them (a todo
/// update that ended the first run and moved to the turn's end, `staysOut`) and two runs with only an
/// agent message of no visible text between them are one run, with no note line.
export function mergeShortNotes(
  rows: readonly AcpmuxRow[],
  keep?: ReadonlySet<string>,
  edits = false,
  joinNotes = true,
): AcpmuxRow[] {
  // A call row the turn that just ended keeps as its live turn drew it (turnEndKeep.ts) joins no run
  // until it is off screen: the join took a line out from under the reader.
  const run = (row: AcpmuxRow | undefined) =>
    row?.turnEndKept !== true && (isRun(row) || (edits && row?.kind === "activity"));
  const out: AcpmuxRow[] = [];
  // The stretch being joined at `out`'s end: its calls and member ids grow in place and go on its row
  // once it ends, so a live turn copies each call once, not once per note.
  let items: AcpmuxActivity[] | undefined;
  let joined: string[] | undefined;
  const close = () => {
    if (items) out[out.length - 1] = { ...out.at(-1)!, items, joined };
    items = joined = undefined;
  };
  for (let index = 0; index < rows.length; index += 1) {
    const row = rows[index]!;
    const previous = out.at(-1);
    let to = index;
    // ends: `to` rises each pass, and drawsNothing is false past the last row
    while (drawsNothing(rows[to])) to += 1;
    const note = joinNotes && to === index && isShortNote(row) && !keep?.has(row.id);
    if (note) to += 1;
    // A stretch being joined is already a run (`items`), so its first run is not re-read per note.
    // A run of a turn the agent ran on its own never joins another turn's run (backgroundTurns.ts).
    if (
      (items !== undefined || run(previous)) &&
      (note || to > index || run(row)) &&
      run(rows[to]) &&
      rows[to]!.inBackground === previous!.inBackground
    ) {
      const next = rows[to]!;
      items ??= [...(previous!.items ?? [])];
      joined ??= [...(previous!.joined ?? [previous!.id])];
      if (note) items.push({ kind: "note", text: row.text!.trim() });
      for (const item of next.items ?? []) items.push(item);
      let version = previous!.version;
      for (let at = index; at <= to; at += 1) {
        joined.push(rows[at]!.id);
        version = mixVersion(version, rows[at]!.version);
      }
      out[out.length - 1] = {
        ...previous!,
        toolCount: (previous!.toolCount ?? 0) + (next.toolCount ?? 0),
        version,
      };
      index = to;
    } else {
      close();
      out.push(row);
    }
  }
  close();
  return out.length === rows.length ? (rows as AcpmuxRow[]) : out;
}

/// A finished step with nothing to draw: no items, or only thoughts that draw no row once done
/// (model.ts `onlyQuietThoughts`: Claude's omitted/redacted thinking arrives empty). A fold over
/// such steps opens to nothing (c-763204aef8, "API-error turn shows an empty 'Worked for Ns'"),
/// however the turn ended. A step with `toolCount` stands for its calls even if items weren't kept.
const drawsNoWork = (row: AcpmuxRow) =>
  row.kind === "activity" && !row.live && (row.items?.length ? onlyQuietThoughts(row) : !row.toolCount);

/// An agent message with no visible text draws no row (visibleMessage.ts), so it splits nothing.
const drawsNothing = (row: AcpmuxRow | undefined) =>
  row?.kind === "assistant" && !row.incoming && isVisiblyEmptyMessage(row);

const mixVersion = (a: number, b: number) => (a * 1_009 + b * 7 + 1) % 2_147_483_647;

/// The turn's one "Worked for" fold, keyed by its original prompt. Steers and received reports
/// related to that turn walk back to the same anchor. An unrelated incoming prompt opens its own
/// turn; a pending or failed prompt opens nothing unless it is the first.
/// A row of a turn the agent ran on its own sits behind that turn's line (backgroundTurns.ts), not
/// the "Worked for" before it: Find and links open the line.
export function turnFoldFor(rows: readonly AcpmuxRow[], index: number): string | undefined {
  const background = rows[index]?.inBackground;
  if (background !== undefined) {
    // An ended turn the agent ran on its own folds under its own "Worked for" (`foldTailTurns`).
    const line = backgroundTurnRowId(background);
    for (let at = Math.min(index, rows.length - 1); at >= 0; at -= 1)
      if (rows[at]!.id === line) return endsDrawingRows(rows[at]!) ? tailWorkedId(background) : line;
    return line;
  }
  // With no accepted prompt before it, the turn is the first one turnView draws, starting at the
  // first user row (an unsent/refused prompt, or a landed steer a history page starts at, with its
  // temporary prompt until the older one loads): the earliest one walking back.
  let first: AcpmuxRow | undefined;
  for (let at = Math.min(index, rows.length - 1); at >= 0; at -= 1) {
    const row = rows[at]!;
    if (row.kind === "user" && isUnsent(row)) {
      first = row;
      continue;
    }
    if (opensTurn(row)) {
      // Split in order, the fold holding the row starts at the last splitting message above it.
      const split = foldsInOrder() ? foldStarts(rows, at, Math.min(index, rows.length - 1) + 1).at(-1) : undefined;
      return `${WORKED}-${foldKeyId(split === undefined ? row : rows[split]!)}`;
    }
    if (row.kind === "user" && continuesTurn(row)) first = row;
  }
  return first && `${WORKED}-${foldKeyId(first)}`;
}

/// Whether a finished turn's folds split at each message that came in mid-turn
/// (turnFoldSteered.experiment.ts `in-order`, foldSegments). A family with no turn fold draws every
/// fold open, so its keys never matter.
const foldsInOrder = () => {
  const arm = experimentArm(turnFoldSteered);
  return arm === "in-order" || arm === "umbrella";
};
/// The `umbrella` arm (turnFoldSteered.experiment.ts): a steer splits the fold only after a reply the
/// agent drew since the fold started; a silent stretch stays under one Working for.
const umbrellaSteers = () => experimentArm(turnFoldSteered) === "umbrella";

/// The rows of a turn's fold anchored at `start`: from `from` up to `end` (exclusive), the next
/// prompt opening a turn or, split in order, the next fold's start (`foldStarts`). Another agent's
/// message that starts a fold is its first entry; the prompt and the person's steer are not.
function foldSpan(rows: readonly AcpmuxRow[], start: number): { from: number; end: number } {
  let end = rows.length;
  for (let at = start + 1; at < rows.length; at += 1)
    if (opensTurn(rows[at]!) && !isUnsent(rows[at]!)) {
      end = at;
      break;
    }
  const anchor = rows[start];
  // A turn the agent ran on its own folds its rows up to the next one (`foldTailTurns`).
  if (anchor?.kind === BACKGROUND_TURN) {
    let next = start + 1;
    // ends: `next` moves up by one each pass, to `end` at most
    while (next < end && rows[next]!.kind !== BACKGROUND_TURN) next += 1;
    return { from: start + 1, end: next };
  }
  if (!anchor || !foldsInOrder()) return { from: start + 1, end };
  let prompt = start;
  // ends: `prompt` falls by one each pass, to 0 at most
  while (prompt > 0 && !(opensTurn(rows[prompt]!) && !isUnsent(rows[prompt]!))) prompt -= 1;
  const next = foldStarts(rows, prompt, end).find((index) => index > start);
  return {
    from: prompt !== start && !isOwnSteer(anchor) ? start : start + 1,
    end: next ?? end,
  };
}

/// The prompt id a turn's fold is keyed by: a delivery Find expanded from an inbox notice
/// (pendingMessages.ts `searchablePendingRows`) keys by the notice that opened the turn, as
/// turnView does, so Find opens the fold that draws it.
const foldKeyId = (row: AcpmuxRow) => row.inboxSource ?? row.id;

/// The keys a click on fold `id` covers: `id`, and for a turn's "Worked for", the original prompt's
/// (`key`) and each steer's (openFolds reads them all).
/// Split in order (`foldsInOrder`), each fold is its own disclosure: a click covers its `key` and the
/// provisional keys of received messages inside it, never another fold's.
function turnFoldKeys(rows: readonly AcpmuxRow[], id: string): { keys: string[]; key?: string } {
  // The "Worked for" over an ended turn the agent ran on its own (`foldTailTurns`) is its own
  // disclosure, never its prompt's turn's.
  const background = tailWorkedBackground(id);
  if (background !== undefined) return { keys: [id], key: id };
  const keys = [id];
  const index = id.startsWith(`${WORKED}-`) ? rows.findIndex((row) => `${WORKED}-${row.id}` === id) : -1;
  const key = index >= 0 ? turnFoldFor(rows, index) : undefined;
  if (foldsInOrder()) {
    const start = key ? rows.findIndex((row) => `${WORKED}-${row.id}` === key) : -1;
    if (start < 0) return { keys };
    if (key !== id) keys.push(key!);
    const { end } = foldSpan(rows, start);
    for (let at = start + 1; at < end; at += 1) {
      const row = rows[at]!;
      if (row.kind === "user" && continuesTurn(row)) keys.push(`${WORKED}-${row.id}`);
    }
    return { keys, key };
  }
  if (key) {
    const start = rows.findIndex((row) => `${WORKED}-${row.id}` === key);
    for (let at = start; at >= 0 && at < rows.length; at += 1) {
      const row = rows[at]!;
      if (at > start && opensTurn(row) && !isUnsent(row)) break;
      if (at === start || continuesTurn(row)) keys.push(`${WORKED}-${row.id}`);
    }
  }
  return { keys, key };
}

/// The other keys a click on drawn line `line` covers: a background-task or message run's line is
/// open under any member's key (backgroundRuns.ts, messageRuns.ts), so two opened runs joined by a
/// reply drawing nothing hold two keys, and closing the joined line clears all. Read from the line's
/// member list, not a transcript scan.
export function foldCovers(line: AcpmuxRow | undefined): string[] {
  if (line?.backgroundRun) return line.backgroundRun.rows.map(backgroundRunRowId);
  if (line?.messageRun) return line.messageRun.rows.map(messageRunRowId);
  if (line?.workedRun) {
    const head = line.workedRun.head ?? line.id;
    if (line.workedRun.head) return [head, workedRunOpenKey(head)];
    if (line.workedRun.ids.length > 1 || line.foldOpen) return [workedRunOpenKey(head)];
  }
  return [];
}

/// The key keeping a joined "Worked for" open as one (`joinBareWorked`): set with its first turn's
/// key, it opens each later bare turn too.
export const workedRunOpenKey = (id: string) => `worked-run-open:${id}`;

/// The closed "Worked for" a finished turn drew with nothing else but its footer (an empty footer
/// draws nothing; a calls-only turn ends on its footer with their Copy, `footer`), or undefined.
/// One naming its messages or work (`namesWork`, turnFoldSteered's `header` arm), a failed/stopped
/// turn's, or a dated turn's keeps its own line. workedLine's outcome arms read calls too
/// (`workedRuns`) but sum them: joined, it says what all its turns did (`joinBareWorked`).
function bareWorked(
  drawn: readonly AcpmuxRow[],
  namesWork: boolean,
): { worked: AcpmuxRow; footer?: AcpmuxRow } | undefined {
  let worked: AcpmuxRow | undefined;
  let footer: AcpmuxRow | undefined;
  for (const row of drawn) {
    if (isEmptyFooter(row)) continue;
    if (worked && !footer && row.kind === "turnSummary" && row.status === "completed" && !row.text) {
      footer = row;
      continue;
    }
    if (worked || row.kind !== WORKED) return undefined;
    worked = row;
  }
  if (!worked || worked.foldOpen || worked.status !== "completed") return undefined;
  if (worked.previous !== undefined || worked.workedMessages || (namesWork && worked.workedRuns)) return undefined;
  return { worked, ...(footer && { footer }) };
}

/// `row` as the line of a run of "Worked for"s (`workedRun`), the same object for the same row and
/// run: reshaping a turn (next one opened, record arrived) leaves the drawn line alone, so layout
/// and height caches keep it.
const workedRunRows = new WeakMap<AcpmuxRow, { key: string; row: AcpmuxRow }>();
function inWorkedRun(row: AcpmuxRow, ids: string[], head?: string): AcpmuxRow {
  const key = `${head ?? ""}\n${ids.join("\n")}`;
  const kept = workedRunRows.get(row);
  if (kept?.key === key) return kept.row;
  const shaped: AcpmuxRow = {
    ...row,
    workedRun: head === undefined ? { ids } : { ids, head },
  };
  workedRunRows.set(row, { key, row: shaped });
  return shaped;
}

/// `joinBareWorked`, the same object for the same two lines: each reshape of the bare turn (last, or
/// the next opened) rejoins them.
const joinedLines = new WeakMap<AcpmuxRow, WeakMap<AcpmuxRow, AcpmuxRow>>();
function joinedBareWorked(run: AcpmuxRow, bare: AcpmuxRow): AcpmuxRow {
  let byBare = joinedLines.get(run);
  if (!byBare) joinedLines.set(run, (byBare = new WeakMap()));
  let joined = byBare.get(bare);
  if (!joined) byBare.set(bare, (joined = joinBareWorked(run, bare)));
  return joined;
}

/// `bare` joined into the line `run` already draws: one "Worked for" over summed time and calls,
/// keyed by its first member to keep its place, its version moving with each member.
function joinBareWorked(run: AcpmuxRow, bare: AcpmuxRow): AcpmuxRow {
  const sum = (a: number | undefined, b: number | undefined) =>
    a === undefined || b === undefined ? undefined : a + b;
  const calls = (run.workedCalls ?? 0) + (bare.workedCalls ?? 0);
  const workedRuns = [...(run.workedRuns ?? []), ...(bare.workedRuns ?? [])];
  return {
    ...run,
    version: mixVersion(run.version, bare.version),
    durationMs: sum(run.durationMs, bare.durationMs),
    toolCount: sum(run.toolCount, bare.toolCount),
    ...(calls > 0 && { workedCalls: calls }),
    ...(workedRuns.length && { workedRuns }),
    workedRun: { ids: [...run.workedRun!.ids, bare.id] },
  };
}

/// Toggle at the person's click, also clearing provisional steer keys for the same turn, so a fold
/// opened at a history page's edge stays closable after the original prompt arrives.
/// `covers`: the clicked line's other keys (`foldCovers`), cleared with it.
export function toggleTurnFold(
  rows: readonly AcpmuxRow[],
  expanded: ReadonlySet<string>,
  id: string,
  covers: readonly string[] = [],
): Set<string> {
  const next = new Set(expanded);
  const { keys: own, key } = turnFoldKeys(rows, id);
  const keys = covers.length ? [...own, ...covers] : own;
  const cancelled = turnFoldOpensOpen(rows, key ?? id);
  const open =
    keys.some((key) => expanded.has(key)) || (cancelled && !keys.some((key) => expanded.has(closedTurnFoldKey(key))));
  for (const key of keys) {
    next.delete(key);
    next.delete(closedTurnFoldKey(key));
  }
  if (!open) {
    next.add(key ?? id);
    // A joined "Worked for" opens every turn it stands for, each drawing its own open line.
    for (const cover of covers) if (cover === workedRunOpenKey(key ?? id)) next.add(cover);
  } else if (id.startsWith(`${WORKED}-`)) next.add(closedTurnFoldKey(key ?? id));
  closeTurnRuns(rows, next, id);
  return next;
}

const closedTurnFoldKey = (id: string) => `${CLOSED_TURN_FOLD}${id}`;

/// A continued stop is bookkeeping, not the summary deciding the fold's resting state.
function hidesContinuedSummary(rows: readonly AcpmuxRow[], at: number, last: boolean): boolean {
  const row = rows[at]!;
  if (row.kind !== "turnSummary" || !row.continued) return false;
  const tail = rows.slice(at + 1);
  return tail.some(continuesTurn) || (last && !tail.some((later) => later.kind === "turnSummary"));
}

/// A turn's fold that draws open until a click closes it: a stopped turn's, and one over an agent's
/// message the turn only replied to (shapeTurn `promptOnly`).
function turnFoldOpensOpen(rows: readonly AcpmuxRow[], id: string): boolean {
  if (!id.startsWith(`${WORKED}-`)) return false;
  const start = rows.findIndex((row) => `${WORKED}-${row.id}` === id);
  if (start < 0) return false;
  let end = start + 1;
  // ends: `end` rises by one each pass, to rows.length
  while (end < rows.length && !(opensTurn(rows[end]!) && !isUnsent(rows[end]!))) end += 1;
  const turn = rows.slice(start + 1, end);
  const summary = turn.find(
    (row, at) => row.kind === "turnSummary" && !hidesContinuedSummary(turn, at, end === rows.length),
  );
  if (summary === undefined) return false;
  return (
    isStopped(summary) ||
    (isAgentPrompt(rows[start]!) &&
      !isToolingPrompt(rows[start]!) &&
      repliesOnly(turn.filter((row) => row.kind !== "turnSummary")))
  );
}

/// A turn's fold opens with every line in it closed (Lucas, 2026-11-11): its message and background
/// runs are opened by key in `expanded`, not the disclosure store, so a click on "Worked for" `id`
/// clears their keys from `expanded` in place. Any view's click (App.tsx).
/// Every row of the turn counts, received messages too, and a run line keyed by a folded edit-run
/// copy (`<id>:fold`, messageRuns.ts `openMessageRuns`).
export function closeTurnRuns(rows: readonly AcpmuxRow[], expanded: Set<string>, id: string): void {
  if (!id.startsWith(`${WORKED}-`) || expanded.size === 0) return;
  const { key } = turnFoldKeys(rows, id);
  const start = rows.findIndex((row) => `${WORKED}-${row.id}` === (key ?? id));
  if (start < 0) return;
  const { from, end } = foldSpan(rows, start);
  for (let at = from; at < end; at += 1) {
    const row = rows[at]!;
    for (const line of [messageRunRowId(row.id), backgroundRunRowId(row.id)]) {
      expanded.delete(line);
      expanded.delete(`${line}${FOLDED}`);
    }
  }
}

/// The rows and calls inside the turn of "Worked for" `id`, excluding its prompt and steers: what
/// the fold draws, whose lines the reader may have opened. Empty when `id` is not a turn's fold.
/// Edit calls are left out: the edited-files card under the answer, outside the fold, draws the same
/// calls under the same keys, so forgetting them would close a diff opened there; `edits` collects
/// them for the runs and groups they start (transcriptDisclosureModel.ts `forgetInsideTurn`).
export function turnInsideIds(rows: readonly AcpmuxRow[], id: string, edits?: Set<string>): Set<string> {
  const ids = new Set<string>();
  if (!id.startsWith(`${WORKED}-`)) return ids;
  const edit = (kind: string | undefined) =>
    kind === "edit" || kind === "delete" || kind === "move" || kind === "fileChange";
  const { key } = turnFoldKeys(rows, id);
  const start = rows.findIndex((row) => `${WORKED}-${row.id}` === (key ?? id));
  if (start < 0) return ids;
  const { from, end } = foldSpan(rows, start);
  for (let at = from; at < end; at += 1) {
    const row = rows[at]!;
    if (row.kind === "user") continue;
    ids.add(row.id);
    for (const item of row.items ?? []) if (item.tool?.id) (edit(item.tool.kind) ? edits : ids)?.add(item.tool.id);
  }
  return ids;
}

/// The same click in Thinking or Verbose, where a turn's "Worked for" is open unless closed there
/// (viewFolds.ts `toggled`): closing marks every key of the turn so a steer's key doesn't hold it
/// open; opening clears them all.
export function toggleViewTurnFold(rows: readonly AcpmuxRow[], toggled: ReadonlySet<string>, id: string): Set<string> {
  const next = new Set(toggled);
  const { keys } = turnFoldKeys(rows, id);
  const closed = keys.some((key) => toggled.has(key));
  for (const key of keys) {
    if (closed) next.delete(key);
    else next.add(key);
  }
  return next;
}

/// Open fold `id` in Thinking or Verbose for Find or a link: forget every close of its turn (the
/// original prompt's key and each steer's, as toggleViewTurnFold marks them). Returns the same set
/// when none was closed. Forgetting only `id` (cmux#28782 review at 7e02fd5c) left a hand-closed
/// steered turn closed when a match in it was revealed.
export function openViewTurnFold(
  rows: readonly AcpmuxRow[],
  toggled: ReadonlySet<string>,
  id: string,
): ReadonlySet<string> {
  const { keys } = turnFoldKeys(rows, id);
  if (!keys.some((key) => toggled.has(key))) return toggled;
  const next = new Set(toggled);
  for (const key of keys) next.delete(key);
  return next;
}

/// The folds to open so `rows[index]`, which `drawn` leaves out, draws: its turn's "Worked for"
/// (`turnFoldFor`) if that hides it, and the message run holding it (messageRuns.ts), which may sit
/// inside that fold. Used by Find, links and a running line's count.
export function hiddenRowFolds(rows: readonly AcpmuxRow[], drawn: readonly AcpmuxRow[], index: number): string[] {
  const row = rows[index];
  if (!row) return [];
  const line = messageRunFoldFor(drawn, row.id);
  if (line) return [line];
  // A row in a closed background-task notification run, or behind a member line of one: the run's
  // line, then the member's own line.
  const behind = row.inBackground === undefined ? undefined : backgroundTurnRowId(row.inBackground);
  const backgroundRun = backgroundRunFoldFor(drawn, row.id) ?? (behind && backgroundRunFoldFor(drawn, behind));
  if (backgroundRun) {
    // A message run inside the member's rows (a send and a read it folded) opens too.
    const inner = messageRunRevealKey(drawn, row);
    return [backgroundRun, ...(behind ? [behind] : []), ...(inner ? [inner] : [])];
  }
  const turn = turnFoldFor(rows, index);
  const run = messageRunRevealKey(drawn, row);
  return [...(turn ? [turn] : []), ...(run ? [run] : [])];
}

/// Where to bring one message into view (a link's `message=<id>`, links.ts): the first of its rows
/// the transcript draws, else its first row plus the "Worked for" fold hiding it. A tool call ends
/// the reply it interrupts, so a message is several rows and only a turn's last stays outside the
/// fold: a link to a worked message lands on a folded row, so the fold must open before scrolling.
/// Undefined when the rows hold none of `messageRows` (another machine's transcript, or history not
/// loaded).
export function messageRevealTarget(
  rows: readonly AcpmuxRow[],
  drawn: readonly AcpmuxRow[],
  messageRows: readonly string[],
): { rowId: string; fold?: string; run?: string; also?: string[] } | undefined {
  if (messageRows.length === 0 || rows.length === 0) return undefined;
  let firstAt = -1;
  if (messageRows.length === 1) {
    const targetId = messageRows[0]!;
    for (let i = 0; i < rows.length; i += 1) {
      if (rows[i]!.id === targetId) {
        firstAt = i;
        break;
      }
    }
    if (firstAt < 0) return undefined;
    if (findRowIndex(drawn, rows[firstAt]!.id) >= 0) return { rowId: rows[firstAt]!.id };
  } else {
    const wanted = new Set(messageRows);
    const indexById = new Map<string, number>();
    for (let i = 0; i < rows.length; i += 1) {
      const id = rows[i]!.id;
      if (wanted.has(id) && !indexById.has(id)) {
        indexById.set(id, i);
        if (indexById.size === wanted.size) break;
      }
    }
    if (indexById.size === 0) return undefined;
    for (let i = 0; i < messageRows.length; i += 1) {
      const at = indexById.get(messageRows[i]!);
      if (at === undefined) continue;
      if (firstAt < 0) firstAt = at;
      if (findRowIndex(drawn, rows[at]!.id) >= 0) return { rowId: rows[at]!.id };
    }
    if (firstAt < 0) return undefined;
  }
  const at = firstAt;
  // The turn's fold first, then the message run inside it (`hiddenRowFolds`).
  // Behind background-task notifications there can be more: the member's line and a message run
  // inside it (`also`).
  const [fold, run, ...also] = hiddenRowFolds(rows, drawn, at);
  return {
    rowId: rows[at]!.id,
    fold,
    ...(run && { run }),
    ...(also.length > 0 && { also }),
  };
}

/// The footer (summary row) of the drawn turn containing `rows[from]`, looking forward to the next
/// turn's prompt; a steer inside the turn does not end it.
export function turnFooterFrom(rows: readonly AcpmuxRow[], from: number): string | undefined {
  for (let index = from; index >= 0 && index < rows.length; index += 1) {
    if (index > from && opensTurn(rows[index]!)) return undefined;
    if (rows[index]!.kind === "turnSummary") return rows[index]!.id;
  }
  return undefined;
}

/// A folded copy of an activity row is drawn as tool rows, never as the edited-files card.
export const isFoldedCopy = (row: AcpmuxRow) => row.id.endsWith(FOLDED);

/// The pane's own row of a prompt the person sent while a compaction runs that waits for its end:
/// not a steer into the turn (`sentSteer`), so it starts after the compaction's note.
const waitsForCompaction = (row: AcpmuxRow | undefined) =>
  row?.kind === "user" &&
  row.pending === true &&
  (row.delivery?.state === "sending" || row.delivery?.state === "delivered") &&
  row.delivery.queued !== true &&
  sentByPerson(row) &&
  !row.failed;
