// The Background tasks panel (Leo, 2026-10-29: "i like these tasks i like the order that things split
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
// on the right i want that in cmux next"), Claude Desktop's panel of the same name in our colours,
// glass and type. It docks in the chat's right column, under the side panel when one is open
// (App.tsx, backgroundTasks.css), so it splits below what is already on the right.
//
// Top to bottom: the head (Background tasks, then Expand and Close; none at all as a tab of its own,
// which already names it; Clear finished is a text button on the Finished heading's hover); then one
// list under "Running" and "Finished", one row per agent or command, as Session Info lists rows
// (Lucas, 2026-11-28, the list lab in outputs/2026-11-28-background-tasks-page): its glyph, its
// title, its time. Every row keeps one grid: the glyph's gutter, the title's column, and
// the time ending on the row's right padding; under Running a slot after the time holds Stop. A
// command opens in place on that grid (its command, its output, how it exited); an agent opens its
// transcript (what it ran inside a nested workflow, which the transcript cannot open, stays listed
// under it); a group that opens nothing (a workflow) folds its tasks open under it.
//
// Opening an agent or a task drills into that agent's transcript in place (SubagentTranscript.tsx),
// with a back chevron (an agent opened from a transcript stacks, and Back steps out one at a time),
// and draws on the click: the transcript is the subagent's view acpmux already
// streamed into the chat's snapshot (`subagentViews`), so nothing waits on the daemon (Leo,
// 2026-10-29: "i also like the way it just loads in the subagent stuff instantly :("). The list
// stays mounted under it, so Back returns to it as it was: scrolled, folded and opened the same.
//
// A Claude workflow's agent is the one transcript that is not in the snapshot: it is read from the
// run's folder through acpmux (summary/useWorkflowTranscript.ts, the reader the app's workflow pane
// uses). Its drill-in draws on the click as well, empty until the first page lands (no loading words,
// Leo, 2026-11-27), then the agent's rows; its progress refreshes it while it is open, and closing it
// disposes the reader. Workflow agents open only where the app reads workflows (Labs), as elsewhere.
//
// What runs draws no running symbol (no spinner, no pulsing dot), only its ticking time and its
// filled square Stop, as Claude Desktop's panel reads (Leo, 2026-11-03: "do we really need a
// running symbol vs just having the time and a square stop button?"). Its one clock ticks each
// second only while something runs and the pane shows (SubagentGroup.tsx `useNow`), and stops
// with the panel.
import { Button } from "../../../ui/Button";
import { useSplitOpenResize } from "../../../ui/SplitEdge";
import {
  createContext,
  Fragment,
  useCallback,
  useContext,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
  memo,
  type RefObject,
} from "react";
import { formatDuration, spanDuration } from "../conversation/turns";
import { Bot, Check, ChevronLeft, Close, Copy, Expand, TerminalSquare } from "../conversation/icons";
import { copyTextResult } from "../conversation/clipboard";
import { COPIED_MS } from "../conversation/copyButtonModel";
import { useLiveBackgroundTaskOutput } from "../conversation/backgroundTaskOutput";
import { ShellBlock, ShellCommand } from "../conversation/ShellBlock";
import { useFold } from "../conversation/fold";
import { stripAnsi } from "../conversation/toolOutputModel";
import { useT, type Translate } from "../i18n";
import { Icon } from "../icons/Icon";
import type { AcpmuxRow } from "../model";
import { useNow } from "../subagents/subagentGroupModel";
import { useOwnLog, type OwnLogChat, type ReadOwnLog } from "../subagents/subagentOwnLog";
import type { WorkflowAgent } from "../summary/workflow";
import type { TranscriptRead } from "../summary/workflowTranscript";
import {
  shouldPullSubagentTranscript,
  useSubagentTranscript,
  useWorkflowTranscript,
} from "../summary/useWorkflowTranscript";
import type { Subagent } from "../subagents/subagent";
import {
  anyRunning,
  isLive,
  finishedGroupIds,
  type BackgroundGroup,
  type BackgroundState,
  type BackgroundTask,
  type StopTarget,
} from "./backgroundTasks";
import { BackgroundTaskOutputView } from "./BackgroundTaskOutputView";
import { FOCUS_FRESH_MS, matchesBackgroundFocus, type BackgroundFocus } from "./openBackgroundTasks";
import { SubagentTranscript } from "./SubagentTranscript";
import { NestedAgents } from "./subagentTranscriptModel";
import "./backgroundTasks.css";
import {
  FINISHED_PAGE,
  type PanelSection,
  panelSections,
  FINISHED_LOAD_MORE_THRESHOLD,
  FINISHED_ROW_PX,
  finishedWindowRange,
} from "./backgroundTasksPanelModel";
import { Clock } from "../../../ui/Typography";

/// Whether this chat's subagents stop on their own (Claude Code's do; App.tsx `stopsSubagents`): a
/// subagent's row shows no stop button where it would do nothing (never a dead click).
const StopsAgents = createContext(true);

/// How a workflow agent's transcript is read (App.tsx `readWorkflowAgent`); unset, a workflow's
/// agents are listed but open nothing.
export type WorkflowReads = { sessionId?: string; chat: string; connection: string; read: TranscriptRead };
const Workflows = createContext<WorkflowReads | undefined>(undefined);

/// Whether the host reads a command's output (a chat on this Mac, App.tsx `canReadTail`); without it
/// a command's card shows its command alone.
const ReadsOutput = createContext(true);

/// How a subagent's own records are read (App.tsx `readSubagentLog`) when the snapshot's view of it
/// holds none of its rows, or it finished and the view may hold only its end: the drill-in then
/// draws them, as the subagent's pane does (subagents/subagentOwnLog.ts `needsOwnLog`).
export type OwnLogReads = {
  chat: OwnLogChat;
  read: ReadOwnLog;
  connected: boolean;
  /// On-demand `_acpmux/subagent_transcript` readback for harnesses whose child steps are not
  /// streamed into the chat log (Antigravity `invoke_subagent` children).
  readTranscript?: TranscriptRead;
  connection?: string;
};
const NO_READ: ReadOwnLog = () => Promise.resolve([]);

/// `agentId` is a subagent's id, or for a workflow's agent (`workflow`) its workflow pane id.
export type Drill = { agentId: string; rowId?: string; workflow?: boolean };

export function BackgroundTasksPanel({
  groups,
  loading = false,
  views,
  expanded = false,
  initialDrill,
  focus,
  stopsAgents = true,
  readsOutput = true,
  workflow,
  ownLog,
  onStop,
  onClearFinished,
  onExpand,
  onClose,
  omittedFinished = 0,
  hasMoreFinished = false,
  loadingMoreFinished = false,
  onLoadMoreFinished,
  onOpenSession,
  onOpenCommand,
}: {
  groups: readonly BackgroundGroup[];
  /// The chat's subagent list has not answered yet: an empty list says it loads, not that nothing runs.
  loading?: boolean;
  /// The subagents' own rows (the snapshot's `subagentViews`), which a drill-in draws from.
  views?: Record<string, AcpmuxRow[]>;
  /// The panel takes the whole right column (Expand); the side panel above it rests.
  expanded?: boolean;
  /// A gallery or a test opens on a transcript.
  initialDrill?: Drill;
  /// The latest request to open on one of the chat's background commands (openBackgroundTasks.ts):
  /// each new one opens directly into the Background Task Output view for that command. One already
  /// old when the panel first draws is history.
  focus?: Pick<BackgroundFocus, "toolCallId" | "processId" | "taskId" | "at">;
  stopsAgents?: boolean;
  /// The host reads a command's output (BackgroundTaskOutputContext); off, its card shows the command.
  readsOutput?: boolean;
  /// Reads a workflow agent's transcript; unset (Labs off), a workflow's agents open nothing.
  workflow?: WorkflowReads;
  /// Reads a subagent's own records for a drill-in the snapshot's view cannot fill; unset, the
  /// drill-in draws the view alone.
  ownLog?: OwnLogReads;
  onStop?(target: StopTarget): Promise<unknown>;
  onClearFinished(ids: string[]): void;
  /// Unset (the panel is a tab of its own, backgroundPane.ts), no Expand button.
  onExpand?(): void;
  /// Unset (its own tab, which the tab's own close closes), no Close button and Escape closes nothing.
  onClose?(): void;
  /// A started chat's row opens that chat; unset leaves it plain text.
  onOpenSession?(sessionId: string): void;
  /// Finished commands remaining on the daemon outside the loaded pages, added to the Finished count.
  omittedFinished?: number;
  /// Whether additional finished pages can be fetched progressively on scroll.
  hasMoreFinished?: boolean;
  /// Whether a finished-page fetch is currently in flight.
  loadingMoreFinished?: boolean;
  /// Requests the next newest-first page of finished commands when scrolling near the loaded tail.
  onLoadMoreFinished?(): void;
  /// A command's row opens its terminal; unset leaves it plain text.
  onOpenCommand?(task: BackgroundTask): void;
}) {
  const t = useT();
  // Docked in the chat's right column (it can be closed), opening narrows the chat and its composer,
  // and closing widens them again: a split's resize (schemas/layout-motion/contract.json `resize`), one
  // move of each box, as the side panel's (ArtifactPanel.tsx). Its own tab narrows nothing.
  useSplitOpenResize(onClose ? "background tasks" : undefined);
  const live = anyRunning(groups);
  const now = useNow(live);
  // The drill-ins, deepest last: an agent opened from another's transcript stacks on it, and Back
  // steps out one at a time, to the list last.
  const [stack, setStack] = useState<Drill[]>(() => (initialDrill ? [initialDrill] : []));
  // Workflows turned off (Labs) while a workflow agent's transcript shows: there is nothing to read
  // it with, so the panel steps back out of it rather than show a blank pane.
  if (!workflow && stack.some((entry) => entry.workflow)) setStack(stack.filter((entry) => !entry.workflow));
  // The request the panel acts on, and the latest one it has seen.
  const [target, setTarget] = useState(() => (focus && Date.now() - focus.at < FOCUS_FRESH_MS ? focus : undefined));
  const [commandDrill, setCommandDrill] = useState<
    Pick<BackgroundFocus, "toolCallId" | "processId" | "taskId"> | undefined
  >(() => (focus && Date.now() - focus.at < FOCUS_FRESH_MS ? focus : undefined));
  const [seenFocus, setSeenFocus] = useState(focus?.at);
  if (focus && focus.at !== seenFocus) {
    setSeenFocus(focus.at);
    setTarget(focus);
    setCommandDrill(focus);
    if (stack.length > 0) setStack([]);
  }
  const drill = stack.at(-1);
  const drilledCommand = useMemo(
    () => (commandDrill ? commandOf(groups, commandDrill) : undefined),
    [groups, commandDrill],
  );
  const showingCommand = commandDrill !== undefined && drilledCommand !== undefined;
  const list = useRef<HTMLDivElement>(null);
  const listScroll = useRef(0);
  // The list stays mounted (hidden) under a transcript or output view, so its open groups, folds
  // and Show more stay as they were; Back puts its scroll where it was before the paint.
  useLayoutEffect(() => {
    if (!drill && !showingCommand && list.current) list.current.scrollTop = listScroll.current;
  }, [drill, showingCommand]);
  const open = (next: Drill) => {
    if (!drill && !showingCommand) listScroll.current = list.current?.scrollTop ?? 0;
    setCommandDrill(undefined);
    setStack((now) => [...now, next]);
  };
  const inspectCommand = (task: BackgroundTask) => {
    if (!drill && !showingCommand) listScroll.current = list.current?.scrollTop ?? 0;
    if (stack.length > 0) setStack([]);
    setCommandDrill({ taskId: task.id, toolCallId: task.toolCallId, processId: task.processId });
  };
  const closeCommand = () => {
    setCommandDrill(undefined);
    setTarget(undefined);
  };
  const back = () => {
    if (showingCommand) return closeCommand();
    setStack((now) => now.slice(0, -1));
  };
  const nested = {
    open: (agentId: string) => open({ agentId }),
    stop: (agentId: string, name: string) => (
      <StopSlot target={{ kind: "agent", id: agentId }} name={name} onStop={onStop} />
    ),
  };
  const finished = useMemo(() => finishedGroupIds(groups), [groups]);
  const sections = useMemo(() => panelSections(groups, omittedFinished), [groups, omittedFinished]);
  const drilled = drill && agentOf(groups, drill.agentId);
  // A subagent's drill-in: the snapshot's view of it, else (or, once it finished, when fuller) its
  // own records, the rule its pane follows (Leo, 2026-11-12: "NO MESSAGES DISPLAYED?").
  const drillAgent = drill && !drill.workflow ? drill.agentId : undefined;
  const viewRows = drillAgent ? views?.[drillAgent] : undefined;
  const drillRunning = drilled?.state === "running";
  const drillPullsTranscript = shouldPullSubagentTranscript({
    paneId: drillAgent,
    canPullTranscript: Boolean(ownLog?.readTranscript && ownLog?.chat.session),
    kind: drilled?.subagent?.kind,
    agentId: drilled?.transcriptAgentId,
  });
  const own = useOwnLog(
    ownLog && drillAgent && !drillPullsTranscript && (!viewRows?.length || !drillRunning) ? drillAgent : undefined,
    ownLog?.chat ?? {},
    ownLog?.read ?? NO_READ,
    ownLog?.connected ?? false,
  );
  const ownRows = drillAgent ? own.log?.views[drillAgent] : undefined;
  const drillRows =
    viewRows?.length && (drillRunning || (ownRows?.length ?? 0) <= viewRows.length) ? viewRows : (ownRows ?? []);
  const commandDuration = drilledCommand
    ? time(t, drilledCommand.startedAt, drilledCommand.endedAt, now, drilledCommand.state === "running")
    : undefined;
  const commandStateLabel = drilledCommand ? t(TASK_STATE_LABEL[drilledCommand.state]) : undefined;
  const commandFacts =
    commandStateLabel && commandDuration
      ? `${commandStateLabel} · ${commandDuration}`
      : (commandDuration ?? commandStateLabel);
  const commandTools = drilledCommand ? (
    <>
      {drilledCommand.stop && onStop && (
        <StopSlot target={drilledCommand.stop} name={drilledCommand.title} onStop={onStop} />
      )}
      <Button
        variant="ghost"
        type="button"
        className="acpmux-bg__icon"
        size="sm"
        icon
        aria-label={t("backgroundTasks.title")}
        title={t("backgroundTasks.title")}
        onClick={closeCommand}
      >
        <Icon name="view.list" size={14} row />
      </Button>
    </>
  ) : undefined;
  return (
    <StopsAgents.Provider value={stopsAgents}>
      <ReadsOutput.Provider value={readsOutput}>
        <Workflows.Provider value={workflow}>
          <PanelFrame
            title={
              showingCommand
                ? t("backgroundTasks.outputTitle")
                : drill
                  ? (drilled?.name ?? drill.agentId)
                  : t("backgroundTasks.title")
            }
            facts={
              showingCommand
                ? commandFacts
                : drilled
                  ? time(t, drilled.startedAt, drilled.endedAt, now, drilled.state === "running")
                  : undefined
            }
            back={showingCommand || drill ? back : undefined}
            backLabel={t("backgroundTasks.back")}
            tools={showingCommand ? commandTools : undefined}
            expanded={expanded}
            onExpand={onExpand}
            onClose={onClose}
          >
            <div ref={list} className="acpmux-bg__list" hidden={drill !== undefined || showingCommand}>
              {sections.length === 0
                ? // Nothing while the list loads, no loading words (Leo, 2026-11-27: "unnecesssary message").
                  !loading && <p className="acpmux-bg__empty">{t("backgroundTasks.empty")}</p>
                : sections.map((section) => (
                    <Section
                      key={section.id}
                      id={section.id}
                      count={
                        section.groups.length +
                        section.commands.length +
                        (section.id === "finished" ? omittedFinished : 0)
                      }
                      openAt={focusedIn(section.commands, target)}
                      onClear={
                        section.id === "finished" && finished.length > 0 ? () => onClearFinished(finished) : undefined
                      }
                      renderBody={() =>
                        section.id === "finished" ? (
                          <VirtualizedFinishedRows
                            commands={section.commands}
                            groups={section.groups}
                            listRef={list}
                            target={target}
                            omittedFinished={omittedFinished}
                            hasMoreFinished={hasMoreFinished}
                            loadingMoreFinished={loadingMoreFinished}
                            onLoadMoreFinished={onLoadMoreFinished}
                            onDrill={open}
                            onInspectCommand={inspectCommand}
                            onStop={onStop}
                            onOpenSession={onOpenSession}
                            onOpenCommand={onOpenCommand}
                          />
                        ) : (
                          <>
                            {section.commands.map((task) => (
                              <TaskRow
                                key={task.id}
                                task={task}
                                openAt={focusedIn([task], target)}
                                now={now}
                                onDrill={open}
                                onInspectCommand={inspectCommand}
                                onStop={onStop}
                                onOpenCommand={onOpenCommand}
                              />
                            ))}
                            {section.groups.map((group) => (
                              <GroupBlock
                                key={group.id}
                                group={group}
                                now={now}
                                onDrill={open}
                                onInspectCommand={inspectCommand}
                                onStop={onStop}
                                onOpenSession={onOpenSession}
                                onOpenCommand={onOpenCommand}
                              />
                            ))}
                          </>
                        )
                      }
                    />
                  ))}
            </div>
            {drill?.workflow && workflow && (
              // Workflow transcripts list no nested agents today (summary/workflowTranscript.ts reads
              // them with no subagents); should one, it opens and stops as anywhere else in the panel.
              <NestedAgents.Provider value={nested}>
                <WorkflowAgentTranscript
                  key={`${stack.length}:${drill.agentId}`}
                  pane={drill.agentId}
                  agent={drilled?.workflow}
                  running={drilled?.state === "running"}
                  reads={workflow}
                />
              </NestedAgents.Provider>
            )}
            {drill && !drill.workflow && drillPullsTranscript && ownLog?.readTranscript && (
              <NestedAgents.Provider value={nested}>
                <PulledSubagentTranscript
                  key={`${stack.length}:${drill.agentId}:${drilled!.transcriptAgentId}`}
                  paneId={drill.agentId}
                  sessionId={ownLog.chat.session}
                  agentId={drilled!.transcriptAgentId!}
                  agent={drilled!.subagent}
                  running={drillRunning}
                  read={ownLog.readTranscript}
                  connection={ownLog.connection ?? ""}
                  streamedSignal={viewRows?.length}
                />
              </NestedAgents.Provider>
            )}
            {drill && !drill.workflow && !drillPullsTranscript && (
              <NestedAgents.Provider value={nested}>
                <SubagentTranscript
                  key={`${stack.length}:${drill.agentId}`}
                  rows={drillRows}
                  running={drillRunning}
                  anchor={drill.rowId}
                />
              </NestedAgents.Provider>
            )}
            {showingCommand && drilledCommand && (
              <BackgroundTaskOutputView
                key={drilledCommand.id}
                task={drilledCommand}
                readsOutput={readsOutput}
                onOpenTerminal={
                  onOpenCommand && drilledCommand.toolCallId ? () => onOpenCommand(drilledCommand) : undefined
                }
              />
            )}
          </PanelFrame>
        </Workflows.Provider>
      </ReadsOutput.Provider>
    </StopsAgents.Provider>
  );
}

/// A heading that folds its rows: Running open at first, Finished folded, as Claude Desktop's panel
/// opens (Leo, 2026-11-07); its fold is the panel's own state, so Back from a transcript finds it as
/// it was. Its words, its count, then a chevron that shows on the heading's hover, as Session Info's
/// section heads draw it. Under Running every row keeps a slot after its time for Stop (`StopColumn`).
function Section({
  id,
  count,
  openAt,
  onClear,
  renderBody,
}: {
  id: PanelSection["id"];
  count: number;
  /// A request to open on a command under it (`focus`): each new one opens the heading.
  openAt?: number;
  /// Finished only: clears the ended groups. A text button on the heading's own line, shown while the
  /// heading is hovered or has focus (Leo, 2026-11-24: "there is for some reason a garbage can").
  onClear?(): void;
  /// Rendered lazily only while `open` is true so collapsed sections with tens of thousands of
  /// finished tasks do zero JSX allocation on render or clock ticks.
  renderBody(): ReactNode;
}) {
  const t = useT();
  const [open, setOpen] = useState(id === "running" || openAt !== undefined);
  const [openedAt, setOpenedAt] = useState(openAt);
  if (openAt !== undefined && openAt !== openedAt) {
    setOpenedAt(openAt);
    setOpen(true);
  }
  return (
    <div className="acpmux-bg__section" data-section={id} data-open={open || undefined}>
      <div className="acpmux-bg__section-bar">
        <Button
          variant="ghost"
          type="button"
          className="acpmux-bg__section-head"
          aria-expanded={open}
          onClick={() => setOpen(!open)}
        >
          {/* Its word and its count, both headings alike (Lucas, 2026-11-28: the running mark read as a
              sparkle, not as running). */}
          <span>{t(id === "running" ? "bgTask.state.running" : "backgroundTasks.section.finished")}</span>
          <span className="acpmux-bg__section-count">{count}</span>
          <span className="acpmux-bg__section-chevron" aria-hidden="true">
            <Icon name="disclosure.collapsed" size={12} row />
          </span>
        </Button>
        {onClear && (
          <Button variant="ghost" type="button" size="sm" className="acpmux-bg__clear" onClick={onClear}>
            {t("backgroundTasks.clearFinished")}
          </Button>
        )}
      </div>
      {open && (
        <StopColumn.Provider value={id === "running"}>
          <div className="acpmux-bg__rows">{renderBody()}</div>
        </StopColumn.Provider>
      )}
    </div>
  );
}

type FinishedEntry =
  | { kind: "command"; id: string; task: BackgroundTask }
  | { kind: "group"; id: string; group: BackgroundGroup };

const MemoFinishedEntry = memo(function MemoFinishedEntry({
  entry,
  openAt,
  onDrill,
  onInspectCommand,
  onStop,
  onOpenSession,
  onOpenCommand,
}: {
  entry: FinishedEntry;
  openAt?: number;
  onDrill(drill: Drill): void;
  onInspectCommand(task: BackgroundTask): void;
  onStop?(target: StopTarget): Promise<unknown>;
  onOpenSession?(sessionId: string): void;
  onOpenCommand?(task: BackgroundTask): void;
}) {
  if (entry.kind === "command") {
    return (
      <TaskRow
        task={entry.task}
        openAt={openAt}
        now={0}
        onDrill={onDrill}
        onInspectCommand={onInspectCommand}
        onStop={onStop}
        onOpenCommand={onOpenCommand}
      />
    );
  }
  return (
    <GroupBlock
      group={entry.group}
      now={0}
      onDrill={onDrill}
      onInspectCommand={onInspectCommand}
      onStop={onStop}
      onOpenSession={onOpenSession}
      onOpenCommand={onOpenCommand}
    />
  );
});

/// O(1) virtualized viewport window for the Finished section: mounts only the visible rows
/// (<= 30 DOM nodes at desktop viewport heights) regardless of whether there are 50 or 50,000+
/// finished commands, and progressively streams older pages from the daemon as the reader scrolls.
function VirtualizedFinishedRows({
  commands,
  groups,
  listRef,
  target,
  omittedFinished,
  hasMoreFinished,
  loadingMoreFinished,
  onLoadMoreFinished,
  onDrill,
  onInspectCommand,
  onStop,
  onOpenSession,
  onOpenCommand,
}: {
  commands: readonly BackgroundTask[];
  groups: readonly BackgroundGroup[];
  listRef: RefObject<HTMLDivElement | null>;
  target?: Pick<BackgroundFocus, "toolCallId" | "processId" | "taskId" | "at">;
  omittedFinished: number;
  hasMoreFinished: boolean;
  loadingMoreFinished: boolean;
  onLoadMoreFinished?(): void;
  onDrill(drill: Drill): void;
  onInspectCommand(task: BackgroundTask): void;
  onStop?(target: StopTarget): Promise<unknown>;
  onOpenSession?(sessionId: string): void;
  onOpenCommand?(task: BackgroundTask): void;
}) {
  const entries = useMemo<FinishedEntry[]>(() => {
    const out: FinishedEntry[] = [];
    for (const task of commands) out.push({ kind: "command", id: task.id, task });
    for (const group of groups) out.push({ kind: "group", id: group.id, group });
    return out;
  }, [commands, groups]);

  const focusIndex = useMemo(() => {
    if (!target) return undefined;
    const idx = entries.findIndex((entry) => entry.kind === "command" && matchesBackgroundFocus(entry.task, target));
    return idx >= 0 ? idx : undefined;
  }, [entries, target]);

  const hostRef = useRef<HTMLDivElement>(null);
  const readMetrics = useCallback(() => {
    const scroller = listRef.current;
    const viewport = scroller?.clientHeight || (typeof window !== "undefined" ? window.innerHeight : 640) || 640;
    const scrollTop = scroller?.scrollTop ?? 0;
    const offsetTop = hostRef.current?.offsetTop ?? 0;
    return { scrollTop, viewport, offsetTop };
  }, [listRef]);

  const [windowRange, setWindowRange] = useState(() =>
    finishedWindowRange(
      entries.length,
      0,
      (typeof window !== "undefined" ? window.innerHeight : 640) || 640,
      0,
      focusIndex,
    ),
  );

  // Once the user scrolls, stop re-clamping the virtualized window back to `focusIndex` for this target.
  const releasedFocusRef = useRef<typeof target>(undefined);

  // Keep the mounted window synced with scroll at 120Hz via rAF coalescing and passive listener.
  useEffect(() => {
    const scroller = listRef.current;
    const doc = scroller?.ownerDocument ?? hostRef.current?.ownerDocument ?? document;
    const view = doc.defaultView ?? window;
    let raf = 0;
    let dirtyWhileHidden = false;
    const update = () => {
      if (isPageHidden(doc)) {
        dirtyWhileHidden = true;
        return;
      }
      dirtyWhileHidden = false;
      const { scrollTop, viewport, offsetTop } = readMetrics();
      const activeFocus = target !== undefined && releasedFocusRef.current === target ? undefined : focusIndex;
      const next = finishedWindowRange(entries.length, scrollTop, viewport, offsetTop, activeFocus);
      setWindowRange((prev) => (prev.start === next.start && prev.end === next.end ? prev : next));
    };
    update();
    const onScroll = () => {
      if (target !== undefined) releasedFocusRef.current = target;
      if (isPageHidden(doc)) {
        dirtyWhileHidden = true;
        return;
      }
      if (raf !== 0) return;
      raf = view.requestAnimationFrame(() => {
        raf = 0;
        update();
      });
    };
    scroller?.addEventListener("scroll", onScroll, { passive: true });
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (raf !== 0) {
          view.cancelAnimationFrame(raf);
          raf = 0;
          dirtyWhileHidden = true;
        }
        return;
      }
      if (dirtyWhileHidden) update();
    }, doc);
    return () => {
      stopVisibility();
      scroller?.removeEventListener("scroll", onScroll);
      if (raf !== 0) view.cancelAnimationFrame(raf);
    };
  }, [listRef, entries.length, focusIndex, target, readMetrics]);

  // Clamp window if entries shrank (e.g. Clear finished).
  const start = Math.min(windowRange.start, entries.length);
  const end = Math.min(Math.max(start, windowRange.end), entries.length);

  // Progressively load the next newest-first page from the daemon when approaching the loaded tail.
  useEffect(() => {
    if (!hasMoreFinished || loadingMoreFinished || !onLoadMoreFinished) return;
    if (entries.length === 0 || end >= entries.length - FINISHED_LOAD_MORE_THRESHOLD) {
      onLoadMoreFinished();
    }
  }, [entries.length, end, hasMoreFinished, loadingMoreFinished, onLoadMoreFinished]);

  const visibleEntries = entries.slice(start, end);
  const topPx = start * FINISHED_ROW_PX;
  const remainingCount = Math.max(0, entries.length - end) + omittedFinished;
  const bottomPx = remainingCount * FINISHED_ROW_PX;

  return (
    <div ref={hostRef} className="acpmux-bg__virtual" data-total-finished={entries.length + omittedFinished}>
      {topPx > 0 && <div className="acpmux-bg__spacer" style={{ height: topPx }} aria-hidden="true" />}
      {visibleEntries.map((entry) => (
        <MemoFinishedEntry
          key={entry.id}
          entry={entry}
          openAt={entry.kind === "command" ? focusedIn([entry.task], target) : undefined}
          onDrill={onDrill}
          onInspectCommand={onInspectCommand}
          onStop={onStop}
          onOpenSession={onOpenSession}
          onOpenCommand={onOpenCommand}
        />
      ))}
      {bottomPx > 0 && <div className="acpmux-bg__spacer" style={{ height: bottomPx }} aria-hidden="true" />}
    </div>
  );
}

/// Whether the rows here keep a slot after their time for Stop: under Running only, so a finished
/// row's time ends on the row's right edge.
const StopColumn = createContext(false);

const TASK_STATE_LABEL = {
  running: "bgTask.state.running",
  done: "bgTask.state.completed",
  failed: "bgTask.state.failed",
  stopped: "bgTask.state.stopped",
} as const;

/// Finds the background command matching `focus` across every group (the chat's own commands and
/// any subagent's commands).
function commandOf(
  groups: readonly BackgroundGroup[],
  focus: Pick<BackgroundFocus, "toolCallId" | "processId" | "taskId">,
): BackgroundTask | undefined {
  for (const group of groups) {
    for (const task of group.running) {
      if (task.kind === "command" && matchesBackgroundFocus(task, focus)) return task;
    }
    for (const task of group.finished) {
      if (task.kind === "command" && matchesBackgroundFocus(task, focus)) return task;
    }
  }
  return undefined;
}

/// The time of the request (`focus`) that names one of `tasks`, if one does.
const focusedIn = (
  tasks: readonly BackgroundTask[],
  focus: Pick<BackgroundFocus, "toolCallId" | "processId" | "taskId" | "at"> | undefined,
) => (focus && tasks.some((task) => matchesBackgroundFocus(task, focus)) ? focus.at : undefined);

/// The group a subagent is, or the one it is a task of.
type Drilled = {
  name: string;
  state: BackgroundState;
  startedAt?: number;
  endedAt?: number;
  workflow?: WorkflowAgent;
  transcriptAgentId?: string;
  subagent?: Subagent;
};

function agentOf(groups: readonly BackgroundGroup[], agentId: string): Drilled | undefined {
  for (const group of groups) {
    const span = (of: { startedAt?: number; endedAt?: number }) => ({ startedAt: of.startedAt, endedAt: of.endedAt });
    if (group.agentId === agentId)
      return {
        name: group.name,
        state: group.state,
        ...span(group),
        ...(group.transcriptAgentId ? { transcriptAgentId: group.transcriptAgentId, subagent: group.subagent } : {}),
      };
    const totalTasks = group.running.length + group.finished.length;
    for (let i = 0; i < totalTasks; i += 1) {
      const task = i < group.running.length ? group.running[i]! : group.finished[i - group.running.length]!;
      if (task.kind === "agent" && task.agentId === agentId)
        return {
          name: task.title,
          state: task.state,
          ...span(task),
          ...(task.transcriptAgentId ? { transcriptAgentId: task.transcriptAgentId, subagent: task.subagent } : {}),
        };
      if (task.workflow?.pane === agentId)
        return { name: task.title, state: task.state, workflow: task.workflow.agent, ...span(task) };
    }
  }
  return undefined;
}

/// On-demand transcript drill-in for a non-workflow subagent (Antigravity `invoke_subagent`).
function PulledSubagentTranscript({
  paneId,
  sessionId,
  agentId,
  agent,
  running,
  read,
  connection,
  streamedSignal,
}: {
  paneId: string;
  sessionId: string | undefined;
  agentId: string;
  agent?: Subagent;
  running: boolean;
  read: TranscriptRead;
  connection: string;
  streamedSignal?: number;
}) {
  const transcript = useSubagentTranscript(paneId, sessionId, agentId, agent, read, connection, streamedSignal);
  const rows = useMemo(() => (transcript.rows ?? []).filter((row) => row.kind !== "notice"), [transcript.rows]);
  const notice = transcript.rows?.find((row) => row.kind === "notice")?.text;
  return (
    <SubagentTranscript
      rows={rows}
      running={running}
      notice={notice}
      onLoadOlder={transcript.canLoadOlder ? transcript.loadOlder : undefined}
    />
  );
}

/// A workflow agent's transcript, read through acpmux as the app's workflow pane reads it. Its rows
/// draw in the same transcript as a subagent's, from the click; nothing shows until the first page
/// lands (no loading words, Leo, 2026-11-27: "unnecesssary message").
function WorkflowAgentTranscript({
  pane,
  agent,
  running,
  reads,
}: {
  pane: string;
  agent?: WorkflowAgent;
  running: boolean;
  reads: WorkflowReads;
}) {
  const transcript = useWorkflowTranscript(pane, reads.sessionId, true, agent, reads.read, reads.connection);
  // The panel's head names the agent. The hook's notice row (Loading, or why the history is short) is a line of its own above the rows, so
  // the window is taken from the agent's rows when they arrive, never from the notice.
  const rows = useMemo(() => (transcript.rows ?? []).filter((row) => row.kind !== "notice"), [transcript.rows]);
  const notice = transcript.rows?.find((row) => row.kind === "notice")?.text;
  // Older history, a page at a time, from the transcript's top (the hook's loader changes each render).
  const loader = useRef(transcript.loadOlder);
  useLayoutEffect(() => {
    loader.current = transcript.loadOlder;
  }, [transcript.loadOlder]);
  const loadOlder = useCallback(() => loader.current(), []);
  return (
    <SubagentTranscript
      rows={rows}
      running={running}
      notice={notice}
      onLoadOlder={transcript.canLoadOlder ? loadOlder : undefined}
    />
  );
}

function PanelFrame({
  title,
  facts,
  back,
  backLabel,
  tools,
  expanded,
  onExpand,
  onClose,
  children,
}: {
  title: string;
  /// After the title, muted: a drilled agent's time or a command's status and elapsed time.
  facts?: string;
  back?: () => void;
  backLabel?: string;
  /// Extra trailing header actions (e.g. Stop and Back-to-list in the Background Task Output view).
  tools?: ReactNode;
  expanded: boolean;
  /// Unset (the panel is a tab of its own, backgroundPane.ts), no Expand button.
  onExpand?(): void;
  /// Unset (its own tab, which the tab's own close closes), no Close button and Escape closes nothing.
  onClose?(): void;
  children: ReactNode;
}) {
  const t = useT();
  const expandLabel = t(expanded ? "backgroundTasks.collapse" : "backgroundTasks.expand");
  // The panel as a tab of its own (backgroundPane.ts): the tab already says "Background tasks", so the
  // list has no head at all (Leo, 2026-11-24: "background tasks title is bad and spaced so far down and
  // ugly and maybe redundant and could be cut entirely"); a drill-in keeps back and the agent's name.
  const ownTab = !onExpand && !onClose;
  const headed = Boolean(back) || !ownTab;
  return (
    // oxlint-disable-next-line jsx-a11y/no-noninteractive-element-interactions -- Escape steps back or closes from anywhere inside.
    <section
      className="acpmux-bg"
      data-headless={!headed || undefined}
      aria-label={t("backgroundTasks.title")}
      data-expanded={expanded || undefined}
      // ui-allow: Escape steps back out of a transcript, else closes the panel
      onKeyDown={(event) => {
        if (
          event.key !== "Escape" ||
          event.defaultPrevented ||
          event.nativeEvent.isComposing ||
          event.keyCode === 229 ||
          event.metaKey ||
          event.ctrlKey ||
          event.altKey ||
          event.shiftKey ||
          !(back || onClose)
        )
          return;
        event.preventDefault();
        if (back) back();
        else onClose?.();
      }}
    >
      {headed && (
        <header className="acpmux-bg__head">
          {back && (
            <Button
              variant="ghost"
              type="button"
              className="acpmux-bg__icon"
              size="sm"
              icon
              aria-label={backLabel}
              onClick={back}
            >
              <ChevronLeft size={14} />
            </Button>
          )}
          <h2 className="acpmux-bg__title">{title}</h2>
          {facts && <span className="acpmux-bg__facts">{facts}</span>}
          <span className="acpmux-bg__tools">
            {tools}
            {onExpand && (
              <Button
                variant="ghost"
                type="button"
                className="acpmux-bg__icon"
                size="sm"
                icon
                aria-label={expandLabel}
                title={expandLabel}
                aria-pressed={expanded}
                onClick={onExpand}
              >
                <Expand size={14} />
              </Button>
            )}
            {onClose && (
              <Button
                variant="ghost"
                type="button"
                className="acpmux-bg__icon"
                size="sm"
                icon
                aria-label={t("backgroundTasks.close")}
                title={t("backgroundTasks.close")}
                onClick={onClose}
              >
                <Close size={14} />
              </Button>
            )}
          </span>
        </header>
      )}
      {children}
    </section>
  );
}

/// Elapsed while it runs; once ended, its duration ("856ms" under a second, spanDuration), or
/// nothing when its end time is unknown (a command known only from the transcript) or it was
/// stamped at one moment, never a time that keeps counting or a floored "0s".
const time = (t: Translate, from: number | undefined, to: number | undefined, now: number, running: boolean) =>
  from === undefined
    ? undefined
    : running
      ? formatDuration(Math.max(0, now - from))
      : to === undefined
        ? undefined
        : spanDuration(t, to - from);

/// An agent, a started chat, or a workflow, as one row: an agent opens its transcript, a chat opens
/// that chat, and a group that opens nothing but has tasks (a workflow, whose agents open their own
/// transcripts) folds them open under it.
function GroupBlock({
  group,
  now,
  onDrill,
  onInspectCommand,
  onStop,
  onOpenSession,
  onOpenCommand,
}: {
  group: BackgroundGroup;
  now: number;
  onDrill(drill: Drill): void;
  onInspectCommand(task: BackgroundTask): void;
  onStop?(target: StopTarget): Promise<unknown>;
  onOpenSession?(sessionId: string): void;
  onOpenCommand?(task: BackgroundTask): void;
}) {
  const t = useT();
  const agentId = group.agentId;
  const sessionId = group.sessionId;
  const opens = agentId
    ? () => onDrill({ agentId })
    : sessionId && onOpenSession
      ? () => onOpenSession(sessionId)
      : undefined;
  const folds = !opens && group.total > 0;
  // A group whose own agent ended still runs while any of its tasks (a nested agent) does.
  const live = isLive(group);
  // Open from the first frame while it runs, also before its first task arrives (a workflow mounts
  // before its first agent starts).
  const [open, setOpen] = useState(!opens && live);
  // An agent's transcript cannot open what it did inside a nested workflow (that workflow's agents and
  // their commands): those stay listed under the agent's row, on a rail.
  const unreachable = (task: BackgroundTask) => task.workflow !== undefined || task.kind === "command";
  const beside = agentId
    ? { ...group, running: group.running.filter(unreachable), finished: group.finished.filter(unreachable) }
    : undefined;
  return (
    <div className="acpmux-bg__item" data-group={group.id}>
      <ListRow
        kind="agent"
        title={group.name}
        state={live ? "running" : group.state}
        expanded={folds ? open : undefined}
        onOpen={opens ?? (folds ? () => setOpen(!open) : undefined)}
        time={
          !live && group.state === "failed" ? (
            <span className="acpmux-bg__time acpmux-bg__failed">{t("subagents.state.failed")}</span>
          ) : (
            <Clock className="acpmux-bg__time" text={time(t, group.startedAt, group.endedAt, now, live) ?? ""} />
          )
        }
        stop={<StopSlot target={group.stop} name={group.name} onStop={onStop} />}
      />
      {beside && beside.running.length + beside.finished.length > 0 && (
        <div className="acpmux-bg__kids">
          <TaskList
            group={beside}
            now={now}
            onDrill={onDrill}
            onInspectCommand={onInspectCommand}
            onStop={onStop}
            onOpenCommand={onOpenCommand}
          />
        </div>
      )}
      {folds && open && (
        <div className="acpmux-bg__kids">
          <TaskList
            group={group}
            now={now}
            onDrill={onDrill}
            onInspectCommand={onInspectCommand}
            onStop={onStop}
            onOpenCommand={onOpenCommand}
          />
        </div>
      )}
    </div>
  );
}

/// One row of the list: the glyph, the title, a chevron on hover, then (after the room the title does
/// not take) its time, and under Running the Stop slot. The row's hover
/// lights the whole row, Stop included (Emil: keep the parent's hover area static; turning it off over
/// Stop flickered); Stop shows its own state on top, and its hit area is its own.
function ListRow({
  kind,
  title,
  state,
  expanded,
  onOpen,
  time: timeNode,
  stop,
}: {
  kind: "agent" | "command";
  title: string;
  state: string;
  /// A row that opens in place (a command, a workflow): whether it is open. Unset, it opens elsewhere.
  expanded?: boolean;
  onOpen?(): void;
  time: ReactNode;
  stop?: ReactNode;
}) {
  const stopColumn = useContext(StopColumn);
  return (
    <div className="acpmux-bg__row" data-kind={kind} data-state={state} data-expanded={expanded || undefined}>
      <Button
        variant="ghost"
        type="button"
        className="acpmux-bg__row-open"
        disabled={!onOpen}
        aria-expanded={expanded}
        onClick={onOpen}
      >
        <KindGlyph kind={kind} />
        <span className="acpmux-bg__label">{title}</span>
        {onOpen && (
          <span className="acpmux-bg__chevron" aria-hidden="true">
            <Icon name="disclosure.collapsed" size={12} row />
          </span>
        )}
        <span className="acpmux-bg__spacer" />
      </Button>
      {timeNode}
      {stopColumn && (stop ?? <span className="acpmux-bg__stop-slot" aria-hidden="true" />)}
    </div>
  );
}

/// What a row is, by its leading glyph, as the chat's tool rows lead with theirs: an agent is the bot,
/// a command or a tool call the terminal.
const KindGlyph = ({ kind }: { kind: "agent" | "command" }) => (
  <span className="acpmux-bg__glyph" data-kind={kind} aria-hidden="true">
    {kind === "agent" ? <Bot size={14} /> : <TerminalSquare size={14} />}
  </span>
);

function TaskList({
  group,
  now,
  onDrill,
  onInspectCommand,
  onStop,
  onOpenCommand,
}: {
  group: BackgroundGroup;
  now: number;
  onDrill(drill: Drill): void;
  onInspectCommand(task: BackgroundTask): void;
  onStop?(target: StopTarget): Promise<unknown>;
  onOpenCommand?(task: BackgroundTask): void;
}) {
  const t = useT();
  const [shown, setShown] = useState(FINISHED_PAGE);
  // A command a workflow's agent started sits under that agent while the agent runs.
  const live = new Set<string>();
  for (let i = 0; i < group.running.length; i += 1) live.add(group.running[i]!.id);
  const kids = new Map<string, BackgroundTask[]>();
  const running: BackgroundTask[] = [];
  for (let i = 0; i < group.running.length; i += 1) {
    const task = group.running[i]!;
    if (task.parent !== undefined && live.has(task.parent)) {
      const bucket = kids.get(task.parent);
      if (bucket) bucket.push(task);
      else kids.set(task.parent, [task]);
    } else {
      running.push(task);
    }
  }
  const finished: BackgroundTask[] = [];
  for (let i = 0; i < group.finished.length; i += 1) {
    const task = group.finished[i]!;
    if (task.parent !== undefined && live.has(task.parent)) {
      const bucket = kids.get(task.parent);
      if (bucket) bucket.push(task);
      else kids.set(task.parent, [task]);
    } else {
      finished.push(task);
    }
  }
  const taskRow = (task: BackgroundTask) => (
    <TaskRow
      key={task.id}
      task={task}
      now={now}
      onDrill={onDrill}
      onInspectCommand={onInspectCommand}
      onStop={onStop}
      onOpenCommand={onOpenCommand}
    />
  );
  const row = (task: BackgroundTask) => {
    const under = kids.get(task.id);
    if (!under) return taskRow(task);
    return (
      <Fragment key={task.id}>
        {taskRow(task)}
        <div className="acpmux-bg__nested">{under.map(taskRow)}</div>
      </Fragment>
    );
  };
  return (
    <div className="acpmux-bg__tasks">
      {running.map(row)}
      {finished.slice(0, shown).map(row)}
      {finished.length > shown && (
        <Button
          variant="ghost"
          type="button"
          className="acpmux-bg__more"
          onClick={() => setShown(shown + FINISHED_PAGE * 3)}
        >
          {t("backgroundTasks.showMore")}
        </Button>
      )}
    </div>
  );
}

function TaskRow({
  task,
  openAt,
  now,
  onDrill,
  onInspectCommand,
  onStop,
  onOpenCommand,
}: {
  task: BackgroundTask;
  /// A request to open on this command (`focus`): it opens and comes into view.
  openAt?: number;
  now: number;
  onDrill(drill: Drill): void;
  onInspectCommand(task: BackgroundTask): void;
  onStop?(target: StopTarget): Promise<unknown>;
  onOpenCommand?(task: BackgroundTask): void;
}) {
  const t = useT();
  const agentId = task.agentId;
  const pane = useContext(Workflows) ? task.workflow?.pane : undefined;
  if (task.kind === "command" && task.command !== undefined && !agentId && !pane)
    return (
      <CommandItem
        task={task}
        openAt={openAt}
        now={now}
        onInspect={() => onInspectCommand(task)}
        onStop={onStop}
        onOpenCommand={onOpenCommand}
      />
    );
  const opens = agentId
    ? () => onDrill({ agentId, rowId: task.kind === "agent" ? undefined : task.rowId })
    : pane
      ? () => onDrill({ agentId: pane, workflow: true })
      : task.kind === "command"
        ? () => onInspectCommand(task)
        : undefined;
  return (
    <div className="acpmux-bg__item">
      <ListRow
        kind={task.kind === "agent" ? "agent" : "command"}
        title={task.title}
        state={task.state}
        onOpen={opens}
        time={
          <Clock
            className="acpmux-bg__time"
            text={time(t, task.startedAt, task.endedAt, now, task.state === "running") ?? ""}
          />
        }
        stop={<StopSlot target={task.stop} name={task.title} onStop={onStop} />}
      />
    </div>
  );
}

/// A background command: its row, which opens in place to its command, its output (the chat's Shell
/// block, set on the row's grid: the $ under the row's glyph, the command on the title's column, the
/// output ending where the time ends, in an eight-line box past eight lines) and how it exited. Open
/// in terminal (a read-only terminal tab with the whole log, processTerminal.ts) and Copy output sit at
/// the end of the command's line. Open by default while it runs. The output is read only while it
/// is open and the page shows (conversation/backgroundTaskOutput.ts).
function CommandItem({
  task,
  openAt,
  now,
  onInspect,
  onStop,
  onOpenCommand,
}: {
  task: BackgroundTask;
  openAt?: number;
  now: number;
  onInspect(): void;
  onStop?(target: StopTarget): Promise<unknown>;
  onOpenCommand?(task: BackgroundTask): void;
}) {
  const t = useT();
  const readsOutput = useContext(ReadsOutput);
  const running = task.state === "running";
  const [open, setOpen] = useState(openAt !== undefined || running);
  const [openedAt, setOpenedAt] = useState(openAt);
  if (openAt !== undefined && openAt !== openedAt) {
    setOpenedAt(openAt);
    setOpen(true);
  }
  const { present: foldPresent, ref: foldRef } = useFold(open);
  const item = useRef<HTMLDivElement>(null);
  // Brought into view once per request, before the paint, so the list never shows it elsewhere first.
  useLayoutEffect(() => {
    if (openAt !== undefined) item.current?.scrollIntoView?.({ block: "nearest" });
  }, [openAt]);
  const read = useLiveBackgroundTaskOutput(task.toolCallId, task.processId, open && readsOutput);
  const output = readsOutput ? read.output : undefined;
  const took = time(t, task.startedAt, task.endedAt, now, running);
  // How it ended, only when that is news: a non-zero exit. A clean exit says nothing (the row's time
  // already says how long it ran).
  const failedExit = !running && read.exitCode !== undefined && read.exitCode !== 0 ? read.exitCode : undefined;
  const terminal = onOpenCommand && task.toolCallId ? () => onOpenCommand(task) : undefined;
  return (
    <div
      ref={item}
      className="acpmux-bg__item acpmux-bg__command"
      data-open={open || undefined}
      data-focused={openAt !== undefined || undefined}
    >
      <ListRow
        kind="command"
        title={task.title}
        state={task.state}
        expanded={open}
        onOpen={() => setOpen(!open)}
        time={<Clock className="acpmux-bg__time" text={took ?? ""} />}
        stop={<StopSlot target={task.stop} name={task.title} onStop={onStop} />}
      />
      {foldPresent && (
        <div ref={foldRef} className="cv-fold acpmux-bg__command-body">
          {/* The command (muted: the row's title names it), its $ under the row's glyph, and at the line's
              end Copy output (only when there is output) and Open in terminal, the last word on the block's
              right edge; then its output in the text colour; then a non-zero exit. */}
          <div className="acpmux-bg__command-line">
            <ShellCommand command={task.command!} />
            <span className="acpmux-bg__command-actions">
              <Button variant="ghost" type="button" size="sm" className="acpmux-bg__command-action" onClick={onInspect}>
                {t("bgTask.showOutput")}
              </Button>
              {output && <CopyOutput text={stripAnsi(output)} />}
              {terminal && (
                <Button
                  variant="ghost"
                  type="button"
                  size="sm"
                  className="acpmux-bg__command-action"
                  onClick={terminal}
                >
                  <TerminalSquare size={12} />
                  {t("shell.openInTerminal")}
                </Button>
              )}
            </span>
          </div>
          {(output || failedExit !== undefined) && (
            <div className="acpmux-bg__command-output">
              <ShellBlock
                output={output}
                cut={read.cut}
                live={read.running}
                footer={
                  failedExit !== undefined ? (
                    <div className="acpmux-bg__exit acpmux-bg__failed">{t("shell.exit", { code: failedExit })}</div>
                  ) : undefined
                }
              />
            </div>
          )}
        </div>
      )}
    </div>
  );
}

/// Copy output, in words beside its glyph; "Copied" with a check for a moment once the clipboard took it.
function CopyOutput({ text }: { text: string }) {
  const t = useT();
  const [copiedText, setCopiedText] = useState<string | null>(null);
  const [trackedText, setTrackedText] = useState(text);
  if (trackedText !== text) {
    setTrackedText(text);
    if (copiedText !== null) setCopiedText(null);
  }
  const copied = copiedText === text;
  const mounted = useRef(true);
  const requestSeq = useRef(0);
  const stopCopyReset = useRef<(() => void) | undefined>(undefined);
  const clearCopyReset = () => {
    stopCopyReset.current?.();
    stopCopyReset.current = undefined;
  };
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      requestSeq.current += 1;
      clearCopyReset();
    };
  }, []);
  useEffect(() => {
    requestSeq.current += 1;
    clearCopyReset();
  }, [text]);
  return (
    <Button
      variant="ghost"
      type="button"
      size="sm"
      className="acpmux-bg__command-action"
      data-copied={copied || undefined}
      onClick={async () => {
        const seq = ++requestSeq.current;
        const done = await copyTextResult(text);
        if (!mounted.current || requestSeq.current !== seq) return;
        clearCopyReset();
        setCopiedText(done ? text : null);
        if (done) {
          const dueAt = Date.now() + COPIED_MS;
          let timer: ReturnType<typeof setTimeout> | undefined;
          let ended = false;
          let stopVis = () => {};
          const clearTimer = () => {
            if (timer !== undefined) {
              clearTimeout(timer);
              timer = undefined;
            }
          };
          const finish = () => {
            if (ended) return;
            ended = true;
            clearTimer();
            stopVis();
            if (stopCopyReset.current === cleanup) stopCopyReset.current = undefined;
            if (mounted.current && requestSeq.current === seq) setCopiedText(null);
          };
          const arm = () => {
            if (ended || timer !== undefined || isPageHidden()) return;
            const left = dueAt - Date.now();
            if (left <= 0) {
              finish();
              return;
            }
            timer = setTimeout(() => {
              timer = undefined;
              finish();
            }, left);
          };
          const cleanup = () => {
            ended = true;
            clearTimer();
            stopVis();
          };
          stopCopyReset.current = cleanup;
          stopVis = onPageVisibilityChange((hidden) => {
            if (ended) return;
            if (hidden) clearTimer();
            else arm();
          });
          arm();
        }
      }}
    >
      {copied ? <Check size={12} /> : <Copy size={12} />}
      {t(copied ? "code.copied" : "tools.detail.copyOutput")}
    </Button>
  );
}

/// A running row's own stop button; an empty slot keeps the times in one column.
function StopSlot({
  target,
  name,
  onStop,
}: {
  target?: StopTarget;
  name: string;
  onStop?(target: StopTarget): Promise<unknown>;
}) {
  const t = useT();
  const [state, setState] = useState<"idle" | "stopping" | "failed">("idle");
  const stopsAgents = useContext(StopsAgents);
  // Its target ended: a later running period of the same agent or command starts with a live button.
  if (!target && state !== "idle") setState("idle");
  if (!target || !onStop || (target.kind === "agent" && !stopsAgents))
    return <span className="acpmux-bg__stop-slot" aria-hidden="true" />;
  // retry-prompt-ok: stopping a task is a destructive action the person chooses, so a failed stop is theirs to try again.
  const label = t(state === "failed" ? "backgroundTasks.stopFailed" : "backgroundTasks.stop", { name });
  return (
    <span className="acpmux-bg__stop-slot">
      <Button
        variant="ghost"
        type="button"
        className="acpmux-bg__stop"
        size="sm"
        icon
        data-state={state}
        disabled={state === "stopping"}
        aria-label={label}
        title={label}
        onClick={() => {
          setState("stopping");
          onStop(target).catch(() => setState("failed"));
        }}
      >
        <Icon name="action.stop" size={12} selected />
      </Button>
    </span>
  );
}
