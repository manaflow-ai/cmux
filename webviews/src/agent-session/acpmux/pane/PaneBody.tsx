// AcpmuxPane's pane body (RFD 0046 step 2.2): the drawn tree around the chat (its New Tab page,
// header, transcript, side panels, asks, composer slot and dialogs), moved out of App.tsx as it was.
// A plain render function AcpmuxPane calls inline for its `pane`, so React sees the same element
// tree (no component boundary of its own); every hook stays in AcpmuxPane, and this holds no state.
import { isPageHidden } from "../../../ui/visibleInterval";
import type { HatPillPlace } from "../hatPillPlace.experiment";
import type React from "react";
import type { createCloudPlanSubscribe } from "../cloudPlanSubscribe";
import type { sideChatRow } from "../header/sideChatRow";
import type { useSummaryCard } from "../summary/cardState";
import type { useNeedsYou } from "../needsYou/useNeedsYou";
import type { cloudFolderGrants } from "../cloudRun";
import type { useCheckpoints } from "../checkpoints/controller";
import type { usePeerCloudMachine } from "../peerCloudMachine";
import type { useFolderTrustAsk } from "../useFolderTrustAsk";
import type { useCloudChatRecovery } from "../useCloudChatRecovery";
import type { useSessionInfo } from "../session-info/useSessionInfo";
import type { SaveDocument } from "../conversation/ArtifactPanel";
import { BrowserSidebar } from "../browser/BrowserSidebar";
import { Activity } from "react";
import { ChatViewParked } from "../pickerOpeners";
import { LivePresenceStack, LiveTypingLine } from "../multiplayer/LivePresence";
import { CloudStartView, ShareDialogHost } from "../lazyScreens";
import { holdComposerPlace } from "../composer/composerHandover";
import { hasNativeHost } from "../native";
import { CloudEnvironmentEditor } from "../CloudEnvironmentEditor";
import { FOCUS_LOCATION_EVENT, type NewTabHost, type NewTabChat } from "../newTabModel";
import type { NewTabStartFailure } from "../newtab/StartFailure";
import type { NewTabScreenActions } from "../newtab/NewTabScreen";
import { LazyNewTabPage, LazyNewTabScreen } from "../newtab/lazyNewTab";
import { SurfaceHidden } from "../../../ui/surfaceHidden";
import { HistoryScreen } from "../lazyScreens";
import { openCloudEnvironment } from "../cloudEnvironment";
import { NewTabClock } from "../newtab/NewTabClock";
import { historyPages } from "../queue/historyPages";
import type { AllChatsPage } from "../newtab/allChatsListModel";
import { newTabScreenActions } from "../newtab/screenActions";
import { cloudSendAgent } from "../cloudModePick";
import { cloudAgentPick, cloudStartPick } from "../cloudAgentPick";
import type { CloudLastPick } from "../cloudLastPick";
import type { NewChatModeBucket } from "../newChatMode";
import { jumpSide } from "../jumpPlace";
import type { ComposerPlace } from "../composerPlace.experiment";
import { StyleSwitch } from "../newtab/StyleSwitch";
import { screenTemplate, shownTemplate, pageStyle, pickNewTabStyle } from "../newtab/templates";
import { newTabPageSubmit } from "../newtab/pageSubmit";
import type { ComposerAttachment, DroppedKind, KnownPaths } from "../attachments";
import { LocalCloneStart, type HeldCloneDraft } from "../localCloneStart";
import { EmptyState } from "../EmptyState";
import { TourStartContext } from "../repoTour/tourBlockModel";
import { ChatUnavailableState } from "../ChatUnavailableState";
import type { ComputerUsePreviewMove } from "../computerUse/computerUsePreview";
import { translate, type Translate } from "../i18n";
import { LINK_DOWN_SAID_MS } from "../afterDelay";
import { PeerCopyBanner } from "../PeerCopyBanner";
import type { ExportOutcome } from "../Inspector";
import type { ReadInspectorHistory } from "../InspectorTiming";
import { Inspector } from "../lazyScreens";
import { SummaryButton } from "../summary/SummaryButton";
import { chatProcessesHere } from "../processTerminal";
import {
  ArtifactPanel,
  BackgroundTasksPanel,
  ComputerUsePreviewCard,
  NewTabAppSlot,
  PastChat,
  WorkflowSideTab,
} from "../lazyScreens";
import { AgentTonesContext } from "../subagents/agentTones";
import { isWaitingForWords, type Dictation, type DictationField } from "../dictation";
import { DictationMic } from "../DictationMic";
import { DictationNotice } from "../DictationNotice";
import { AgentNamesContext, AgentOpenContext } from "../conversation/agentNames";
import { BackgroundTaskOutputContext, type BackgroundTaskOutputReader } from "../conversation/backgroundTaskOutput";
import { turnView } from "../conversation/turns";
import { changeArtifactPin, type OpenedArtifact } from "../conversation/artifactPin";
import { ShortcutsContext } from "../shortcuts";
import { PaneLoadingMark } from "../PaneLoadingMark";
import { NeedsYouButton } from "../needsYou/NeedsYou";
import { ImageViewer } from "../conversation/ImageViewer";
import { ImageViewerContext } from "../conversation/imageViewerContext";
import { ChatHeaderInlineStatus, ChatHeaderStatus } from "../header/ChatHeaderStatus";
import { ChatHeaderTools } from "../header/ChatHeaderTools";
import { HEADER_ACTIONS, type ChatMenuItem, filesFolder } from "../header/chatHeaderToolsModel";
import { ThreadTitle } from "../header/ThreadTitle";
import { setHeaderState } from "../header/headerState";
import { tabRowStyle, type TabRow } from "../header/tabRow";
import { cloudStartFolder, newTabProjectPick, type CloudSignInRetry } from "../cloudRun";
import { configureQuickActions, quickActions, type QuickActionMode } from "../header/quickActions";
import { ChatDisplaySettings } from "../ChatDisplaySettings";
import { afterDeleteDismiss } from "../header/deleteDismiss";
import { DeleteChatDialog } from "../header/DeleteChatDialog";
import { ToastLayer } from "../ToastLayer";
import { SubagentClockContext } from "../subagents/subagentGroupModel";
import { NewProjectUnsupported } from "../newtab/newProjectUnsupported";
import { newWorktree, cloneRepository } from "../startFolderModel";
import { LiveChatChoice } from "../LiveChatChoice";
import { HandoffReviewMessage } from "../handoff/ReviewMessage";
import { withExtensionCommands, withToolCommands } from "../composer/extensionCommands";
import { ReplayScreen } from "../replay/ReplayScreen";
import { recordSteer, type SteerAct } from "../steerQueue/log";
import { SteerQueue, type SteerActions } from "../steerQueue/SteerQueue";
import { StatusIsland } from "../statusIsland/StatusIsland";
import { sandboxRetryable, type SandboxTab, type RunModeRows, type SandboxRun } from "../sandboxRun";
import { SandboxRunView } from "../lazyScreens";
import { PaneFeatureTips } from "../featureTips";
import { callNative } from "../callNative";
import { pullRequestActionPrompt } from "../header/pullRequestActionPrompt";
import type { EvacuateState } from "../place/placeModel";
import type { EvacuateActions } from "../place/usePlace";
import { openOfferChat } from "../rows/rowActions";
import { VirtualTranscript } from "../VirtualTranscript";
import { SpareRehearsal } from "../spareRehearsal";
import { LiveTreePill } from "../header/LiveTreePill";
import { chatMenuHasRows } from "./chatMenu";
import { NewTabComposerChips } from "./ComposerChips";
import type { AcpmuxSnapshot, paneHeader } from "../model";
import type { AcpmuxDirectClient } from "../direct";
import type { SteerItem } from "../steerQueue/model";
import type { IslandState } from "../statusIsland/model";
import type { EmptyChatComposerPosition } from "../composerSettings";
import type { TrayHandleSide } from "../chatDisplay";
import type { CmuxCommand, CmuxCommandResult } from "../cmuxCommands";
import type { SendGesture } from "../heldPrompt";
import type { CloudChatHintState } from "../cloudChatHintModel";
import type { CloudGitHubHintController } from "../cloudGitHubHintModel";
import type { CloudStartProgress } from "../cloudStartProgress";
import type { SendToCloud } from "./useCloudSend";
import type { UploadProgressReport, UploadResult } from "../cloudUploads";
import type { SlashCommand } from "../slashCommands";
import type { CloudMachine } from "../cloudMachines";
import type { Project } from "../ProjectChooser";
import type { ExtraFolderDraft } from "../extraFolders";
import type { ShellRuns } from "../shell/shellRuns";
import type { EventRecord } from "../direct/records";
import type { Folds } from "../conversation/viewFolds";
import type { RowProps } from "../rows/rowProps";
import type { TurnFile } from "../diffTypes";
import type { PathRef } from "../diff";
import type { UnderHeaderLines } from "../header/underHeader";
import type { ChatUnavailable } from "../chatUnavailable";
import type { ComputerUsePreview } from "../computerUse/computerUsePreview";
import type { ComputerUsePlace } from "../computerUse/computerUseState";
import type { ComposerWake } from "../Composer";
import type { Handoff } from "../handoff/protocol";
import type { HandoffStrings } from "../handoff/strings";
import type { PastTurn } from "../pastChatModel";
import type { TourTask } from "../repoTour/tourModel";
import type { PerfSend } from "../perfReporter";
import type { NoticeQueue } from "../../../ui/NoticeStack";
import type { Artifact } from "../conversation/artifactPreview";
import type { BackgroundGroup } from "../backgroundTasks/backgroundTasks";
import type { BackgroundFocus } from "../backgroundTasks/openBackgroundTasks";
import type { TranscriptRead } from "../summary/workflowTranscript";
import type { BackgroundCommand } from "../session-info/processes";
import type { ChatImage } from "../conversation/chatImages";
import type { WorkflowSummary, WorkflowAgent } from "../summary/workflow";
import type { Held } from "./paneHeld";

/** Saves the inspector's export through the host's save panel (`pane.saveLog`): true is saved, false a cancelled panel. A host without it, or one that refuses the log, leaves the inspector to copy it. */
async function saveLogNatively(text: string, suggestedName: string): Promise<ExportOutcome> {
  try {
    return (await callNative<boolean>("pane.saveLog", { text, suggestedName })) === true ? "saved" : "cancelled";
  } catch {
    return "unavailable";
  }
}

/// The New Tab page shows only with its host (App.tsx `showNewTab` reads `newTab !== undefined`), and
/// the Cloud start view only with its progress (`cloudStartShown`): each pair passes as one, so the
/// tree reads `newTab` and `cloudStart` as set where AcpmuxPane's render did.
type NewTabShown = { showNewTab: true; newTab: NewTabHost } | { showNewTab: false; newTab: NewTabHost | undefined };
type CloudStartShown =
  | { cloudStartShown: true; cloudStart: CloudStartProgress }
  | { cloudStartShown: false; cloudStart: CloudStartProgress | undefined };

/// What AcpmuxPane's render hands its pane body: each value as the render worked it out.
export type PaneBodyDeps = NewTabShown &
  CloudStartShown & {
    /// One stable caller per place for an inline callback (paneHeld.ts), so a token draws no chrome.
    held: Held;
    knowsWhatItIs: boolean;
    /// The header's tools are unseen until the host's first snapshot is in (App.tsx `headerToolsWait`).
    headerToolsWait: boolean;
    shortcuts: Readonly<Record<string, string>>;
    setShell: React.Dispatch<React.SetStateAction<HTMLElement | null>>;
    inTabRow: boolean;
    hasLivePresence: boolean;
    nativeHeaderFallback: boolean;
    setNativeHeaderFallback: (fallenBack: boolean) => void;
    header: ReturnType<typeof paneHeader>;
    soloTab: boolean;
    tabRow: TabRow;
    ownBackgroundPane: boolean;
    composerSnapshot: AcpmuxSnapshot;
    t: Translate;
    connected: boolean;
    snapshot: AcpmuxSnapshot;
    selectSession: (sessionId: string) => void;
    directClient: React.RefObject<AcpmuxDirectClient | undefined>;
    steering: boolean;
    steerQueueOn: boolean;
    steerItems: SteerItem[];
    steerNow: number;
    steerActions: SteerActions;
    setSteering: React.Dispatch<React.SetStateAction<boolean>>;
    setSteerLog: React.Dispatch<React.SetStateAction<SteerAct[]>>;
    statusIsland: IslandState | undefined;
    needsYou: ReturnType<typeof useNeedsYou>;
    freshView: boolean;
    /// A prompt sent while its GitHub repository gets ready here (cmux#76281): the chat shows it with that step.
    heldGitHubDraft: HeldCloneDraft | undefined;
    emptyChatComposerPosition: EmptyChatComposerPosition;
    reviewing: boolean;
    inspectorOpen: boolean;
    summaryCard: ReturnType<typeof useSummaryCard>;
    jumpPlaceArm: "center" | "end" | "start" | "corner";
    composerPlaceArm: ComposerPlace;
    trayHandle: TrayHandleSide;
    /** The hat-pill-place arm while the tucked hat's pill shows (jumpPlace.css), else undefined. */
    hatPill: HatPillPlace | undefined;
    chatMinimapBeside: boolean;
    hasBottomAsk: boolean;
    setPaneMain: (element: HTMLDivElement | null) => void;
    setToastTop: React.Dispatch<React.SetStateAction<HTMLDivElement | null>>;
    harnessesOpen: boolean;
    postOnboardingAgentsNode?: React.ReactNode;
    newTabApp: string | undefined;
    setNewTab: React.Dispatch<React.SetStateAction<NewTabHost | undefined>>;
    folderAskView: React.JSX.Element | null;
    newTabGeneration: number;
    setNewTabAppGone: React.Dispatch<React.SetStateAction<number | undefined>>;
    newTabAdoptions: number;
    handleCmuxCommand: (
      command: CmuxCommand,
      typedArgs?: string,
      fresh?: boolean,
      attachments?: ComposerAttachment[],
      gesture?: SendGesture,
    ) => CmuxCommandResult;
    importFile: (file: File) => Promise<void>;
    importError: string | undefined;
    sandbox: SandboxTab;
    newTabStartMachine: string | undefined;
    newTabStartMachineFolder: string | undefined;
    leaveNewTabDraft: (text: string, attachments: ComposerAttachment[]) => void;
    takeNewTabDraft: () => { text: string; attachments: ComposerAttachment[] } | undefined;
    initialNewProject: boolean;
    cloudPickPending: boolean;
    takeCloudPick: () => void;
    cloudHintShown: boolean;
    cloudHint: CloudChatHintState;
    cloudGitHubHintShown: boolean;
    cloudGitHubHint: CloudGitHubHintController;
    newTabRunMode: RunModeRows | undefined;
    /// The project the New Tab page shows (its Cloud options are remembered per project).
    onNewTabProject: (project: string | undefined) => void;
    cloudWaitsForCheck: boolean;
    cloudHeld: "checking" | { refusal: string; prompt: string; cwd?: string | undefined } | undefined;
    setCloudHeld: React.Dispatch<
      React.SetStateAction<"checking" | { refusal: string; prompt: string; cwd?: string | undefined } | undefined>
    >;
    openCloudChatWith: (start: { prompt?: string | undefined; cwd?: string | undefined }) => Promise<unknown>;
    retryCloudStart: () => void;
    cloudSignInRetry: CloudSignInRetry;
    cloudPlanStore: ReturnType<typeof createCloudPlanSubscribe>;
    runCloudHere: (expectedKey?: string) => void;
    dismissCloudFailure: () => void;
    switchTeamAndRetry: (team: { id: string }) => void;
    openNewCloudChatForStart: () => void;
    cloudTooBigActions: {
      onPickRepo: (cwd: string) => void;
      onPickFolder: () => void;
      onStartWithoutFolder: () => void;
    };
    setUpCloud: (action: "connectChatGPT" | "setUpClaude" | "addKey" | "openSettings") => void;
    dismissCloudSetUp: () => void;
    cloudSendHeld: boolean;
    cloudPageHeld: boolean;
    cloudRetryFolder: React.RefObject<{ cwd: string } | { home: true } | undefined>;
    cloudLast: CloudLastPick | undefined;
    modeFor: (bucket: NewChatModeBucket, harness: string | undefined) => string | undefined;
    sendToCloud: SendToCloud;
    sandboxing: boolean;
    startSandbox: (text: string, attachmentCount: number, harness: string | undefined) => string | boolean;
    sandboxNotNow: "sandbox_spent" | "unavailable_now";
    newTabSandboxSent: React.RefObject<boolean>;
    heldBack: React.RefObject<{ text: string; attachments: ComposerAttachment[] }[] | undefined>;
    setSandboxDraftMoved: React.Dispatch<React.SetStateAction<boolean>>;
    connectMachine: (
      kind: "cloud" | "ssh" | "cloudSignIn" | "cloudPage" | "addMachine" | "move" | "bringBack" | "phone",
    ) => undefined;
    dictation: Dictation;
    uploadFiles: (
      files: File[],
      cancelled?: (index: number) => boolean,
      progress?: UploadProgressReport,
    ) => Promise<UploadResult>;
    newTabDictationField: React.RefObject<DictationField | null>;
    sandboxUncheckedNotice: boolean;
    sandboxUnchecked: React.JSX.Element;
    trustQuestion: React.JSX.Element | undefined;
    quick: boolean;
    localPaths: (kind: DroppedKind, files: File[], gestureAt?: number) => Promise<KnownPaths | undefined>;
    commandSession: string | undefined;
    newTabSnapshot: AcpmuxSnapshot;
    pendingCommands: SlashCommand[] | undefined;
    readSessionCommands: (sessionId: string) => Promise<SlashCommand[]>;
    extensionCommands: readonly SlashCommand[];
    /// Computer use and browser use in the `/` and `$` menus (toolMentions.ts).
    toolCommands: readonly SlashCommand[];
    /// Whether a send of `text` from `place` waits for Computer Use (App.tsx, #48541).
    holdsForComputerUseSetup: (
      text: string,
      toast?: boolean,
      place?: ComputerUsePlace,
      opensSetup?: boolean,
    ) => boolean;
    /// A New Tab start that failed before any chat opened: the page came back and says it.
    newTabStartFailure: Omit<NewTabStartFailure, "retry"> | undefined;
    /// Leaves New Tab for a start, keeping the page until it opens a chat or fails (App.tsx).
    leaveNewTabForStart: (sent?: { text: string; attachments: ComposerAttachment[] }) => void;
    newTabKnownProjects: readonly string[] | null;
    startFolder: string | undefined;
    onNewTabPromptTyped: (text: string, target?: { harness?: string; cwd?: string }) => void;
    onCloudMachinePicked: (machine: CloudMachine | undefined, peer?: string | null) => void;
    cloudOfferable: boolean;
    cloudFolderGrant: ReturnType<typeof cloudFolderGrants>;
    handshaken: boolean;
    newTabChatsPending: boolean;
    machineName: string | undefined;
    newTabProjects: Project[];
    extraFolderDraft: ExtraFolderDraft | undefined;
    setExtraFolderDraft: React.Dispatch<React.SetStateAction<ExtraFolderDraft | undefined>>;
    registryChips: React.ComponentType<{ snapshot: AcpmuxSnapshot }> | undefined;
    runNewTabPlusSearch: (id: string) => Promise<unknown>;
    withSubmitAfterHandshake: (actions: NewTabScreenActions) => NewTabScreenActions;
    requestFolder: (cwd: string, use: (folder: string) => void, cancel?: (refusal?: unknown) => void) => Promise<void>;
    newTabStartGeneration: React.RefObject<number>;
    showAllChats: () => undefined;
    setProjectDraft: React.Dispatch<React.SetStateAction<string | undefined>>;
    shellRuns: ShellRuns;
    harnessesPage: React.JSX.Element;
    contextOpen: boolean;
    contextPage: React.JSX.Element;
    whenHandshaken: (run: () => void) => void;
    chatFromNewTab: (text: string, cwd?: string, attachments?: ComposerAttachment[], chat?: NewTabChat) => void;
    newTabFieldEdited: (text: string) => void;
    replaying: string | undefined;
    loadReplay: () => Promise<EventRecord[]>;
    setReplaying: React.Dispatch<React.SetStateAction<string | undefined>>;
    folds: Folds;
    minimapVisible: boolean;
    noDismissRegistry: {
      recap: React.NamedExoticComponent<RowProps>;
      memoryOffer: React.NamedExoticComponent<RowProps>;
      presetApproval: React.NamedExoticComponent<RowProps>;
    };
    toggleActivity: (id: string, covers?: readonly string[]) => void;
    showsChatView: boolean;
    premountsChatView: boolean;
    chatViewMount: React.RefObject<{ shown: boolean; key: number }>;
    soloUnder: boolean;
    shellCardUnder?: boolean;
    parkStyle: React.CSSProperties | undefined;
    parked: boolean;
    chatName: string;
    renameFromTitle: (() => void) | undefined;
    /// What the header says: the chat's title, or a subagent's own pane's
    /// title and "Subagent of <chat>" (subagents/subagentPanes.ts `paneHeading`).
    heading: { title: string; of?: string; renamable: boolean };
    titleTrail: readonly string[] | undefined;
    tabRowTools: (element: HTMLElement | null) => void;
    liveTreeEnabled: boolean;
    readLiveTree: () => Promise<unknown>;
    shareOpen: boolean;
    setShareOpen: React.Dispatch<React.SetStateAction<boolean>>;
    sessionInfo: ReturnType<typeof useSessionInfo>;
    readOnlySubagent: boolean;
    /// The dock draws the composer and its quiet row (App.tsx `dockFoot`; bottomStack.css `data-foot`).
    dockFoot: boolean;
    localCwd: string | undefined;
    remoteChat: boolean;
    runSplitAction: (id: string, cwd: string | undefined, mode: QuickActionMode) => void;
    lastEditTurn: { key: string; rowId: string; files: TurnFile[]; pathsOnly: PathRef[] } | undefined;
    chatCwd: string | undefined;
    toggleChanges: (mode: QuickActionMode) => void;
    previewUrl: string | undefined;
    ignoreFailure: (result: Promise<unknown>) => undefined;
    refreshTabState: () => undefined;
    sideTabs: boolean;
    toggleSideTabs: () => undefined;
    sideChat: ReturnType<typeof sideChatRow>;
    canMove: boolean;
    newTerminal: () => void;
    newBrowser: () => void;
    chatMenu: () => ChatMenuItem[];
    readTabState: (pair?: boolean) => Promise<void>;
    continuing: boolean;
    canContinue: boolean;
    stopContinuing: () => void;
    turnWorking: boolean;
    summaryPanel: React.JSX.Element;
    underHeader: UnderHeaderLines;
    /// An Auto chat's line and kept-changes notice, built by App.tsx; null when there is none.
    autoBanner: React.JSX.Element | null;
    checkpoints: ReturnType<typeof useCheckpoints>;
    cloudUnavailable: ChatUnavailable | undefined;
    cloudRecovery: ReturnType<typeof useCloudChatRecovery>;
    runHeaderAction: (id: string, cwd?: string, mode?: QuickActionMode) => void;
    peerMachine: ReturnType<typeof usePeerCloudMachine>;
    reconnectPeer: (peer: string) => Promise<unknown>;
    previewShown: boolean;
    computerUsePreview: ComputerUsePreview | null;
    /// The Environment card at the chat's top right (session-info/EnvironmentCard.tsx), null when off.
    environmentCardNode: React.JSX.Element | null;
    viewedSandbox: SandboxRun | undefined;
    pendingWake: React.RefObject<ComposerWake | undefined>;
    sandboxWake: React.RefObject<ComposerWake | undefined>;
    setSandboxViewing: React.Dispatch<React.SetStateAction<boolean>>;
    handoff: Handoff | undefined;
    reviewReload: number;
    handoffLabels: HandoffStrings;
    setReviewReload: React.Dispatch<React.SetStateAction<number>>;
    missingRows: boolean;
    pastTurns: PastTurn[] | undefined;
    pastWaitsForTrust: boolean;
    trustAsk: ReturnType<typeof useFolderTrustAsk>;
    githubRepository: string | undefined;
    sandboxView: SandboxRun | undefined;
    sandboxHoldsChat: boolean;
    chatTones: Map<string, number> | undefined;
    chatAgentNames: ReadonlyMap<string, string>;
    chatAgentOpen: { views: ReadonlyMap<string, string>; open: (id: string) => undefined };
    backgroundTaskOutput: BackgroundTaskOutputReader | undefined;
    tourHere: boolean;
    startTourTask: (task: TourTask) => Promise<string>;
    transcript: React.JSX.Element;
    /// The floating preview window of the chat's newest frame (liveFrames/FramesDock.tsx).
    framesDock?: React.JSX.Element;
    displayAnchor: HTMLElement | null;
    setDisplayAnchor: React.Dispatch<React.SetStateAction<HTMLElement | null>>;
    closeInspector: () => void;
    sendPerf: PerfSend;
    /// `_acpmux/history` through the client connected now (the Inspector's Timing tab).
    readInspectorHistory: ReadInspectorHistory;
    setDock: React.Dispatch<React.SetStateAction<HTMLElement | null>>;
    paneToasts: NoticeQueue;
    /// The chat list's place and Evacuate calls (place/usePlace.ts).
    chatListPlace: EvacuateActions;
    /// The running Evacuate, for the chat list (`pane.tabState.evacuate`).
    chatListEvacuate: EvacuateState | undefined;
    toastTop: HTMLDivElement | null;
    asks: React.JSX.Element | null;
    hostLine: React.JSX.Element;
    forkPendingLine: React.JSX.Element | undefined;
    composer: false | React.JSX.Element;
    artifact: OpenedArtifact | undefined;
    /** The open side panel covers the whole pane (a narrow pane, App.tsx `artifactCovers`). */
    artifactCovers: boolean;
    liveArtifact: Artifact | undefined;
    artifactVersionList: readonly Artifact[] | undefined;
    setArtifact: React.Dispatch<React.SetStateAction<OpenedArtifact | undefined>>;
    saveDocumentNatively: SaveDocument;
    backgroundPanel: { sessionId?: string | undefined; expanded: boolean; dismissed: ReadonlySet<string> } | undefined;
    backgroundList: BackgroundGroup[];
    /// acpmux's list of the chat's subagents has not answered yet (backgroundTasks/useListedSubagents.ts).
    backgroundListing: boolean;
    backgroundOmittedFinished: number;
    backgroundHasMoreFinished: boolean;
    backgroundLoadingMoreFinished: boolean;
    onLoadMoreBackgroundFinished?: () => void;
    clientEpoch: number;
    backgroundFocus: BackgroundFocus | undefined;
    stopSubagent: ((id: string) => Promise<unknown>) | undefined;
    backgroundWorkflowReads:
      | {
          sessionId: string | undefined;
          chat: string;
          connection: string;
          read: TranscriptRead;
        }
      | undefined;
    backgroundOwnLogReads: {
      chat: { session: string | undefined; harness: string | undefined };
      read: (id: string) => Promise<EventRecord[]>;
      readTranscript?: TranscriptRead;
      connection?: string;
      connected: boolean;
    };
    stopProcess: (id: string) => Promise<unknown>;
    setBackgroundPanel: React.Dispatch<
      React.SetStateAction<
        { sessionId?: string | undefined; expanded: boolean; dismissed: ReadonlySet<string> } | undefined
      >
    >;
    panelCommands: BackgroundCommand[];
    openTrayCommand: (command: BackgroundCommand) => void;
    imageView: { images: ChatImage[]; index: number } | undefined;
    setImageView: React.Dispatch<React.SetStateAction<{ images: ChatImage[]; index: number } | undefined>>;
    /// Opens a picture in the pane's viewer: the New Tab page's staged image chips open with it too.
    openImage: (src: string, alt: string, path?: string) => void;
    deleteConfirmOpen: boolean;
    setDeleteConfirmOpen: React.Dispatch<React.SetStateAction<boolean>>;
    setDeleteConfirmSession: React.Dispatch<React.SetStateAction<string | undefined>>;
    deleteInFlight: React.RefObject<
      { target: string; client: AcpmuxDirectClient; harness?: string | undefined } | undefined
    >;
    deleteChat: () => Promise<void>;
    workflowSideTab: WorkflowSummary | undefined;
    closeWorkflowSideTab: () => void;
    showWorkflowAgent: (agent: WorkflowAgent) => void;
  };

/// The pane's body: clear until it knows what it is, then the New Tab page or the chat view.

/// The stack of a chat view parked under a New Tab page, out of the page's flow at the pane's foot,
/// where the floating stack lies (bottomStack.css `[data-dock=float] > .acpmux-dock`). The dock is
/// `display: contents` elsewhere, so the stage's PARKED_STYLE (absolute, inset 0) placed no box
/// here: its hidden composer flowed under the page and moved 406 px when the page's chunk drew
/// (gallery-health `agent-pane.new-tab` undeclared layout move). Transparent too, as PARKED_STYLE: a
/// fit label that sets `visibility: visible` (composerLocation.css) still painted under a hidden dock,
/// and the New Tab suggestions' glass, which no longer keeps its underlay there, would show it.
const PARKED_DOCK_STYLE = {
  visibility: "hidden",
  opacity: 0,
  position: "absolute",
  right: 0,
  bottom: 0,
  left: 0,
  display: "flex",
  flexDirection: "column",
  pointerEvents: "none",
} as const satisfies React.CSSProperties;

export function openStatusIslandSession(
  sessionId: string,
  currentSessionId: string | undefined,
  openOther: (sessionId: string) => void,
  doc: Document = document,
): void {
  if (sessionId === currentSessionId) {
    if (isPageHidden(doc)) return;
    const failures = doc.querySelectorAll(".cv-turn-error__cause");
    failures[failures.length - 1]?.scrollIntoView?.({ block: "nearest" });
    return;
  }
  openOther(sessionId);
}

export function drawPaneBody({
  held,
  knowsWhatItIs,
  headerToolsWait,
  shortcuts,
  setShell,
  inTabRow,
  hasLivePresence,
  nativeHeaderFallback,
  setNativeHeaderFallback,
  header,
  soloTab,
  tabRow,
  ownBackgroundPane,
  composerSnapshot,
  t,
  connected,
  snapshot,
  selectSession,
  directClient,
  steering,
  steerQueueOn,
  steerItems,
  steerNow,
  steerActions,
  setSteering,
  setSteerLog,
  statusIsland,
  needsYou,
  showNewTab,
  freshView,
  heldGitHubDraft,
  emptyChatComposerPosition,
  reviewing,
  inspectorOpen,
  summaryCard,
  jumpPlaceArm,
  composerPlaceArm,
  trayHandle,
  hatPill,
  chatMinimapBeside,
  hasBottomAsk,
  setPaneMain,
  setToastTop,
  harnessesOpen,
  postOnboardingAgentsNode,
  newTab,
  newTabApp,
  setNewTab,
  folderAskView,
  newTabGeneration,
  setNewTabAppGone,
  newTabAdoptions,
  handleCmuxCommand,
  importFile,
  importError,
  sandbox,
  newTabStartMachine,
  newTabStartMachineFolder,
  leaveNewTabDraft,
  takeNewTabDraft,
  initialNewProject,
  cloudPickPending,
  takeCloudPick,
  cloudHintShown,
  cloudHint,
  cloudGitHubHintShown,
  cloudGitHubHint,
  newTabRunMode,
  onNewTabProject,
  cloudStart,
  cloudWaitsForCheck,
  cloudHeld,
  setCloudHeld,
  openCloudChatWith,
  retryCloudStart,
  cloudSignInRetry,
  cloudPlanStore,
  runCloudHere,
  dismissCloudFailure,
  switchTeamAndRetry,
  openNewCloudChatForStart,
  cloudTooBigActions,
  setUpCloud,
  dismissCloudSetUp,
  cloudSendHeld,
  cloudPageHeld,
  cloudRetryFolder,
  cloudLast,
  modeFor,
  sendToCloud,
  sandboxing,
  startSandbox,
  sandboxNotNow,
  newTabSandboxSent,
  heldBack,
  setSandboxDraftMoved,
  connectMachine,
  dictation,
  uploadFiles,
  newTabDictationField,
  sandboxUncheckedNotice,
  sandboxUnchecked,
  trustQuestion,
  quick,
  localPaths,
  commandSession,
  newTabSnapshot,
  pendingCommands,
  readSessionCommands,
  extensionCommands,
  toolCommands,
  holdsForComputerUseSetup,
  newTabStartFailure,
  leaveNewTabForStart,
  newTabKnownProjects,
  startFolder,
  onNewTabPromptTyped,
  onCloudMachinePicked,
  cloudOfferable,
  cloudFolderGrant,
  handshaken,
  newTabChatsPending,
  machineName,
  newTabProjects,
  extraFolderDraft,
  setExtraFolderDraft,
  registryChips,
  runNewTabPlusSearch,
  withSubmitAfterHandshake,
  requestFolder,
  newTabStartGeneration,
  showAllChats,
  setProjectDraft,
  shellRuns,
  harnessesPage,
  contextOpen,
  contextPage,
  whenHandshaken,
  chatFromNewTab,
  newTabFieldEdited,
  replaying,
  loadReplay,
  setReplaying,
  folds,
  minimapVisible,
  noDismissRegistry,
  toggleActivity,
  showsChatView,
  premountsChatView,
  chatViewMount,
  soloUnder,
  shellCardUnder = false,
  parkStyle,
  parked,
  chatName,
  renameFromTitle,
  titleTrail,
  heading,
  tabRowTools,
  liveTreeEnabled,
  readLiveTree,
  shareOpen,
  setShareOpen,
  sessionInfo,
  readOnlySubagent,
  dockFoot,
  localCwd,
  remoteChat,
  runSplitAction,
  lastEditTurn,
  chatCwd,
  toggleChanges,
  previewUrl,
  ignoreFailure,
  refreshTabState,
  sideTabs,
  toggleSideTabs,
  sideChat,
  canMove,
  newTerminal,
  newBrowser,
  chatMenu,
  readTabState,
  continuing,
  canContinue,
  stopContinuing,
  turnWorking,
  summaryPanel,
  underHeader,
  autoBanner,
  checkpoints,
  cloudUnavailable,
  cloudRecovery,
  runHeaderAction,
  peerMachine,
  reconnectPeer,
  previewShown,
  computerUsePreview,
  environmentCardNode,
  viewedSandbox,
  pendingWake,
  sandboxWake,
  setSandboxViewing,
  handoff,
  reviewReload,
  handoffLabels,
  setReviewReload,
  missingRows,
  pastTurns,
  pastWaitsForTrust,
  trustAsk,
  githubRepository,
  cloudStartShown,
  sandboxView,
  sandboxHoldsChat,
  chatTones,
  chatAgentNames,
  chatAgentOpen,
  backgroundTaskOutput,
  tourHere,
  startTourTask,
  transcript,
  framesDock,
  displayAnchor,
  setDisplayAnchor,
  closeInspector,
  sendPerf,
  readInspectorHistory,
  setDock,
  paneToasts,
  chatListPlace,
  chatListEvacuate,
  toastTop,
  asks,
  hostLine,
  forkPendingLine,
  composer,
  artifact,
  artifactCovers,
  liveArtifact,
  artifactVersionList,
  setArtifact,
  saveDocumentNatively,
  backgroundPanel,
  backgroundList,
  backgroundListing,
  backgroundOmittedFinished,
  backgroundHasMoreFinished,
  backgroundLoadingMoreFinished,
  onLoadMoreBackgroundFinished,
  clientEpoch,
  backgroundFocus,
  stopSubagent,
  backgroundWorkflowReads,
  backgroundOwnLogReads,
  stopProcess,
  setBackgroundPanel,
  panelCommands,
  openTrayCommand,
  imageView,
  setImageView,
  openImage,
  deleteConfirmOpen,
  setDeleteConfirmOpen,
  setDeleteConfirmSession,
  deleteInFlight,
  deleteChat,
  workflowSideTab,
  closeWorkflowSideTab,
  showWorkflowAgent,
}: PaneBodyDeps) {
  // Over cmux's composer, never in its place (Leo 2026-11-16), on every New Tab look, Classic too
  // (Leo, 2026-11-16: "the time on new tab at least it doesn't work for me right now"): the clock
  // (`tabs.newTabClock.*`, newtab/NewTabClock.tsx), then an extension's slot (`tabs.newTabApp`,
  // newtab/NewTabAppSlot.tsx). Whatever the extension does, the composer, its focus and its
  // input-ready report stay the page's own. `newTab.app`, not `newTabApp`: the room stays after the
  // slot gives up, so the composer never jumps.
  const newTabAbove =
    showNewTab && (newTab.app || newTab.clock) ? (
      <>
        {newTab.clock && <NewTabClock {...newTab.clock} />}
        {newTabApp && (
          <NewTabAppSlot
            key={`${newTabGeneration}:${newTabApp}`}
            app={newTabApp}
            {...(newTab.cwd ? { cwd: newTab.cwd } : {})}
            onUnavailable={() => setNewTabAppGone(newTabAdoptions)}
            onOpen={(target) =>
              "chat" in target
                ? void callNative("chats.open", { key: target.chat }).catch(() => undefined)
                : void callNative("tab.jump", { target: "closed", id: target.closed }).catch(() => undefined)
            }
          />
        )}
      </>
    ) : undefined;
  const nativeHeaderTools = !quick && !parked && !inspectorOpen && tabRow.nativeRowTools === true;
  const nativeHeaderCollapsed =
    nativeHeaderTools && !nativeHeaderFallback && !inTabRow && !header.status && !liveTreeEnabled && !hasLivePresence;
  return !knowsWhatItIs ? (
    // Clear until it knows: the pane's background shows, never a chat screen a New Tab replaces.
    <ShortcutsContext.Provider value={shortcuts}>
      <section
        ref={setShell}
        className="acpmux-shell"
        data-tab-row={inTabRow ? "" : undefined}
        data-native-header={nativeHeaderCollapsed ? "" : undefined}
        data-solo-tab={soloTab ? "" : undefined}
        aria-busy="true"
        style={inTabRow ? tabRowStyle(tabRow) : undefined}
      >
        {/* The host's loading state covers this until the page paints; a page it gave up on shows here
            still connecting, so it shows the same mark, never a blank pane (cmux#48605). */}
        <PaneLoadingMark label={t("transcript.loading")} />
      </section>
    </ShortcutsContext.Provider>
  ) : (
    <ShortcutsContext.Provider value={shortcuts}>
      <section
        ref={setShell}
        className="acpmux-shell"
        data-tab-row={inTabRow ? "" : undefined}
        data-native-header={nativeHeaderCollapsed ? "" : undefined}
        data-solo-tab={soloTab ? "" : undefined}
        data-background-pane={ownBackgroundPane ? "" : undefined}
        // The side panel covers the pane: what it covers is hidden (conversation.css).
        data-artifact-covers={artifactCovers && liveArtifact ? "" : undefined}
        aria-label={composerSnapshot.summary?.title || t("header.agentChat")}
        style={inTabRow ? tabRowStyle(tabRow) : undefined}
      >
        {document.documentElement.hasAttribute("data-cmux-browser-pane") && connected && (
          <BrowserSidebar
            sessions={snapshot.sessions}
            workspaces={snapshot.browserWorkspaces}
            selected={snapshot.sessionId}
            onSelect={selectSession}
            onRefresh={() => void directClient.current?.refreshBrowserWorkspaces()}
          />
        )}
        {steering && steerQueueOn ? (
          <SteerQueue
            items={steerItems}
            now={steerNow || Date.now()}
            actions={steerActions}
            onClose={() => setSteering(false)}
            onAct={(item, act, text) =>
              setSteerLog((log) =>
                recordSteer(log, { sessionId: item.sessionId, act, ...(text ? { text } : {}), at: Date.now() }),
              )
            }
          />
        ) : null}
        {statusIsland ? (
          <StatusIsland
            state={statusIsland}
            actions={{
              answer: needsYou.actions.answer,
              goTo: needsYou.actions.goTo,
              // The chat on screen: its failure is right here, at the foot of the transcript. Another
              // chat opens beside this one (`chat.asks.open`), which the host does only for a chat on
              // this Mac's acpmux and never from New Tab: there the card offers no Open Chat.
              openSession: (sessionId) =>
                openStatusIslandSession(
                  sessionId,
                  snapshot.sessionId,
                  (targetId) => void callNative("chat.asks.open", { sessionId: targetId }).catch(() => undefined),
                ),
              canOpen: (sessionId) =>
                !showNewTab &&
                (sessionId === snapshot.sessionId ||
                  !snapshot.sessions.some((session) => session.sessionId === sessionId && session.peer)),
            }}
          />
        ) : null}
        <div
          className="acpmux-main"
          data-new-chat={freshView && !showNewTab ? "" : undefined}
          // Settings' `agentPane.emptyChatComposerPosition`: "center" sits a new chat's composer in the
          // middle of the pane (styles.css); absent, it docks at the bottom as always.
          data-empty-chat-composer={
            freshView && !showNewTab && !heldGitHubDraft && emptyChatComposerPosition === "center"
              ? "center"
              : undefined
          }
          // The transcript runs the pane's height under the bottom stack (bottomStack.css) while the
          // stage shows it; a new chat's hero, a handoff review, the diff and the inspector keep it in flow.
          // An open chat's stack in flow is `flow`: its composer keeps the floating one's place
          // (composerLocation.css), so it does not move as the stage over it switches. The
          // composer-place experiment's `outside` arm keeps it in flow there too.
          data-dock={
            !reviewing && !freshView && !inspectorOpen && composerPlaceArm === "over"
              ? "float"
              : !freshView
                ? "flow"
                : undefined
          }
          data-summary={summaryCard.column ? "inline" : "popover"}
          // The jump stack's place and side (jumpPlace.css): the whole stack moves together.
          data-jump-place={jumpPlaceArm}
          data-jump-side={jumpSide(jumpPlaceArm, trayHandle)}
          // The tucked hat's pill and how it shares the center line with the disc (jumpPlace.css).
          data-hat-pill={hatPill}
          data-vscode-minimap={chatMinimapBeside ? "" : undefined}
          // A question or permission card in the bottom stack (conversation.css). An attribute, not a
          // `:has()` over the pane: that would be checked again for every node a streamed chunk inserts
          // into the transcript, and restyle the composer each time.
          data-asks={hasBottomAsk ? "" : undefined}
          // data-jump-latest: Jump to latest is up (hidden under the inspector), set by setJumpLatestShown.
          ref={setPaneMain}
        >
          <div ref={setToastTop} className="acpmux-toasts-top" />
          {framesDock}
          {!harnessesOpen && showNewTab && !newTab.history && pageStyle(shownTemplate(newTab)) !== "minimal" && (
            <StyleSwitch
              current={pageStyle(shownTemplate(newTab))}
              onPick={(next) =>
                pickNewTabStyle(next, {
                  callNative,
                  show: (template) => setNewTab((current) => current && { ...current, template }),
                })
              }
              onCancel={() => window.dispatchEvent(new Event(FOCUS_LOCATION_EVENT))}
            />
          )}
          {showNewTab && folderAskView}
          {showNewTab && !newTab.history && shownTemplate(newTab) !== "classic" ? (
            <>
              {/* Setup keeps this page's draft and project, while its hidden input effects stop. */}
              <Activity mode={harnessesOpen ? "hidden" : "visible"}>
                {/* Its open popovers and menus portal out of the hidden page: they hide and close too (ui/surfaceHidden.ts). */}
                <SurfaceHidden value={harnessesOpen}>
                  <ImageViewerContext.Provider value={openImage}>
                    <LazyNewTabScreen
                      // `@computer-use` held on the send's own gesture, before the page waits or starts anything (CMUX-682).
                      // A page whose chats start on another machine (an inherited remote workspace: the client starts
                      // them on the first send) is that machine's, whatever the screen's own pick says.
                      holdsSend={(text, place, late) =>
                        holdsForComputerUseSetup(
                          text,
                          true,
                          place === "here" && (newTab.startsRemote || directClient.current?.startsOnSend)
                            ? "machine"
                            : place,
                          !late,
                        )
                      }
                      {...(newTabAbove ? { above: newTabAbove } : {})}
                      onCmuxCommand={(command, args) => handleCmuxCommand(command, args, true)}
                      onImportFile={importFile}
                      importError={importError}
                      importSandboxed={sandbox.mode === "sandboxed"}
                      // The machine the person last picked for a new chat (cmux#46019), while acpmux lists it.
                      {...(newTabStartMachine ? { startMachine: newTabStartMachine } : {})}
                      {...(newTabStartMachineFolder ? { startMachineFolder: newTabStartMachineFolder } : {})}
                      // The deferred chat that lists the commands starts only in a folder the pane already
                      // has: a `/` grants nothing (a grant would also trust the folder). Until it answers,
                      // the New Tab lists the newest chat's list there (folderCommands.ts).
                      onCommands={(harness, cwd) => {
                        void callNative("chat.new", { harness, ...(cwd ? { cwd } : {}), deferred: true }).catch(
                          () => undefined,
                        );
                      }}
                      readChatCommands={readSessionCommands}
                      key={newTabGeneration}
                      environments
                      onLeaveDraft={leaveNewTabDraft}
                      takeDraft={takeNewTabDraft}
                      initialNewProject={initialNewProject}
                      {...(cloudPickPending ? { cloudPick: takeCloudPick } : {})}
                      {...(cloudHintShown ? { cloudHint: { onClose: cloudHint.close } } : {})}
                      {...(cloudGitHubHintShown
                        ? {
                            cloudGitHubHint: {
                              onSetUp: cloudGitHubHint.openSettings,
                              onClose: cloudGitHubHint.dismiss,
                            },
                          }
                        : {})}
                      onProjectShown={onNewTabProject}
                      {...(newTabRunMode
                        ? {
                            runMode: newTabRunMode,
                            // A page-side refusal goes to the chat view, which says why (SandboxRunView), with
                            // the prompt and attachments put back in its composer.
                            ...(!cloudStart && cloudWaitsForCheck && !sandbox.unread
                              ? {
                                  cloudStatus: (
                                    <output className="acpmux-switch-notice">
                                      <span>{t("cloudStart.checkingTab")}</span>
                                    </output>
                                  ),
                                }
                              : {}),
                            ...(!cloudStart && typeof cloudHeld === "object"
                              ? {
                                  cloudStatus: (
                                    <output className="acpmux-switch-notice acpmux-folder-choice">
                                      <span role="alert">{cloudHeld.refusal}</span>{" "}
                                      <button
                                        type="button"
                                        className="acpmux-folder-choice-button"
                                        onClick={() => {
                                          const { prompt, cwd } = cloudHeld;
                                          setCloudHeld(undefined);
                                          void openCloudChatWith({
                                            ...(prompt ? { prompt } : {}),
                                            ...(cwd ? { cwd } : {}),
                                          }).catch(() => undefined);
                                        }}
                                      >
                                        {t("cloudStart.openNewCloudChat")}
                                      </button>
                                    </output>
                                  ),
                                }
                              : {}),
                            ...(cloudStart
                              ? {
                                  cloudStatus: (
                                    <CloudStartView
                                      start={cloudStart}
                                      bubble={cloudStart.state === "starting"}
                                      onRetry={retryCloudStart}
                                      onSignIn={cloudSignInRetry}
                                      planStore={cloudPlanStore}
                                      onRunHere={runCloudHere}
                                      onDismiss={dismissCloudFailure}
                                      onSwitchTeam={switchTeamAndRetry}
                                      onOpenNewCloudChat={openNewCloudChatForStart}
                                      onOpenEnvironment={({ environmentId, repository, section }) =>
                                        openCloudEnvironment({ environmentId, repo: repository, section })
                                      }
                                      {...cloudTooBigActions}
                                      onSetUp={setUpCloud}
                                      onSetUpDismiss={dismissCloudSetUp}
                                    />
                                  ),
                                }
                              : {}),
                            // The page stays locked through a stall: its send would start a chat in this tab.
                            cloudStarting: cloudSendHeld || cloudPageHeld,
                            onCloud: (
                              harness: string,
                              text: string,
                              cwd: string | undefined,
                              model: string | undefined,
                              attachments: ComposerAttachment[],
                            ) => {
                              // A Cloud chat has no Computer Use tools: @computer holds here, with the notice (cmux#48541).
                              if (holdsForComputerUseSetup(text, true, "cloud")) return false;
                              const folder = cloudStartFolder(cwd);
                              // New Tab sends use this callback directly, so record their complete folder too.
                              // Otherwise Retry would reuse the pane's previous folder.
                              cloudRetryFolder.current = folder;
                              return sendToCloud(
                                text,
                                attachments,
                                {
                                  ...folder,
                                  // The agent the Mode chip names and its pick: a harness with no
                                  // Cloud start mode is left out, so the machine starts Claude.
                                  // The agent picked for the machine (cloudAgentPick.ts), as the chips show it.
                                  // The agent, model and level the chips drew (cloudAgentPick.ts `cloudStartPick`):
                                  // Cloud's own pick, with its mode, never this Mac's.
                                  ...(() => {
                                    const family = snapshot.catalog.find((entry) => entry.id === harness)?.family;
                                    const pick = cloudStartPick(
                                      {
                                        harness,
                                        ...(model ? { model } : {}),
                                        ...(family ? { family } : {}),
                                      },
                                      cloudLast ?? null,
                                    );
                                    return {
                                      ...cloudSendAgent(
                                        snapshot.catalog.find((entry) => entry.id === pick.harness)?.family ??
                                          pick.harness,
                                        pick.harness,
                                        pick.model,
                                        (cloudAgentPick() ?? cloudLast) !== undefined,
                                        modeFor("cloud", pick.harness) ?? null,
                                      ),
                                      ...(pick.effort && pick.effort !== "default" ? { effort: pick.effort } : {}),
                                    };
                                  })(),
                                },
                                true,
                              );
                            },
                            onSandbox: (harness: string, text: string, attachments: ComposerAttachment[]) => {
                              // A sandbox is another machine, with no Computer Use tools (cmux#48541).
                              if (holdsForComputerUseSetup(text, true, "machine")) return false;
                              // Only a run this tab can make goes: a Sandboxed pick left over once a session opened here is refused.
                              const started = sandboxing
                                ? startSandbox(text, attachments.length, harness)
                                : sandboxNotNow;
                              if (started !== false) newTabSandboxSent.current = true;
                              if (typeof started !== "string") return started;
                              heldBack.current = [...(heldBack.current ?? []), { text, attachments }];
                              setSandboxDraftMoved(true);
                              sandbox.refuse(text, started);
                              return true;
                            },
                          }
                        : {})}
                      onConnect={connectMachine}
                      onRefreshMachines={() => void directClient.current?.refreshPeers()}
                      onNewProject={(name) => {
                        const client = directClient.current;
                        return client?.newProjectSupported
                          ? client.newProject(name)
                          : Promise.reject(new NewProjectUnsupported());
                      }}
                      onCloneRepository={!quick && !remoteChat ? (url) => cloneRepository(callNative, url) : undefined}
                      onNewWorktree={(cwd, github) => {
                        let folder: string | undefined;
                        return newWorktree(
                          callNative,
                          cwd,
                          (used) => {
                            folder = used;
                          },
                          github,
                        ).then(() => folder);
                      }}
                      accessory={<DictationMic dictation={dictation} />}
                      upload={uploadFiles}
                      dictating={isWaitingForWords(dictation.state)}
                      dictationField={newTabDictationField}
                      dictation={dictation}
                      notice={
                        <>
                          <DictationNotice dictation={dictation} />
                          {sandboxUncheckedNotice && sandboxUnchecked}
                          {postOnboardingAgentsNode}
                        </>
                      }
                      startNotice={trustQuestion}
                      // The host answers only for a page on this Mac; another machine's keeps the refusal.
                      {...(!quick ? { localPaths } : {})}
                      template={screenTemplate(shownTemplate(newTab))}
                      {...(newTab.allChats === false ? { allChats: false } : {})}
                      {...(newTab.suggestionOrder ? { suggestionOrder: newTab.suggestionOrder } : {})}
                      // Until the deferred chat lists its commands, the page's own list stays: an empty one
                      // closed the open `/` menu, and nothing opened it again.
                      snapshot={
                        commandSession && pendingCommands?.length
                          ? {
                              ...newTabSnapshot,
                              commands: withToolCommands(
                                withExtensionCommands(pendingCommands ?? [], extensionCommands),
                                toolCommands,
                              ),
                            }
                          : newTabSnapshot
                      }
                      {...(newTabStartFailure ? { startFailure: newTabStartFailure } : {})}
                      omnibar={newTab.omnibar}
                      location={newTab.location}
                      lastAgent={newTab.lastAgent}
                      home={newTab.home}
                      {...(newTab.startedProject ? { startedProject: newTab.startedProject } : {})}
                      {...(newTab.cloudStartedProject ? { cloudStartedProject: newTab.cloudStartedProject } : {})}
                      {...(newTab.startsRemote ? { startsRemote: true } : {})}
                      {...(newTab.startAs ? { startAs: newTab.startAs } : {})}
                      knownProjects={newTabKnownProjects}
                      // The field takes keys from its first render (the host's buffer hands them over at
                      // once); only a submit waits for acpmux (`whenHandshaken`).
                      inputToken={newTab.inputToken}
                      {...(newTab.cwd ? { cwd: newTab.cwd } : {})}
                      {...(startFolder ? { startCwd: startFolder } : {})}
                      onPromptTyped={onNewTabPromptTyped}
                      onCloudMachinePicked={quick ? undefined : onCloudMachinePicked}
                      // Leo, 2026-10-31: "JUST PASSING THE SELECTED FOLDER/'PROJECT' WHEN YOU PICK CLOUD THAT'S
                      // THE BEST WAY. IT JUST GOES IT JUST WORKS". A project picked here goes to the host on its
                      // click (workspace.useFolder, as the chat composer's chip does in chooseProject), so a Cloud
                      // send copies it: cloud.startChat copies only the pane's own folders, and a recent project
                      // this page lists was none until the person sent in it here (#29294). Not on Return: the
                      // grant spends a gesture, and the Return's is the start's. Only a folder Cloud would copy
                      // (never home or above it, cloudStartFolder), and whenever Cloud may be offered, the
                      // host's sandbox check still out included (newTabProjectPick); a home or root answer
                      // asks nothing here (the local start still asks on Return).
                      {...newTabProjectPick(
                        callNative,
                        cloudOfferable,
                        cloudFolderGrant.granting,
                        !quick && !remoteChat && !newTab.startsRemote && !snapshot.sessionId,
                      )}
                      {...(!handshaken ? { startPending: true } : {})}
                      {...(newTabChatsPending ? { chatsPending: true } : {})}
                      {...((newTab.host ?? machineName) ? { machineName: (newTab.host ?? machineName)! } : {})}
                      projects={newTabProjects}
                      onBrowseProject={() =>
                        callNative<{ cwd?: string }>("project.browse").then((result) => result?.cwd)
                      }
                      // Add folder…: folders the new chat sees beside its project (extraFolders.ts).
                      extraFolders={{
                        draft: extraFolderDraft,
                        onChange: setExtraFolderDraft,
                      }}
                      chips={registryChips ?? NewTabComposerChips}
                      focusField={newTab.focusesField !== false}
                      onPlusCommand={runNewTabPlusSearch}
                      {...withSubmitAfterHandshake(
                        newTabScreenActions({
                          callNative,
                          cwd: newTab.cwd,
                          chatCwd: startFolder,
                          requestFolder,
                          peerCloudRegistry: (peer) => directClient.current?.cloudPeerRegistry(peer),
                          startsHere: () => !directClient.current?.startsOnSend,
                          // After the screen's own early hold (NewTabScreen `holdsSend`): only holds and says why.
                          holdsSend: (text, here) =>
                            holdsForComputerUseSetup(text, true, here ? "here" : "machine", false),
                          // A start belongs to this New Tab visit. Cmd-T adoption, chat selection,
                          // or another start advances the marker and fences every late completion.
                          // Harness starts may reconnect their client while the queued prompt waits;
                          // direct starts remain tied to the client that received the click.
                          startScope: (allowReconnect) => {
                            const generation = newTabStartGeneration.current;
                            const page = newTabGeneration;
                            const client = directClient.current;
                            return () =>
                              newTabStartGeneration.current === generation &&
                              newTabGeneration === page &&
                              (allowReconnect || directClient.current === client);
                          },
                          // The chat's composer glides from where New Tab's drew (composer/composerHandover.ts).
                          leave: (sent) => {
                            holdComposerPlace();
                            // Kept until the start opens a chat or fails (`startLeftNewTab`).
                            leaveNewTabForStart(sent);
                          },
                          selectSession,
                          showAllChats,
                          runShell: (command, cwd) => {
                            if (cwd) setProjectDraft(cwd);
                            shellRuns.start(command, cwd ? { cwd } : {});
                          },
                        }),
                      )}
                      // A chat card's Compress Chat or Decompress Chat: acpmux's cold archive, on this page's
                      // connection. acpmux answers it to this Mac's own app only, never a remote one.
                      {...(snapshot.origin !== "remote" && snapshot.origin !== "peer"
                        ? {
                            onColdArchive: (sessionId: string, archived: boolean) =>
                              directClient.current?.coldArchive(sessionId, archived) ??
                              Promise.reject(new Error(translate("error.notOpen"))),
                          }
                        : {})}
                      // A chat card's place and Evacuate rows: the app moves the chats (chatPlace.set, cloudEvacuate).
                      {...(snapshot.origin !== "remote" && snapshot.origin !== "peer"
                        ? {
                            onPlace: chatListPlace.setMode,
                            onEvacuate: chatListPlace.evacuate,
                            onCancelEvacuate: chatListPlace.cancelEvacuate,
                            onBringBack: chatListPlace.bringBack,
                            ...(chatListEvacuate ? { evacuate: chatListEvacuate } : {}),
                          }
                        : {})}
                    />
                  </ImageViewerContext.Provider>
                </SurfaceHidden>
              </Activity>
              {harnessesOpen && harnessesPage}
            </>
          ) : harnessesOpen ? (
            harnessesPage
          ) : contextOpen && !showNewTab ? (
            contextPage
          ) : showNewTab && newTab.history ? (
            <HistoryScreen
              load={(params) => callNative<AllChatsPage | undefined>("chats.page", params)}
              onOpen={(key) => callNative("chats.open", { key })}
              onOpenInTerminal={(key) => void callNative("chats.openInTerminal", { key }).catch(() => undefined)}
              onViewOnly={(key) => void callNative("chats.watch", { key }).catch(() => undefined)}
              // Waiting on you and Costs read this Mac's acpmux, which answers them to its own app only
              // (an older acpmux that names no origin says on the tab that it keeps neither yet).
              {...(snapshot.origin !== "remote" && snapshot.origin !== "peer"
                ? historyPages({
                    client: () => directClient.current,
                    callNative,
                    selectSession,
                    asks: snapshot.asks ?? [],
                    sessions: snapshot.sessions,
                  })
                : {})}
            />
          ) : showNewTab ? (
            <ImageViewerContext.Provider value={openImage}>
              <LazyNewTabPage
                holdsSend={(text, late) =>
                  holdsForComputerUseSetup(
                    text,
                    true,
                    newTab.startsRemote || directClient.current?.startsOnSend ? "machine" : "here",
                    !late,
                  )
                }
                onCmuxCommand={(command, args) => handleCmuxCommand(command, args, true)}
                onImportFile={importFile}
                importError={importError}
                importSandboxed={sandbox.mode === "sandboxed"}
                key={newTabGeneration}
                snapshot={newTabSnapshot}
                hotkeys={newTab.hotkeys}
                initialKind={newTab.initialKind}
                cwd={newTab.cwd}
                {...(newTab.startedProject ? { startedProject: newTab.startedProject } : {})}
                {...(newTab.home ? { home: newTab.home } : {})}
                knownProjects={newTabKnownProjects}
                host={newTab.host ?? machineName}
                location={newTab.location}
                omnibar={newTab.omnibar}
                projects={newTabProjects}
                // The same deferred chips as the other templates: a pick before the chat starts opens
                // the page's chat behind it, as on the New Tab screen, never the active chat's path.
                chips={registryChips ?? NewTabComposerChips}
                {...(newTab.lastAgent ? { lastAgent: newTab.lastAgent } : {})}
                // A terminal or browser tab opens at once; a chat waits for acpmux (cx-hnpxh).
                onSubmit={newTabPageSubmit({
                  callNative,
                  whenHandshaken,
                  startChat: chatFromNewTab,
                  // After the page's own hold on Return (NewTabPage `holdsSend`) and its wait for files: holds and says why.
                  holdsSend: (text) =>
                    holdsForComputerUseSetup(
                      text,
                      true,
                      newTab.startsRemote || directClient.current?.startsOnSend ? "machine" : "here",
                      false,
                    ),
                })}
                onJump={(target, id) => void callNative("tab.jump", { target, id })}
                onOpenSession={selectSession}
                onShowAll={showAllChats}
                onBrowseProject={() => callNative<{ cwd?: string }>("project.browse").then((result) => result?.cwd)}
                onEditShortcut={(kind) => void callNative("shortcut.edit", { kind })}
                inputToken={newTab.inputToken}
                onInputReady={(token) => void callNative("newTab.inputReady", { token })}
                onLeaveDraft={leaveNewTabDraft}
                takeDraft={takeNewTabDraft}
                {...(newTabStartFailure ? { startFailure: newTabStartFailure } : {})}
                onFieldEdit={newTabFieldEdited}
                {...(newTabAbove ? { above: newTabAbove } : {})}
              />
            </ImageViewerContext.Provider>
          ) : replaying && replaying === snapshot.sessionId ? (
            <ReplayScreen
              sessionId={replaying}
              title={snapshot.summary?.title || snapshot.summary?.name}
              load={loadReplay}
              onClose={() => setReplaying(undefined)}
              onContinue={
                snapshot.canFork
                  ? (throughSeq) => {
                      setReplaying(undefined);
                      void directClient.current?.fork(throughSeq);
                    }
                  : undefined
              }
              transcript={(replayed) => (
                <VirtualTranscript
                  // The replayed rows fold into turns as the live chat's do (turnViewFrom above):
                  // raw, a turn's tool calls sit in activity rows the transcript draws no line for.
                  rows={turnView(replayed.rows, folds, {
                    working: replayed.isWorking,
                    clockOffset: replayed.clockOffsetMs,
                    turnStartedAtMs: replayed.turnStartedAtMs,
                    agentFamily: replayed.summary?.family ?? snapshot.summary?.family,
                  })}
                  sessionId={`replay:${replaying}`}
                  // A replay draws under its chat's view too (conversation/viewFolds.ts), as the live transcript.
                  expanded={folds}
                  showMinimap={minimapVisible}
                  minimapBeside={chatMinimapBeside}
                  registry={noDismissRegistry}
                  onToggleActivity={toggleActivity}
                />
              )}
            />
          ) : null}
          {(showsChatView || premountsChatView) && (
            // Its own key space: the classic page beside it is keyed by `newTabGeneration` (0 and up),
            // and a shared key let React lose the page's fiber and mount the page again beside it.
            <ChatViewParked.Provider key={`chat-view-${chatViewMount.current.key}`} value={parked}>
              <div
                className={`acpmux-stage${inspectorOpen ? " acpmux-inspecting" : ""}`}
                data-solo-tab={soloUnder ? "" : undefined}
                data-shell-card={shellCardUnder ? "" : undefined}
                // The stack under it ends in the quiet row (the dock's `data-foot`): in flow the stage
                // keeps the floating stack's floor for it (bottomStack.css), so the composer keeps its height.
                data-foot={dockFoot ? "" : undefined}
                style={parkStyle ?? (inTabRow ? tabRowStyle(tabRow) : undefined)}
                inert={parked || undefined}
              >
                {/* In the tab row the native tabs draw over this band, so a tooltip stays out of it
                      (ui/titleTooltips.ts `data-tooltip-covered`). */}
                <header
                  className="acpmux-header"
                  data-tab-row={inTabRow ? "" : undefined}
                  data-shell-card={shellCardUnder ? "" : undefined}
                  data-native-header={nativeHeaderCollapsed ? "" : undefined}
                  data-tooltip-covered={inTabRow ? "" : undefined}
                >
                  {(!shellCardUnder || heading.of) && (
                    <ChatHeaderStatus
                      status={shellCardUnder ? "" : header.status}
                      detail={shellCardUnder ? undefined : header.detail}
                    >
                      {!inTabRow && !nativeHeaderTools && !showNewTab && snapshot.sessionId && (
                        <span className="acpmux-header-status-content">
                          {!shellCardUnder && (
                            <ThreadTitle
                              key={snapshot.sessionId}
                              title={heading.title}
                              onRename={heading.renamable ? renameFromTitle : undefined}
                              trail={heading.renamable ? titleTrail : undefined}
                              icon={heading.renamable ? snapshot.summary?.icon : undefined}
                              formerNames={heading.renamable ? snapshot.summary?.formerNames : undefined}
                            />
                          )}
                          {/* No rolling summary beside a chat's name: the sidebar's hover card and Expanded rows show it
                                (Leo, 2026-11-22, on the line here: "im not sure if this is useful ... it's overlapping").
                                A subagent's own pane says whose it is there instead (Leo, 2026-11-22: "it is prob ok to
                                somehow denote the \"subagent of\"... at the top i feel like"). */}
                          {heading.of && (
                            <span className="acpmux-subagent-of" data-subagent-of="">
                              {heading.of}
                            </span>
                          )}
                        </span>
                      )}
                    </ChatHeaderStatus>
                  )}
                  <div
                    className="acpmux-handoff-header-tools"
                    ref={tabRowTools}
                    style={headerToolsWait ? { visibility: "hidden" } : undefined}
                  >
                    {liveTreeEnabled && snapshot.sessionId && (
                      <LiveTreePill key={snapshot.sessionId} cwd={snapshot.summary?.cwd} readStatus={readLiveTree} />
                    )}
                    <LivePresenceStack
                      sessionId={snapshot.sessionId ?? snapshot.summary?.sessionId}
                      fallback={snapshot.presence}
                    />
                    {/* No Share button here: Share… lives in the ••• menu (Leo, 2026-11-07: "would that
                          defeat the minimalism? ... you'd want to put it in the dot dot dot area").
                          This only hosts its dialog; the faces before it draw only when someone else
                          is here. */}
                    {snapshot.sessionId && !showNewTab && hasNativeHost() && (
                      <ShareDialogHost
                        key={snapshot.sessionId}
                        sessionId={snapshot.sessionId}
                        chat={chatName}
                        open={shareOpen}
                        onOpenChange={setShareOpen}
                      />
                    )}
                    {/* No title in the tab row or Shell/Tab Sheet card: the pane's tab right above already names the chat. */}
                    {(inTabRow || shellCardUnder) && (
                      <ChatHeaderInlineStatus status={header.status} detail={header.detail} />
                    )}
                    <ChatHeaderTools
                      chat={snapshot.sessionId}
                      nativeRowTools={{
                        enabled: nativeHeaderTools,
                        hostCapable: tabRow.nativeRowTools === true,
                        onFallback: setNativeHeaderFallback,
                        callNative,
                        panel: sessionInfo.on
                          ? {
                              // The native row's wire id for Session Info's toggle (header/nativeRowTools.ts), kept as the host knows it.
                              id: "inspector",
                              label: t("sessionInfo.title"),
                              toggled: sessionInfo.shown === true,
                              run: sessionInfo.toggle,
                            }
                          : {
                              id: "summary",
                              label: t("summary.open"),
                              toggled: summaryCard.shown,
                              run: summaryCard.toggle,
                            },
                      }}
                      nativeNeedsYou={{
                        items: needsYou.items,
                        mode: needsYou.mode,
                        actions: needsYou.actions,
                        nativeMenu: nativeHeaderTools,
                      }}
                      tabTools={!quick}
                      menuHasRows={chatMenuHasRows(quick, snapshot.sessionId)}
                      pullRequestChip={!readOnlySubagent}
                      working={snapshot.isWorking === true}
                      // Fix checks and Address review: Rust reads the displayed chat's PR, then the prompt goes to that chat.
                      onPullRequestAction={
                        localCwd && snapshot.sessionId
                          ? async (pr, action, signal) => {
                              const client = directClient.current;
                              const sessionId = snapshot.sessionId;
                              if (!client || !sessionId) throw new Error(translate("error.notOpen"));
                              return pullRequestActionPrompt(client, sessionId, pr, action, signal, {
                                currentClient: () => directClient.current,
                                send: (params) => callNative("chat.send", { ...params }),
                                error: () => new Error(translate("header.prActionFailed")),
                              });
                            }
                          : undefined
                      }
                      pullRequestScope={snapshot.sessionId}
                      // A merge asks the header again, so the chip shows the pull request merged.
                      onMergePullRequest={
                        localCwd
                          ? ({ number, url }) =>
                              callNative("git.pullRequest", { action: "merge", number, url }).then((value) => {
                                const result = value as {
                                  merged?: unknown;
                                  queued?: unknown;
                                } | null;
                                if (result?.merged !== true && result?.queued !== true)
                                  throw new Error(translate("header.prMergeFailed"));
                                void callNative("pane.tabState", { refresh: true })
                                  .then(setHeaderState)
                                  .catch(() => undefined);
                                return { queued: result.queued === true };
                              })
                          : undefined
                      }
                      // The glass toolbar's search chip (Settings > Advanced > Experiments): the palette's chats page.
                      onSearch={showAllChats}
                      onTerminal={(mode) => runSplitAction(HEADER_ACTIONS.terminal, localCwd, mode)}
                      onSplitDown={(mode) => runSplitAction(HEADER_ACTIONS.splitDown, localCwd, mode)}
                      onBrowser={(mode) => runSplitAction(HEADER_ACTIONS.browser, undefined, mode)}
                      // Changes owns the diff of the chat's folder, read on the chat's machine (a Cloud chat's too).
                      hasChanges={lastEditTurn !== undefined && chatCwd !== undefined}
                      onChanges={toggleChanges}
                      // Files shows the chat's folder on its own machine, a Cloud chat's too (cmux#55413).
                      onFiles={
                        filesFolder(snapshot.summary)
                          ? (mode) => runSplitAction(HEADER_ACTIONS.files, filesFolder(snapshot.summary), mode)
                          : undefined
                      }
                      previewUrl={previewUrl}
                      onPreview={(url, mode) => {
                        ignoreFailure(
                          callNative("pane.action", {
                            id: HEADER_ACTIONS.preview,
                            ...(url ? { url } : {}),
                            mode,
                          }),
                        );
                        window.setTimeout(refreshTabState, 400);
                      }}
                      sideTabs={sideTabs}
                      onSideTabs={toggleSideTabs}
                      onPointerEnter={quick ? undefined : refreshTabState}
                      onCustomize={(list) => {
                        // Shown at once; the App saves it to layout.json, whose watch pushes it to every chat.
                        // A save the App refused (layout.json mid-edit) puts the buttons back.
                        const before = quickActions();
                        configureQuickActions({ quickActions: list });
                        callNative("pane.setQuickActions", { quickActions: list }).catch(() =>
                          configureQuickActions({ quickActions: before }),
                        );
                      }}
                      sessionInfo={sessionInfo.button}
                      inbox={<NeedsYouButton items={needsYou.items} mode={needsYou.mode} actions={needsYou.actions} />}
                      inboxRelevant={needsYou.items.length > 0}
                      newButton={
                        quick
                          ? undefined
                          : {
                              available: {
                                sideChat: sideChat !== undefined,
                                // chat.newHere needs a started chat that is not a Cloud chat (canMove, as the folder menu's
                                // New Chat) and its folder; another machine's only when absolute.
                                newTab: canMove && chatCwd !== undefined && (!remoteChat || chatCwd.startsWith("/")),
                              },
                              make: (kind) => {
                                if (kind === "terminal") newTerminal();
                                else if (kind === "browser") newBrowser();
                                else if (kind === "sideChat") sideChat?.onSelect?.();
                                // The New Tab page beside the chat, in the chat's folder: it starts a chat or opens anything else.
                                else if (chatCwd) ignoreFailure(callNative("chat.newHere", { cwd: chatCwd }));
                              },
                            }
                      }
                      summary={sessionInfo.on ? null : (native) => <SummaryButton card={summaryCard} native={native} />}
                      menu={chatMenu}
                      onMenuOpen={() => readTabState(true)}
                      expand={continuing && canContinue ? "continue" : undefined}
                      onExpanded={stopContinuing}
                    />
                  </div>
                </header>
                {/* A feature tip under its header control (featureTips.tsx; it portals out). */}
                {!quick && !showNewTab && snapshot.sessionId && <PaneFeatureTips streaming={turnWorking} />}
                {!sessionInfo.on && !summaryCard.column && summaryPanel}
                {underHeader.checkpointReview && checkpoints.review}
                {/* The lines under the header drop in from the top (ui/popupSurface.css `data-enter`). */}
                {underHeader.liveChat && snapshot.liveChat && (
                  <LiveChatChoice
                    {...snapshot.liveChat}
                    onChoose={(choice) => void callNative("chat.adoptLive", { choice }).catch(() => undefined)}
                  />
                )}
                {underHeader.unavailable && cloudUnavailable && cloudUnavailable.reason !== "paused" && (
                  <ChatUnavailableState
                    line
                    unavailable={cloudUnavailable}
                    onResumeMachine={cloudRecovery.resume}
                    resuming={cloudRecovery.resuming}
                    resumeLong={cloudRecovery.slow}
                    error={cloudRecovery.error}
                    {...(machineName ? { machine: machineName } : {})}
                    onRemove={() => runHeaderAction(HEADER_ACTIONS.close)}
                    onReconnect={() => {
                      cloudRecovery.refresh();
                      void directClient.current?.recheckMissing();
                    }}
                    onResume={showAllChats}
                    onClose={() => runHeaderAction(HEADER_ACTIONS.close)}
                  />
                )}
                {underHeader.peerCopy && snapshot.peerCopy && (
                  <PeerCopyBanner
                    key={`${snapshot.sessionId ?? ""}:${snapshot.peerCopy.peer}`}
                    copy={snapshot.peerCopy}
                    machine={peerMachine.state}
                    onResume={peerMachine.resume}
                    asked={peerMachine.asked}
                    onReconnect={reconnectPeer}
                    // An ssh peer's offline copy waits out acpmux's own redial (LINK_DOWN_SAID_MS): a
                    // drop that heals on its own says nothing (Leo, 2026-11-14).
                    noteDelayMs={snapshot.peerKinds?.[snapshot.peerCopy.peer] === "ssh" ? LINK_DOWN_SAID_MS : undefined}
                  />
                )}
                {underHeader.autoSession && autoBanner}
                {/* Computer use's live preview: the app this chat's agent drives, at the top right. Always
                      mounted: with no card it draws the last one's exit, then nothing (cardMotion.ts). */}
                <ComputerUsePreviewCard
                  preview={previewShown ? computerUsePreview : null}
                  onClose={held("computerUse.close", () =>
                    ignoreFailure(callNative("chat.computerUsePreview", { action: "close" })),
                  )}
                  onMove={held("computerUse.move", (_session: string, move: ComputerUsePreviewMove) =>
                    ignoreFailure(callNative("chat.computerUsePreview", { action: "place", ...move })),
                  )}
                />
                {environmentCardNode}
                {/* A watched session is one session with many views (RFD 0074): opening it gives a normal chat,
                      with no View Only banner and no Take Over or Continue in New Chat (Leo, 2026-12-08: "we
                      shouldnt be seeing that message liek that nor encountering that situation"). A reply goes to
                      the session where it runs (bridged), or takes it over once the app running it lets go
                      (`takeOver` with `waitWhileLive`, acpmux `hub/take_over_wait.rs`). */}
                {underHeader.watching && snapshot.liveTakeOver && (
                  <LiveChatChoice
                    {...snapshot.liveTakeOver}
                    onChoose={(choice) => void callNative("chat.adoptLive", { choice }).catch(() => undefined)}
                  />
                )}
                {underHeader.handoffError && snapshot.handoff?.error && (
                  <p className="acpmux-handoff-error" role="alert" data-enter="top">
                    {snapshot.handoff.error}
                  </p>
                )}
                {viewedSandbox ? (
                  // The person opened the tab's Sandboxed Run: it shows whatever the chat's state
                  // (its composer is hidden while it does).
                  <SandboxRunView
                    run={viewedSandbox}
                    onCheckAgain={() => void sandbox.read()}
                    unread={sandbox.unread}
                    onBack={() => {
                      pendingWake.current = sandboxWake.current ?? pendingWake.current;
                      sandboxWake.current = undefined;
                      setSandboxViewing(false);
                    }}
                  />
                ) : reviewing && handoff && snapshot.handoff ? (
                  <HandoffReviewMessage
                    key={`${handoff.handoffId}:${reviewReload}`}
                    record={handoff}
                    state={snapshot.handoff}
                    strings={handoffLabels}
                    onSave={(review) => callNative("chat.handoff.draft", { review })}
                    onStart={(review) => callNative("chat.handoff.start", { review })}
                    onReturn={() => selectSession(handoff.source.sessionId)}
                    onDiscard={() => ignoreFailure(callNative("chat.handoff.discard"))}
                    onReload={() =>
                      ignoreFailure(callNative("chat.handoff.get").then(() => setReviewReload((value) => value + 1)))
                    }
                  />
                ) : cloudUnavailable && cloudUnavailable.reason !== "paused" && !missingRows ? (
                  // The tab's chat is not here: which case it is, centered where the chat would be.
                  <ChatUnavailableState
                    unavailable={cloudUnavailable}
                    onResumeMachine={cloudRecovery.resume}
                    resuming={cloudRecovery.resuming}
                    resumeLong={cloudRecovery.slow}
                    error={cloudRecovery.error}
                    {...(snapshot.missingSession ? { session: snapshot.missingSession } : {})}
                    {...(machineName ? { machine: machineName } : {})}
                    onRemove={() => runHeaderAction(HEADER_ACTIONS.close)}
                    onReconnect={() => {
                      cloudRecovery.refresh();
                      void directClient.current?.recheckMissing();
                    }}
                    onResume={showAllChats}
                    onClose={() => runHeaderAction(HEADER_ACTIONS.close)}
                  />
                ) : freshView && pastTurns && (!pastWaitsForTrust || trustAsk.ask) ? (
                  <PastChat turns={pastTurns} {...(githubRepository ? { githubRepository } : {})} />
                ) : heldGitHubDraft && freshView && !snapshot.sessionId ? (
                  <LocalCloneStart draft={heldGitHubDraft} />
                ) : cloudStartShown ? (
                  <CloudStartView
                    start={cloudStart}
                    onRetry={retryCloudStart}
                    onSignIn={cloudSignInRetry}
                    planStore={cloudPlanStore}
                    onRunHere={runCloudHere}
                    onDismiss={dismissCloudFailure}
                    onSwitchTeam={switchTeamAndRetry}
                    onOpenNewCloudChat={openNewCloudChatForStart}
                    onOpenEnvironment={({ environmentId, repository, section }) =>
                      openCloudEnvironment({ environmentId, repo: repository, section })
                    }
                    {...cloudTooBigActions}
                    onSetUp={setUpCloud}
                    onSetUpDismiss={dismissCloudSetUp}
                  />
                ) : sandboxView && !snapshot.sessionId && (sandboxHoldsChat || sandbox.mode === "sandboxed") ? (
                  <SandboxRunView
                    run={sandboxView}
                    onCheckAgain={() => void sandbox.read()}
                    unread={sandbox.unread}
                    // Sandboxed can't run here now: the person says how the message goes instead.
                    {...(sandboxRetryable(sandboxView) ? { onPersistent: () => sandbox.setMode("persistent") } : {})}
                  />
                ) : freshView && !premountsChatView ? (
                  <EmptyState
                    // Once per chat: the empty state remounted by this chat (picker, reconnect) is at rest.
                    entranceKey={snapshot.sessionId ?? "new-chat"}
                  />
                ) : (
                  <AgentTonesContext.Provider value={chatTones}>
                    <AgentNamesContext.Provider value={chatAgentNames}>
                      <AgentOpenContext.Provider value={chatAgentOpen}>
                        <BackgroundTaskOutputContext.Provider value={backgroundTaskOutput}>
                          <TourStartContext.Provider value={tourHere ? startTourTask : undefined}>
                            {transcript}
                          </TourStartContext.Provider>
                        </BackgroundTaskOutputContext.Provider>
                      </AgentOpenContext.Provider>
                    </AgentNamesContext.Provider>
                  </AgentTonesContext.Provider>
                )}
                {displayAnchor && (
                  <ChatDisplaySettings
                    open
                    anchor={displayAnchor}
                    onOpenChange={(open) => !open && setDisplayAnchor(null)}
                  />
                )}
                {inspectorOpen && (
                  <Inspector
                    snapshot={snapshot}
                    sessionEvents={() => directClient.current?.sessionEvents() ?? []}
                    onClose={closeInspector}
                    onExport={saveLogNatively}
                    perf={sendPerf}
                    readHistory={readInspectorHistory}
                  />
                )}
              </div>
              <div
                ref={setDock}
                className="acpmux-dock"
                style={parked ? PARKED_DOCK_STYLE : undefined}
                inert={parked || undefined}
                // The stack holds the composer, whose card always draws its quiet row (ComposerFoot):
                // bottomStack.css gives the transcript up first for it, from this, not from a
                // `.acpmux-dock:has(.acpmux-composer-foot)` checked again for every inserted node.
                data-foot={dockFoot ? "" : undefined}
              >
                {/* The pane's toasts stand on the stack's top edge, over the transcript (ToastLayer.tsx). */}
                <ToastLayer queue={paneToasts} topHost={toastTop} />
                {asks}
                {hostLine}
                {forkPendingLine}
                <LiveTypingLine
                  sessionId={snapshot.sessionId ?? snapshot.summary?.sessionId}
                  fallback={snapshot.presence}
                />
                {/* A draft a refusal put back stays in reach even once the tab's run shows. */}
                {dockFoot && composer}
              </div>
            </ChatViewParked.Provider>
          )}
          {/* The spare's warm-up: the hidden chat view above has no rows to run the row code on (spareRehearsal.tsx). */}
          {premountsChatView && !showsChatView && <SpareRehearsal />}
        </div>
        {!harnessesOpen &&
          !showNewTab &&
          !(replaying && replaying === snapshot.sessionId) &&
          !inspectorOpen &&
          !sessionInfo.on &&
          summaryCard.column &&
          summaryPanel}
        {/* Beside the chat view only: New Tab, Harnesses and a replay have no session header. */}
        {!harnessesOpen &&
          !contextOpen &&
          !showNewTab &&
          !(replaying && replaying === snapshot.sessionId) &&
          sessionInfo.panel}
        {artifact && liveArtifact && (
          <ArtifactPanel
            key={artifact.opened}
            artifact={liveArtifact}
            versions={artifactVersionList}
            pinned={!!artifact.pinned}
            sourceTitle={artifact.sourceTitle}
            sourceSessionId={artifact.sessionId}
            onPinChange={
              artifact.sessionId
                ? (pinned) =>
                    setArtifact((current) =>
                      changeArtifactPin(current, pinned, snapshot.sessionId, artifactVersionList),
                    )
                : undefined
            }
            onClose={() => setArtifact(undefined)}
            onSave={saveDocumentNatively}
          />
        )}
        {/* Under the side panel in its column, or the column itself (backgroundTasks.css). */}
        {backgroundPanel && !harnessesOpen && !showNewTab && (
          <SubagentClockContext.Provider value={snapshot.clockOffsetMs ?? 0}>
            {/* A command is a card there, its output read as the composer hat's tail reads it. */}
            <BackgroundTaskOutputContext.Provider value={backgroundTaskOutput}>
              <BackgroundTasksPanel
                groups={backgroundList}
                loading={backgroundListing}
                omittedFinished={backgroundOmittedFinished}
                hasMoreFinished={backgroundHasMoreFinished}
                loadingMoreFinished={backgroundLoadingMoreFinished}
                onLoadMoreFinished={onLoadMoreBackgroundFinished}
                readsOutput={
                  chatProcessesHere(snapshot.summary) &&
                  clientEpoch > 0 &&
                  directClient.current !== undefined &&
                  backgroundTaskOutput !== undefined
                }
                views={snapshot.subagentViews}
                expanded={backgroundPanel.expanded}
                focus={backgroundFocus}
                stopsAgents={stopSubagent !== undefined}
                workflow={backgroundWorkflowReads}
                ownLog={backgroundOwnLogReads}
                onStop={(target) =>
                  target.kind === "agent"
                    ? (stopSubagent?.(target.id) ?? Promise.reject(new Error()))
                    : stopProcess(target.id)
                }
                onClearFinished={(ids) =>
                  setBackgroundPanel((panel) => panel && { ...panel, dismissed: new Set([...panel.dismissed, ...ids]) })
                }
                // Its own tab has the tab's own close and the whole tab already: no Expand or Close.
                onExpand={
                  ownBackgroundPane
                    ? undefined
                    : () => setBackgroundPanel((panel) => panel && { ...panel, expanded: !panel.expanded })
                }
                onClose={ownBackgroundPane ? undefined : () => setBackgroundPanel(undefined)}
                onOpenSession={openOfferChat}
                onOpenCommand={(task) => {
                  const command = panelCommands.find((candidate) => candidate.id === task.id);
                  if (command) openTrayCommand(command);
                }}
              />
            </BackgroundTaskOutputContext.Provider>
          </SubagentClockContext.Provider>
        )}
        {imageView && (
          <ImageViewer
            images={imageView.images}
            index={imageView.index}
            onIndex={(index) => setImageView((current) => current && { ...current, index })}
            onClose={() => setImageView(undefined)}
          />
        )}
        <CloudEnvironmentEditor />
        <DeleteChatDialog
          open={deleteConfirmOpen}
          onOpenChange={held("delete.openChange", (next: boolean) => {
            setDeleteConfirmOpen(next);
            if (!next) {
              setDeleteConfirmSession(undefined);
              deleteInFlight.current = afterDeleteDismiss(
                deleteInFlight.current,
                directClient.current?.purgeInFlight === true,
              );
            }
          })}
          onDismiss={held("delete.dismiss", () => {
            setDeleteConfirmOpen(false);
            setDeleteConfirmSession(undefined);
            deleteInFlight.current = afterDeleteDismiss(
              deleteInFlight.current,
              directClient.current?.purgeInFlight === true,
            );
          })}
          onConfirm={held("delete.confirm", () => ignoreFailure(deleteChat()))}
          title={t("permission.verb.delete")}
          body={t("chatMenu.deleteConfirmBody")}
          closeLabel={t("chatMenu.close")}
        />
        {workflowSideTab &&
          !harnessesOpen &&
          !showNewTab &&
          !replaying &&
          !inspectorOpen &&
          !artifact &&
          !imageView && (
            <SubagentClockContext.Provider value={snapshot.clockOffsetMs ?? 0}>
              <WorkflowSideTab
                workflow={workflowSideTab}
                onClose={closeWorkflowSideTab}
                onStop={stopSubagent}
                onOpenWorkflowAgent={showWorkflowAgent}
              />
            </SubagentClockContext.Provider>
          )}
      </section>
    </ShortcutsContext.Provider>
  );
}
