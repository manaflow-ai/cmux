// AcpmuxPane's turn rows and turn actions (RFD 0046 step 2.5): the bodies of its `turnRowsShown` and
// `turnActions` memos, moved out of App.tsx as they were. The memos, their deps arrays and every
// hook stay in AcpmuxPane; these are plain functions over the values it closes over.
import type { AnswerBlock } from "../subagents/restart";
import type { RefObject } from "react";
import type { AccessOffer } from "../accessOffer";
import { callNative } from "../callNative";
import type { HarnessCatalog } from "../catalog";
import type { HunkReview } from "../changes/hunkReview";
import type { Presentation } from "../chatDisplay";
import { type CloudSignIn, terminalSignIn } from "../cloudAgentLogin";
import type { ComposerHandle } from "../Composer";
import { PICKER_LABELS } from "../composerPickerModel";
import type { MessageBranch } from "../conversation/branches";
import { chatAfterRewind, type ChatMarks } from "../conversation/cloudTurnCheckpoints";
import { projectInboxRows } from "../conversation/laneNoticeBatches";
import { detailRows, showsThoughts } from "../chatDetail";
import { chatDetailOf } from "../conversation/chatDetailChoice";
import { takeBackSteer, takesSteersBack } from "../conversation/pendingSteerModel";
import type { QueuedMessageActionsValue } from "../conversation/QueuedMessageCard";
import type { RetryModel } from "../conversation/retryModelSections";
import { shapeThoughts } from "../conversation/thoughts";
import { oneRecap } from "../conversation/oneRecap";
import { splitSilentTurnsFull } from "../conversation/silentTurns";
import { commandSaid } from "../conversation/commandActions";
import {
  answerThrough,
  CHAT_CHANGED,
  compactThrough,
  offersCompact,
  resumeThrough,
  type TurnActions,
} from "../conversation/turnActions";
import {
  callsToHold,
  foldsToHold,
  linedCallOf,
  oneKeyPerMessageRun,
  rowsToHold,
  withHeldFolds,
  withoutHeldCalls,
  withoutHeldRows,
} from "../conversation/turnEndHold";
import { retryFailedPrompt, sendUntilTaken } from "../conversation/turnRetry";
import { NO_MESSAGE_BREAKS, trayWaitAgents, turnViewFrom, type TurnView, warmLiveTurn } from "../conversation/turns";
import type { Folds } from "../conversation/viewFolds";
import type { AcpmuxDirectClient, WarmedChat } from "../direct";
import { currentTranslator, translate } from "../i18n";
import { sessionLink } from "../links";
import { GITHUB_CONNECT_ACTION, SERVICE_CONNECT_ACTION, type GitHubConnectOffer } from "../conversation/githubConnect";
import type { AcpmuxRow, AcpmuxSnapshot } from "../model";
import { postNative } from "../native";
import { openPicker } from "../pickerOpeners";
import { acpmuxPerf } from "../perf";
import { withoutAskedCalls } from "../permissions/askRows";
import { editQueued } from "../rows/rowActions";
import { withShellRows, type ShellRun } from "../shell/shellRuns";
import { withStartedSessions, type StartedCache, type StartedSession } from "../started/startedSessions";
import { restartPrompt, restartReaches } from "../subagents/restart";
import { runResume as runSubagentResume } from "../subagents/resumeState";
import { runRetry, type RetryTarget } from "../subagents/retryState";
import { type DoneLineCache, withSubagentLines } from "../subagents/runningTray";
import type { Subagent } from "../subagents/subagentFold";
import { subagentRowsFrom, type SubagentRows } from "../subagents/subagentRows";

type Summary = NonNullable<AcpmuxSnapshot["summary"]>;
type Held = { session?: string; keys: ReadonlySet<string> };

/// The reader's click on a Worked for held open at its turn's end (`heldWorked`): the hold without
/// it, and the fold named in `letGo`, so the pass the click asks for does not hold it open again over
/// the work leaving the view. Undefined when the fold is not held.
export function letGoHeldWorked<T extends Held & { letGo?: ReadonlySet<string> }>(held: T, id: string): T | undefined {
  if (!held.keys.has(id)) return undefined;
  const keys = new Set(held.keys);
  keys.delete(id);
  return { ...held, keys, letGo: new Set(held.letGo).add(id) };
}

/// What `turnRowsShownFrom` reads of AcpmuxPane: the values its `turnRowsShown` memo closes over.
export interface TurnRowsShownDeps {
  chatPresentation: Presentation;
  /// The shown chat's level draws the model's thoughts (chatDetail.ts `showsThoughts`).
  chatThoughts: boolean;
  childRows: AcpmuxRow[] | undefined;
  sourceRows: AcpmuxRow[];
  panelAsks: Set<string>;
  started: readonly StartedSession[];
  startedCache: RefObject<StartedCache>;
  doneLines: RefObject<DoneLineCache>;
  workflowLabsEnabled: boolean;
  lastTurns: RefObject<{ sessionId: string | undefined; turns: TurnView; subagents: SubagentRows } | undefined>;
  /// The last turns of each chat shown before, newest last, at most ``PAST_TURNS_KEPT``: a chat shown
  /// again builds on its own (turnViewFrom), its rows the objects it was left with (direct.ts
  /// `leftRows`), not shaping every turn anew on a chat switch.
  pastTurns?: RefObject<Map<string, { sessionId: string | undefined; turns: TurnView; subagents: SubagentRows }>>;
  shownSessionId: string | undefined;
  heldCalls: RefObject<Held & { lined?: string }>;
  callRelease: number;
  transcriptInView: RefObject<(() => readonly string[] | null) | undefined>;
  heldRuns: RefObject<Held & { asked?: true }>;
  /// `letGo`: the held Worked for folds the reader's click let go of (App.tsx `toggleActivity`); the
  /// pass it asks for does not hold them again.
  heldWorked: RefObject<Held & { letGo?: ReadonlySet<string> }>;
  heldWorkedClosing: RefObject<boolean>;
  /// Only the fields the memo's deps array names.
  snapshot: Pick<
    AcpmuxSnapshot,
    "isWorking" | "canLoadNewer" | "clockOffsetMs" | "turnStartedAtMs" | "waitingSteers" | "heldFromAt"
  > & {
    summary?: Pick<Summary, "family">;
  };
  messageBreaks: readonly number[];
  supersededReplyIds: Set<string> | undefined;
  foldsSeen: RefObject<{ session?: string; folds?: Folds }>;
  folds: Folds;
  heldFolds: RefObject<Held>;
  chatShellRuns: ShellRun[];
}

/// What `turnActionsFrom` reads of AcpmuxPane: the values its `turnActions` memo closes over.
export interface TurnActionsDeps {
  showCall: (toolCallId: string, startedAt?: number) => boolean;
  /// True: a failed turn's Retry of `prompt` is held (`@computer-use` while Computer Use is not ready,
  /// CMUX-682); the chat already said why, or the click opened setup.
  holdsRetry?: (prompt: string) => boolean;
  restartChat: string | undefined;
  /// Why the shown chat takes no answer, when `restartChat` is undefined (subagents/restart.ts).
  answerBlock?: AnswerBlock;
  queuedMessageActionsRef: RefObject<QueuedMessageActionsValue | undefined>;
  stableBranches: Map<string, MessageBranch>;
  runningBranchSessions: ReadonlySet<string>;
  turnForkable: boolean;
  forkAny: boolean;
  stablePromptSeqs: Map<string, number>;
  forkSeq: number | undefined;
  cloudMachineID: string | undefined;
  tryAnotherApproachInFlight: RefObject<Promise<void> | undefined>;
  cloudTurnRewind: ChatMarks | undefined;
  rewindReady: ReadonlySet<string>;
  rewindInFlight: RefObject<boolean>;
  rewindRows: Map<string, string>;
  snapshotRef: RefObject<AcpmuxSnapshot | undefined>;
  setCloudTurnRewind: (
    update: ChatMarks | undefined | ((marks: ChatMarks | undefined) => ChatMarks | undefined),
  ) => void;
  directClient: RefObject<AcpmuxDirectClient | undefined>;
  stableEditSeqs: Map<string, number>;
  connected: boolean;
  sessionIdRef: RefObject<string | undefined>;
  queueRunsNext: boolean;
  nextStepKey: (fire: () => void) => () => void;
  asker: string | undefined;
  /// Only the fields the memo's deps array names.
  snapshot: Pick<AcpmuxSnapshot, "sessionId" | "commands"> & {
    summary?: Pick<Summary, "hostKind" | "cwd" | "harness" | "model" | "backgroundsWork">;
  };
  subagentRelayChat: string | undefined;
  retryModels: RetryModel[];
  retryHarnessName: string | undefined;
  retryTop: string[] | undefined;
  composerHandle: RefObject<ComposerHandle | null>;
  loginCommand: string | undefined;
  chatSignIns: {
    cloudSignIn: CloudSignIn | undefined;
    apiKeySignIn: CloudSignIn | undefined;
    refusedSignIn: CloudSignIn | undefined;
  };
  hunkReview: HunkReview;
  catalog: HarnessCatalog;
  cloudRouteHostKind: "local" | "cloud" | undefined;
  cloudTeamMachine: boolean;
  access: AccessOffer;
}

/// A chat folded ahead while the page was idle (direct.ts `warmRows`), shaped into turns as its first
/// open shapes them, with the open folds it opens with (`expanded`, App.tsx `aheadFolds`), and kept
/// in `pastTurns`: the open reuses every turn whose rows came out the same (turns.ts `turnViewFrom`),
/// as a switch back to a chat shown before does (settled-page bench, chat_switch).
export function shapeAhead(
  warmed: WarmedChat,
  {
    expanded,
    doneLines,
    workflowLabsEnabled,
    splitSilent,
    clockOffset,
    pastTurns,
  }: {
    expanded: Folds;
    doneLines: DoneLineCache;
    workflowLabsEnabled: boolean;
    /// The pane draws a silent turn in the composer hat, not the transcript (App.tsx `silentSplit`).
    splitSilent: boolean;
    clockOffset: number | undefined;
    pastTurns: Map<string, { sessionId: string | undefined; turns: TurnView; subagents: SubagentRows }>;
  },
): readonly AcpmuxRow[] {
  if (pastTurns.has(warmed.sessionId)) return [];
  // App.tsx `allSourceRows` and `sourceRows` of a chat that is not working.
  // Its thoughts as its own level draws them (chatDetail.ts `showsThoughts`).
  const all = shapeThoughts(oneRecap([...warmed.rows]), false, showsThoughts(chatDetailOf(warmed.sessionId)));
  // The full split: `splitSilentTurns` keeps its last split for the shown chat's next snapshot, and
  // a split of this chat would put it out.
  const source = splitSilent ? splitSilentTurnsFull(all, false).rows : all;
  // `turnRowsShownFrom`: no chat it started is known before it shows, so none is drawn here.
  const rows = withSubagentLines(source, doneLines, workflowLabsEnabled);
  const turns = turnViewFrom(rows, expanded, {
    clockOffset,
    agentFamily: warmed.family,
    messageBreaks: NO_MESSAGE_BREAKS,
    trayAgents: trayWaitAgents(source),
  });
  const subagents = subagentRowsFrom(projectInboxRows(turns.rows, undefined, turns.reusedRows), expanded);
  pastTurns.set(warmed.sessionId, { sessionId: warmed.sessionId, turns, subagents });
  readRunningCommands(warmed.rows);
  // Its last turn as a running one is shaped (turns.ts `warmLiveTurn`): a switch to a chat that streams
  // shapes its live turn first, and that first run on a page is cold. While that turn has not ended (no
  // summary after its prompt) its rows go back to the caller, which measures them ahead with the rest
  // (App.tsx `shapeAheadFrom`): a switch to it draws them, not the folded turn above.
  const shapedLive = warmLiveTurn(warmed.rows);
  const live = lastTurnEnded(warmed.rows) ? [] : shapedLive;
  // ends: each pass deletes the oldest key, so the map shrinks to PAST_TURNS_KEPT
  while (pastTurns.size > PAST_TURNS_KEPT) pastTurns.delete(pastTurns.keys().next().value!);
  return live;
}

/// Whether the last prompt's turn has its summary (it ended), or there is no prompt.
function lastTurnEnded(rows: readonly AcpmuxRow[]): boolean {
  // ends: `at` falls by one each pass and stops at the last prompt or below 0
  for (let at = rows.length - 1; at >= 0 && rows[at]!.kind !== "user"; at -= 1)
    if (rows[at]!.kind === "turnSummary") return true;
  return !rows.some((row) => row.kind === "user");
}

/// A chat folded ahead is shaped as it rests, so the live line of a turn it still runs is first read
/// on the switch: its running command's words (commandActions.ts `runningCommandSaid`, a shell parse
/// and a rule match, ~1.3 ms the first time on a page; settled-page bench, chat_switch stream). Each
/// command still running in its last turn is read here, which keeps its words for the switch. Not by
/// shaping the turn as running: the running turn's shape is kept for the shown chat alone
/// (turns.ts `liveTurnShapes`).
function readRunningCommands(rows: readonly AcpmuxRow[]): void {
  const t = currentTranslator();
  // ends: `at` falls by one each pass and stops at the last prompt or below 0
  for (let at = rows.length - 1; at >= 0 && rows[at]!.kind !== "user"; at -= 1)
    for (const item of rows[at]!.items ?? []) {
      const tool = item.tool;
      if (tool?.kind === "execute" && (tool.status === "pending" || tool.status === "in_progress"))
        commandSaid(t, tool);
    }
}

/// The transcript's rows as AcpmuxPane draws them (its `turnRowsShown` memo's body).
/// How many chats' last turns the pane keeps once it shows another (`pastTurns`).
const PAST_TURNS_KEPT = 8;

export function turnRowsShownFrom(deps: TurnRowsShownDeps) {
  const {
    chatPresentation,
    chatThoughts,
    childRows,
    sourceRows,
    panelAsks,
    started,
    startedCache,
    doneLines,
    workflowLabsEnabled,
    lastTurns,
    pastTurns,
    shownSessionId,
    heldCalls,
    callRelease,
    transcriptInView,
    heldRuns,
    heldWorked,
    heldWorkedClosing,
    snapshot,
    messageBreaks,
    supersededReplyIds,
    foldsSeen,
    folds,
    heldFolds,
    chatShellRuns,
  } = deps;
  if (chatPresentation === "messages") return detailRows(childRows ?? sourceRows, "messages");
  if (childRows) {
    return withoutAskedCalls(shapeThoughts(childRows, false, chatThoughts), panelAsks);
  }
  const startedRows = withStartedSessions(sourceRows, started, startedCache.current);
  // Labs: a Claude workflow is a card where it started (summary/WorkflowCard.tsx), not a tray line.
  const rows = withSubagentLines(startedRows, doneLines.current, workflowLabsEnabled);
  // The tray takes the running groups out of the rows, so the live line's wait is counted first.
  const trayAgents = trayWaitAgents(startedRows);
  return acpmuxPerf.timed("app.rows", () => {
    const left = lastTurns.current;
    if (pastTurns && left?.sessionId !== undefined && left.sessionId !== shownSessionId) {
      const past = pastTurns.current;
      past.delete(left.sessionId);
      past.set(left.sessionId, left);
      // ends: each pass deletes the oldest key, so the map shrinks to PAST_TURNS_KEPT
      while (past.size > PAST_TURNS_KEPT) past.delete(past.keys().next().value!);
    }
    const last =
      left?.sessionId === shownSessionId
        ? left
        : shownSessionId === undefined
          ? undefined
          : pastTurns?.current.get(shownSessionId);
    // The render that first shows another chat runs with the folds of the chat it left: AcpmuxPane
    // puts the shown chat's own folds in `expanded` later in that render, so React renders it again
    // and throws this pass away. Shaped here, under folds the kept turns were not shaped with, every
    // turn was shaped again, and that pass's turns, kept as the last ones, made the pass React keeps
    // shape every turn once more (settled-page bench, chat_switch: two whole shapes a switch). The
    // turns kept for the chat stand in for this pass, and nothing is kept from it.
    if (last && foldsSeen.current.session !== shownSessionId && foldsSeen.current.folds === folds)
      return withoutAskedCalls(withShellRows(last.subagents.rows, chatShellRuns), panelAsks);
    if (heldCalls.current.session !== shownSessionId) heldCalls.current = { session: shownSessionId, keys: new Set() };
    // Null while the view follows the latest row: what was held out goes back in there. The view
    // following again with calls held (`callRelease`) shapes the rows again for that.
    void callRelease;
    const viewNow = transcriptInView.current?.();
    if (!viewNow && heldCalls.current.keys.size > 0) heldCalls.current = { ...heldCalls.current, keys: new Set() };
    // The reader asked for a held run (`showHeldRuns`): they all go back in, and this pass holds none.
    const asked = heldRuns.current.asked === true;
    if (heldRuns.current.session !== shownSessionId || asked || (!viewNow && heldRuns.current.keys.size > 0))
      heldRuns.current = { session: shownSessionId, keys: new Set() };
    if (heldWorked.current.session !== shownSessionId)
      heldWorked.current = { session: shownSessionId, keys: new Set() };
    else if (!viewNow && heldWorked.current.keys.size > 0) {
      // Back at the latest row: the Worked for held open over what the reader read closes, in
      // the turn's end motion (VirtualTranscript `heldWorkedClosing`), never in one frame.
      heldWorked.current = { session: shownSessionId, keys: new Set() };
      heldWorkedClosing.current = true;
    }
    const shapeFrom = (source: readonly AcpmuxRow[], open: Folds) =>
      turnViewFrom(
        source,
        open,
        {
          // A window whose newer records are left (direct.ts `newerLeft`) ends in history: the running turn's
          // live line is drawn under the chat's latest row, never under the window's last.
          working: snapshot.isWorking && snapshot.canLoadNewer !== true,
          clockOffset: snapshot.clockOffsetMs,
          turnStartedAtMs: snapshot.turnStartedAtMs,
          // A finished turn folds as its harness family's app does: Codex under one Worked for, Claude per run.
          agentFamily: snapshot.summary?.family,
          // Other sessions' messages among them, two or more in a run, draw as one card.
          waitingSteers: snapshot.waitingSteers,
          messageBreaks,
          trayAgents,
          supersededReplyIds,
          // What the chat let go of stays gone (turns.ts `retainVisibleReplies`).
          heldFromAt: snapshot.heldFromAt,
        },
        last?.turns,
      );
    const shape = (open: Folds) =>
      shapeFrom(withoutHeldRows(withoutHeldCalls(rows, heldCalls.current.keys), heldRuns.current.keys), open);
    // While the reader is scrolled up, an update that would fold away a row they have in view (a
    // turn's end folding its work, a run of calls closing) leaves that fold open
    // (conversation/turnEndHold.ts); the effect below puts it in `expanded`. The reader's own
    // toggles change `folds` and are left alone, as is a chat just switched to.
    // A click on a held Worked for changes no fold, so it names the fold (`letGo`): held again
    // here, the work it hides leaving the view, it stayed open until the view followed the latest
    // row. Only that fold: another turn that ends in the same pass still holds its own.
    const workedLetGo = heldWorked.current.letGo;
    if (workedLetGo) heldWorked.current = { session: heldWorked.current.session, keys: heldWorked.current.keys };
    const ownChange = foldsSeen.current.session !== shownSessionId || foldsSeen.current.folds !== folds;
    foldsSeen.current = { session: shownSessionId, folds };
    if (heldFolds.current.session !== shownSessionId) heldFolds.current = { session: shownSessionId, keys: new Set() };
    // The open folds with what a turn's end holds: the reader's held folds and a deferred Worked for.
    const heldOpen = () =>
      heldWorked.current.keys.size === 0
        ? heldFolds.current.keys
        : new Set([...heldFolds.current.keys, ...heldWorked.current.keys]);
    let turns = shape(withHeldFolds(folds, heldOpen()));
    const inView = ownChange ? null : transcriptInView.current?.();
    if (inView) {
      const worked = new Set<string>();
      const held = foldsToHold(rows, turns.rows, last?.turns.rows, turns.reusedRows, inView, folds, worked);
      for (const key of workedLetGo ?? []) worked.delete(key);
      if (worked.size > 0) {
        heldWorked.current = { session: shownSessionId, keys: new Set([...heldWorked.current.keys, ...worked]) };
        turns = shape(withHeldFolds(folds, heldOpen()));
      }
      if (held.length > 0) {
        const kept = heldFolds.current.keys;
        heldFolds.current = { session: shownSessionId, keys: new Set([...kept, ...held]) };
        turns = shape(withHeldFolds(folds, heldOpen()));
        // One key per message run, the one its line closes by (turnEndHold.ts): the line and its
        // rows draw the same with it alone.
        const one = oneKeyPerMessageRun(held, turns.rows, turns.reusedRows);
        if (one.length !== held.length)
          heldFolds.current = { session: shownSessionId, keys: new Set([...kept, ...one]) };
      }
      // The finished runs a running turn kept out of sight, which this update draws again between
      // rows in view (another agent's prompt ends the stretch they are in), stay out while the
      // reader is scrolled up, as they saw the stretch (turnEndHold.ts `rowsToHold`).
      const back = asked ? [] : rowsToHold(rows, turns.rows, last?.turns.rows, turns.reusedRows, inView);
      if (back.length > 0) {
        heldRuns.current = { session: shownSessionId, keys: new Set([...heldRuns.current.keys, ...back]) };
        turns = shape(withHeldFolds(folds, heldOpen()));
      }
    }
    // A command the live line named out of its run, which it no longer names, stays out of the
    // run while the reader is scrolled up, as they saw it (turnEndHold.ts, cmux#33200).
    let lined = linedCallOf(turns.rows);
    // A held command that still runs and that the line would name again (a newer call took the
    // line and finished) goes back to the line, out of its run as before, so it never reads
    // nowhere: in neither its run nor the line. Shaped from every row only while one is held.
    if (snapshot.isWorking && heldCalls.current.keys.size > 0) {
      const again = linedCallOf(shapeFrom(rows, withHeldFolds(folds, heldOpen())).rows);
      if (again !== undefined && heldCalls.current.keys.has(again)) {
        const keys = new Set(heldCalls.current.keys);
        keys.delete(again);
        heldCalls.current = { ...heldCalls.current, keys };
        turns = shape(withHeldFolds(folds, heldOpen()));
        lined = linedCallOf(turns.rows);
      }
    }
    const letGo = viewNow ? callsToHold(heldCalls.current.lined, lined, heldCalls.current.keys) : undefined;
    if (letGo !== undefined) {
      heldCalls.current = { ...heldCalls.current, keys: new Set([...heldCalls.current.keys, letGo]) };
      turns = shape(withHeldFolds(folds, heldOpen()));
      lined = linedCallOf(turns.rows);
    }
    heldCalls.current.lined = lined;
    // Expand inbox summaries only after turn shaping. Source rows remain the semantic anchors
    // for turn boundaries, retries and queue actions; this is a display-only projection.
    const displayRows = projectInboxRows(turns.rows, last?.turns.rows, turns.reusedRows);
    const subagents = subagentRowsFrom(displayRows, folds, last?.subagents);
    lastTurns.current = { sessionId: shownSessionId, turns, subagents };
    // After the turns: a live turn's status reads its last row, the call's included.
    return withoutAskedCalls(withShellRows(subagents.rows, chatShellRuns), panelAsks);
  });
}

/// The actions a turn's rows offer (AcpmuxPane's `turnActions` memo's body).
export function turnActionsFrom(deps: TurnActionsDeps): TurnActions {
  const {
    showCall,
    holdsRetry,
    restartChat,
    answerBlock,
    queuedMessageActionsRef,
    stableBranches,
    runningBranchSessions,
    turnForkable,
    forkAny,
    stablePromptSeqs,
    forkSeq,
    cloudMachineID,
    tryAnotherApproachInFlight,
    cloudTurnRewind,
    rewindReady,
    rewindInFlight,
    rewindRows,
    snapshotRef,
    setCloudTurnRewind,
    directClient,
    stableEditSeqs,
    connected,
    sessionIdRef,
    queueRunsNext,
    nextStepKey,
    asker,
    snapshot,
    subagentRelayChat,
    retryModels,
    retryHarnessName,
    retryTop,
    composerHandle,
    loginCommand,
    chatSignIns,
    hunkReview,
    catalog,
    cloudRouteHostKind,
    cloudTeamMachine,
    access,
  } = deps;
  // Sign in again's terminal login: a chat here or on an own machine, and a Cloud chat on an older
  // machine whose acpmux runs no in-card sign-in (cloudAgentLogin.ts `terminalSignIn`).
  const terminalLogin = terminalSignIn({
    connected,
    loginCommand,
    card: chatSignIns.cloudSignIn,
    onCloud: cloudMachineID !== undefined || snapshot.summary?.hostKind === "cloud",
    machineSignsIn: directClient.current?.supportsAgentLogin === true,
    teamMachine: cloudTeamMachine,
  });
  return {
    showCall,
    canSendPromptAgain: restartChat !== undefined,
    queuedMessages: () => queuedMessageActionsRef.current,
    ...(stableBranches.size > 0 && {
      branches: {
        of: stableBranches,
        running: runningBranchSessions,
        open: (sessionId: string) => void callNative("chat.select", { sessionId }).catch(() => undefined),
      },
    }),
    ...(turnForkable && {
      fork: (throughSeq: number) => void callNative("chat.fork", { throughSeq }).catch(() => undefined),
      forkAny,
      promptTurns: stablePromptSeqs,
    }),
    // Cloud's latest-turn action is available even when the harness does not advertise the
    // ordinary transcript fork capability; ForkRuns supplies the machine copy and this action
    // uses the child acpmux bridge for the transcript.
    forkSeq,
    ...(cloudMachineID &&
      forkSeq !== undefined && {
        tryAnotherApproach: async (throughSeq: number) => {
          if (tryAnotherApproachInFlight.current) return tryAnotherApproachInFlight.current;
          // Straight to native: callNative would select the page action of the same name.
          const task = postNative("chat.tryAnotherApproach", { throughSeq });
          const settled = task.then(
            () => undefined,
            () => undefined,
          );
          tryAnotherApproachInFlight.current = settled;
          try {
            await task;
          } finally {
            if (tryAnotherApproachInFlight.current === settled) tryAnotherApproachInFlight.current = undefined;
          }
        },
      }),
    // Back to before this turn: the host restores the Cloud machine to the checkpoint taken before
    // the prompt's turn and answers how long it took. Straight to native, as Try another approach.
    ...(cloudMachineID &&
      cloudTurnRewind && {
        rewind: {
          ready: rewindReady,
          before: async (rowId: string) => {
            if (rewindInFlight.current) throw new Error("rewind in flight"); // l10n-allow: an error the button reads as failed, never shown
            rewindInFlight.current = true;
            const mark = rewindRows.get(rowId) ?? rowId;
            const session = snapshotRef.current?.sessionId;
            try {
              const answer = await postNative<{ seconds?: unknown } | null>("chat.rewindTurn", { rowId: mark });
              // Back at that checkpoint: the chat's marks past it name discarded states.
              setCloudTurnRewind((marks) => chatAfterRewind(marks, answer, session, mark));
              return { seconds: typeof answer?.seconds === "number" ? answer.seconds : Number.NaN };
            } finally {
              rewindInFlight.current = false;
            }
          },
        },
      }),
    promptImage: (id: string) => directClient.current?.promptImage(id) ?? Promise.resolve(undefined),
    ...(stableEditSeqs.size > 0 && {
      edit: {
        seqs: stableEditSeqs,
        send: (rowId: string, throughSeq: number, text: string) =>
          callNative<boolean>("chat.editResend", { rowId, throughSeq, text }).then(
            (sent) => sent === true,
            () => false,
          ),
      },
    }),

    ...(connected &&
      ((resend: (rowId: string, prompt: string) => Promise<unknown>) => ({
        retry: (rowId: string, prompt: string) =>
          resend(rowId, prompt).then(
            () => true,
            () => false,
          ),
        // A failed turn's Retry asks acpmux to retry the turn of the chat its row was drawn for
        // (turnRetry.ts), and sends the prompt again only where acpmux cannot. Like Continue and
        // Restart, never to a View Only chat or a read-only pane, and never to the next chat
        // during a switch's hold: checked before it asks and again before a fallback send.
        ...(restartChat && {
          retryFailed: ((owner: string) => (rowId: string | undefined, prompt: string | undefined) => {
            const reaches = () => restartReaches(owner, sessionIdRef.current, directClient.current?.selectedSession);
            const client = directClient.current;
            // Nothing to ask (the daemon went away and the client is not back yet, or the pane moved
            // to another chat): say so on the card. Settling as sent left a Retry that did nothing
            // (cmux#34369).
            if (!client || !reaches()) return Promise.resolve("retry.failed" as const);
            // The footer's Retry sends the turn's prompt again (acpmux rebuilds it): held as a send is.
            if (prompt && holdsRetry?.(prompt)) return Promise.resolve("retry.failed" as const);
            return retryFailedPrompt({
              sessionId: owner,
              rowId,
              prompt,
              client,
              currentClient: () => directClient.current,
              owns: reaches,
              capabilities: client.capabilities,
              request: (method, params) => client.retry(method, params),
              restore: (rowId, prompt) => client.resendPrompt(rowId, prompt),
              send: (draft) =>
                sendUntilTaken((taken) =>
                  callNative("chat.send", { text: draft.input, attachments: draft.attachments, taken }),
                ),
            });
          })(restartChat),
        }),
      }))(async (rowId: string, prompt: string) => {
        const draft = await directClient.current?.resendPrompt(rowId, prompt);
        // Settled once acpmux took it, not when its turn ends (turnRetry.ts `sendUntilTaken`).
        return sendUntilTaken((taken) =>
          callNative("chat.send", {
            text: draft?.input ?? prompt,
            attachments: draft?.attachments ?? [],
            taken,
          }),
        );
      })),

    // Continue after a stop (Codex's) sends its prompt as the composer would: it shows as the
    // reader's prompt and starts the next turn, or queues behind one already sent. Like Restart
    // (restart.ts), never to a View Only chat, a subagent's read-only pane or where the composer
    // cannot send, and only to the chat this pane still shows, never the next during a switch's hold.
    // A prompt that runs next anyway (a queued one no Stop or owner holds, such as a message acpmux
    // queued again after the Stop) starts the next turn: no Continue beside it.
    ...(restartChat &&
      !queueRunsNext && {
        resume: (
          (owner: string) => () =>
            restartReaches(owner, sessionIdRef.current, directClient.current?.selectedSession)
              ? resumeThrough(callNative)()
              : Promise.resolve()
        )(restartChat),
      }),
    // Where it cannot send, the card says why (NextStepCard.tsx), in the typed answer's row.
    ...(!restartChat && answerBlock && { answerBlock }),
    // A tagged ask's answer (NextStepCard.tsx) sends as Continue does, with the same reach.
    ...(restartChat && {
      nextStepKey,
      ...(asker && { asker }),
      // A pane that moved to another chat since sends nothing there, and says so on the card.
      answer: (
        (owner: string) => (text: string) =>
          restartReaches(owner, sessionIdRef.current, directClient.current?.selectedSession)
            ? answerThrough(callNative)(text)
            : Promise.reject(new Error(CHAT_CHANGED))
      )(restartChat),
    }),
    // Connect GitHub (githubConnect.ts, a GitHub call that found no connection for this chat): the
    // app's `accounts.githubConnect` with the call's repository and this chat's link, which GitHub's
    // return opens; then Continue, with Continue's reach. A Connect the app did not run rejects with
    // its reason, for the card.
    ...(restartChat && {
      githubConnect: ((owner: string): GitHubConnectOffer => ({
        connect: (repo, org) => {
          const returnTo = sessionLink(owner);
          return callNative("action.run", {
            id: GITHUB_CONNECT_ACTION,
            ...(repo && { repo }),
            // An agent's ask for an org (settings_ask `connection:github:ORG`): the Mac connects
            // another account even when one is connected (GitHubConnections.swift `connect`).
            ...(org && !repo && { org }),
            ...(returnTo && { returnTo }),
          }).then(() => undefined);
        },
        // Any other connection (a hosted call's `mcp_server.needs_auth`, settings_ask
        // `connection:linear`): the app's `connections.connect`, Settings > Connections' own flow,
        // with this chat's link to come back to.
        connectService: (service) => {
          const returnTo = sessionLink(owner);
          return callNative("action.run", {
            id: SERVICE_CONNECT_ACTION,
            service,
            ...(returnTo && { returnTo }),
          }).then(() => undefined);
        },
        continue: () =>
          restartReaches(owner, sessionIdRef.current, directClient.current?.selectedSession)
            ? resumeThrough(callNative)()
            : Promise.resolve(),
      }))(restartChat),
    }),
    // A context-full failure's Compact sends the agent's own /compact as Continue sends its prompt,
    // with the same reach: never to a View Only chat or a read-only pane, never the next chat.
    ...(restartChat &&
      offersCompact(snapshot.commands) && {
        compact: (
          (owner: string) => () =>
            restartReaches(owner, sessionIdRef.current, directClient.current?.selectedSession)
              ? compactThrough(callNative)()
              : Promise.resolve()
        )(restartChat),
      }),
    // Restart sends a prompt as the composer would (restart.ts `restartOwner`, `restartReaches`):
    // never to a View Only chat, from a subagent's read-only pane or where the composer cannot send,
    // and only to the chat whose row was clicked, never to the next chat during a switch's hold.
    ...(restartChat && {
      restartSubagent: ((owner: string) => (agent: Subagent) => {
        if (!restartReaches(owner, sessionIdRef.current, directClient.current?.selectedSession)) return;
        const text = restartPrompt(agent, translate);
        if (text) void callNative("chat.send", { text }).catch(() => undefined);
      })(restartChat),
      // Retry asks acpmux, the only one that retries (subagents/retryState.ts); it reads acpmux's
      // capabilities, `retryCapabilities`, set with Resume below.
      // One it can't reach (a reconnect, a switch's hold) is refused with a note, never taken as sent.
      retryAgent: ((owner: string) => (agent: RetryTarget) => {
        const client = directClient.current;
        const reaches = () => restartReaches(owner, sessionIdRef.current, directClient.current?.selectedSession);
        if (!client) return Promise.resolve("retry.failed" as const);
        const request = (method: string, params: Record<string, unknown>) => client.retry(method, params);
        return runRetry(agent, owner, { request, capabilities: client.capabilities, reaches });
      })(restartChat),
    }),
    // Resume asks acpmux to start a stopped subagent again from its transcript (resumeState.ts).
    // It sends no prompt through the composer, so the helper's own read-only pane offers it too,
    // on its tab (Leo, 2026-11-12: "A Resume button in cmux on a stopped helper's row and tab"):
    // owned by the chat that pane's composer relays to.
    ...(subagentRelayChat && {
      retryCapabilities: directClient.current?.capabilities,
      resumeAgent: ((owner: string) => (agent: Subagent) => {
        const client = directClient.current;
        const reaches = () => restartReaches(owner, sessionIdRef.current, directClient.current?.selectedSession);
        if (!client) return Promise.resolve("retry.failed" as const);
        const request = (method: string, params: Record<string, unknown>) => client.retry(method, params);
        return runSubagentResume(agent, owner, { request, capabilities: client.capabilities, reaches });
      })(subagentRelayChat),
    }),
    ...(connected &&
      retryModels.length > 1 && {
        retryWith: {
          models: retryModels,
          current: snapshot.summary?.model,
          ...(retryHarnessName ? { harness: retryHarnessName } : {}),
          ...(retryTop ? { top: retryTop } : {}),
          retry: (rowId: string, prompt: string, model: string) =>
            void callNative("chat.retryWith", { rowId, prompt, model }).catch(() => undefined),
        },
      }),
    // The X beside a steer the agent has not read: it comes back into the composer to edit. Only
    // Claude Code's adapter takes one back (acpmux `_acpmux/steer_withdraw`), under any family.
    ...(takesSteersBack({ backgroundsWork: snapshot.summary?.backgroundsWork }, connected) && {
      unsteer: (row: AcpmuxRow) =>
        takeBackSteer(row, {
          withdraw: (promptId) => editQueued(promptId, { op: "withdraw" }),
          attachments: (rowId) => directClient.current?.promptAttachments(rowId) ?? Promise.resolve([]),
          draft: (rowId, text) =>
            directClient.current?.resendPrompt(rowId, text) ?? Promise.reject(new Error(translate("error.notOpen"))),
          restore: (text, attachments) => composerHandle.current?.restore(text, attachments),
        }),
    }),
    // Sign in again runs the login in a terminal only where the card can't: a chat on this Mac, or
    // on a machine whose acpmux has no `agent_login` (an older Cloud machine too: its pane's terminal
    // opens on that machine).
    ...(terminalLogin.runs &&
      loginCommand && {
        reauthenticate: () =>
          void callNative("tab.open", {
            kind: "terminal",
            text: loginCommand,
            ...(snapshot.summary?.cwd ? { cwd: snapshot.summary.cwd } : {}),
            run: true,
          }).catch(() => undefined),
      }),
    cloudSignIn: chatSignIns.cloudSignIn,
    apiKeySignIn: chatSignIns.apiKeySignIn,
    review: hunkReview,
    route: {
      harness: snapshot.summary?.harness,
      name: catalog.find((entry) => entry.id === (snapshot.summary?.harness ?? ""))?.name,
      hostKind: cloudRouteHostKind,
      ...(cloudMachineID && cloudTeamMachine && { teamMachine: true }),
      ...(terminalLogin.onCloud && { terminalSignIn: true }),
    },
    switchModel: () => void openPicker(translate(PICKER_LABELS.model)),
    access,
  };
}
