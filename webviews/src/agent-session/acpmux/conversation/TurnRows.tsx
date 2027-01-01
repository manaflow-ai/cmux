// Turn rows for the pane's transcript: the "Worked for" disclosure, tool rows and the
// footer under an answer. Markup and metrics from reference prototype (messages.tsx,
// TurnMessage.tsx); each component takes the pane's row and draws one transcript entry.
import { FindReveal, isRevealRow } from "./chatFind";
import { useContext, useEffect, useLayoutEffect, useMemo, useRef, useState, type ReactNode } from "react";
import type { AcpmuxRow } from "../model";
import { RETRY_HOLD_MS, useAnswerHold } from "../answerHold";
import { ErrorDetails } from "./ErrorDetails";
import { MessageCard } from "./MessageCard";
import { DispatchCard } from "./DispatchCard";
import { WhoElseCard } from "./WhoElseCard";
import { ForumCallCard } from "./ForumCallCard";
import { GitHubConnectCard } from "./GitHubConnectCard";
import { McpCallRows } from "./McpCallRows";
import { SubsessionCallCard } from "./SubsessionCallCard";
import { AgentCallCard } from "./AgentCallCard";
import { AcpmuxSendLine, SentMessageGroup } from "./SentMessageLine";
import { sendKey } from "./sentMessageLineModel";
import { mcpNames, McpNamesContext } from "./mcpCalls";
import { ToolGroupRow } from "./ToolGroupRow";
import { ToolRow } from "./ToolRow";
import { ToolRun } from "./ToolRun";
import { toolRunSummary } from "./toolRunSummary";
import { ToolRunSteps } from "./ToolRunSteps";
import { KeepOpenedLine } from "./KeepOpenedLine";
import { visibleToolItems } from "./mcpPresentation";
import { ThoughtRow } from "./ThoughtRow";
import { groupId, runStretches, stretchStart, toolGroups, type ToolGroup } from "./toolGroups";
import type { RetryNote } from "../subagents/retryState";
import { RowReplyButton } from "./SelectionReply";
import { failureRouteForTurn, TurnActionsContext } from "./turnActions";
import { FailedSendsContext } from "./promptDeliveryModel";
import { errorRecovery, signInRetry, type ErrorRecovery } from "./errorRecovery";
import {
  isEmptyFooter,
  isStopped,
  offersRetry,
  workedCallsText,
  workedLabel,
  workedMessagesText,
  turnTimeKey,
  formatDuration,
  FOLD_COUNTS_SWITCH,
  workedCountsText,
} from "./turns";
import { FailedCount } from "./FailedCount";
import { useExperimentSwitch } from "../../../experiments/switches";
import { stoppedTurnLook } from "./stoppedTurn.experiment";
import { failedTurnMark } from "./failedTurnMark.experiment";
import { turnCopyText } from "./turnCopy";
import { workedLine } from "./workedLine.experiment";
import { workedCountParts, workedOutcome, workedOutcomeParts, workedSentence, type WorkedPart } from "./workedOutcome";
import { TimedLabel } from "./TurnTokens";
import { AlertCircle, Retry, Close } from "./icons";
import { DisclosureChevron } from "./DisclosureChevron";
import {
  ForkButton,
  MessageCopy,
  MessageFooterRow,
  MessageMore,
  PinButton,
  ReadAloudButton,
  ReplyTime,
} from "./MessageActions";
import { forkWithFeedback, ROW_ICON } from "./messageActionsModel";
import { dismissFailure, useFailureDismissed } from "./dismissedFailures";
import { SteerChatContext } from "./pendingSteerModel";
import { RetryModelMenu } from "./RetryModelMenu";
import { CloudSignIn } from "./CloudSignIn";
import { offersGateway, type CloudSignIn as CloudSignInActions } from "../cloudAgentLogin";
import { useT, type Translate } from "../i18n";
import {
  cloudClaudeTokenRejected,
  failureCopy,
  failureKind,
  failureRecovery,
  isTeamMachineSignIn,
  type FailureRoute,
  isAccountLimit,
} from "../failureCopy";
import { experimentArm } from "../../../experiments/experiment";
import { useExperimentArm } from "../../../experiments/useExperimentArm";
import { forumCallLook } from "./forumCall.experiment";
import { turnErrorCard } from "./turnErrorCard.experiment";
import { capacityWaitLook } from "./capacityWait.experiment";
import { CapacityWaitContext, waitsFor } from "../capacityWait";
import { CapacityWaitCard } from "./CapacityWaitCard";
import { TranscriptDisclosureProvider } from "./transcriptDisclosure";
import { PresentationContext } from "./presentationContextModel";
import { useTurnWaterfall } from "./useTurnWaterfall";
import { groupDisclosureKey, runDisclosureKey, runShape, thoughtIds, runLinks } from "./turnRowsModel";
import { WithFacts } from "../chips/FactsHoverCard";
import { Button } from "../../../ui/Button";
import { releaseFlagOn } from "../../../experiments/releaseFlags";

/// Parts of a closed line after a " · ", failures in the failure red (workedOutcome.ts).
function WorkedParts({ parts }: { parts: readonly WorkedPart[] }) {
  return parts.map((part, index) => (
    <span key={index}>
      {" · "}
      <span className={part.failed ? "cv-tool__failed" : undefined}>{part.text}</span>
    </span>
  ));
}

/// What a finished turn's line says besides its time, by workedLine.experiment.ts's arm (`time`, the
/// default, says nothing more): undefined for a line that keeps today's words.
function workedOutcomeLabel(t: Translate, row: AcpmuxRow, arm: string): ReactNode | undefined {
  const runs = row.workedRuns;
  if (arm === "time" || !runs?.length || row.previous !== undefined || row.durationMs === undefined) return undefined;
  const duration = row.durationMs;
  if (arm === "sentence") {
    const sentence = workedSentence(t, runs);
    if (!sentence) return undefined;
    const [first, ...rest] = sentence.results;
    const tone = (part: WorkedPart) => (part.failed ? "cv-tool__failed" : undefined);
    // The outcome's place in the catalog's sentence ("{work}: {outcome}"), so its red is only its words.
    const marker = "\u0000";
    const [before, after = ""] = first
      ? t("workedLine.sentence", { work: sentence.work, outcome: marker }).split(marker)
      : [sentence.work];
    return (
      <>
        {before}
        {first && <span className={tone(first)}>{first.text}</span>}
        {rest.map((part, index) => (
          <span key={index} className={tone(part)}>
            {t("toolRun.separator") + part.text}
          </span>
        ))}
        {after}
        <span className="cv-worked__work">
          {" · "}
          <span className="cv-worked__label-time">{formatDuration(duration)}</span>
        </span>
      </>
    );
  }
  const outcome = workedOutcome(runs);
  const parts = arm === "counts" ? workedCountParts(t, outcome) : workedOutcomeParts(t, runs);
  if (!parts.length) return undefined;
  const key = turnTimeKey(row);
  return (
    <>
      <TimedLabel text={(time) => t(key, { time })} time={duration} />
      <span className="cv-worked__work">
        <WorkedParts parts={parts} />
      </span>
    </>
  );
}

/// "Worked for 15s" with its time in the line's quieter color (workedLabel's words otherwise).
function WorkedLabel({ row }: { row: AcpmuxRow }) {
  const t = useT();
  // The `header` arm of turnFoldSteered names the work the line holds after its time.
  const runs = row.workedRuns;
  const work = useMemo(() => (runs?.length ? toolRunSummary(t, runs) : undefined), [t, runs]);
  // Settings > Advanced > Experiments > Fold Summary Counts (off by default): the line names what
  // it hides after its time, "· ran 4 commands, edited 2 files", with the runs' "(1 failed)".
  const countsOn = useExperimentSwitch(FOLD_COUNTS_SWITCH);
  const counts = useMemo(
    () => (countsOn && !work && row.durationMs !== undefined ? workedCountsText(t, row) : undefined),
    [countsOn, work, t, row],
  );
  // workedLine.experiment.ts: a line that says what the turn did and how it came out.
  const outcome = workedOutcomeLabel(t, row, experimentArm(workedLine));
  if (outcome) return outcome;
  let label: ReactNode;
  if (row.previous !== undefined || row.durationMs === undefined) label = workedLabel(t, row);
  else {
    const key = turnTimeKey(row);
    // A line that names its runs' work leaves their count to it.
    const after = (work || counts ? "" : workedCallsText(t, row)) + workedMessagesText(t, row);
    label = <TimedLabel text={(time) => t(key, { time }) + after} time={row.durationMs} />;
  }
  // No time, no call count, nothing named (history paged in mid-turn): never an empty line over a
  // bare chevron (asks c-f3b471c5d1, c-3868c53401).
  if (label === "" && !work && !counts) label = t("turn.workedUntimed");
  if (counts && row.previous === undefined)
    return (
      <>
        {label}
        <span className="cv-worked__work">
          {` · ${counts.text}`}
          <FailedCount n={counts.failed} />
        </span>
      </>
    );
  if (!work) return label;
  return (
    <>
      {label}
      {/* A line with no time or count of its own (a fold whose time is unknown) opens on its work: never
          a bare "·" before the first word (Leo, 2026-11-25: "dot on left weird"). */}
      <span className="cv-worked__work">{label ? ` · ${work}` : work}</span>
    </>
  );
}

/// The "Worked for 15s" line; it opens the turn's commentary and tool calls. It says the time alone,
/// as Codex does (Lucas, 2026-11-06): the turn's tokens stay on the running line (WorkingFor.tsx).
/// A turn's end draws no done flash here: Codex has none (Lucas, 2026-11-14).
export function WorkedFor({
  row,
  expanded,
  controls,
  onToggle,
}: {
  row: AcpmuxRow;
  expanded: boolean;
  controls?: string;
  onToggle: () => void;
}) {
  // A failed turn with nothing to fold keeps its time's line, "Failed after 6s", as words alone: no
  // chevron, no toggle, so it never opens to nothing (turns.ts, c-763204aef8).
  if (row.foldEmpty)
    return (
      <div className="cv-worked has-divider" data-alone={row.workedAlone ? "" : undefined} data-empty="">
        <span className="cv-worked__label">
          <WorkedLabel row={row} />
        </span>
      </div>
    );
  return (
    <Button
      bare
      type="button"
      className="cv-worked has-divider is-toggle"
      data-alone={row.workedAlone ? "" : undefined}
      aria-expanded={expanded}
      aria-controls={expanded ? controls : undefined}
      onClick={onToggle}
    >
      <span className="cv-worked__label">
        <WorkedLabel row={row} />
      </span>
      <DisclosureChevron open={expanded} look="worked" />
    </Button>
  );
}

/// One entry of a run: a group, a message or sub-session card, a lone call or a thought. `live`: the entry is the
/// last of the live turn's latest row, so a thought there may still stream. `folded`: the run is
/// finished and draws no summary line of its own, so a group starts closed. `thoughts`: how many
/// thoughts the row's earlier entries hold, so a thought is `${rowId}:thought:<n>` wherever it
/// draws, on its own or inside a group a later call joined it to.
function groupNode(
  group: ToolGroup,
  index: number,
  rowId: string,
  rowAt: number,
  live: boolean,
  folded = false,
  thoughts = 0,
  runLine?: readonly string[],
  foldId?: number,
  onLoadFold?: (fold: number) => Promise<void>,
): ReactNode {
  switch (group.type) {
    case "group":
      return (
        <ToolGroupRow
          key={groupId(group.items) || index}
          kind={group.kind}
          items={group.items}
          folded={folded}
          disclosureKey={groupDisclosureKey(group, index, rowId)!}
          // An edits group keeps its own state: closed, each file's diff one click away, whatever the
          // run's line around it was (it draws inside the opened run's line as its own line too).
          inherits={group.kind === "edits" ? undefined : runLine}
          closedBy={group.kind === "edits" ? undefined : runLine}
          foldId={foldId}
          onLoadFold={onLoadFold}
          thoughtId={(n) => `${rowId}:thought:${thoughts + n}`}
        />
      );
    case "mcp":
      return (
        <McpCallRows
          key={group.items[0]!.tool!.id || index}
          items={group.items}
          disclosureKey={groupDisclosureKey(group, index, rowId)!}
        />
      );
    case "message":
      return (
        <MessageCard
          key={group.item.tool!.id || index}
          item={group.item}
          message={group.message}
          messageAt={group.item.tool!.startedAt ?? rowAt}
        />
      );
    case "dispatch":
      return <DispatchCard key={group.item.tool!.id || index} item={group.item} call={group.call} />;
    case "whoElse":
      return <WhoElseCard key={group.item.tool!.id || index} item={group.item} call={group.call} />;
    case "send":
      return (
        <AcpmuxSendLine
          key={sendKey(group.item.tool!.id, group.send.index) || index}
          tool={group.item.tool!}
          messageAt={rowAt}
          send={group.send}
        />
      );
    case "sendGroup": {
      const key = `sends:${group.entries[0]!.type === "send" ? sendKey(group.items[0]!.tool!.id, group.entries[0]!.send.index) : group.items[0]!.tool!.id}`;
      return (
        <SentMessageGroup key={key} entries={group.entries} disclosureKey={key}>
          {group.entries.map((entry, at) =>
            entry.type === "send" ? (
              <AcpmuxSendLine
                key={sendKey(entry.item.tool!.id, entry.send.index) || at}
                tool={entry.item.tool!}
                messageAt={rowAt}
                send={entry.send}
                grouped
              />
            ) : (
              groupNode(entry, at, rowId, rowAt, false)
            ),
          )}
        </SentMessageGroup>
      );
    }
    case "subsession":
      return (
        <SubsessionCallCard
          key={group.item.tool!.id || index}
          call={group.call}
          tool={group.item.tool!}
          messageAt={rowAt}
        />
      );
    case "subsessionGroup":
      return (
        <SubsessionCallCard
          key={group.items[0]!.tool!.id || index}
          group={group.calls.map((call, i) => ({ call, tool: group.items[i]!.tool! }))}
        />
      );
    case "forum":
      return <ForumCallCard key={group.item.tool!.id || index} item={group.item} call={group.call} look={group.look} />;
    case "agentCall":
      return <AgentCallCard key={group.item.tool!.id || index} call={group.call} tool={group.item.tool!} />;
    case "item":
      // A short interim note folded into the run (turns.ts mergeShortNotes).
      if (group.item.kind === "note")
        return (
          <p key={index} className="cv-tool-note">
            {group.item.text}
          </p>
        );
      return group.item.tool ? (
        <ToolRow key={group.item.tool.id || index} item={group.item} />
      ) : (
        <ThoughtRow
          key={`${rowId}:thought:${thoughts}`}
          id={`${rowId}:thought:${thoughts}`}
          item={group.item}
          streaming={live}
        />
      );
  }
}

export function ToolRows({
  row,
  sessionId,
  onLoadFold,
}: {
  row: AcpmuxRow;
  sessionId?: string;
  onLoadFold?: (fold: number) => Promise<void>;
}) {
  const reveal = useContext(FindReveal);
  // Keep the original transcript for copy/export and reveal discovery calls when Find names them.
  const revealing = reveal && isRevealRow(row, reveal);
  const items = useMemo(() => visibleToolItems(row.items, Boolean(revealing)), [row.items, revealing]);
  // An `agent-forum` shell call draws as a forum card only in the `forum-call-card` experiment; a
  // Settings switch regroups at once.
  const forumLook = useExperimentArm(forumCallLook);
  const groups = useMemo(() => toolGroups(items ?? [], forumLook), [items, forumLook]);
  const foldRun = row.foldRun;
  const stretches = useMemo(() => runStretches({ foldRun }, groups), [foldRun, groups]);
  const thoughts = useMemo(() => thoughtIds(groups), [groups]);
  // The row's groups and runs, in a word: when a new call changes it, the line the reader opened is
  // kept where it is on screen (KeepOpenedLine.tsx).
  const shape = useMemo(() => runShape(stretches), [stretches]);
  const nodes = stretches.map((stretch) => {
    // A stretch's line and its groups' lines take each other's place as calls arrive (one group
    // grows into a run of two kinds; a run loses its line when a call in it runs again): each opens
    // where the reader opened the other, so a line the reader opened never closes on its own.
    const key = runDisclosureKey(stretch, row.id);
    // model.ts estimates the stretch from the same start (toolGroups.ts `stretchStart`).
    const start = stretchStart(row, stretch);
    const drawn =
      !stretch.fold &&
      stretch.groups.map((group, offset) => {
        const at = stretch.from + offset;
        return groupNode(
          group,
          at,
          row.id,
          row.at,
          row.live === true && at === groups.length - 1,
          // A run line open from the start (`runOpen`) opens the groups it holds too.
          start.groupsClosed,
          thoughts[at],
          [key],
          row.foldId,
          onLoadFold,
        );
      });
    if (!stretch.fold) return drawn;
    const links = runLinks(stretch, row.id);
    // Its thoughts' ids, as ToolRunSteps numbers them from the row's earlier thoughts.
    const before = thoughts[stretch.from] ?? 0;
    const runThoughts = stretch.items
      .filter((item) => !item.tool && item.kind !== "note")
      .map((_, at) => `${row.id}:thought:${before + at}`);
    return (
      <ToolRun
        key={key}
        disclosureKey={key}
        inherits={links.inherits}
        passesDown={links.passesDown}
        closedBy={links.closedBy}
        thoughts={runThoughts}
        items={stretch.items}
        defaultOpen={start.lineOpen}
      >
        <ToolRunSteps items={stretch.items} rowId={row.id} thoughtsBefore={thoughts[stretch.from] ?? 0} />
      </ToolRun>
    );
  });
  // Find opens what holds its current match in this row only (chatFind.ts).
  // Ids an MCP call names, to the titles the run's other calls give them ("Read Coordination hub").
  const names = useMemo(() => mcpNames(items), [items]);
  // Leave no child in RowFrame: its empty-row rule removes padding as well as content height.
  if (row.items?.length && !items?.length) return null;
  return (
    <TranscriptDisclosureProvider sessionId={sessionId}>
      <McpNamesContext.Provider value={names}>
        <FindReveal.Provider value={reveal && isRevealRow(row, reveal) ? reveal : undefined}>
          {/* No verb column: each row reads icon, verb, then its subject one space after, as Claude Code
              lists them (Leo, 2026-10-31: "why are these indented for no reason"). */}
          <KeepOpenedLine shape={shape}>{nodes}</KeepOpenedLine>
        </FindReveal.Provider>
      </McpNamesContext.Provider>
    </TranscriptDisclosureProvider>
  );
}

/// The quiet row under an answer, as ChatGPT's: its buttons first, the first glyph's ink on the
/// prose's left edge whatever the turn did (Copy, Fork from here when acpmux serves forks, Pin, Read
/// aloud, More), then the answer's exact time, shown on hover.
/// Leo, 2026-11-02: "this should not be placed in front of the copy/whatever buttons. those buttons
/// should always just be there left aligned". A turn without a "Worked for" line (a Claude turn,
/// #30176; history paged in mid-turn) keeps its time and tokens in the time's tooltip, never in the
/// row. Successful replies offer Send prompt again and model choices through More. Failed replies
/// retain their inline Retry and recovery controls; stopped replies resume from the empty composer.
export function TurnFooter({ row }: { row: AcpmuxRow }) {
  const t = useT();
  const messages = useContext(PresentationContext) === "messages";
  const {
    fork,
    forkSeq,
    forkAny,
    retry,
    retryFailed,
    canSendPromptAgain,
    retryWith,
    reauthenticate,
    cloudSignIn,
    openClaudeCloudSettings,
    apiKeySignIn,
    resume,
    compact,
    route,
    harnessName,
    switchModel,
  } = useContext(TurnActionsContext);
  const text = row.text;
  // The turn's Timeline (TurnWaterfall.tsx): a clock button, closed until the reader opens it.
  const timeline = useTurnWaterfall(row);
  // Copy copies the whole turn, its replies and tool lines (turnCopy.ts), as Claude Code desktop's;
  // a turn of tool calls alone copies their lines and the last call's output, and draws no Read aloud.
  const turnCopy = row.turnCopy;
  const copy = useMemo(() => (turnCopy ? turnCopyText(t, turnCopy) : text), [t, turnCopy, text]);
  const prompt = row.prompt;
  const seq = row.seq;
  const failed = row.status === "failed" || row.status === "error";
  // A turn acpmux holds for capacity and goes on with by itself (its `capacityWait`, hub/
  // capacity_wait.rs) draws one calm wait instead of the failed card, its mark or red footer (RFD
  // model-overload-smoothing §3.8; Leo, 2026-11-24: "fix 529s properly with better designs").
  const capacityWait = useContext(CapacityWaitContext);
  const waitLook =
    failed && !row.recovered && waitsFor(capacityWait, row.turnId) ? experimentArm(capacityWaitLook) : "off";
  const waiting = waitLook !== "off" && capacityWait !== undefined;
  // The turn's time and tokens, for the time's tooltip: "Worked for 13s", then one token count per
  // row (turnTokensModel.ts `replyTimeDetail`). A Stop acpmux had to force (the agent never answered it)
  // says so here only, never in the transcript's text (Leo, 2026-11-03: "idk if it should be showing
  // things like that").
  const forced = row.stopForced ? t("stop.forced") : undefined;
  // No time at the row's end: the Codex app shows none (Lawrence, 2026-11-11 standup: "when I hover,
  // the time shows up on the right, which I don't think is good").
  // A stopped turn says so in one muted word, whoever ended it (stoppedTurn.experiment.ts).
  const stoppedLook = isStopped(row) ? experimentArm(stoppedTurnLook) : "none";
  const stoppedWord = stoppedLook !== "none" && (
    <WithFacts facts={[{ value: forced ?? workedLabel(t, row) }]}>
      {(facts) => (
        <span {...facts} className="cv-turn-stopped">
          {t("turn.stoppedMark")}
        </span>
      )}
    </WithFacts>
  );
  // A failed turn's row says the turn failed (G04): the failed mark after its buttons
  // (failedTurnMark.experiment.ts), so a failed turn with nothing to copy still ends on a row that
  // reads as its end, never a bare line of hover controls. No tooltip: the row carries no time or
  // Worked for (Lawrence and Lucas, 2026-11-11 standup).
  const failedLook = failed && !waiting ? experimentArm(failedTurnMark) : undefined;
  const endMark = failedLook && (
    <span
      className={`cv-turn-end-mark cv-turn-end-mark--failed cv-turn-end-mark--${failedLook}`}
      // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- an icon glyph with a spoken name, not an image file.
      role="img"
      aria-label={t("turn.failedMark")}
    >
      {failedLook === "word" ? (
        t("turn.failedMark")
      ) : failedLook === "cross" ? (
        <Close size={ROW_ICON} />
      ) : (
        <AlertCircle size={ROW_ICON} />
      )}
    </span>
  );
  // A failed turn's Retry (card and footer) asks acpmux's turn retry where the chat has one
  // (turnRetry.ts): one at a time, and a refusal leaves its note on the card.
  const [retrying, setRetrying] = useState(false);
  const [retryNote, setRetryNote] = useState<RetryNote>();
  // The card says Retrying… from the click until the retried attempt reaches the transcript and
  // changes this row (it stops offering Retry, or a new attempt draws below it), and only while this
  // row is still the version that was clicked (cmux#34369). Without it the card came back at once
  // looking untouched, and a retry that failed again as fast (a gateway outage) read as a click that
  // did nothing. The button waits only while the request is in flight (acpmux's answer, or a fallback
  // send until acpmux took it): a second click is acpmux's to refuse (Busy, try again shortly), so a
  // row that never changes cannot leave it stuck. Its label is the click's: the attempt can reach the
  // chat (and change what the row offers) before acpmux answers. A retry acpmux took whose attempt
  // never shows (the link dropped, the agent exited before it ran) says Retrying… for RETRY_HOLD_MS
  // at most (answerHold.ts), then the card is the failed turn it is, with its Retry.
  const [retryAt, setRetryAt] = useState<number>();
  const [retryWentHeld, setRetryWent] = useAnswerHold<true>(RETRY_HOLD_MS);
  const retryWent = retryWentHeld === true;
  const [retryLabel, setRetryLabel] = useState<ErrorRecovery["label"]>("retry");
  const mountedRef = useRef(true);
  const retryingRef = useRef(false);
  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
    };
  }, []);
  const retryProgress = retryAt !== undefined && retryAt === row.version && (retrying || retryWent);
  const runRetry = (run: () => Promise<RetryNote | undefined>, label: ErrorRecovery["label"]) => {
    if (retryingRef.current) return;
    retryingRef.current = true;
    setRetryAt(row.version);
    setRetryWent(undefined);
    setRetryLabel(label);
    setRetrying(true);
    setRetryNote(undefined);
    void run()
      .then(
        (note) => {
          if (!mountedRef.current) return;
          setRetryNote(note);
          setRetryWent(note === undefined ? true : undefined);
        },
        // retry-prompt-ok: the resend the person clicked did not go; another resend is a paid model request.
        () => {
          if (mountedRef.current) setRetryNote("retry.failed");
        },
      )
      .finally(() => {
        retryingRef.current = false;
        if (mountedRef.current) setRetrying(false);
      });
  };
  // acpmux's retry needs no prompt: an attempt it sent (a hidden prompt row) that failed again
  // still offers Retry. Without it, Retry sends the turn's prompt again, so it needs one.
  const onFailedRetry = () => {
    if (!failed || retrying) return;
    if (retryFailed && row.retryable) {
      runRetry(() => retryFailed(row.retryRowId, prompt), row.continuable ? "continue" : "retry");
      return;
    }
    if (retry && prompt !== undefined && row.retryRowId) {
      // A chat without acpmux's retry sends the prompt again; a send that did not go says so.
      const rowId = row.retryRowId;
      // retry-prompt-ok: sends the prompt again, a paid model request.
      runRetry(async () => ((await retry(rowId, prompt)) === false ? "retry.failed" : undefined), "retry");
    }
  };
  const menuRetry =
    canSendPromptAgain === true &&
    !failed &&
    (row.status === undefined || row.status === "completed" || isStopped(row)) &&
    offersRetry(row) &&
    !isEmptyFooter(row);
  const hasFooterRetry =
    failed && Boolean((retryFailed && row.retryable) || (retry && prompt !== undefined && row.retryRowId));
  // retry-prompt-ok: the turn's Retry sends the prompt again, a paid model request (and may change files again).
  const retryTitle = row.changedFiles ? t("turn.retryChangedFiles") : t("turn.retryLabel");
  const retryModels = failed && prompt && retry && retryWith && retryWith.models.length > 1 ? retryWith : undefined;
  // The card's lead (errorRecovery.ts): Continue when the turn had done work, Retry when nothing
  // ran; it shares the footer Retry's one-at-a-time state and refusal note. A sign-in failure's comes
  // only after its Sign in again, so only the card offers it (signInRetry), never the native command.
  // A failure copied from before a cross-harness fork or failover keeps the harness that ran it,
  // and does not offer the new harness's own sign-in actions.
  const turnRoute = failureRouteForTurn(route, row.harness, harnessName);
  const sameHarness = !row.harness || !route?.harness || row.harness === route.harness;
  const turnReauthenticate = sameHarness ? reauthenticate : undefined;
  const turnCloudSignIn = sameHarness ? cloudSignIn : undefined;
  const turnOpenClaudeCloudSettings = sameHarness ? openClaudeCloudSettings : undefined;
  const turnApiKeySignIn = sameHarness ? apiKeySignIn : undefined;
  const goOnRecovery = failed ? errorRecovery(row, turnRoute, { resume, retry, retryFailed }) : undefined;
  const recoverToken = cloudClaudeTokenRejected(row.error, turnRoute, row.errorCode)
    ? turnOpenClaudeCloudSettings
    : undefined;
  const recovery =
    goOnRecovery ??
    (failed
      ? signInRetry(row, turnRoute, { retryFailed, reauthenticate: recoverToken ?? turnReauthenticate })
      : undefined);
  const goOn =
    recovery &&
    (() => {
      if (retrying) return;
      runRetry(recovery.run, recovery.label);
    });
  // A failed turn's card goes once the chat went on and the agent answered after it (turns.ts
  // `markRecovered`), or once the person closed it with its × (cmux#48434). The footer's own Retry
  // stays for the turn that is still the chat's last.
  const chat = useContext(SteerChatContext);
  const dismissed = useFailureDismissed(chat, row.id);
  const showsCard = failed && !waiting && !row.recovered && !dismissed;
  const promptOnly = row.toolCount === 0 && !text && !copy && !row.turnWork?.length && !row.changedFiles;
  // The failed footer's always-shown line belongs to a failure still live: its card shows, or its
  // Retry does. Once the card expired or closed and no Retry is left, the row is the turn's history,
  // hover-only like any other (an expired one that gave no answer takes no line, turns.ts
  // isEmptyFooter), so no Fork stands alone at rest where the error was (Leo, 2026-12-01,
  // ask-0242614a7c: "these errant fork buttons need to go").
  const liveFailure = failed && !waiting && (showsCard || hasFooterRetry || Boolean(retryModels));
  const emptyFooter = !liveFailure && isEmptyFooter(row.resumable ? { ...row, resumable: undefined } : row);
  const actionsRef = useRef<HTMLDivElement>(null);
  // Mirror empty-footer state onto the row article so conversation.css does not need
  // `article.acpmux-row.acpmux-turnSummary:has(.cv-turn-actions--empty)`.
  useLayoutEffect(() => {
    const article = actionsRef.current?.closest<HTMLElement>("article.acpmux-row");
    if (!article) return;
    if (emptyFooter) article.setAttribute("data-empty-footer", "");
    else article.removeAttribute("data-empty-footer");
    return () => {
      article.removeAttribute("data-empty-footer");
    };
  }, [emptyFooter]);
  if (!failed && promptOnly && !stoppedWord) return null;
  // A failed turn that said nothing, whose card went (the chat went on, or its × closed it) and that
  // offers no Retry, is that turn ended without an answer: no row, not a lone Fork glyph held open in
  // its own line (Leo, 2026-11-30, ask-8789813421: "EITHER KEEP THE RENDER OR REMOVE THE SPACE IT AND
  // ITS ICONS WOULDVE TAKEN UP").
  if (
    failed &&
    promptOnly &&
    !stoppedWord &&
    !showsCard &&
    !waiting &&
    !hasFooterRetry &&
    !retryModels &&
    !row.githubConnect
  )
    return null;
  // A failure reads as the turn's answer does: its own block above the footer row, never squeezed
  // into it (Codex, Claude desktop). The row is one quiet line under the answer's left edge; it
  // shows on hover or keyboard focus, and always for a failed turn (VirtualTranscript marks the
  // turn the reader points at, from its answer to its footer).
  return (
    <>
      {waiting && capacityWait && <CapacityWaitCard wait={capacityWait} look={waitLook} />}
      {showsCard && (
        <TurnFailure
          onDismiss={() => dismissFailure(chat, row.id)}
          message={row.error}
          code={row.errorCode}
          route={turnRoute}
          switchModel={switchModel}
          compact={compact}
          reauthenticate={turnReauthenticate}
          cloudSignIn={turnCloudSignIn}
          openClaudeCloudSettings={turnOpenClaudeCloudSettings}
          apiKeySignIn={turnApiKeySignIn}
          retryRowId={row.retryRowId}
          prompt={prompt}
          retry={hasFooterRetry ? onFailedRetry : undefined}
          goOn={goOn}
          goOnLabel={recovery?.label}
          retrying={retrying}
          retryProgress={retryProgress}
          retryLabel={retryLabel}
          failedAgain={row.failedAgain === true}
          retryNote={retryNote}
        />
      )}
      {row.githubConnect && (
        <GitHubConnectCard need={row.githubConnect} phaseKey={`${row.id}:${row.githubConnect.callId}`} />
      )}
      <div
        ref={actionsRef}
        className={
          liveFailure
            ? "cv-turn-actions cv-turn-actions--failed"
            : emptyFooter
              ? "cv-turn-actions cv-turn-actions--empty"
              : waiting
                ? "cv-turn-actions cv-turn-actions--waiting"
                : "cv-turn-actions"
        }
      >
        <MessageFooterRow className="cv-turn-footer-row">
          <span className="cv-turn-action-group">
            {!messages && copy && <MessageCopy text={copy} />}
            {(hasFooterRetry || retryModels) && (
              // Retry and its model switch read as one split control: Retry's square, then a narrow
              // chevron tight against it (conversation.css .cv-turn-retry).
              <span className="cv-turn-retry">
                {hasFooterRetry && (
                  <Button
                    bare
                    type="button"
                    className="cv-iconbtn cv-iconbtn--compact"
                    // retry-prompt-ok: sends the turn's prompt again, a paid model request.
                    aria-label={t("turn.retry")}
                    title={retryTitle}
                    disabled={retrying}
                    onClick={onFailedRetry}
                  >
                    <Retry size={ROW_ICON} />
                  </Button>
                )}
                {retryModels && prompt !== undefined && (
                  <RetryModelMenu
                    retryWith={retryModels}
                    onPick={(model) => retryModels.retry(row.retryRowId ?? "", prompt, model)}
                  />
                )}
              </span>
            )}
            {!messages &&
              fork &&
              seq !== undefined &&
              (forkAny || seq === forkSeq ? (
                <ForkButton throughSeq={seq} onFork={() => forkWithFeedback(seq, () => fork(seq))} />
              ) : (
                <ForkButton onFork={() => undefined} unavailable={t("turn.forkLatestOnly")} />
              ))}
            {!messages && <PinButton rowId={row.id} />}
            {!messages && timeline.toggle}
            {!messages && text && <ReadAloudButton id={row.id} text={text} />}
            {!messages && text && <RowReplyButton text={text} />}
            {!messages && ((text && row.answerId) || menuRetry) && <MessageMore rowId={row.answerId ?? row.id} />}
          </span>
          {stoppedLook === "word" && stoppedWord}
          {stoppedLook === "trailing" && stoppedWord}
          {/* The reply's age after its buttons ("4 minutes ago", the exact time on its tooltip), shown
              with the row while the pointer is on the turn, as Claude's (Leo, 2026-11-22: "you hover
              and you get the timing ... and we already have logic for the timing"). */}
          {!messages && !failed && <ReplyTime at={row.at} />}
          {!messages && endMark}
        </MessageFooterRow>
      </div>
      {!messages && timeline.panel}
    </>
  );
}

/// A failed turn's card (cx-w10a; Leo 2026-10-22: "we need to have prettier errors"): the cause in
/// one human line, naming the harness and the proxy or endpoint when the error names one, never a
/// generic "sign-in expired" and never the agent's raw words; the way out first (Retry, or Switch
/// model for capacity, key and proxy failures; Sign in again for a sign-in failure, with Retry and
/// Switch model after it; Compact for a chat that outgrew its context window, with Retry after it); Details opens the agent's own message with Copy error. Its surface is the
/// `turn-error-card` experiment's arm (turnErrorCard.experiment.ts).
function TurnFailure({
  onDismiss,
  message,
  code,
  route,
  switchModel,
  compact,
  reauthenticate,
  cloudSignIn,
  openClaudeCloudSettings,
  apiKeySignIn,
  retryRowId,
  prompt,
  retry: _retry,
  goOn,
  goOnLabel,
  retrying = false,
  retryProgress = false,
  retryLabel = "retry",
  failedAgain = false,
  retryNote,
}: {
  /// Closes the card for good (dismissedFailures.ts); the turn's footer stays.
  onDismiss?: () => void;
  message: string | undefined;
  code?: string;
  route?: FailureRoute;
  switchModel?: () => void;
  compact?: () => Promise<void>;
  /// Runs the chat harness's login (only the CLI's own login, or an unexplained 401 on a direct
  /// route, asks to sign in; cx-w10a).
  reauthenticate?: () => void;
  /// A Cloud chat's own sign-in on its machine (cloudAgentLogin.ts, CloudSignIn.tsx).
  cloudSignIn?: CloudSignInActions;
  openClaudeCloudSettings?: () => void;
  /// A chat here whose built-in Claude Code or Codex is not signed in: Use an API key
  /// (cloudAgentLogin.ts `localApiKeyLogin`).
  apiKeySignIn?: CloudSignInActions;
  /// The failed prompt's row and text, which the Cloud sign-in sends again once signed in.
  retryRowId?: string;
  prompt?: string;
  /// Sends the prompt again.
  retry?: () => void;
  /// The way on (errorRecovery.ts): Continue or Retry, the card's lead and its Return.
  goOn?: () => void;
  /// What the lead says: Continue when the turn had done work, Retry when nothing ran.
  goOnLabel?: ErrorRecovery["label"];
  /// A Continue or Retry is in flight: its button waits, and the note says Retrying….
  retrying?: boolean;
  /// The note says Retrying… (or Continuing…): from the click, while this row is still the version
  /// that was clicked and the retry is in flight or acpmux took it (cmux#34369).
  retryProgress?: boolean;
  /// What the click under way was: the note says Continuing… or Retrying….
  retryLabel?: ErrorRecovery["label"];
  /// This turn was a retry of a failed one and failed too (turns.ts `failedAgain`).
  failedAgain?: boolean;
  /// Why acpmux refused the last Continue or Retry (turnRetry.ts), shown beside the actions.
  retryNote?: RetryNote;
}) {
  const t = useT();
  const { access } = useContext(TurnActionsContext);
  const sends = useContext(FailedSendsContext);
  // One click sends one /compact: the button stays disabled until that send settles.
  const [compacting, setCompacting] = useState(false);
  const compactMountedRef = useRef(true);
  const compactingRef = useRef(false);
  useEffect(() => {
    compactMountedRef.current = true;
    return () => {
      compactMountedRef.current = false;
    };
  }, []);
  const kind = failureKind(message, route, code);
  const sentence = failureCopy(t, message, route, code);
  const arm = experimentArm(turnErrorCard);
  const recovery = failureRecovery(kind);
  // A sign-in failure offers it too: the picker moves the chat to a route that is signed in (cx-gz0dz).
  const offersSwitch =
    switchModel &&
    [
      "rate-limited",
      "gateway-stalled",
      "usage-limit",
      "account-disabled",
      "unreachable",
      "invalid-key",
      "proxy-auth",
      "subscription-login",
      "auth",
      "needs-credits",
      "team-cap",
      "no-credit",
      "cloud-auth-expired",
    ].includes(kind);
  // The cmux model router refused the turn: no paid plan and no credits, or credits that do not cover
  // the call (accessOffer.ts; Leo 2026-10-26: "we offer them to add credits or add their own api key").
  // A paid plan lifts both, so Add Credits… leads as the card's one filled button.
  // No Add Credits… while pricing is off by release flag: the card says why the turn was refused.
  const accessOffer = kind === "needs-credits" && releaseFlagOn("pricingRelease") ? access : undefined;
  const accessLeads = accessOffer !== undefined;
  const accessButtons = accessOffer && (
    <Button bare type="button" className="cv-turn-auth-action cv-turn-error__primary" onClick={accessOffer.addCredits}>
      {t("access.addCredits")}
    </Button>
  );
  // An expired login leads with Sign in again, and Continue or Retry follows it for once the login
  // is done. Where the chat has no login to run (a Cloud chat, a harness that names none), the card
  // is as it was: Switch model, and no Retry, which would fail the same way.
  const renewClaude = cloudClaudeTokenRejected(message, route, code) ? openClaudeCloudSettings : undefined;
  const signInFirst = !renewClaude && recovery === "sign-in" && reauthenticate !== undefined;
  // A Cloud chat's agent signs in on its own machine (Leo 2026-11-01, on the one-click sign-in:
  // "yes those are important"): Sign in to Claude or Codex leads the card, Use an API key beside it,
  // and Switch model follows them outlined.
  // A team Cloud machine takes no personal login (isTeamMachineSignIn): Switch model leads, and the
  // card keeps only Use an API key of the sign-in, never Sign in to Claude, which would dead-end.
  const teamMachine = isTeamMachineSignIn(kind, route);
  const cloudSignInLeads =
    !renewClaude && recovery === "sign-in" && cloudSignIn !== undefined && !signInFirst && !teamMachine;
  // A chat here whose built-in Claude Code or Codex is not signed in (Leo 2026-10-26: "if user picks a
  // model they don't have api key, we offer them to add credits or add their own api key"): Use an API
  // key follows Sign in again, outlined; the key goes where the agent's own CLI reads it.
  const localKey = recovery === "sign-in" && cloudSignIn === undefined ? apiKeySignIn : undefined;
  // The folder's trust holds this turn (its question open, or Not now): Trust folder answers it here, as a failed
  // send's card does (PromptDelivery.tsx), where the folder is not trusted and this pane may answer for it.
  const trustFix = kind === "trust-pending" || kind === "trust-untrusted" ? sends?.trustFolder : undefined;
  // A team Cloud machine whose team has no account for the agent: the agent's own API key on the machine goes on
  // now (CloudSignIn's Use an API key, as a team machine's sign-in offers); the team's account stays the card's words.
  const teamAccountKey = kind === "no-team-account" && route?.hostKind === "cloud" ? cloudSignIn : undefined;
  // Continue or Retry is the way out, or the second one after Switch model for a key or proxy
  // failure, or after Sign in again; never for trust (errorRecovery.ts).
  const offersRetry = goOn !== undefined && (recovery !== "sign-in" || signInFirst || !!renewClaude);
  // A chat that outgrew its context window fails the same way on Retry until it is compacted, so
  // Compact leads and Retry follows it; a harness without /compact keeps Retry alone.
  const compactFirst = recovery === "compact" && compact !== undefined;
  // The way out goes first and reads as the card's one filled button.
  // Sign in again leads whenever the chat has a login to run, with or without a Retry beside it.
  // A server or connection that could not be reached is not the model's fault (Leo 2026-11-03, on a
  // card that led with Switch model: "this ui is pretty awkward looking"): Retry leads it, the same
  // acpmux turn retry whose attempts the live line counts (Thinking.tsx, "Can't reach the model ·
  // retrying"), and Switch model only ever follows, outlined. Where the card has no Retry (an
  // earlier turn, or one a retry already went on from) it keeps Switch model outlined, never filled.
  const connectionFailure = kind === "unreachable";
  const switchFirst =
    offersSwitch &&
    !connectionFailure &&
    !signInFirst &&
    !renewClaude &&
    !cloudSignInLeads &&
    (recovery === "switch-model" || !offersRetry);
  // The agent's account is out of usage or turned off (cmux#55066): Use another agent leads, and
  // Sign in with another account follows it, outlined: the agent's own login here, its sign-in on
  // the machine for a Cloud chat (only Use an API key on a team machine, which takes no personal login).
  const accountLimit = isAccountLimit(kind);
  const otherAccount = accountLimit ? cloudSignIn : undefined;
  const otherAccountKeyOnly = route?.hostKind === "cloud" && route.teamMachine === true;
  const otherAccountHere = accountLimit && otherAccount === undefined ? reauthenticate : undefined;
  const switchButton = offersSwitch && (
    <Button
      bare
      type="button"
      className={`cv-turn-auth-action${switchFirst && !accessLeads ? " cv-turn-error__primary" : ""}`}
      onClick={switchModel}
    >
      {accountLimit ? t("turn.failure.useAnotherAgent") : t("turn.failure.switchModel")}
    </Button>
  );
  return (
    <div className={`cv-turn-note cv-turn-error cv-turn-error--${arm}`} data-failure-kind={kind}>
      <span className="cv-turn-error__cause">
        {arm !== "note" && <AlertCircle size={arm === "card" ? 16 : 14} className="cv-turn-error__icon" />}
        <span className="text-fg">{sentence}</span>
      </span>
      <span className="cv-turn-error__actions">
        {trustFix && (
          <Button bare type="button" className="cv-turn-auth-action cv-turn-error__primary" onClick={trustFix}>
            {t("trust.trustFolder")}
          </Button>
        )}
        {teamAccountKey && <CloudSignIn signIn={teamAccountKey} rowId={retryRowId} prompt={prompt} keyOnly />}
        {renewClaude && (
          <Button bare type="button" className="cv-turn-auth-action cv-turn-error__primary" onClick={renewClaude}>
            {t("turn.action.claudeCloudSetup")}
          </Button>
        )}
        {accessButtons}
        {switchFirst && switchButton}
        {otherAccountHere && (
          <Button bare type="button" className="cv-turn-auth-action" onClick={otherAccountHere}>
            {t("turn.failure.signInAnotherAccount")}
          </Button>
        )}
        {otherAccount && (
          <CloudSignIn
            signIn={otherAccount}
            rowId={retryRowId}
            prompt={prompt}
            keyOnly={otherAccountKeyOnly}
            another
            gateway={offersGateway(message)}
          />
        )}
        {compactFirst && (
          <Button
            bare
            type="button"
            className="cv-turn-auth-action cv-turn-error__primary"
            disabled={compacting}
            onClick={() => {
              if (compacting || compactingRef.current) return;
              compactingRef.current = true;
              setCompacting(true);
              void compact()
                .catch(() => {})
                .finally(() => {
                  compactingRef.current = false;
                  if (compactMountedRef.current) setCompacting(false);
                });
            }}
          >
            {t("context.compact")}
          </Button>
        )}
        {(cloudSignInLeads || (teamMachine && cloudSignIn)) && (
          <CloudSignIn
            signIn={cloudSignIn}
            rowId={retryRowId}
            prompt={prompt}
            keyOnly={teamMachine}
            gateway={offersGateway(message)}
          />
        )}
        {signInFirst && (
          <Button bare type="button" className="cv-turn-auth-action cv-turn-error__primary" onClick={reauthenticate}>
            {/* retry-prompt-ok: a sign-in the person does. */}
            {t("turn.signInAgain")}
          </Button>
        )}
        {localKey && <CloudSignIn signIn={localKey} rowId={retryRowId} prompt={prompt} keyOnly />}
        {offersRetry && (
          <Button
            bare
            type="button"
            className={`cv-turn-auth-action${switchFirst || accessLeads || compactFirst || signInFirst || renewClaude ? "" : " cv-turn-error__primary"}`}
            // The card's first stop in the tab order, so Return on the focused card goes on.
            aria-keyshortcuts="Enter"
            disabled={retrying}
            onClick={goOn}
          >
            {/* retry-prompt-ok: sends the failed turn again, a paid model request. */}
            {goOnLabel === "continue" ? t("turn.continue") : t("turn.retry")}
          </Button>
        )}
        {!switchFirst && switchButton}
        {retryNote ? (
          <output className="cv-turn-error__note text-detail text-dim">{t(retryNote)}</output>
        ) : retryProgress ? (
          // The click went (cmux#34369): said from the click until the retried attempt shows.
          <output className="cv-turn-error__note text-detail text-dim">
            {t(retryLabel === "continue" ? "turn.continuing" : "turn.retrying")}
          </output>
        ) : (
          // A retried attempt that failed too says so, so the new card is not read as the old one.
          failedAgain && <output className="cv-turn-error__note text-detail text-dim">{t("turn.failedAgain")}</output>
        )}
        {message && <ErrorDetails text={message} />}
      </span>
      {onDismiss && (
        <Button
          bare
          type="button"
          className="cv-iconbtn cv-iconbtn--compact cv-turn-error__dismiss text-dim"
          aria-label={t("toast.dismiss")}
          title={t("toast.dismiss")}
          onClick={onDismiss}
        >
          <Close size={14} />
        </Button>
      )}
    </div>
  );
}
