/** @jsxImportSource ../../../../kit/closed */
// A closed file (tsconfig.closed.json): no raw element, `style` or `className` compiles here.
// Session Info for the App to draw (model.ts): the page's sections as plain rows, sent as
// `pane.sessionInfo` whenever what they list changes, and none of the page's own panel. It takes
// what ChatSessionInfo takes and derives the same lists the same way; the per-section mappers turn them
// into rows. The person's choices the page's sections kept in their own state (a fold, Show more, a
// Reconnect under way) are kept here, since the App's rows have none.
import type { SessionInfoCloudControl } from "../../hybrid/SessionInfoCloud";
import { sameJson } from "../../../../sameJson";
import { useContext, useEffect, useLayoutEffect, useMemo, useRef, useState, useSyncExternalStore } from "react";
import { OpenBackgroundTasks } from "../../backgroundTasks/openBackgroundTasks";
import { usePaneLanguage, useT } from "../../i18n";
import { useConnectionQuietKeys, useConnectionQuiet } from "../../../../ui/lasting";
import type { AcpmuxRow } from "../../model";
import { callNative } from "../../callNative";
import { postNative } from "../../native";
import { screenSharingKind, useScreenSharing } from "../screenSharing";
import { opensProcessTerminal } from "../../processTerminal";
import type { StartedSession } from "../../started/startedSessions";
import { useNow } from "../../subagents/subagentGroupModel";
import type { Subagent } from "../../subagents/subagentFold";
import type { ResumeActions } from "../../subagents/ResumeControl";
import { useResumeRuns } from "../../subagents/useResume";
import { resumeVersion } from "../../subagents/resumeState";
import type { WorkflowAgent, WorkflowSummary } from "../../summary/workflow";
import type { Artifact } from "../../conversation/artifactPreview";
import type { TurnFile } from "../../diff";
import type { SessionSummary, SummaryBackgroundTask, SummaryWakeup } from "../../summary/sessionSummary";
import { useScheduledClock } from "../scheduled";
import { visibleChanges, type SessionInfoPullRequestStatus } from "../changesSectionModel";
import type { OutputArtifact, OutputLink } from "../outputsSectionModel";
import type { ProducedLink } from "../producedLinks";
import { sessionInfoLists, type SessionInfoProcess } from "../processes";
import { useSectionOrder } from "../sectionOrder";
import {
  claimSessionInfoIMessageReveal,
  setSessionInfoSection,
  setSessionInfoSourcesAll,
  useSessionInfoState,
  type SessionInfoSectionId,
} from "../sessionInfoState";
import { changesSection } from "./changes";
import { connectorsSection } from "./connectors";
import { contextSection } from "./context";
import { environmentSection } from "./environment";
import { setNativeSessionInfoActions, setNativeSessionInfoHost } from "./host";
import { useNativeOperations } from "./useNativeOperations";
import { useNativeSourceFiles } from "./useNativeSourceFiles";
import { NativeInfoActions, type NativeInfoSection, type NativeSessionInfo as NativeSessionInfoModel } from "./model";
import { outputsSection } from "./outputs";
import { useNativeOverlayReport } from "./overlays";
import { useNativePinchReport } from "./pinch";
import { panelAction } from "./panelActions";
import { usageSection } from "./usage";
import type { AccessGrant } from "../EnvironmentSection";
import type { AcpmuxSessionEntry } from "../../sessionList";
import { byUsage, compactingUsage, type UsageSort } from "../../usageStats";
import { sourcesSection } from "./sources";
import { subagentsSection } from "./subagents";
import { tasksSection, useNativeWorkflowPhases } from "./tasks";
import type { AgentSideRow } from "../agentSide";
import { CloudRepositoryPicker } from "../CloudRepositoryPicker";
import { chatMachine, type ChatPlace } from "../../chatMachine";
import { cloudV2Machine, isCloudV2Chat } from "../../cloudV2";
import { useCloudRepositories } from "./useCloudRepositories";
import { cloudEnvironmentRequest, openCloudEnvironment, subscribeCloudEnvironment } from "../../cloudEnvironment";
import { copyText } from "../../conversation/clipboard";
import { useSubagentLimitController } from "../subagentLimitStepperModel";
import { useIMessage } from "../imessage";
import { orderSections } from "./nativeSessionInfoModel";
import { useAutoCloudLab, useSessionInfoHiddenSections } from "../../chatDisplay";
import { useCloudV2Place } from "../../cloudV2Place";
import { useLiveSummary } from "../../liveSummary";
import { useMachineCard, useMachineName } from "../../useMachineCard";
import { refreshCloudMachines, useCloudMachines } from "../../cloudMachines";
import { useMachineRefresh } from "../../environmentPickerModel";
import { SESSION_INFO_MACHINE_MOVES, sessionInfoMachineSource } from "../environmentSectionModel";
import { setHeaderState, useHeaderState } from "../../header/headerState";
import { offloadReasonsOf } from "../../environments";
import { machineChipActions } from "../../machine/machineChipActions";
import {
  STATE_WORDS,
  machineChipState,
  machineWhere,
  reconcilePendingMachineMove,
  syntheticMovingPlace,
  type PendingMachineMove,
} from "../../machine/machineChipModel";
import { machineMenuEntries, offloadsOf, sessionMachineMoves } from "../../machine/sessionMachineMoves";
import { releaseFlagOn } from "../../../../experiments/releaseFlags";

const NO_SCHEDULED: readonly SummaryWakeup[] = [];

type Summary = Parameters<typeof environmentSection>[0]["summary"];

export type NativeSessionInfoProps = {
  /// The panel shows (on, open, nothing took the pane).
  shown: boolean;
  /// Its frame, CSS pixels (ChatSessionInfo's SessionInfoPresence works them out).
  width: number;
  top: number;
  side: number;
  foot?: number;
  /// It lies over the chat (model.ts `overChat`).
  overChat?: boolean;
  label: string;
  /// A subagent's panel names it.
  title?: string;
  onBack?: () => void;
  backLabel?: string;
  grants?: readonly AccessGrant[];
  cloudRepositoryAvailable?: boolean;
  remoteControl?: { on: boolean; set: (on: boolean) => void };
  cloud?: SessionInfoCloudControl;
  onCompact?: () => void;
  /// Context's View Prompt (ContextSection.tsx).
  onViewPrompt?: () => void;
  allSessions?: readonly AcpmuxSessionEntry[];
  onOpenChat?: (id: string) => void;
  onShowUsage?: () => void;
  revealed?: { section: SessionInfoSectionId; at: number };
  onRevealed?: () => void;
  summary?: Summary;
  /// The same compacted context usage shown by the web panel.
  usage?: { used: number; size: number };
  machineName?: string;
  peerKinds?: Readonly<Record<string, "ssh" | "cloud">>;
  /// The page's route to the chat (chatMachine.ts `chatPlace`).
  place?: ChatPlace;
  repository?: string;
  made?: Pick<SessionSummary, "outputs" | "pullRequests" | "scheduled"> & Partial<Pick<SessionSummary, "sources">>;
  links: readonly OutputLink[];
  /// The pull requests, issues and commits the chat produced (producedLinks.ts).
  produced?: readonly ProducedLink[];
  artifacts: number;
  documents: readonly OutputArtifact[];
  rows: readonly AcpmuxRow[];
  agents: readonly Subagent[];
  waiting: ReadonlySet<string>;
  statuses: Readonly<Record<string, SessionInfoPullRequestStatus>>;
  processes: readonly SessionInfoProcess[];
  listed: boolean;
  transcriptTasks: readonly SummaryBackgroundTask[];
  /// What waits on the agent's side (agentSide.ts), at the foot of Background tasks.
  agentSide?: readonly AgentSideRow[];
  sessions: readonly StartedSession[];
  workflows: readonly WorkflowSummary[];
  agent?: Subagent;
  onOpenSubagent?: (id: string) => void;
  /// Resume on a stopped subagent's row (subagents/ResumeControl.tsx), as a row button here.
  resumeSubagent?: ResumeActions;
  onOpenSession?: (sessionId: string) => void;
  onSetRunningLimit?: (sessionId: string, maxRunning: number | null, from?: number) => Promise<unknown>;
  onStopWorkflow?: (id: string) => Promise<unknown>;
  onOpenWorkflowAgent?: (agent: WorkflowAgent) => void;
  onStopProcess?: (id: string) => Promise<unknown>;
  onOpenOutput?: (path: string) => void;
  onOpenSourceFile?: (path: string) => unknown;
  onRemoveFolder?: (path: string) => Promise<unknown> | unknown;
  onOpenUrl?: (url: string) => void;
  onOpenDocument?: (artifact: Artifact) => void;
  onOpenArtifacts?: () => void;
  onReconnectMcp?: (server: string) => Promise<unknown>;
  onOpenFolder?: (path: string) => void;
  onShowCall?: (toolCallId: string) => boolean;
  /// Reveals the turn linked by a native time breakdown row.
  onShowTurn?: (turnId: string) => void;
};

/// Sends the model when it changes, coalesced to a frame; withdraws it when the chat's panel goes.
function usePostSessionInfo(info: NativeSessionInfoModel, actions: NativeInfoActions, onRevealed?: () => void) {
  const sent = useRef<typeof info>(undefined);
  const mounted = useRef(false);
  const posted = useRef(0);
  const reveal = useRef(info.reveal);
  const acknowledge = useRef(onRevealed);
  useLayoutEffect(() => {
    reveal.current = info.reveal;
    acknowledge.current = onRevealed;
  });
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
    };
  }, []);
  useLayoutEffect(() => {
    setNativeSessionInfoActions(actions, (id) => panelAction(id, info.sections));
    return () => setNativeSessionInfoActions(undefined);
  }, [actions, info.sections]);
  useEffect(() => {
    const frame = requestAnimationFrame(() => {
      if (sent.current !== undefined && sameJson(info, sent.current)) return;
      sent.current = info;
      const request = ++posted.current;
      void postNative("pane.sessionInfo", { info })
        .then(() => {
          if (
            mounted.current &&
            info.reveal &&
            reveal.current?.section === info.reveal.section &&
            reveal.current?.at === info.reveal.at
          )
            acknowledge.current?.();
        })
        .catch(() => {
          if (mounted.current && request === posted.current) setNativeSessionInfoHost(false);
        });
    });
    return () => {
      cancelAnimationFrame(frame);
    };
  }, [info, onRevealed]);
  useEffect(
    () => () => {
      void postNative("pane.sessionInfo", { info: null }).catch(() => undefined);
    },
    [],
  );
}

export function NativeSessionInfo(props: NativeSessionInfoProps) {
  const t = useT();
  // A subagent's retry waits out the shared bound before its line says so (retryState.ts ``retryWords``).
  const connectionQuiet = useConnectionQuietKeys();
  const language = usePaneLanguage();
  const openBackgroundTask = useContext(OpenBackgroundTasks);
  const state = useSessionInfoState();
  const { shown, onShowUsage } = props;
  // A usage update reaches the panel without the pane (liveSummary.ts).
  const summary = useLiveSummary(props.summary);
  const source = useMemo(() => sessionInfoMachineSource(summary), [summary]);
  const machineNow = chatMachine(source, props.machineName, props.peerKinds, props.place);
  // A Cloud v2 chat's machine has no screen route in the app: no View screen row (cloudV2.ts).
  const screenSharing = useScreenSharing(
    summary?.sessionId,
    isCloudV2Chat(summary) ? undefined : screenSharingKind(machineNow),
  );
  const imessage = useIMessage(shown);
  const imessageStatus = imessage?.data.status;
  useEffect(() => {
    if (!imessageStatus || imessageStatus === "connected") return;
    // A persistent claim reveals Connect once across panels; later folds belong to the person.
    if (claimSessionInfoIMessageReveal()) setSessionInfoSection("connectors", true);
  }, [imessageStatus]);
  useEffect(() => {
    if (imessage?.expanded) setSessionInfoSection("connectors", true);
  }, [imessage?.expanded]);
  // The pane's usage (`props.usage`) is as of its last draw; a usage update since reached `summary`
  // alone (liveSummary.ts).
  const contextUsage =
    summary !== props.summary || !props.usage
      ? compactingUsage(summary?.usage, summary?.usageStats, summary?.contextBreakdown)
      : props.usage;
  const environmentEditor = useSyncExternalStore(subscribeCloudEnvironment, cloudEnvironmentRequest);
  const cloudSession = props.cloudRepositoryAvailable && machineNow.kind === "cloud" ? summary?.sessionId : undefined;
  const cloud = useCloudRepositories(cloudSession, shown);
  const activeStops = useMemo(() => {
    const out: string[] = [];
    for (let i = 0; i < props.processes.length; i += 1) {
      const process = props.processes[i]!;
      if (process.state === "running") out.push(`process:${process.id}`);
    }
    for (let i = 0; i < props.workflows.length; i += 1) {
      const workflow = props.workflows[i]!;
      if (workflow.state === "running" || workflow.state === "pending") out.push(`workflow:${workflow.id}`);
    }
    return out;
  }, [props.processes, props.workflows]);
  const stops = useNativeOperations(activeStops);
  // Each stopped subagent's Resume as it goes, as the page's own rows keep it (ResumeControl.tsx).
  const resumes = useResumeRuns();
  const resumeAgent = props.resumeSubagent?.resumeAgent;
  const sourceFiles = useNativeSourceFiles(props.onOpenSourceFile, t);
  const [localReveal, setLocalReveal] = useState<NativeSessionInfoModel["reveal"]>();
  // The person's choices inside the sections (the page's components keep these in their own state).
  const [openLists, setOpenLists] = useState<ReadonlySet<string>>(new Set());

  // A connector still connecting says so only once that has lasted the shared bound (connectors.ts).
  const connectorsPendingShown = useConnectionQuiet(
    (props.summary?.mcpServers ?? []).some((server) => server.status === "pending"),
  );
  const [changesAll, setChangesAll] = useState(false);
  const [outputsAll, setOutputsAll] = useState(false);
  const [usageAll, setUsageAll] = useState(false);
  const [usageSort, setUsageSort] = useState<UsageSort>("cost");
  const hasSessionUsage = useMemo(
    () => props.allSessions?.some((entry) => entry.usageStats) ?? false,
    [props.allSessions],
  );
  const usageRanked = useMemo(
    () => (shown && state.sections.usage ? byUsage(props.allSessions ?? [], usageSort) : []),
    [shown, state.sections.usage, props.allSessions, usageSort],
  );
  const [subagentsAll, setSubagentsAll] = useState(false);
  const [endedOpen, setEndedOpen] = useState(false);
  const [finishedOpen, setFinishedOpen] = useState(false);
  const { phases, onPhase } = useNativeWorkflowPhases(shown && state.sections.tasks ? props.workflows : []);
  // Order follows a drag in any pane.
  useSectionOrder();
  // The sections the person turned off in Settings (shownSections.ts).
  const hiddenSections = useSessionInfoHiddenSections();
  useEffect(() => {
    if (shown) onShowUsage?.();
  }, [shown, onShowUsage]);
  // Elapsed times tick while anything listed still runs, a workflow included.
  const live =
    shown &&
    (props.agents.some((agent) => agent.state === "running") ||
      props.sessions.some((session) => session.state === "running") ||
      props.processes.some((process) => process.state === "running") ||
      props.transcriptTasks.some((task) => task.state === "running") ||
      props.workflows.some((workflow) => workflow.state === "running" || workflow.state === "pending"));
  const tickingNow = useNow(live);
  // Moves once, when the earliest wakeup or cron job still ahead ends (no per-second poll).
  const scheduledNow = useScheduledClock(props.made?.scheduled ?? NO_SCHEDULED);
  const now = Math.max(tickingNow, scheduledNow);
  const chatId = summary?.sessionId;
  const { onSetRunningLimit, onReconnectMcp } = props;
  const setRunningLimit =
    onSetRunningLimit && chatId && !summary?.peer
      ? (maxRunning: number | null, from?: number) => onSetRunningLimit(chatId, maxRunning, from)
      : undefined;
  const limit = useSubagentLimitController({
    chatId,
    limits: summary?.subsessionLimits,
    onSet: setRunningLimit,
  });
  const local = opensProcessTerminal(summary);
  // A command's row shows its call where its terminal cannot open; a wakeup or cron job's row shows
  // the call that made it on any chat (tasks.ts `scheduledRow`).
  const showsCalls =
    shown &&
    !!props.onShowCall &&
    ((!local &&
      sessionInfoLists(props.processes, props.transcriptTasks, props.listed).tasks.some((task) => task.toolCallId)) ||
      (props.made?.scheduled?.length ?? 0) > 0);
  const calls = useMemo(() => {
    if (!showsCalls) return undefined;
    const out = new Set<string>();
    const rows = props.rows;
    for (let r = 0; r < rows.length; r += 1) {
      const items = rows[r]!.items;
      if (!items) continue;
      for (let i = 0; i < items.length; i += 1) {
        const id = items[i]!.tool?.id;
        if (id) out.add(id);
      }
    }
    return out;
  }, [showsCalls, props.rows]);
  const { reconnecting, reconnect } = useMcpReconnect(onReconnectMcp);
  // A Cloud chat's machine card, the composer chip's own (useMachineCard), drawn as native rows (environment.ts).
  // A Cloud v2 chat's machine is the bridge's word (cloudV2.ts `cloudV2Machine`): its size and whether it is awake.
  // The account's machine list names it ("machine-3") and says its own state: a thread idles while its machine pauses.
  // Read again while the panel shows a v2 chat.
  const listedMachines = useCloudMachines();
  useMachineRefresh(shown && isCloudV2Chat(source), refreshCloudMachines);
  const v2Machine = useMemo(
    () => cloudV2Machine(source, t, machineNow.name ?? "", listedMachines),
    [source, t, machineNow.name, listedMachines],
  );
  const cardComputer = useMemo(
    () =>
      machineNow.kind === "cloud" && machineNow.name
        ? {
            id: machineNow.name,
            label: v2Machine?.name || machineNow.name,
            kind: "cloud",
            ...(v2Machine ? { cloudMachine: v2Machine, noReadings: true } : {}),
          }
        : undefined,
    [machineNow.kind, machineNow.name, v2Machine],
  );
  const machineCard = useMachineCard(cardComputer, cardComputer !== undefined);
  // The machine row's menu: the composer chip's (MachineChip.tsx), from the same `pane.tabState` state and actions.
  const header = useHeaderState();
  const isBridgeChat = isCloudV2Chat(summary);
  // Cloud v2 (cloudV2Place.ts): shared remote guard ensures non-bridge remote/Cloud/SSH chats keep header.place.
  const v2Place = useCloudV2Place(
    header.place,
    summary?.sessionId,
    useAutoCloudLab(),
    isBridgeChat
      ? { onBridge: true, moved: summary?.cloudV2?.moved }
      : machineNow.kind !== "local"
        ? { onBridge: false, remote: true }
        : undefined,
  );
  const machineHookName = useMachineName(machineNow.kind, machineNow.name).name;
  const machineTitle = v2Machine?.name || machineHookName;
  const sessionForMenu = summary?.sessionId;
  const [pendingMove, setPendingMove] = useState<PendingMachineMove | undefined>();
  const [moveError, setMoveError] = useState<{ session: string; message: string } | undefined>();
  // Refresh machine move targets and Cloud machines whenever the native Session Info panel opens.
  useEffect(() => {
    if (!shown || !sessionForMenu || !SESSION_INFO_MACHINE_MOVES) return;
    let cancelled = false;
    void refreshCloudMachines();
    void callNative("pane.tabState", { refresh: true }).then(
      (state) => {
        if (!cancelled) setHeaderState(state);
      },
      () => undefined,
    );
    return () => {
      cancelled = true;
    };
  }, [shown, sessionForMenu]);
  const sessionPlace =
    v2Place && (!v2Place.move?.session || v2Place.move.session === sessionForMenu) ? v2Place : undefined;
  const currentMachineWhere = { kind: machineNow.kind, ...(machineNow.name ? { name: machineNow.name } : {}) };
  const activePending = reconcilePendingMachineMove(pendingMove, sessionForMenu, currentMachineWhere, sessionPlace);
  useEffect(() => {
    if (pendingMove !== activePending) setPendingMove(activePending);
  }, [pendingMove, activePending]);
  const effectivePlace =
    sessionForMenu && activePending && sessionPlace?.move?.state !== "moving"
      ? syntheticMovingPlace(
          sessionPlace,
          sessionForMenu,
          activePending.direction,
          activePending.startedMs,
          currentMachineWhere,
        )
      : sessionPlace;
  const machineState = machineChipState(effectivePlace);
  const machineWorking = effectivePlace?.move?.state === "moving" || effectivePlace?.status?.phase === "moving";
  const machineStateKey = STATE_WORDS[machineState];
  const machineStateWord = machineStateKey ? t(machineStateKey) : undefined;
  const machineMenu = useMemo(() => {
    if (!sessionForMenu || !SESSION_INFO_MACHINE_MOVES) return undefined;
    const offloads = offloadsOf(header.moves);
    const cloud = props.cloud;
    // A refused move, Cancel or Retry is said in the pane, as the web row's (MachineRowMenu.tsx), never dropped.
    const say = cloud?.say ? (text: string) => cloud.say?.(text) : undefined;
    const moves = sessionMachineMoves(sessionForMenu, say, callNative, {
      onStart: (direction) => {
        setMoveError(undefined);
        setPendingMove({
          session: sessionForMenu,
          direction,
          startedMs: Date.now(),
          fromKind: machineNow.kind,
          fromName: machineNow.name,
          sawHostMoving: false,
        });
      },
      onSettled: () => setPendingMove((current) => (current?.session === sessionForMenu ? undefined : current)),
      onError: (message) => setMoveError({ session: sessionForMenu, message }),
    });
    const where = machineWhere(effectivePlace, {
      kind: machineNow.kind,
      ...(machineNow.name ? { name: machineNow.name } : {}),
    });
    return machineMenuEntries(
      {
        onCloud: where.kind === "cloud",
        where,
        ...(machineTitle ? { shownName: machineTitle } : {}),
        place: effectivePlace,
        offloads,
        offloadReasons: offloadReasonsOf(offloads, header.moveReasons),
        targets: header.moveTargets,
        cloudMachines: listedMachines,
        actions: machineChipActions(sessionForMenu, moves.move, moves.moveTo, say),
        ...(props.machineName ? { localName: props.machineName } : {}),
        ...(moveError?.session === sessionForMenu ? { moveError: moveError.message } : {}),
        ...(cloud?.modes?.length
          ? {
              choices: {
                modes: cloud.modes,
                pin: cloud.view.pin,
                blocked: cloud.blocked,
                setPin: (pin) => {
                  setMoveError(undefined);
                  cloud.setPin(pin);
                },
                ...(say ? { say } : {}),
              },
            }
          : {}),
      },
      t,
    );
  }, [
    sessionForMenu,
    effectivePlace,
    header.moves,
    header.moveReasons,
    header.moveTargets,
    listedMachines,
    props.cloud,
    machineNow.kind,
    machineNow.name,
    machineTitle,
    props.machineName,
    moveError,
    t,
  ]);
  const actions = new NativeInfoActions();
  const sections: (NativeInfoSection | undefined)[] = [];
  if (shown) {
    const sources = props.made?.sources ?? [];
    sections.push(
      environmentSection(
        {
          summary,
          machineName: props.machineName,
          peerKinds: props.peerKinds,
          place: props.place,
          repository: props.repository,
          grants: props.grants,
          remoteControl: props.remoteControl,
          cloud: props.cloud,
          ...(machineMenu ? { machineMenu } : {}),
          ...(machineTitle ? { machineTitle } : {}),
          ...(machineWorking ? { machineWorking: true } : {}),
          ...(machineStateWord ? { machineStateWord } : {}),
          ...(v2Machine?.id ? { machineHelp: v2Machine.id } : {}),
          ...(machineCard.model
            ? { machineCard: { model: machineCard.model, ...(machineCard.wake ? { wake: machineCard.wake } : {}) } }
            : {}),
          // The Cloud chat's environment and repositories are cmux Cloud's: none while it is off by release flag.
          cloudRepositoryAvailable: props.cloudRepositoryAvailable && releaseFlagOn("cloudRelease"),
          onAddCloudRepository: cloud.open,
          ...(releaseFlagOn("cloudRelease")
            ? { onOpenCloudEnvironment: () => openCloudEnvironment({ section: "overview" }) }
            : {}),
          attachedCloudRepos: cloud.attachedRepos,
          pendingCloudRepos: cloud.pendingRepos,
          onOpenFolder: props.onOpenFolder,
          onOpenUrl: props.onOpenUrl,
          onShareScreen: screenSharing.run,
          screenShareKind: screenSharing.kind,
          screenShareNote: screenSharing.note,
        },
        actions,
        t,
      ),
      contextSection(
        {
          usage: contextUsage,
          breakdown: summary?.contextBreakdown,
          agent: props.agent,
          language,
          open: state.sections.context,
          onCompact: props.onCompact,
          openLists,
          onToggleList: (id) =>
            setOpenLists((was) => {
              const next = new Set(was);
              if (!next.delete(id)) next.add(id);
              return next;
            }),
        },
        actions,
        t,
      ),
      connectorsSection(
        {
          servers: summary?.mcpServers ?? [],
          onReconnect: reconnect,
          open: state.sections.connectors,
          reconnecting,
          imessage,
          pendingShown: connectorsPendingShown,
        },
        actions,
        t,
      ),
      changesSection(
        {
          pullRequests: visibleChanges(props.made?.pullRequests ?? [], props.statuses),
          statuses: props.statuses,
          onOpenBeside: props.onOpenUrl,
          onCopyText: (text) => postNative("pane.copyText", { text }).catch(() => copyText(text)),
          open: state.sections.changes,
          expanded: changesAll,
          onExpandedChange: setChangesAll,
        },
        actions,
        t,
      ),
      sourcesSection(
        {
          sources,
          ...(summary?.additionalDirectories ? { folders: summary.additionalDirectories } : {}),
          cwd: summary?.cwd,
          onOpenFile: sourceFiles.open,
          onRemoveFolder: props.onRemoveFolder,
          failures: sourceFiles.failures,
          onOpenBeside: props.onOpenUrl,
          expanded: state.sourcesAll,
          onExpandedChange: setSessionInfoSourcesAll,
          open: state.sections.sources,
        },
        actions,
        t,
      ),
      outputsSection(
        {
          files: (props.made?.outputs ?? []) as readonly TurnFile[],
          links: props.links,
          produced: props.produced,
          repository: props.repository,
          artifacts: props.artifacts,
          documents: props.documents,
          onOpenFile: props.onOpenOutput,
          onOpenArtifacts: props.onOpenArtifacts,
          onOpenDocument: props.onOpenDocument,
          onOpenUrl: props.onOpenUrl,
          open: state.sections.outputs,
          expanded: outputsAll,
          onExpandedChange: setOutputsAll,
        },
        actions,
        t,
      ),
      subagentsSection(
        {
          language,
          open: state.sections.subagents,
          agents: props.agents,
          harness: summary?.harness,
          workflows: props.workflows,
          waiting: props.waiting,
          sessions: props.sessions,
          limits: summary?.subsessionLimits,
          onSet: setRunningLimit
            ? (max, from) => {
                limit.set(max, from);
                return Promise.resolve();
              }
            : undefined,
          onStep: setRunningLimit ? limit.step : undefined,
          pendingMax: limit.pendingMax,
          limitState: limit.state,
          onOpen: props.onOpenSubagent,
          ...(resumeAgent && {
            resume: {
              capabilities: props.resumeSubagent?.retryCapabilities,
              run: (agent) => resumes.run(agent, resumeVersion(agent), resumeAgent),
              shown: (agent) => resumes.shown(agent.id, resumeVersion(agent)),
            },
          }),
          onOpenSession: props.onOpenSession,
          now,
          connectionQuiet,
          showAll: subagentsAll,
          onShowAll: setSubagentsAll,
          endedOpen,
          onEndedOpen: setEndedOpen,
        },
        actions,
        t,
      ),
      tasksSection(
        {
          open: state.sections.tasks,
          processes: props.processes,
          transcriptTasks: props.transcriptTasks,
          agentSide: props.agentSide,
          listed: props.listed,
          scheduled: props.made?.scheduled ?? NO_SCHEDULED,
          language,
          workflows: props.workflows,
          local,
          calls,
          onShowCall: props.onShowCall,
          onOpenBackgroundTask: openBackgroundTask,
          onStopProcess:
            props.onStopProcess &&
            ((id) => stops.run(`process:${id}`, () => props.onStopProcess!(id)) ?? Promise.resolve()),
          onStopWorkflow:
            props.onStopWorkflow &&
            ((id) => stops.run(`workflow:${id}`, () => props.onStopWorkflow!(id)) ?? Promise.resolve()),
          operations: stops.operations,
          onOpenWorkflowAgent: props.onOpenWorkflowAgent,
          onOpenUrl: props.onOpenUrl,
          now,
          finishedOpen,
          onFinishedOpen: setFinishedOpen,
          phases,
          onPhase,
        },
        actions,
        t,
      ),
    );
  }
  if (shown)
    sections.push(
      usageSection(
        {
          own: summary?.usageStats,
          timeBreakdown: summary?.timeBreakdown,
          onShowTurn: props.onShowTurn,
          planLimits: typeof summary?.usageLimits === "object" ? summary.usageLimits : undefined,
          sessions: props.allSessions ?? [],
          chatId,
          onOpen: props.onOpenChat,
          onCompact: props.onCompact,
          onShowSubagents: sections.some((section) => section?.id === "subagents")
            ? () => {
                setSessionInfoSection("subagents", true);
                setLocalReveal({ section: "subagents", at: Date.now() });
              }
            : undefined,
          locale: language,
          open: state.sections.usage,
          expanded: usageAll,
          onExpandedChange: setUsageAll,
          sort: usageSort,
          onSortChange: setUsageSort,
          ranked: usageRanked,
          hasSessionUsage,
        },
        actions,
        t,
      ),
    );
  const info: NativeSessionInfoModel = {
    open: shown && !cloud.picker && !environmentEditor,
    width: props.width,
    top: props.top,
    side: props.side,
    ...(props.foot !== undefined ? { foot: props.foot } : {}),
    ...(props.overChat ? { overChat: true } : {}),
    label: props.label,
    ...(props.title ? { title: props.title } : {}),
    ...(props.onBack ? { back: actions.add("scope.back", props.onBack), backLabel: props.backLabel } : {}),
    ...((props.revealed ?? localReveal) ? { reveal: props.revealed ?? localReveal } : {}),
    sections: orderSections(sections, t, hiddenSections),
  };
  // The page's popups over the App's panel: it steps behind them (overlays.ts).
  useNativeOverlayReport(info.open);
  // The page's trackpad pinch: the App's panel zooms and pans with it (pinch.ts).
  useNativePinchReport(info.open);
  usePostSessionInfo(info, actions, () => {
    if (props.revealed) props.onRevealed?.();
    else setLocalReveal(undefined);
  });
  return cloudSession && cloud.picker ? (
    <CloudRepositoryPicker
      session={cloudSession}
      anchor={cloud.anchor}
      point={cloud.picker}
      open
      onOpenChange={(open) => {
        if (!open) cloud.close();
      }}
      onAttached={cloud.attached}
    />
  ) : null;
}

function omitRecordKey<T>(record: Readonly<Record<string, T>>, key: string): Record<string, T> {
  if (!Object.hasOwn(record, key)) return record as Record<string, T>;
  const next: Record<string, T> = {};
  for (const entryKey in record) {
    if (Object.hasOwn(record, entryKey) && entryKey !== key) next[entryKey] = record[entryKey]!;
  }
  return next;
}

function useMcpReconnect(onReconnectMcp: ((server: string) => Promise<unknown> | unknown) | undefined) {
  const [reconnecting, setReconnecting] = useState<Readonly<Record<string, "reconnecting" | "failed">>>({});
  const reconnectingServers = useRef(new Set<string>());
  const reconnect = useMemo(
    () =>
      onReconnectMcp &&
      ((server: string) => {
        if (reconnectingServers.current.has(server)) return Promise.resolve();
        reconnectingServers.current.add(server);
        setReconnecting((was) => ({ ...was, [server]: "reconnecting" }));
        return Promise.resolve()
          .then(() => onReconnectMcp(server))
          .then(
            () => setReconnecting((was) => omitRecordKey(was, server)),
            () => setReconnecting((was) => ({ ...was, [server]: "failed" })),
          )
          .finally(() => reconnectingServers.current.delete(server));
      }),
    [onReconnectMcp],
  );
  return { reconnecting, reconnect };
}
