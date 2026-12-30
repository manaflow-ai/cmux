// AcpmuxPane's turn rows and turn actions (RFD 0046 step 2.5): bodies of its `turnRowsShown` and
// `turnActions` memos, moved out of App.tsx. Memos, deps and hooks stay in AcpmuxPane.
import type { AnswerBlock } from "../subagents/restart";
import type { RefObject } from "react";
import type { AccessOffer } from "../accessOffer";
import { agentName, chatAgentName } from "../agents";
import { CLOUD_V2_HARNESS, isCloudV2Chat } from "../cloudV2";
import { callNative } from "../callNative";
import type { HarnessCatalog } from "../catalog";
import type { HunkReview } from "../changes/hunkReview";
import type { Presentation } from "../chatDisplay";
import { type CloudSignIn, terminalSignIn } from "../cloudAgentLogin";
import type { ComposerHandle } from "../Composer";
import { PICKER_LABELS } from "../composerPickerModel";
import { projectInboxRows } from "../conversation/laneNoticeBatches";
import { detailRows, showsThoughts, showsHooks } from "../chatDetail";
import { withHookRuns } from "../conversation/hookRun";
import { chatDetailOf } from "../conversation/chatDetailChoice";
import { takeBackSteer, takesSteersBack } from "../conversation/pendingSteerModel";
import type { QueuedMessageActionsValue } from "../conversation/QueuedMessageCard";
import type { RetryModel } from "../conversation/retryModelSections";
import { shapeThoughts } from "../conversation/thoughts";
import { withoutTurnEndHidden, type TurnEndKeep } from "../conversation/turnEndKeep";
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
import { NO_MESSAGE_BREAKS, trayWaitAgents, turnViewFrom, warmLiveTurn, type TurnView } from "../conversation/turns";
import type { Folds } from "../conversation/viewFolds";
import type { AcpmuxDirectClient, WarmedChat } from "../direct";
import { currentTranslator, translate } from "../i18n";
import { sessionLink } from "../links";
import { GITHUB_CONNECT_ACTION, type GitHubConnectOffer } from "../conversation/githubConnect";
import type { AcpmuxRow, AcpmuxSnapshot } from "../model";
import { cloudV2On } from "../cloudV2";
import { cloudV2GitHubConnect, cloudV2Meta } from "../cloudV2Moves";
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

const EMPTY_STRING_SET: ReadonlySet<string> = new Set();

function unionStringSets(a: ReadonlySet<string>, b: Iterable<string>, c?: Iterable<string>): Set<string> {
  const out = new Set<string>(a);
  for (const item of b) out.add(item);
  if (c) for (const item of c) out.add(item);
  return out;
}

/// The reader's click on a Worked for held open at its turn's end (`heldWorked`): returns the hold
/// without it, naming the fold in `letGo` so the click's pass does not hold it again. Undefined if not held.
export function letGoHeldWorked<T extends Held & { letGo?: ReadonlySet<string> }>(held: T, id: string): T | undefined {
  if (!held.keys.has(id)) return undefined;
  const keys = new Set(held.keys);
  keys.delete(id);
  return { ...held, keys, letGo: new Set(held.letGo).add(id) };
}

/// What `turnRowsShownFrom` reads of AcpmuxPane: the values its `turnRowsShown` memo closes over.
export interface TurnRowsShownDeps {
  chatPresentation: Presentation;
  /// Whether the shown chat's level draws thoughts (chatDetail.ts `showsThoughts`).
  chatThoughts: boolean;
  /// Whether the shown child subagent draws thoughts (defaults to `chatThoughts`).
  childThoughts?: boolean;
  /// Whether the level draws hook runs (chatDetail.ts `showsHooks`).
  chatHooks: boolean;
  childRows: AcpmuxRow[] | undefined;
  sourceRows: AcpmuxRow[];
  panelAsks: Set<string>;
  started: readonly StartedSession[];
  startedCache: RefObject<StartedCache>;
  doneLines: RefObject<DoneLineCache>;
  workflowLabsEnabled: boolean;
  lastTurns: RefObject<{ sessionId: string | undefined; turns: TurnView; subagents: SubagentRows } | undefined>;
  /// Last turns of each chat shown before, newest last, at most `PAST_TURNS_KEPT`: a chat shown again
  /// builds on them (turnViewFrom) and its left rows (direct.ts `leftRows`), not every turn anew.
  pastTurns?: RefObject<Map<string, { sessionId: string | undefined; turns: TurnView; subagents: SubagentRows }>>;
  shownSessionId: string | undefined;
  heldCalls: RefObject<Held & { lined?: string }>;
  callRelease: number;
  transcriptInView: RefObject<(() => readonly string[] | null) | undefined>;
  heldRuns: RefObject<Held & { asked?: true }>;
  /// `letGo`: held Worked for folds the reader's click released (App.tsx `toggleActivity`); not held again.
  heldWorked: RefObject<Held & { letGo?: ReadonlySet<string> }>;
  heldWorkedClosing: RefObject<boolean>;
  /// What a turn's end keeps on screen for a reader at the latest row (conversation/turnEndKeep.ts).
  turnEndKeep?: RefObject<TurnEndKeep | null>;
  /// The rows on screen now, following or not (VirtualTranscript `onScreenNow`).
  transcriptOnScreen?: RefObject<(() => readonly string[] | null) | undefined>;
  /// Only the fields the memo's deps array names.
  snapshot: Pick<
    AcpmuxSnapshot,
    | "isWorking"
    | "canLoadNewer"
    | "clockOffsetMs"
    | "turnStartedAtMs"
    | "turnModelHeardAtMs"
    | "waitingSteers"
    | "heldFromAt"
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
  /// Why the shown chat takes no answer when `restartChat` is undefined (subagents/restart.ts).
  answerBlock?: AnswerBlock;
  queuedMessageActionsRef: RefObject<QueuedMessageActionsValue | undefined>;
  turnForkable: boolean;
  forkAny: boolean;
  stablePromptSeqs: Map<string, number>;
  forkSeq: number | undefined;
  cloudMachineID: string | undefined;
  snapshotRef: RefObject<AcpmuxSnapshot | undefined>;
  directClient: RefObject<AcpmuxDirectClient | undefined>;
  stableEditSeqs: Map<string, number>;
  connected: boolean;
  sessionIdRef: RefObject<string | undefined>;
  queueRunsNext: boolean;
  nextStepKey: (fire: () => void) => () => void;
  asker: string | undefined;
  /// Only the fields the memo's deps array names.
  snapshot: Pick<AcpmuxSnapshot, "sessionId" | "commands" | "forkPending"> & {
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

/// Shapes a chat folded ahead while idle (direct.ts `warmRows`) into turns as its first open would,
/// with its open folds (`expanded`, App.tsx `aheadFolds`), and keeps them in `pastTurns` so the open
/// reuses turns with identical rows (turns.ts `turnViewFrom`), like a switch back (bench chat_switch).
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
  // App.tsx `allSourceRows`/`sourceRows` of a non-working chat, thoughts per its level (chatDetail.ts `showsThoughts`).
  const detail = chatDetailOf(warmed.sessionId);
  const all = shapeThoughts(
    oneRecap(withHookRuns([...warmed.rows], showsHooks(detail))),
    false,
    showsThoughts(detail, { family: warmed.family, harness: warmed.harness, model: warmed.model }),
  );
  // Full split: `splitSilentTurns` keeps its last split for the shown chat's next snapshot; splitting this chat would evict it.
  const source = splitSilent ? splitSilentTurnsFull(all, false).rows : all;
  // As in `turnRowsShownFrom`: no started chat is known before it shows, so none is drawn.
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
  // Shapes the last turn as running (turns.ts `warmLiveTurn`): the first run on a page is cold, so a switch to a streaming chat would pay for it. If that turn has not ended (no summary after its prompt), its rows return to the caller to measure ahead (App.tsx `shapeAheadFrom`), so a switch draws them.
  const shapedLive = warmLiveTurn(warmed.rows);
  const live = lastTurnEnded(warmed.rows) ? [] : shapedLive;
  // ends: each pass deletes the oldest key, shrinking the map to PAST_TURNS_KEPT
  while (pastTurns.size > PAST_TURNS_KEPT) pastTurns.delete(pastTurns.keys().next().value!);
  return live;
}

/// Whether the last prompt's turn has its summary (ended), or there is no prompt.
function lastTurnEnded(rows: readonly AcpmuxRow[]): boolean {
  // ends: `at` falls each pass, stopping at the last prompt or below 0
  for (let at = rows.length - 1; at >= 0 && rows[at]!.kind !== "user"; at -= 1)
    if (rows[at]!.kind === "turnSummary") return true;
  return !rows.some((row) => row.kind === "user");
}

/// Reads each command still running in the last turn so its words are kept for the switch
/// (commandActions.ts `runningCommandSaid`: shell parse and rule match, ~1.3 ms cold; bench chat_switch stream). Not done by shaping the turn as running: that shape is kept for the shown chat alone (turns.ts `liveTurnShapes`).
function readRunningCommands(rows: readonly AcpmuxRow[]): void {
  const t = currentTranslator();
  // ends: `at` falls each pass, stopping at the last prompt or below 0
  for (let at = rows.length - 1; at >= 0 && rows[at]!.kind !== "user"; at -= 1)
    for (const item of rows[at]!.items ?? []) {
      const tool = item.tool;
      if (tool?.kind === "execute" && (tool.status === "pending" || tool.status === "in_progress"))
        commandSaid(t, tool);
    }
}

/// The transcript's rows as AcpmuxPane draws them (its `turnRowsShown` memo's body).
/// How many chats' last turns are kept once another shows (`pastTurns`).
const PAST_TURNS_KEPT = 8;

export function turnRowsShownFrom(deps: TurnRowsShownDeps) {
  const {
    chatPresentation,
    chatThoughts,
    childThoughts,
    chatHooks,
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
    turnEndKeep,
    transcriptOnScreen,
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
    return withoutAskedCalls(
      shapeThoughts(withHookRuns(childRows, chatHooks), false, childThoughts ?? chatThoughts),
      panelAsks,
    );
  }
  const startedRows = withStartedSessions(sourceRows, started, startedCache.current);
  // Labs: a Claude workflow is a card where it started (summary/WorkflowCard.tsx), not a tray line.
  const rawRows = withSubagentLines(startedRows, doneLines.current, workflowLabsEnabled);
  const keep = turnEndKeep?.current;
  keep?.hideFrom(rawRows);
  const rows = keep && keep.hidden.size > 0 ? withoutTurnEndHidden(rawRows, keep.hidden) : rawRows;
  // The tray removes running groups from the rows, so count the live line's wait first.
  const trayAgents = trayWaitAgents(startedRows);
  return acpmuxPerf.timed("app.rows", () => {
    const left = lastTurns.current;
    if (pastTurns && left?.sessionId !== undefined && left.sessionId !== shownSessionId) {
      const past = pastTurns.current;
      past.delete(left.sessionId);
      past.set(left.sessionId, left);
      // ends: each pass deletes the oldest key, shrinking the map to PAST_TURNS_KEPT
      while (past.size > PAST_TURNS_KEPT) past.delete(past.keys().next().value!);
    }
    const last =
      left?.sessionId === shownSessionId
        ? left
        : shownSessionId === undefined
          ? undefined
          : pastTurns?.current.get(shownSessionId);
    // The render first showing another chat runs with the previous chat's folds; AcpmuxPane sets the shown chat's folds in `expanded` later, so React re-renders and discards this pass. Shaping here under mismatched folds reshaped every turn, and keeping that pass doubled it again (bench chat_switch: two whole shapes a switch). So the chat's kept turns stand in and nothing is kept.
    if (last && foldsSeen.current.session !== shownSessionId && foldsSeen.current.folds === folds)
      return withoutAskedCalls(withShellRows(last.subagents.rows, chatShellRuns), panelAsks);
    if (heldCalls.current.session !== shownSessionId)
      heldCalls.current = { session: shownSessionId, keys: EMPTY_STRING_SET };
    // Null while the view follows the latest row: held-out rows go back in. Following again with calls held (`callRelease`) reshapes for that.
    void callRelease;
    const viewNow = transcriptInView.current?.();
    if (!viewNow && heldCalls.current.keys.size > 0)
      heldCalls.current = { ...heldCalls.current, keys: EMPTY_STRING_SET };
    // The reader asked for held runs (`showHeldRuns`): all go back in; this pass holds none.
    const asked = heldRuns.current.asked === true;
    if (heldRuns.current.session !== shownSessionId || asked || (!viewNow && heldRuns.current.keys.size > 0))
      heldRuns.current = { session: shownSessionId, keys: EMPTY_STRING_SET };
    if (heldWorked.current.session !== shownSessionId)
      heldWorked.current = { session: shownSessionId, keys: EMPTY_STRING_SET };
    else if (!viewNow && heldWorked.current.keys.size > 0) {
      // Back at the latest row: the Worked for held open closes in the turn's end motion (VirtualTranscript `heldWorkedClosing`), not in one frame.
      heldWorked.current = { session: shownSessionId, keys: EMPTY_STRING_SET };
      heldWorkedClosing.current = true;
    }
    const shapeFrom = (source: readonly AcpmuxRow[], open: Folds) =>
      turnViewFrom(
        source,
        open,
        {
          // A window with newer records left (direct.ts `newerLeft`) ends in history: the live line goes under the chat's latest row, not the window's last.
          working: snapshot.isWorking && snapshot.canLoadNewer !== true,
          clockOffset: snapshot.clockOffsetMs,
          turnStartedAtMs: snapshot.turnStartedAtMs,
          turnModelHeardAtMs: snapshot.turnModelHeardAtMs,
          // A finished turn folds per its harness family: Codex under one Worked for, Claude per run.
          agentFamily: snapshot.summary?.family,
          // Two or more messages from other sessions in a run draw as one card.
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
    // While the reader is scrolled up, an update that would fold a row in view (a turn's end, a run of calls closing) leaves it open (conversation/turnEndHold.ts); the effect below puts it in `expanded`. The reader's own toggles and a just-switched chat are left alone.
    // A click on a held Worked for changes no fold, so it names the fold (`letGo`); held again, it stayed open until the view followed the latest row. Only that fold: other turns ending in the same pass still hold.
    const workedLetGo = heldWorked.current.letGo;
    if (workedLetGo) heldWorked.current = { session: heldWorked.current.session, keys: heldWorked.current.keys };
    const ownChange = foldsSeen.current.session !== shownSessionId || foldsSeen.current.folds !== folds;
    foldsSeen.current = { session: shownSessionId, folds };
    if (heldFolds.current.session !== shownSessionId)
      heldFolds.current = { session: shownSessionId, keys: EMPTY_STRING_SET };
    // Open folds plus what a turn's end holds: the reader's held folds and a deferred Worked for.
    const heldOpen = () =>
      heldWorked.current.keys.size === 0 && !turnEndKeep?.current?.folds.size
        ? heldFolds.current.keys
        : unionStringSets(heldFolds.current.keys, heldWorked.current.keys, turnEndKeep?.current?.folds);
    let turns = shape(withHeldFolds(folds, heldOpen()));
    const inView = ownChange ? null : transcriptInView.current?.();
    if (inView) {
      const worked = new Set<string>();
      const held = foldsToHold(rows, turns.rows, last?.turns.rows, turns.reusedRows, inView, folds, worked);
      if (workedLetGo) for (const key of workedLetGo) worked.delete(key);
      if (worked.size > 0) {
        heldWorked.current = { session: shownSessionId, keys: unionStringSets(heldWorked.current.keys, worked) };
        turns = shape(withHeldFolds(folds, heldOpen()));
      }
      if (held.length > 0) {
        const kept = heldFolds.current.keys;
        heldFolds.current = { session: shownSessionId, keys: unionStringSets(kept, held) };
        turns = shape(withHeldFolds(folds, heldOpen()));
        // One key per message run, the one its line closes by (turnEndHold.ts), so line and rows draw alike.
        const one = oneKeyPerMessageRun(held, turns.rows, turns.reusedRows);
        if (one.length !== held.length)
          heldFolds.current = { session: shownSessionId, keys: unionStringSets(kept, one) };
      }
      // Finished runs a running turn kept hidden, redrawn by this update between rows in view (another agent's prompt ends their stretch), stay out while the reader is scrolled up (turnEndHold.ts `rowsToHold`).
      const back = asked ? [] : rowsToHold(rows, turns.rows, last?.turns.rows, turns.reusedRows, inView);
      if (back.length > 0) {
        heldRuns.current = { session: shownSessionId, keys: unionStringSets(heldRuns.current.keys, back) };
        turns = shape(withHeldFolds(folds, heldOpen()));
      }
    }
    // The reader at the latest row: a turn's end keeps open each fold it would close over rows on screen, until they are off it (conversation/turnEndKeep.ts). Scrolled up, the holds above do it.
    if (keep?.takeEnded() && !inView && !ownChange) {
      const screen = transcriptOnScreen?.current?.();
      if (screen && screen.length > 0) {
        const worked = new Set<string>();
        const held = foldsToHold(rows, turns.rows, last?.turns.rows, turns.reusedRows, screen, folds, worked);
        if (held.length > 0 || worked.size > 0) {
          const drawn = new Set<string>();
          for (let index = turns.reusedRows ?? 0; index < turns.rows.length; index += 1)
            drawn.add(turns.rows[index]!.id);
          keep.hold(
            [...held, ...worked],
            screen.filter((id) => !drawn.has(id)),
          );
          turns = shape(withHeldFolds(folds, heldOpen()));
        }
      }
    }
    // A command the live line named but no longer names stays out of its run while the reader is scrolled up (turnEndHold.ts, cmux#33200).
    let lined = linedCallOf(turns.rows);
    // A held, still-running command the line would name again (a newer call took the line and finished) goes back to the line, so it is never in neither its run nor the line. Shaped from every row only while one is held.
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
    // Inbox summaries expand only after turn shaping: source rows stay the anchors for turn boundaries, retries and queue actions; this is display-only.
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
    turnForkable,
    forkAny,
    stablePromptSeqs,
    forkSeq,
    cloudMachineID,
    snapshotRef,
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
  // Sign in again's terminal login: a chat here or on an own machine, or a Cloud chat on an older machine with no in-card sign-in (cloudAgentLogin.ts `terminalSignIn`).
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
    ...(turnForkable && {
      fork: (throughSeq: number) => void callNative("chat.fork", { throughSeq }).catch(() => undefined),
      forkAny,
      promptTurns: stablePromptSeqs,
    }),
    forkSeq,
    forkPending: Boolean(snapshot.forkPending),
    // No client yet (a reload, a reconnect) is a read to try again, never "acpmux has no such image".
    promptImage: (id: string) => directClient.current?.promptImage(id) ?? Promise.reject(new Error("no_client")),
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
        // A failed turn's Retry asks acpmux to retry the turn of the chat its row was drawn for (turnRetry.ts), sending the prompt again only where acpmux cannot. Like Continue and Restart: never to a View Only chat, read-only pane, or the next chat during a switch's hold; checked before asking and before a fallback send.
        ...(restartChat && {
          retryFailed: ((owner: string) => (rowId: string | undefined, prompt: string | undefined) => {
            const reaches = () => restartReaches(owner, sessionIdRef.current, directClient.current?.selectedSession);
            const client = directClient.current;
            // Nothing to ask (daemon gone and client not back, or pane moved chats): say so on the card. Settling as sent left a Retry doing nothing (cmux#34369).
            if (!client || !reaches()) return Promise.resolve("retry.failed" as const);
            // The footer's Retry sends the turn's prompt again (acpmux rebuilds it): held like a send.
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

    // Continue after a stop (Codex's) sends its prompt as the composer would: shown as the reader's prompt, starting the next turn or queuing behind one. Like Restart (restart.ts): never to a View Only chat, a subagent's read-only pane or where the composer cannot send, and only to the chat this pane shows, not the next during a switch's hold.
    // If a prompt runs next anyway (a queued one no Stop or owner holds, e.g. re-queued after the Stop), no Continue beside it.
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
    // A tagged ask's answer (NextStepCard.tsx) sends like Continue, with the same reach.
    ...(restartChat && {
      nextStepKey,
      ...(asker && { asker }),
      // A pane that has moved to another chat sends nothing there and says so on the card.
      answer: (
        (owner: string) => (text: string) =>
          restartReaches(owner, sessionIdRef.current, directClient.current?.selectedSession)
            ? answerThrough(callNative)(text)
            : Promise.reject(new Error(CHAT_CHANGED))
      )(restartChat),
    }),
    // Connect GitHub (githubConnect.ts, a GitHub call with no connection for this chat): the app's `accounts.githubConnect` with the call's repository and this chat's link for GitHub's return; then Continue, same reach. A Connect the app did not run rejects with its reason, for the card.
    ...(restartChat && {
      githubConnect: ((owner: string): GitHubConnectOffer => ({
        connect: async (repo, org) => {
          const returnTo = sessionLink(owner);
          // A Cloud v2 chat connects through Cloud v2's own page (cloudV2Moves.ts); any other chat as before.
          const v2 = await cloudV2GitHubConnect({
            on: () => cloudV2On(catalog),
            chat: () => ({ harness: snapshot.summary?.harness }),
            set: async (configId, value) => cloudV2Meta(await directClient.current?.setCloudV2Option(configId, value)),
            openURL: (url) => void postNative("browser.openIn", { url, browserId: "cmux" }).catch(() => undefined),
          });
          if (v2) return;
          return callNative("action.run", {
            id: GITHUB_CONNECT_ACTION,
            ...(repo && { repo }),
            // An agent's ask for an org (settings_ask `connection:github:ORG`): the Mac connects another account even if one is connected (GitHubConnections.swift `connect`).
            ...(org && !repo && { org }),
            ...(returnTo && { returnTo }),
          }).then(() => undefined);
        },
        continue: () =>
          restartReaches(owner, sessionIdRef.current, directClient.current?.selectedSession)
            ? resumeThrough(callNative)()
            : Promise.resolve(),
      }))(restartChat),
    }),
    // A context-full failure's Compact sends the agent's own /compact like Continue, same reach: never to a View Only chat, read-only pane, or the next chat.
    ...(restartChat &&
      offersCompact(snapshot.commands) && {
        compact: (
          (owner: string) => () =>
            restartReaches(owner, sessionIdRef.current, directClient.current?.selectedSession)
              ? compactThrough(callNative)()
              : Promise.resolve()
        )(restartChat),
      }),
    // Restart sends a prompt as the composer would (restart.ts `restartOwner`, `restartReaches`): never to a View Only chat, a subagent's read-only pane or where the composer cannot send, and only to the clicked row's chat, not the next during a switch's hold.
    ...(restartChat && {
      restartSubagent: ((owner: string) => (agent: Subagent) => {
        if (!restartReaches(owner, sessionIdRef.current, directClient.current?.selectedSession)) return;
        const text = restartPrompt(agent, translate);
        if (text) void callNative("chat.send", { text }).catch(() => undefined);
      })(restartChat),
      // Retry asks acpmux, the only one that retries (subagents/retryState.ts), reading `retryCapabilities` set with Resume below.
      // An unreachable one (reconnect, switch's hold) is refused with a note, never taken as sent.
      retryAgent: ((owner: string) => (agent: RetryTarget) => {
        const client = directClient.current;
        const reaches = () => restartReaches(owner, sessionIdRef.current, directClient.current?.selectedSession);
        if (!client) return Promise.resolve("retry.failed" as const);
        const request = (method: string, params: Record<string, unknown>) => client.retry(method, params);
        return runRetry(agent, owner, { request, capabilities: client.capabilities, reaches });
      })(restartChat),
    }),
    // Resume asks acpmux to restart a stopped subagent from its transcript (resumeState.ts). It sends no composer prompt, so the helper's read-only pane offers it too, on its tab (Leo, 2026-11-12: "A Resume button in cmux on a stopped helper's row and tab"), owned by the chat its composer relays to.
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
    // The X beside an unread steer returns it to the composer for editing, and Send now stops the
    // running step to read it immediately (`_acpmux/steer_withdraw`, `_acpmux/step_now`). Only
    // Claude Code's adapter supports these (`backgroundsWork`), under any family.
    canStepNow: takesSteersBack({ backgroundsWork: snapshot.summary?.backgroundsWork }, connected),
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
    // Sign in again runs the login in a terminal only where the card can't: a chat on this Mac, or on a machine whose acpmux lacks `agent_login` (older Cloud machines too; the terminal opens on that machine).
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
      // A Cloud v2 chat's failures name the agent it runs, never the bridge profile ("Cloud V2 ran into a problem").
      name:
        snapshot.summary && isCloudV2Chat(snapshot.summary)
          ? chatAgentName({ harness: CLOUD_V2_HARNESS, model: snapshot.summary.model })
          : catalog.find((entry) => entry.id === (snapshot.summary?.harness ?? ""))?.name,
      hostKind: cloudRouteHostKind,
      ...(cloudMachineID && cloudTeamMachine && { teamMachine: true }),
      ...(terminalLogin.onCloud && { terminalSignIn: true }),
    },
    harnessName: (harness: string) => agentName(harness, catalog.find((entry) => entry.id === harness)?.name),
    switchModel: () => void openPicker(translate(PICKER_LABELS.model)),
    access,
  };
}
