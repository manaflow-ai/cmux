// O(1) incremental shaping for a live running turn as records append or stream at its tail.
//
// In a long-running or steered coordinator turn (thousands of tool calls, commentary replies, and
// incoming lane messages inside a single turn), `turnViewFrom` can only reuse completed turns
// before the last changed turn (`reuse = Math.max(0, reuse - 1)`). Without an incremental live-turn
// path, every appended record re-runs ~25 O(N) scans over the entire running turn and omits
// `noteKeptPrefix` on the output array (forcing downstream `subagentRowsFrom` and
// `layoutConversation` to scan all drawn rows too).
//
// When a full pass shapes a clean running turn under the default folded live-turn layout
// (`liveTurnWork === "folded"` closed, `liveTurnClock === "top"`, no pending/held/steered/retry/
// compaction/background/subagent/wrap-up state), `captureLiveTurnIncrement` records its exact
// tail state (`continuationStart`, `liveClock`, header state, and `beforeLast` checkpoint for
// in-place streaming assistant updates). Subsequent clean tail appends or streaming updates advance
// that state in O(delta) via `tryApplyLiveTurnIncrement` and publish `noteKeptPrefix` on the
// resulting rows array. Any non-standard record or arm change bails out to the full pass, keeping
// output bit-for-bit identical to an uncached `turnViewFrom`.
import {
  LANE_NOTICE_BATCH,
  SINCE_DIVIDER,
  TURN_RETRY,
  type AcpmuxActivity,
  type AcpmuxRow,
  sentByPerson,
} from "../model";
import { continuesTurn } from "../turnStart";
import { keptPrefix, noteKeptPrefix } from "./prefixFlatMap";
import { renderCall } from "./renderCall";
import { hasTimestamp, type TurnTimes } from "./timestamps";
import { isSubagentGroup, SUBAGENT_DONE } from "../subagents/subagentRows";
import { STARTED_SESSIONS } from "../started/startedSessions";
import type { LiveWait } from "./liveWait";
import { execWrapUp, isWrapUp } from "./wrapUp";
import { awaitsPermission, isRunning } from "./toolGroups";
import { experimentArm } from "../../../experiments/experiment";
import { liveTurnWork } from "./liveTurnWork.experiment";
import { liveTurnClock } from "./liveTurnClock.experiment";
import { turnFoldSteered } from "./turnFoldSteered.experiment";
import { waitingMessagesOrder } from "./waitingMessagesOrder.experiment";
import { oneRowPerCall } from "./oneRowPerCall.experiment";
import { isWaitingMessage } from "./pendingMessages";
import { isVisiblyEmptyMessage, isVisiblyEmptyText } from "./visibleMessage";
import { hidesEveryCall } from "./mcpPresentation";
import { isThought } from "./thoughts";
import { SILENT_MS } from "./thinkingModel";
import { BACKGROUND_TURN } from "./backgroundTurns";
import { MESSAGE_RUN } from "../model";
import { BACKGROUND_RUN } from "./backgroundRuns";
import { currentLanguage } from "../i18n";
import type { Folds } from "./viewFolds";

/// Mutable state for `continuationStart`, advanced incrementally per turn row.
export type ContinuationState = {
  from: number;
  replied: number | undefined;
};

/// Advance `continuationStart` across one row of a turn.
export function advanceContinuationStart(state: ContinuationState, row: AcpmuxRow): void {
  if (row.kind === "assistant" && !isVisiblyEmptyMessage(row)) state.replied = row.at;
  else if (
    state.replied !== undefined &&
    row.kind === "activity" &&
    row.at >= state.replied &&
    row.items?.some((item) => item.tool)
  )
    state.replied = undefined;
  else if (
    row.kind === "user" &&
    !sentByPerson(row) &&
    state.replied !== undefined &&
    hasTimestamp(row.at) &&
    row.at > state.from
  ) {
    state.from = row.at;
    state.replied = undefined;
  }
}

/// When the live turn's current stretch began: `start`, or the latest notice (a prompt the person did
/// not send) after an agent reply that was the agent's last step before it, which set it going again.
/// A call after the reply means the agent was still working and the reply was commentary, so a notice
/// then (acpmux who-else steers one in) set nothing going; a who-else notice 7 s before a 6m 44s
/// turn's answer read "Worked for 7s". The call must start at or after the reply: a history page can
/// place an earlier-started call later in the rows.
type ContStartCache = {
  rows: readonly AcpmuxRow[];
  len: number;
  start: number;
  from: number;
  replied: number | undefined;
};
let lastContStart: ContStartCache | undefined;

export function continuationStart(rows: readonly AcpmuxRow[], start: number): number {
  const state: ContinuationState = { from: start, replied: undefined };
  let begin = 0;
  const prev = lastContStart;
  if (prev && prev.start === start && prev.len > 0 && rows.length >= prev.len) {
    const prevRows = prev.rows;
    const prevLen = prev.len;
    if (rows[prevLen - 1] === prevRows[prevLen - 1] && rows[0] === prevRows[0]) {
      let same = true;
      for (let i = 1; i < prevLen - 1; i += 1) {
        if (rows[i] !== prevRows[i]) {
          same = false;
          break;
        }
      }
      if (same) {
        state.from = prev.from;
        state.replied = prev.replied;
        begin = prevLen;
      }
    }
  }
  for (let i = begin; i < rows.length; i += 1) advanceContinuationStart(state, rows[i]!);
  if (rows.length > 0) lastContStart = { rows, len: rows.length, start, from: state.from, replied: state.replied };
  return state.from;
}

export type ThoughtSpan = { from: number; to: number };

/// Mutable state for `liveClock`, advanced incrementally per turn row.
export type LiveClockState = {
  step: number;
  heard: number;
  thoughts: ThoughtSpan[];
};

const isDated = (at: number | undefined): at is number => at !== undefined && hasTimestamp(at);

/// Advance `liveClock` state across one row of a live turn.
/// When `prune` is true, drops thought spans with `to <= step` (which can never affect `finishLiveClock`
/// because `step` is monotonically non-decreasing).
export function advanceLiveClock(state: LiveClockState, row: AcpmuxRow, prune = false): void {
  const prevStep = state.step;
  const note = (at: number | undefined) => {
    if (!isDated(at)) return;
    if (at > state.heard) state.heard = at;
    if (at > state.step) state.step = at;
  };
  const think = (from: number | undefined, to: number | undefined) => {
    const first = isDated(from) ? from : isDated(to) ? to : undefined;
    if (first === undefined) return;
    const last = isDated(to) && to > first ? to : first;
    if (last > state.heard) state.heard = last;
    if (!prune || last > state.step) state.thoughts.push({ from: first, to: last });
  };
  if (row.kind !== "activity") {
    note(row.at);
  } else {
    const items = row.items;
    if (!items || items.length === 0) {
      note(row.at);
    } else {
      let allThought = true;
      for (let j = 0; j < items.length; j += 1) {
        if (!isThought(items[j]!)) {
          allThought = false;
          break;
        }
      }
      // An activity row starts at its first item; a row of only thoughts is no step.
      if (allThought) think(row.at, row.at);
      else note(row.at);
      for (let j = 0; j < items.length; j += 1) {
        const item = items[j]!;
        if (isThought(item)) think(item.startedAt, item.endedAt);
        else {
          note(item.startedAt);
          note(item.endedAt);
        }
        const tool = item.tool;
        if (tool) {
          note(tool.startedAt);
          note(tool.endedAt);
        }
      }
    }
  }
  if (prune && state.step > prevStep && state.thoughts.length > 0) {
    let write = 0;
    for (let i = 0; i < state.thoughts.length; i += 1) {
      const span = state.thoughts[i]!;
      if (span.to > state.step) state.thoughts[write++] = span;
    }
    state.thoughts.length = write;
  }
}

/// Compute `{ phaseAt, heardAt }` from an accumulated `LiveClockState`.
export function finishLiveClock(
  state: LiveClockState,
  clockOffset = 0,
  modelHeardAtMs?: number,
): { phaseAt: number; heardAt: number } {
  const step = state.step;
  let heard = state.heard;
  if (isDated(modelHeardAtMs) && modelHeardAtMs > heard) heard = modelHeardAtMs;
  let phase = step;
  if (state.thoughts.length > 0) {
    let last = step;
    const afterStep: ThoughtSpan[] = [];
    for (let i = 0; i < state.thoughts.length; i += 1) {
      const span = state.thoughts[i]!;
      if (span.to > step) afterStep.push(span);
    }
    if (afterStep.length > 1) afterStep.sort((a, b) => a.from - b.from);
    for (let i = 0; i < afterStep.length; i += 1) {
      const span = afterStep[i]!;
      const from = Math.max(span.from, step);
      if (from - last >= SILENT_MS) phase = from;
      if (span.to > last) last = span.to;
    }
  }
  return { phaseAt: phase + clockOffset, heardAt: heard + clockOffset };
}

/// When a live turn's current stretch of thinking began and when the turn last heard anything, on
/// this computer's clock. Every dated moment of the turn's rows is a sign of life: a row's start, a
/// thought's first and latest chunk, a call's start and end. The stretch begins at the latest sign
/// that is no thought (a call that ended, a reply, the prompt), or later at the first thought after
/// a silence of SILENT_MS, which the line drew as "Waiting" (Thinking.tsx), so the time beside
/// "Thinking" never counts a wait as thought.
type LiveClockCache = {
  rows: readonly AcpmuxRow[];
  len: number;
  start: number;
  step: number;
  heard: number;
  thoughts: ThoughtSpan[];
};
let lastLiveClock: LiveClockCache | undefined;

export function liveClock(
  rows: readonly AcpmuxRow[],
  start: number,
  clockOffset = 0,
  modelHeardAtMs?: number,
): { phaseAt: number; heardAt: number } {
  const state: LiveClockState = { step: start, heard: start, thoughts: [] };
  let begin = 0;
  const prev = lastLiveClock;
  if (prev && prev.start === start && prev.len > 0 && rows.length >= prev.len) {
    const prevRows = prev.rows;
    const prevLen = prev.len;
    if (rows[prevLen - 1] === prevRows[prevLen - 1] && rows[0] === prevRows[0]) {
      let same = true;
      for (let i = 1; i < prevLen - 1; i += 1) {
        if (rows[i] !== prevRows[i]) {
          same = false;
          break;
        }
      }
      if (same) {
        state.step = prev.step;
        state.heard = prev.heard;
        state.thoughts = prev.thoughts.length ? prev.thoughts.slice() : [];
        begin = prevLen;
      }
    }
  }
  for (let i = begin; i < rows.length; i += 1) advanceLiveClock(state, rows[i]!);
  if (rows.length > 0) {
    lastLiveClock = {
      rows,
      len: rows.length,
      start,
      step: state.step,
      heard: state.heard,
      thoughts: state.thoughts,
    };
  }
  return finishLiveClock(state, clockOffset, modelHeardAtMs);
}

type LiveArmsSnapshot = {
  readonly liveTurnWork: string;
  readonly liveTurnClock: string;
  readonly oneRowPerCall: string;
  readonly turnFoldSteered: string;
  readonly waitingMessagesOrder: string;
  readonly language: string;
};

function readLiveArms(): LiveArmsSnapshot {
  return {
    liveTurnWork: experimentArm(liveTurnWork),
    liveTurnClock: experimentArm(liveTurnClock),
    oneRowPerCall: experimentArm(oneRowPerCall),
    turnFoldSteered: experimentArm(turnFoldSteered),
    waitingMessagesOrder: experimentArm(waitingMessagesOrder),
    language: currentLanguage(),
  };
}

function sameLiveArms(a: LiveArmsSnapshot, b: LiveArmsSnapshot): boolean {
  return (
    a.liveTurnWork === b.liveTurnWork &&
    a.liveTurnClock === b.liveTurnClock &&
    a.oneRowPerCall === b.oneRowPerCall &&
    a.turnFoldSteered === b.turnFoldSteered &&
    a.waitingMessagesOrder === b.waitingMessagesOrder &&
    a.language === b.language
  );
}

/// Checkpoint captured right before an appended clean `assistant` row so in-place streaming updates
/// to that tail reply also advance in O(1).
type BeforeLastAssistant = {
  readonly contFrom: number;
  readonly contReplied: number | undefined;
  readonly clockStep: number;
  readonly clockHeard: number;
  readonly clockThoughts: readonly ThoughtSpan[];
  readonly headerFoldEmpty: boolean;
  readonly answerAt: number | undefined;
  readonly lastWentOn: number;
  readonly lastBodyRow: AcpmuxRow | undefined;
};

/// Incremental state kept on a `TurnView` whose last turn is a clean running turn.
export type LiveTurnIncrement = {
  readonly turnIdx: number;
  readonly turnStart: number;
  readonly turnOutStart: number;
  readonly headerOutIdx: number;
  readonly headerId: string;
  readonly headerAt: number;
  readonly headerFoldEmpty: boolean;
  readonly drawnLen: number;
  readonly contFrom: number;
  readonly contReplied: number | undefined;
  readonly clockStep: number;
  readonly clockHeard: number;
  readonly clockThoughts: readonly ThoughtSpan[];
  readonly lastWentOn: number;
  readonly lastBodyRow: AcpmuxRow | undefined;
  readonly arms: LiveArmsSnapshot;
  readonly beforeLast?: BeforeLastAssistant;
};

const isCleanPrompt = (user: AcpmuxRow): boolean =>
  user.kind === "user" &&
  !user.incoming &&
  !user.received &&
  !user.failed &&
  !user.pending &&
  user.inBackground === undefined &&
  !isVisiblyEmptyMessage(user) &&
  !/^\/compact(?:\s|$)/.test((user.text ?? "").trimStart());

const isHarnessSwitch = (row: AcpmuxRow): boolean =>
  (row.kind === "notice" && Boolean(row.forkFromHarness)) || (row.kind === "failover" && Boolean(row.failover?.from));

const isFailedRow = (row: AcpmuxRow): boolean =>
  row.kind === "turnSummary" && (row.status === "failed" || row.status === "error");

const isCleanActivityRow = (
  row: AcpmuxRow,
  rowPerCall: boolean,
  requireTool: boolean,
  inspectToolMetadata = true,
): boolean => {
  if (inspectToolMetadata && hidesEveryCall(row)) return false;
  const items = row.items;
  if (!items || items.length === 0) return !requireTool;
  let hasTool = false;
  let lastTool: AcpmuxActivity["tool"];
  for (let i = 0; i < items.length; i += 1) {
    const tool = items[i]!.tool;
    if (!tool) continue;
    hasTool = true;
    lastTool = tool;
    if (isRunning(tool)) return false;
    if (inspectToolMetadata && (awaitsPermission(tool) || renderCall(tool))) return false;
    if (rowPerCall && (tool.kind === "edit" || tool.kind === "fileChange") && isRunning(tool)) return false;
  }
  if (requireTool && !hasTool) return false;
  if (
    inspectToolMetadata &&
    lastTool &&
    lastTool.status === "completed" &&
    (isWrapUp(lastTool) || execWrapUp(lastTool))
  )
    return false;
  return true;
};

/// Whether `row` is one of the 3 clean live-turn record shapes (completed activity, non-final
/// commentary reply, or non-person incoming message continuing the turn) that never triggers
/// structural turn-level re-shaping (steers, splits, wrap-ups, compactions, summaries, retries,
/// background turns, subagents, or failures).
function isCleanLiveRow(
  row: AcpmuxRow,
  rowPerCall: boolean,
  groupWaiting: boolean,
  turnStartedAtMs: number | undefined,
  requireActivityTool: boolean,
  inspectToolMetadata = true,
): boolean {
  if (
    row.inBackground !== undefined ||
    row.readAtOpen ||
    row.failed ||
    row.id === TURN_RETRY ||
    row.kind === SINCE_DIVIDER ||
    row.kind === STARTED_SESSIONS ||
    row.kind === BACKGROUND_TURN ||
    row.kind === SUBAGENT_DONE ||
    isSubagentGroup(row) ||
    isFailedRow(row) ||
    isHarnessSwitch(row)
  )
    return false;
  if (turnStartedAtMs === undefined && row.turnStartedAtMs !== undefined) return false;
  if (row.kind === "activity") return isCleanActivityRow(row, rowPerCall, requireActivityTool, inspectToolMetadata);
  if (row.kind === "assistant") {
    if (isVisiblyEmptyMessage(row) || isVisiblyEmptyText(row.text)) return false;
    if (row.assistantPhase === "final_answer") return false;
    return true;
  }
  if (row.kind === "user") {
    if (!continuesTurn(row) || sentByPerson(row) || row.pending || row.received !== undefined) return false;
    if (row.steer === "waiting" || row.queuedMessage) return false;
    if (groupWaiting && isWaitingMessage(row)) return false;
    if (row.incoming?.kind !== "message") return false;
    const msg = row.incoming.message;
    if (msg.lineOrigin !== undefined || msg.fromPerson || msg.notice !== undefined) return false;
    if (isVisiblyEmptyMessage(row)) return false;
    return true;
  }
  return false;
}

const isUserOrBatchTail = (row: AcpmuxRow | undefined): boolean =>
  row !== undefined &&
  (row.kind === "user" ||
    row.kind === LANE_NOTICE_BATCH ||
    row.kind === MESSAGE_RUN ||
    row.kind === BACKGROUND_RUN ||
    row.kind === "compaction" ||
    row.kind === "activity");

export type CaptureLiveInput = {
  readonly rows: readonly AcpmuxRow[];
  readonly out: readonly AcpmuxRow[];
  readonly expanded: Folds;
  readonly working: boolean;
  readonly clockOffset: number;
  readonly turnStartedAtMs: number | undefined;
  readonly starts: readonly number[];
  readonly times: readonly TurnTimes[];
  readonly dated: readonly boolean[];
  readonly ends: readonly { wentOn: number }[];
  readonly pending: readonly AcpmuxRow[];
  readonly foldedBackground: ReadonlySet<string>;
  readonly nextSteps: readonly { settled?: boolean; outOfOrder?: boolean }[];
  readonly failures: readonly number[];
  readonly lastTurnLive: boolean;
  readonly lastTurnOutStart: number;
  readonly lastTurnFoldedEmpty: boolean;
  readonly workedKind: string;
  readonly thinkingKind: string;
  readonly liveThinkingId: string;
  readonly turnHeaderId: (promptId: string) => string;
};

/// Inspect the freshly built full-pass `TurnView` once and, when its trailing turn is a clean
/// standard live turn, return its `LiveTurnIncrement` state so subsequent appends/streaming updates
/// run in O(1). Returns `undefined` if any edge-case invariant does not hold.
export function captureLiveTurnIncrement(input: CaptureLiveInput): LiveTurnIncrement | undefined {
  const {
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
    workedKind,
    thinkingKind,
    liveThinkingId,
    turnHeaderId,
  } = input;
  if (!working || !lastTurnLive || !lastTurnFoldedEmpty || starts.length === 0) return undefined;
  if (pending.length > 0 || foldedBackground.size > 0) return undefined;
  const turnIdx = starts.length - 1;
  const turnStart = starts[turnIdx]!;
  const user = rows[turnStart]!;
  if (!isCleanPrompt(user)) return undefined;
  const headerId = turnHeaderId(user.id);
  if (expanded.has(headerId)) return undefined;
  const arms = readLiveArms();
  if (arms.liveTurnWork !== "folded" || arms.liveTurnClock !== "top" || arms.turnFoldSteered === "stacked")
    return undefined;
  const headerOutIdx = lastTurnOutStart + (dated[turnIdx] ? 2 : 1);
  if (out.length < headerOutIdx + 2) return undefined;
  const header = out[headerOutIdx]!;
  const liveLine = out[out.length - 1]!;
  if (
    header.id !== headerId ||
    header.kind !== workedKind ||
    header.turnPhase !== "running" ||
    header.foldOpen !== false ||
    header.durationMs !== undefined
  )
    return undefined;
  if (
    liveLine.id !== liveThinkingId ||
    liveLine.kind !== thinkingKind ||
    liveLine.headed !== true ||
    liveLine.untimed !== true ||
    liveLine.doing !== undefined ||
    liveLine.liveState === "compacting"
  )
    return undefined;
  const lastWentOn = ends[turnIdx]?.wentOn ?? -1;
  if (failures.length > 0 && lastWentOn <= failures[failures.length - 1]!) return undefined;
  for (let i = 0; i < nextSteps.length; i += 1) {
    const card = nextSteps[i]!;
    if (!card.settled || card.outOfOrder) return undefined;
  }
  const rowPerCall = arms.oneRowPerCall === "row";
  const groupWaiting = arms.waitingMessagesOrder === "group";
  const opened = turnStartedAtMs ?? user.at;
  const contBase = !sentByPerson(user) && hasTimestamp(user.at) && user.at > opened ? user.at : opened;
  const cont: ContinuationState = { from: contBase, replied: undefined };
  const clock: LiveClockState = { step: contBase, heard: contBase, thoughts: [] };
  const bodyCount = rows.length - (turnStart + 1);
  if (bodyCount <= 0) return undefined;

  // When `liveLine.heardKey` is present, its leading count is `drawn.length` from `shapeLiveTurn`.
  // Combined with verifying that `out` between header and live line holds no RENDER/activity cards,
  // `parsedDrawnLen === bodyCount` proves zero rows were hidden by `hidesEveryCall` and zero RENDER
  // cards were injected by `withRenderRows` without touching `tool.title` on any earlier call.
  let inspectToolMetadata = true;
  if (liveLine.heardKey !== undefined) {
    const colon = liveLine.heardKey.indexOf(":");
    const parsedDrawnLen = colon > 0 ? Number(liveLine.heardKey.slice(0, colon)) : -1;
    if (parsedDrawnLen !== bodyCount) return undefined;
    for (let j = headerOutIdx + 1; j < out.length - 1; j += 1) {
      const k = out[j]!.kind;
      if (k !== "assistant" && k !== "user" && k !== LANE_NOTICE_BATCH) return undefined;
    }
    inspectToolMetadata = false;
  }

  let beforeLast: BeforeLastAssistant | undefined;
  const lastSrcIdx = rows.length - 1;
  const prevRowIsAssistant = rows[lastSrcIdx]!.kind === "assistant" && bodyCount >= 2;
  let trackedAnswerAt: number | undefined;

  for (let i = turnStart + 1; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (!isCleanLiveRow(row, rowPerCall, groupWaiting, turnStartedAtMs, false, inspectToolMetadata)) return undefined;
    if (prevRowIsAssistant && i === lastSrcIdx) {
      const prevBody = out.length >= headerOutIdx + 3 ? out[out.length - 3] : undefined;
      beforeLast = {
        contFrom: cont.from,
        contReplied: cont.replied,
        clockStep: Math.max(clock.step, cont.from),
        clockHeard: Math.max(clock.heard, cont.from),
        clockThoughts: clock.thoughts.slice(),
        headerFoldEmpty: Boolean(header.foldEmpty),
        answerAt: trackedAnswerAt,
        lastWentOn: lastWentOn === out.length - 2 ? -1 : lastWentOn,
        lastBodyRow: prevBody,
      };
    }
    advanceContinuationStart(cont, row);
    if (cont.from > clock.step) clock.step = cont.from;
    if (cont.from > clock.heard) clock.heard = cont.from;
    advanceLiveClock(clock, row, true);
    if (row.kind === "assistant") trackedAnswerAt = row.at;
  }
  if (header.at !== cont.from + clockOffset) return undefined;
  if (trackedAnswerAt !== times[turnIdx]?.answerAt) return undefined;
  // Only keep beforeLast when lastWentOn does not depend on scanning earlier rows in this turn.
  if (beforeLast && beforeLast.lastWentOn === -1 && failures.length > 0) beforeLast = undefined;
  if (beforeLast && out[out.length - 2] !== rows[lastSrcIdx]) beforeLast = undefined;

  return {
    turnIdx,
    turnStart,
    turnOutStart: lastTurnOutStart,
    headerOutIdx,
    headerId,
    headerAt: header.at,
    headerFoldEmpty: Boolean(header.foldEmpty),
    drawnLen: bodyCount,
    contFrom: cont.from,
    contReplied: cont.replied,
    clockStep: clock.step,
    clockHeard: clock.heard,
    clockThoughts: clock.thoughts,
    lastWentOn,
    lastBodyRow: out[out.length - 2],
    arms,
    ...(beforeLast && { beforeLast }),
  };
}

export type IncrementalApplyInput = {
  readonly rows: readonly AcpmuxRow[];
  readonly prevSource: readonly AcpmuxRow[];
  readonly prevOut: readonly AcpmuxRow[];
  readonly prevLive: LiveTurnIncrement;
  readonly prevTimes: readonly TurnTimes[];
  readonly prevEnds: readonly {
    count: number;
    row: AcpmuxRow | undefined;
    before?: AcpmuxRow;
    visible?: number;
    openRun?: string;
    wentOn: number;
  }[];
  readonly clockOffset: number;
  readonly turnStartedAtMs: number | undefined;
  readonly turnModelHeardAtMs: number | undefined;
  readonly trayAgents: number;
  readonly workedKind: string;
  readonly thinkingKind: string;
  readonly liveThinkingId: string;
  readonly liveLineFrame: (prompt: AcpmuxRow) => string;
  readonly liveWaitForLast: (last: AcpmuxRow, modelHeardAtMs: number | undefined) => LiveWait;
  readonly steadyRow: (user: AcpmuxRow, row: AcpmuxRow, turnOutLen: number) => AcpmuxRow | undefined;
  readonly commitSteadyDrawn: (user: AcpmuxRow, out: readonly AcpmuxRow[], turnOutStart: number) => void;
  readonly noteLazyLiveShape: (
    user: AcpmuxRow,
    rows: readonly AcpmuxRow[],
    turnStart: number,
    out: readonly AcpmuxRow[],
    headerOutIdx: number,
  ) => void;
};

export type IncrementalApplyResult = {
  readonly out: AcpmuxRow[];
  readonly times: TurnTimes[];
  readonly ends: {
    count: number;
    row: AcpmuxRow | undefined;
    before?: AcpmuxRow;
    visible?: number;
    openRun?: string;
    wentOn: number;
  }[];
  readonly reusedRows: number;
  readonly liveTurn: LiveTurnIncrement;
};

/// Attempt to advance `prevLive` across newly appended rows (or a streaming in-place update of the
/// tail assistant row) in O(delta). Returns `undefined` to fall back to the full `turnViewFrom`.
export function tryApplyLiveTurnIncrement(input: IncrementalApplyInput): IncrementalApplyResult | undefined {
  const {
    rows,
    prevSource,
    prevOut,
    prevLive,
    prevTimes,
    prevEnds,
    clockOffset,
    turnStartedAtMs,
    turnModelHeardAtMs,
    trayAgents,
    workedKind,
    thinkingKind,
    liveThinkingId,
    liveLineFrame,
    liveWaitForLast,
    steadyRow,
    commitSteadyDrawn,
    noteLazyLiveShape,
  } = input;

  const arms = readLiveArms();
  if (!sameLiveArms(arms, prevLive.arms)) return undefined;

  const prevLen = prevSource.length;
  if (rows.length < prevLen) return undefined;

  const from = keptPrefix(prevSource, rows);
  const isAppend = from === prevLen && rows.length > prevLen;
  const isTailAssistantUpdate =
    !isAppend &&
    from === prevLen - 1 &&
    rows.length === prevLen &&
    prevLive.beforeLast !== undefined &&
    prevSource[prevLen - 1]?.kind === "assistant" &&
    rows[prevLen - 1]?.kind === "assistant" &&
    prevOut[prevOut.length - 2] === prevSource[prevLen - 1];

  if (!isAppend && !isTailAssistantUpdate) return undefined;

  const rowPerCall = arms.oneRowPerCall === "row";
  const groupWaiting = arms.waitingMessagesOrder === "group";
  const user = rows[prevLive.turnStart]!;

  // Start from either the previous end state (append) or the beforeLast checkpoint (streaming update).
  const bl = isTailAssistantUpdate ? prevLive.beforeLast! : undefined;
  const cont: ContinuationState = {
    from: bl ? bl.contFrom : prevLive.contFrom,
    replied: bl ? bl.contReplied : prevLive.contReplied,
  };
  const clock: LiveClockState = {
    step: bl ? bl.clockStep : prevLive.clockStep,
    heard: bl ? bl.clockHeard : prevLive.clockHeard,
    thoughts: (bl ? bl.clockThoughts : prevLive.clockThoughts).slice(),
  };
  let headerFoldEmpty = bl ? bl.headerFoldEmpty : prevLive.headerFoldEmpty;
  let drawnLen = bl ? prevLive.drawnLen - 1 : prevLive.drawnLen;
  let answerAt = bl ? bl.answerAt : prevTimes[prevLive.turnIdx]?.answerAt;
  let lastWentOn = bl ? bl.lastWentOn : prevLive.lastWentOn;
  let lastBodyRow = bl ? bl.lastBodyRow : prevLive.lastBodyRow;
  const baseBodyEnd = isTailAssistantUpdate ? prevOut.length - 2 : prevOut.length - 1;
  let nextBeforeLast: BeforeLastAssistant | undefined;

  const addedBody: AcpmuxRow[] = [];
  const startIdx = isTailAssistantUpdate ? prevLen - 1 : prevLen;
  const lastIdx = rows.length - 1;

  for (let i = startIdx; i <= lastIdx; i += 1) {
    const row = rows[i]!;
    if (!isCleanLiveRow(row, rowPerCall, groupWaiting, turnStartedAtMs, headerFoldEmpty)) return undefined;
    // Back-to-back incoming/notice rows may batch via appendLaneNotice or foldMessageRuns: let the
    // full pass handle consecutive incoming messages so batching stays exact.
    if (row.kind === "user" && isUserOrBatchTail(lastBodyRow)) return undefined;
    if (i === lastIdx && row.kind === "assistant") {
      nextBeforeLast = {
        contFrom: cont.from,
        contReplied: cont.replied,
        clockStep: clock.step,
        clockHeard: clock.heard,
        clockThoughts: clock.thoughts.slice(),
        headerFoldEmpty,
        answerAt,
        lastWentOn,
        lastBodyRow,
      };
    }
    advanceContinuationStart(cont, row);
    if (cont.from > clock.step) clock.step = cont.from;
    if (cont.from > clock.heard) clock.heard = cont.from;
    advanceLiveClock(clock, row, true);
    drawnLen += 1;
    if (row.kind === "activity") {
      headerFoldEmpty = false;
    } else {
      if (row.kind === "assistant") {
        answerAt = row.at;
        if (row.text?.trim()) lastWentOn = baseBodyEnd + addedBody.length;
      }
      addedBody.push(row);
      lastBodyRow = row;
    }
  }

  const last = rows[lastIdx]!;
  const newOutLen = baseBodyEnd + addedBody.length + 1;
  const turnOutLen = newOutLen - prevLive.turnOutStart;

  const headerAt = cont.from + clockOffset;
  const headerChanged = headerAt !== prevLive.headerAt || headerFoldEmpty !== prevLive.headerFoldEmpty;
  let headerRow = prevOut[prevLive.headerOutIdx]!;
  if (headerChanged) {
    const rawHeader: AcpmuxRow = {
      id: prevLive.headerId,
      version: 1,
      at: headerAt,
      kind: workedKind,
      turnPhase: "running",
      foldOpen: false,
      ...(headerFoldEmpty && { foldEmpty: true }),
    };
    const steadied = steadyRow(user, rawHeader, turnOutLen);
    if (!steadied) return undefined;
    headerRow = steadied;
  }

  // Stabilize any added body rows against `drawnTurnRows`.
  for (let i = 0; i < addedBody.length; i += 1) {
    const steadied = steadyRow(user, addedBody[i]!, turnOutLen);
    if (!steadied) return undefined;
    addedBody[i] = steadied;
  }
  if (addedBody.length > 0) lastBodyRow = addedBody[addedBody.length - 1];

  // Build the bottom `LIVE_THINKING` row identically to `codexLiveTurn` + `shapeLiveRows`.
  const answering = last.kind === "assistant";
  const clockResult = finishLiveClock(clock, clockOffset, turnModelHeardAtMs);
  const rawLine: AcpmuxRow = {
    id: liveThinkingId,
    frame: liveLineFrame(user),
    version: 1,
    at: headerAt,
    kind: thinkingKind,
    below: true,
    verbKey: user.id,
    turnTotal: true,
    untimed: true,
    headed: true,
  };
  if (answering) {
    rawLine.quietKey = `${last.id}:${last.version}`;
    rawLine.quietAt = last.at + clockOffset;
    rawLine.liveState = "writing";
  } else if (trayAgents > 0) {
    rawLine.liveState = "subagents";
    rawLine.liveAgents = trayAgents;
    rawLine.liveAgentNames = [];
    rawLine.waitAt = clockResult.heardAt;
  }
  if (rawLine.liveState === undefined || rawLine.liveState === "writing") {
    const heardSuffix = turnModelHeardAtMs !== undefined ? `:h${turnModelHeardAtMs}` : "";
    rawLine.phaseAt = clockResult.phaseAt;
    rawLine.heardAt = clockResult.heardAt;
    rawLine.heardKey = `${drawnLen}:${last.id}:${last.version}${heardSuffix}`;
    rawLine.liveWait = liveWaitForLast(last, turnModelHeardAtMs);
  }
  const line = steadyRow(user, rawLine, turnOutLen);
  if (!line) return undefined;

  // Construct `out` with a single fast native copy of the kept prefix.
  const out = prevOut.slice(0, baseBodyEnd);
  if (headerChanged) out[prevLive.headerOutIdx] = headerRow;
  for (let i = 0; i < addedBody.length; i += 1) out.push(addedBody[i]!);
  out.push(line);

  const keptOutCount = headerChanged ? prevLive.headerOutIdx : baseBodyEnd;
  noteKeptPrefix(out, prevOut, keptOutCount);
  commitSteadyDrawn(user, out, prevLive.turnOutStart);
  noteLazyLiveShape(user, rows, prevLive.turnStart, out, prevLive.headerOutIdx);

  const prevTime = prevTimes[prevLive.turnIdx]!;
  let times: TurnTimes[];
  if (prevTime.answerAt === answerAt) {
    times = prevTimes as TurnTimes[];
  } else {
    times = prevTimes.slice();
    times[prevLive.turnIdx] = { promptAt: prevTime.promptAt, answerAt };
  }

  const ends = prevEnds.slice();
  ends[prevLive.turnIdx] = {
    count: out.length,
    row: out[out.length - 1],
    before: out[out.length - 2],
    visible: prevLive.turnIdx,
    wentOn: lastWentOn,
  };

  return {
    out,
    times,
    ends,
    reusedRows: keptOutCount,
    liveTurn: {
      turnIdx: prevLive.turnIdx,
      turnStart: prevLive.turnStart,
      turnOutStart: prevLive.turnOutStart,
      headerOutIdx: prevLive.headerOutIdx,
      headerId: prevLive.headerId,
      headerAt,
      headerFoldEmpty,
      drawnLen,
      contFrom: cont.from,
      contReplied: cont.replied,
      clockStep: clock.step,
      clockHeard: clock.heard,
      clockThoughts: clock.thoughts,
      lastWentOn,
      lastBodyRow,
      arms,
      ...(nextBeforeLast && { beforeLast: nextBeforeLast }),
    },
  };
}
