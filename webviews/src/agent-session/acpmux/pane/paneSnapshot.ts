import { subscribePageVisibilityWake } from "../../../ui/pageVisibilityWake";
import { isPageHidden } from "../../../ui/visibleInterval";
import { browserSignInNeeded, noteBrowserChatRefusal, subscribeBrowserSignIn } from "../browserDevice";
import { chatOpenRefusal } from "../chatUnavailable";
import { registerViewBridge, takePendingReveal } from "./viewBridges";
import { startDevMotionAudit } from "../devMotionAudit";
import { openFork, openInOwnTab } from "../conversation/openFork";
import React from "react";
import { restoreForkSource } from "../handoff/restoreForkSource";
import type { QueryClient } from "@tanstack/react-query";
import type { AcpmuxRow, AcpmuxSnapshot, QueueEdit } from "../model";
import type { RowsStore } from "./rowsStore";
import {
  AcpmuxDirectClient,
  type AcpmuxHostConfig,
  type CarriedChat,
  harnessBlock,
  type HarnessBlock,
  isTrustRefusal,
} from "../direct";
import { observeHostTail } from "../tailCache";
import { failedRowOf, failedRowTrustRetry } from "../failedRowTrustRetry";
import { postNative, hasNativeHost } from "../native";
import { resendToastAvoidance } from "../toastAvoidance";
import { NativeError } from "../nativeError";
import { errorMessage, isStartCancelled, knownRefusalText, startCancelled, switchFailedText } from "../transportErrors";
import { pageHostClient, startHostEvents } from "../pageHost";
import { newTabHost, type NewTabHost } from "../newTabModel";
import { setDeviceChats } from "../newtab/deviceChats";
import { setRecentlyClosed } from "../newtab/recentlyClosed";
import { setNowPlaying } from "../newtab/nowPlaying";
import { setAttentionTabs } from "../needsYou/attentionTabs";
import { type useEarlyNewTabContext, type useLostSharedPart, withHandshakeNewTab } from "../newtab/adoption";
import { markMockPage, publishSessions } from "../newtab/chatStore";
import { dismissNewTabBoot, markDocumentBecameChat } from "../newtab/bootHandoff";
import { removeChatSnapshot } from "../chatSnapshot/live";
import type { CloudStartPick } from "../newtab/draftFolder";
import { configurationSessionMatches, pickEffort } from "../configurationActions";
import { rememberRecentFolders } from "../newtab/recentProject";
import { publishWarmNewTab } from "../newtab/warmSnapshot";
import {
  drawPaneSnapshot,
  type PendingPaneDraw,
  drawsAtOnce,
  keepDrawnMembers,
  KeptMembers,
} from "../paneSnapshotLane";
import { setBookmarkTransport } from "../threadMinimap/bookmarks";
import { setSavedPromptsTransport } from "../savedPrompts";
import { setStashTab, setStashTransport } from "../composer/draftStash";
import {
  composerDraft,
  DRAFT_SETTLE_MS,
  notifyDraftActionsChanged,
  settleDraftWithin,
  writePersistedDraft,
} from "../composerDraft";
import { paneContext } from "../paneContext";
import { followHarnessChanges, type HarnessCatalogSource, type useHarnessCatalog, rereadHarnesses } from "../catalog";
import { reloadModelCatalog } from "../modelCatalogHost";
import { type HarnessSwitch, lastOfferedModel, type SwitchPort, type SwitchView } from "../harnessSwitch";
import { harnessAccess } from "../harnessAccess";
import type { NewChatModeBucket } from "../newChatMode";
import { modeBucket } from "./modeBucket";
import type { NewChatPrewarm } from "../newChatPrewarm";
import { harnessProfiles } from "../harnessProfiles";
import { setStartModeSource } from "../startMode";
import { openCodePolicy } from "../openCodePolicy";
import { setAttachmentView } from "../composerSettings";
import { setStartRecoveryPreview } from "../startRecoveryPreview";
import { setPromptSurfaces } from "../surfaces/promptSurface";
import { preparedMockTransport } from "../mockTransport";
import { BridgeSocket } from "../bridgeSocket";
import { createAcpmuxDebug } from "../debug";
import { type AutomationCompose, pageAction } from "../automation";
import { acpWire } from "../wire";
import { chatPerfCapture } from "../chatPerfCapture";
import { acpmuxPerf } from "../perf";
import { actionTrace } from "../actionTrace";
import { perfReporter } from "../perfReporter";
import { frameTally } from "../conversation/frameTally";
import { reconciledProject } from "../newtab/startHint";
import { streamingRow, streamingRowBlocked } from "../streamingRow";
import { liveToolOutput, toolOutputOnly, sameButRows } from "../liveToolOutput";
import { liveThought, thoughtOnly, thoughtMiss } from "../liveThought";
import { changeHidden } from "../drawnRows";
import { callOnly, liveCallLine, setLiveLine, callMiss, callOnlyMiss, setOpenRows } from "../liveCallLine";
import { liveSummary, usageOnly } from "../liveSummary";
import { hiddenReply, hiddenReplyOnly } from "../hiddenReply";
import { pageLanes } from "../schedule/lanes";
import type { ComposerHandle, ComposerWake } from "../Composer";
import { composerReadback, takeExternalInto } from "../composer/externalAttach";
import type { FolderContinuation } from "../folderContinuation";
import type { ComposerAttachment } from "../attachments";
import { seedAdoption } from "../newtab/seedAdoption";
import { PICKER_LABELS } from "../composerPickerModel";
import { openComposerControl } from "../composerControls";
import { openPicker } from "../pickerOpeners";
import type { CloudChatIdentity } from "../cloudChatRecovery";
import { type PastTurn, readPastTurns } from "../pastChatModel";
import { uploadForSend } from "../sendUploads";
import { isStartSuperseded, startFailureNotice } from "../startFailure";
import { translate } from "../i18n";
import {
  computerUseGate,
  computerUseHoldText,
  computerUseState,
  type ComputerUsePlace,
} from "../computerUse/computerUseState";
import { cloudMachineAsleep } from "../cloudMachines";
import type { TrustHeldPrompt, useTrustHeldPrompts } from "../trustHeld";
import { routeCurrentTrustRefusal, routeOwnedTrustRefusal, type TrustRefusalOwner } from "../trustRefusalRoute";
import { heldPrompts, type SendGesture } from "../heldPrompt";
import { FILE_SEARCH_LIMIT } from "../fileSearchModel";
import type { useSessionInfo } from "../session-info/useSessionInfo";
import { setRemoteControl } from "../remoteControl";
import type { BackgroundCommand } from "../session-info/processes";
import { setSessionInfoTab } from "../session-info/sessionInfoState";
import type { useSummaryCard } from "../summary/cardState";
import { shouldScrollToBottomAfterSend } from "../sendScrollSetting";
import { configureDictation, deliverDictation } from "../dictation";
import { setReadAloudState } from "../conversation/readAloud";
import { sendPromptAgain, type SendPromptAgainState } from "../conversation/sendPromptAgain";
import {
  interruptedResumeRunner,
  shouldNoticeResumeFailure,
  type InterruptedResumeState,
} from "../conversation/resumeInterrupted";
import { sendUntilTaken } from "../conversation/turnRetry";
import { CONTINUE_PROMPT } from "../conversation/turnActions";
import type { ChatFind } from "../conversation/chatFind";
import {
  forkRefusal,
  forkToTarget,
  messageMenuSessionMatches,
  messageMenuTarget,
  openReportedImage,
  setMessageMenuSource,
  withSendPromptAgain,
} from "../conversation/messageMenu";
import { actOnReportedImage } from "../conversation/imageMenuActions";
import { callChipHost } from "../chips/host";
import { forkAnchor } from "../conversation/branches";
import { readShortcuts } from "../shortcuts";
import { FALLBACK_LINK_SCHEME, setLinkScheme, openAppLink, settingsLink } from "../links";
import { lastCodeBlock } from "../conversation/lastCodeBlock";
import { transcriptSelectionAttachment } from "../transcriptSelection";
import { setHeaderState } from "../header/headerState";
import { TERMINAL_SWITCH_ACTION } from "../header/terminalMoveRow";
import { setTabRow } from "../header/tabRow";
import {
  draftMessage as subagentDraftMessage,
  subagentDraftUnsaved,
  takeUnsavedSubagentDrafts,
  wakeIntoSubagentDrafts,
  wakeSubagentDrafts,
} from "../subagents/subagentDrafts";
import { type CloudStartProgress, cloudStartPushed } from "../cloudStartProgress";
import { cloudStartEndPushed, readCloudStartResume, resumedCloudStart } from "../cloudStartResume";
import { configureQuickActions } from "../header/quickActions";
import { configureNativeSidebarPreviewVariant, configureSidebarPreviewVariant } from "../sidebarPreview";
import { agentAvatarChanged } from "../agentAvatar";
import { recordedConversationMarkdown } from "../conversation/exportMarkdown";
import { type PaneFolds, readWakeFolds, wakeFolds } from "../conversation/wakeFolds";
import type { paneNotices } from "../paneToasts";
import {
  type AcpmuxRestartGate,
  hostErrorShows,
  hostIsReconnecting,
  hostRefusedTooLarge,
  type HostRestoring,
  jitteredDelay,
  lostRetryDelay,
  nextRetryDelay,
  offersAcpmuxRestart,
  quickRetry,
  readHostRestoring,
  troubleSinceAfterLoss,
  hostPlannedRestart,
  hostRetryStep,
  HOST_WAKE_EVENTS,
  hostWakeAsks,
  lostRetryStep,
  reconnectRefusalStarts,
  RETRY_FIRST_MS,
  retryWaitsForShow,
} from "../hostRetry";
import {
  acpmuxSendsReady,
  heldStartStop,
  sendsHeldForHost,
  untilHostAnswers,
  pageClientLink,
  paneSends,
} from "../sendWhenReady";
import { pinAgentTone } from "../subagents/agentTones";
import { paneReveal, revealedSubagent } from "../subagents/subagentPanes";
import { newChatFolder } from "../startFolderModel";
import { dismissPlanScopeDrift, keepPlanScopeArea } from "../planScopeDriftStore";
import { setPaneNotices } from "../paneNoticeStore";
import type { HandoffReviewInput } from "../handoff/review";
import { CmuxCommandRefused } from "../cmuxCommands";
import { handoffStore, receiveHandedCloudStart } from "../commandPlace";
import { holdCloudAgentPick } from "../cloudAgentPick";
import { askPermissionFocus } from "../permissions/focusRequest";
import type { PermissionDecision } from "../permissions/protocol";
import { planBuildTarget } from "../permissions/planBuild";
import { type PaneSurface, readSurface } from "../paneSurface";
import { designSelectionChips, designSelectionRemovals } from "../designSelection";
import { receiveViewerAnnotation } from "../annotations/viewerAnnotationBridge";
import { setFloatingState } from "../floatingState";
import { type FailedRun, failedSendText } from "../sendFailure";
import type { clientWaiter } from "../lostPrompt";
import { HELD_EFFORT_ID, HELD_FAST_ID, HELD_FAST_ON } from "../heldOptions";
import { setSuggestedTasks, subscribeSuggestedTasks } from "../offer/offersShown";
import { offerPicks } from "../offer/offerChoice";
import { offerWorktree, releaseOfferWorktree } from "../offer/offerWorktree";
import { openStartedOffer } from "../offer/openStartedOffer";
import { setLinkPlaces, updateLinkPlaces } from "../chips/cmuxLinkPlaces";
import { setExperimentSwitches } from "../../../experiments/switches";
import { pageEditHold, pageReleaseHold } from "../../../pages/shared/webSwap";
import type { SandboxTab } from "../sandboxRun";
import { callNative } from "../callNative";
import { pullRequestUrl, reviewPrompt } from "../prReview";
import { nativeUnsentPrompts } from "../unsentPrompts";
import { flushHeldModePick } from "../heldModePick";
import type { NativeRegistry, OpenDiff } from "../rows/rowProps";
import type { ScrollAnchor } from "../VirtualTranscript";
import { emptySnapshot, saveSnapshot } from "../snapshotCache";
import type { ShownChrome } from "../shownChrome";
import { applyPaneTheme, applyPaneThemeCSS } from "../paneTheme";
import { dismissFocusRing } from "../../../ui/focusModality";
import { focusRoute } from "../../../ui/focusRoute";
import { NEW_TAB_CLOSE_EVENT } from "../App";
import { currentRegistry } from "../currentRegistry";
import { streamedOnly, streamedWithToolOutput } from "../streamedOnly";
import {
  failedRowIds,
  heldGoesAfterTrust,
  heldPromptParams,
  type HeldSend,
  isStartRefusal,
  refusedMachine,
  sendGestureParam,
  type SentFrom,
} from "./sendHost";
import { postScrollAnchor, openingAnchor, placeBeforeSwitch, withRecord } from "./scrollAnchorHost";
import { readWake } from "./wake";
import { CLOUD_V2_TOOL_COMMANDS, cloudV2ToolCommand } from "../cloudV2";
import { togglePlace, togglePromptRow } from "../conversation/togglePlace";
import { putToggleDraft, takeToggleDraft, toggleDraft } from "../conversation/toggleDraft";
import { pickOffers } from "../pickRule";

/// What the chat-list stores read of a snapshot (newtab/chatStore.ts `publishSessions`,
/// newtab/warmSnapshot.ts `publishWarmNewTab`, newtab/recentProject.ts `rememberRecentFolders`),
/// plus whether this page shows New Tab. If these fields are the same objects, the listener skips all three.
type ListInput = Pick<AcpmuxSnapshot, "sessions" | "listedSessions" | "sessionsWindowed" | "connection" | "origin"> & {
  readonly showsNewTab: boolean;
};

const listInputOf = (snapshot: AcpmuxSnapshot, showsNewTab: boolean): ListInput => ({
  sessions: snapshot.sessions,
  listedSessions: snapshot.listedSessions,
  sessionsWindowed: snapshot.sessionsWindowed,
  connection: snapshot.connection,
  origin: snapshot.origin,
  showsNewTab,
});

const sameListInput = (a: ListInput | undefined, b: ListInput): boolean =>
  a !== undefined &&
  a.sessions === b.sessions &&
  a.listedSessions === b.listedSessions &&
  a.sessionsWindowed === b.sessionsWindowed &&
  a.connection === b.connection &&
  a.origin === b.origin &&
  a.showsNewTab === b.showsNewTab;

/** What AcpmuxPane's snapshot effect reads from the pane (App.tsx). */
export type PaneSnapshotArgs = {
  /// The pane view this chat is in a shared document (paneViewStore.ts); null or absent: own page.
  paneView?: string | null;
  scrollToBottomOnSendRef: React.RefObject<boolean>;
  sandbox: SandboxTab;
  setWorkflowLabsEnabled: React.Dispatch<React.SetStateAction<boolean>>;
  setLiveTreeEnabled: React.Dispatch<React.SetStateAction<boolean>>;
  setDraft: React.Dispatch<React.SetStateAction<string | undefined>>;
  setNewSession: React.Dispatch<React.SetStateAction<boolean>>;
  setHandshaken: React.Dispatch<React.SetStateAction<boolean>>;
  handshakenRef: React.RefObject<boolean>;
  submitsReadyRef: React.RefObject<boolean>;
  reconnectingRef: React.RefObject<boolean>;
  setAwaitsChat: React.Dispatch<React.SetStateAction<boolean>>;
  pendingSubmits: React.RefObject<(() => void)[]>;
  setProjectDraft: React.Dispatch<React.SetStateAction<string | undefined>>;
  startedFromHint: React.RefObject<string | undefined>;
  setChooseFolder: React.Dispatch<React.SetStateAction<boolean>>;
  setFolderNeeded: React.Dispatch<React.SetStateAction<{ reason: string; error?: string } | undefined>>;
  setPastTurns: React.Dispatch<React.SetStateAction<PastTurn[] | undefined>>;
  setPastWaitsForTrust: React.Dispatch<React.SetStateAction<boolean>>;
  setMachineName: React.Dispatch<React.SetStateAction<string | undefined>>;
  setLocalMachineName: React.Dispatch<React.SetStateAction<string | undefined>>;
  setAutoCloudStartKey: React.Dispatch<React.SetStateAction<string | undefined>>;
  setCloudMachineID: React.Dispatch<React.SetStateAction<string | undefined>>;
  setCloudRepositoryAvailable: React.Dispatch<React.SetStateAction<boolean>>;
  setCloudChatIdentity: React.Dispatch<React.SetStateAction<CloudChatIdentity | undefined>>;
  cloudIdentityBound: React.RefObject<boolean>;
  setCloudTeamMachine: React.Dispatch<React.SetStateAction<boolean>>;
  setScrollAnchor: React.Dispatch<React.SetStateAction<(ScrollAnchor & { sessionId: string }) | undefined>>;
  setGithubRepository: React.Dispatch<React.SetStateAction<string | undefined>>;
  setSnapshot: React.Dispatch<React.SetStateAction<AcpmuxSnapshot>>;
  harnessSwitch: HarnessSwitch;
  switchViewRef: React.RefObject<SwitchView>;
  newChatPrewarm: NewChatPrewarm;
  queryClient: QueryClient;
  catalogClientId: React.RefObject<number>;
  directClient: React.RefObject<AcpmuxDirectClient | undefined>;
  notices: ReturnType<typeof paneNotices>;
  connectedClients: ReturnType<typeof clientWaiter<AcpmuxDirectClient>>;
  setCatalogSource: React.Dispatch<React.SetStateAction<{ id: number; client: HarnessCatalogSource } | undefined>>;
  setBlockedHarness: React.Dispatch<React.SetStateAction<HarnessBlock | undefined>>;
  catalogRef: React.RefObject<ReturnType<typeof useHarnessCatalog>>;
  trustRouteSnapshot: React.RefObject<AcpmuxSnapshot>;
  trustRenderedOwner: React.RefObject<
    { client?: AcpmuxDirectClient; generation?: number; sessionId?: string } | undefined
  >;
  setCheckpointVariant: React.Dispatch<React.SetStateAction<"compact" | "expanded">>;
  showCheckpoint: React.RefObject<() => void>;
  setContinuing: React.Dispatch<React.SetStateAction<boolean>>;
  transcriptInView: React.RefObject<(() => readonly string[] | null) | undefined>;
  revealRef: React.RefObject<(value: string, chat?: string) => undefined>;
  startFolderRef: React.RefObject<string | undefined>;
  peerTrustStarted: React.RefObject<(() => void) | undefined>;
  trustRefused: React.RefObject<((error: unknown, again?: () => void, declined?: () => void) => boolean) | undefined>;
  trustCancelEpoch: React.RefObject<number>;
  pendingTrustRefusal: React.RefObject<
    | {
        client: AcpmuxDirectClient;
        generation: number;
        sessionId?: string;
        cancelEpoch: number;
        error: unknown;
        again?: () => void;
        declined?: () => void;
      }
    | undefined
  >;
  trustRouteOwner: React.RefObject<
    | {
        client: AcpmuxDirectClient;
        generation: number;
        sessionId?: string;
        cancelEpoch: number;
      }
    | undefined
  >;
  holdPrompt: React.RefObject<(() => void) | undefined>;
  holdRefused: React.RefObject<
    (text: string, attachments: ComposerAttachment[], error: unknown, sentFrom: SentFrom) => void
  >;
  shownFrom: React.RefObject<() => SentFrom>;
  trustRevision: React.RefObject<number>;
  retryAfterTrust: React.RefObject<<T>(again: () => Promise<T>) => Promise<T | undefined>>;
  setSurface: React.Dispatch<React.SetStateAction<PaneSurface>>;
  setPreviewHost: React.Dispatch<React.SetStateAction<boolean>>;
  lastFailedRuns: React.RefObject<ReadonlyMap<string, FailedRun> | undefined>;
  setWokenFolds: React.Dispatch<React.SetStateAction<{ session: string; folds: PaneFolds } | undefined>>;
  foldsNow: React.RefObject<{ session?: string } & PaneFolds>;
  findRef: React.RefObject<ChatFind | undefined>;
  toggleInspector: (open?: boolean) => boolean;
  sessionIdRef: React.RefObject<string | undefined>;
  subagentDraftChatRef: React.RefObject<string>;
  /// The subagent this pane shows now (App.tsx), for the wake state.
  subagentPaneNow: React.RefObject<string | undefined>;
  openChangesTab: React.RefObject<() => void>;
  setClientEpoch: React.Dispatch<React.SetStateAction<number>>;
  folderContinuation: FolderContinuation;
  continuationProjectGeneration: React.RefObject<number>;
  setHarnessesOpen: React.Dispatch<React.SetStateAction<boolean>>;
  setRegistry: React.Dispatch<React.SetStateAction<NativeRegistry>>;
  setNewTab: React.Dispatch<React.SetStateAction<NewTabHost | undefined>>;
  newTabStartGeneration: React.RefObject<number>;
  showsNewTabRef: React.RefObject<boolean>;
  newTabNow: React.RefObject<NewTabHost | undefined>;
  newTabRetainsDraft: React.RefObject<boolean>;
  earlyNewTab: ReturnType<typeof useEarlyNewTabContext>;
  checkSharedPart: ReturnType<typeof useLostSharedPart>;
  automationView: React.RefObject<
    | {
        snapshot: AcpmuxSnapshot;
        selectSession: (sessionId: string) => void;
        openDiff: OpenDiff;
      }
    | undefined
  >;
  setShortcuts: React.Dispatch<React.SetStateAction<Readonly<Record<string, string>>>>;
  setCloudPickRequest: React.Dispatch<React.SetStateAction<number>>;
  setCloudStart: React.Dispatch<React.SetStateAction<CloudStartProgress | undefined>>;
  composerHandle: React.RefObject<ComposerHandle | null>;
  externalWaiting: React.RefObject<boolean>;
  shownCloudStartPickNow: () => CloudStartPick | undefined;
  toggleSessionInfo: React.RefObject<(() => void) | undefined>;
  paletteCommands: React.RefObject<{
    sessionId: string;
    commands: Record<string, () => void>;
  }>;
  counted: React.RefObject<{
    summary: AcpmuxSnapshot["summary"];
    sourceRows: AcpmuxRow[];
    childRows: AcpmuxRow[] | undefined;
    transcriptRows: AcpmuxRow[];
    summaryCard: ReturnType<typeof useSummaryCard>;
    sessionInfo: ReturnType<typeof useSessionInfo>;
    backgroundCommandList: BackgroundCommand[];
  }>;
  opensSideSessionsRef: React.RefObject<boolean>;
  promptLanded: React.RefObject<() => void>;
  rowsRef: RowsStore;
  drawnSnapshot: React.RefObject<AcpmuxSnapshot | undefined>;
  receivedSnapshot: React.RefObject<AcpmuxSnapshot | undefined>;
  toolOutputEpoch: React.RefObject<number>;
  /// The draw (liveThought.ts `redraw`) of the pane's last snapshot.
  thoughtEpoch: React.RefObject<number>;
  pendingPaneDraw: PendingPaneDraw;
  snapshotRef: React.RefObject<AcpmuxSnapshot | undefined>;
  /// Chrome drawn before the attach answered, kept until then (shownChrome.ts).
  chrome: ShownChrome;
  /// The reload copy shown first, until a frame replaces it.
  firstShown: React.RefObject<AcpmuxSnapshot | undefined>;
  /// Whether a prompt naming `@computer-use` waits for Computer Use setup (App.tsx
  /// `holdsForComputerUseSetup`, #48541); `/side` forks nothing while it holds.
  holdsForComputerUseSetupRef: React.RefObject<
    (text: string, toast?: boolean, place?: ComputerUsePlace, opensSetup?: boolean) => boolean
  >;
  readSendAgain: () => SendPromptAgainState;
  readInterruptedResume: () => InterruptedResumeState;
  opensSideChat: React.RefObject<boolean>;
  archiveChatRef: React.RefObject<(() => void) | undefined>;
  newChatLeftover: React.RefObject<() => { leave: () => void; cancel: () => void } | undefined>;
  heldBack: React.RefObject<{ text: string; attachments: ComposerAttachment[] }[] | undefined>;
  quoteReply: (markdown: string) => void;
  giveBackTrustHeld: React.RefObject<
    (
      _entries: readonly TrustHeldPrompt[],
      _behind?: boolean,
      _closing?: boolean,
      _until?: number,
    ) => Promise<ComposerAttachment[]>
  >;
  trustHeldNow: React.RefObject<ReturnType<typeof useTrustHeldPrompts>>;
  untakenSends: React.RefObject<number>;
  pendingWake: React.RefObject<ComposerWake | undefined>;
  transcriptAnchor: React.RefObject<(() => ScrollAnchor | null | undefined) | undefined>;
  /// The transcript's Toggle Terminal and Chat placement (VirtualTranscript `placeNow`).
  placeTranscript: React.RefObject<((rowId: string | null) => boolean) | null>;
  setSends: React.Dispatch<React.SetStateAction<number>>;
  followingTranscript: React.RefObject<boolean>;
  setHostError: React.Dispatch<React.SetStateAction<string | undefined>>;
  setHostFailure: React.Dispatch<unknown>;
  setHostErrorShown: React.Dispatch<React.SetStateAction<boolean>>;
  setRetryQueued: React.Dispatch<React.SetStateAction<boolean>>;
  retryHost: React.RefObject<(() => void) | undefined>;
  cancelRetry: React.RefObject<(() => void) | undefined>;
  setAcpmuxRestartOffered: React.Dispatch<React.SetStateAction<boolean>>;
  restartGate: AcpmuxRestartGate;
  setLinkDown: React.Dispatch<React.SetStateAction<boolean>>;
  /// When the pane's trouble began (`troubleSince`): bounds the bare "Reconnecting…".
  setHostTroubleSince: React.Dispatch<React.SetStateAction<number | undefined>>;
  setHostRestoring: React.Dispatch<React.SetStateAction<HostRestoring | undefined>>;
  /// The chat's Cloud machine is paused (cloudSleep.ts `cloudChatAsleep`), read at each failure: the
  /// loop rests (hostRetry.ts `rest`) and the machine's wake asks.
  cloudAsleep: React.RefObject<boolean>;
  runPendingAdoption: React.RefObject<() => void>;
  freshRef: React.RefObject<boolean>;
  inheritedFolderRef: React.MutableRefObject<string | undefined>;
  modeForRef?: React.RefObject<(bucket: NewChatModeBucket, harness: string | undefined) => string | undefined>;
  setHandedFolder: React.Dispatch<React.SetStateAction<string | undefined>>;
  automationPick: React.RefObject<((cwd: string) => void) | undefined>;
  automationCompose: React.RefObject<AutomationCompose | undefined>;
  focusComposer: () => void;
};

/** Body of AcpmuxPane's snapshot effect (RFD 0046 step 2), run in App.tsx; returns its cleanup. */
export function paneSnapshotEffect({
  paneView = null,
  scrollToBottomOnSendRef,
  sandbox,
  setWorkflowLabsEnabled,
  setLiveTreeEnabled,
  setDraft,
  setNewSession,
  setHandshaken,
  handshakenRef,
  submitsReadyRef,
  reconnectingRef,
  setAwaitsChat,
  pendingSubmits,
  setProjectDraft,
  startedFromHint,
  setChooseFolder,
  setFolderNeeded,
  setPastTurns,
  setPastWaitsForTrust,
  setMachineName,
  setLocalMachineName,
  setCloudMachineID,
  setAutoCloudStartKey,
  setCloudRepositoryAvailable,
  setCloudChatIdentity,
  cloudIdentityBound,
  setCloudTeamMachine,
  setScrollAnchor,
  setGithubRepository,
  setSnapshot,
  harnessSwitch,
  switchViewRef,
  newChatPrewarm,
  queryClient,
  catalogClientId,
  directClient,
  notices,
  connectedClients,
  setCatalogSource,
  setBlockedHarness,
  catalogRef,
  trustRouteSnapshot,
  trustRenderedOwner,
  setCheckpointVariant,
  showCheckpoint,
  setContinuing,
  transcriptInView,
  revealRef,
  startFolderRef,
  peerTrustStarted,
  trustRefused,
  trustCancelEpoch,
  pendingTrustRefusal,
  trustRouteOwner,
  holdPrompt,
  holdRefused,
  shownFrom,
  trustRevision,
  retryAfterTrust,
  setSurface,
  setPreviewHost,
  lastFailedRuns,
  setWokenFolds,
  foldsNow,
  findRef,
  toggleInspector,
  sessionIdRef,
  subagentDraftChatRef,
  subagentPaneNow,
  openChangesTab,
  setClientEpoch,
  folderContinuation,
  continuationProjectGeneration,
  setHarnessesOpen,
  setRegistry,
  setNewTab,
  newTabStartGeneration,
  showsNewTabRef,
  newTabNow,
  newTabRetainsDraft,
  earlyNewTab,
  checkSharedPart,
  automationView,
  setShortcuts,
  setCloudPickRequest,
  setCloudStart,
  composerHandle,
  externalWaiting,
  shownCloudStartPickNow,
  toggleSessionInfo,
  paletteCommands,
  counted,
  opensSideSessionsRef,
  promptLanded,
  rowsRef,
  drawnSnapshot,
  receivedSnapshot,
  toolOutputEpoch,
  thoughtEpoch,
  pendingPaneDraw,
  snapshotRef,
  chrome,
  firstShown,
  holdsForComputerUseSetupRef,
  readSendAgain,
  readInterruptedResume,
  opensSideChat,
  archiveChatRef,
  newChatLeftover,
  heldBack,
  quoteReply,
  giveBackTrustHeld,
  trustHeldNow,
  untakenSends,
  pendingWake,
  transcriptAnchor,
  placeTranscript,
  setSends,
  followingTranscript,
  setHostError,
  setHostFailure,
  setHostErrorShown,
  setRetryQueued,
  retryHost,
  cancelRetry,
  setAcpmuxRestartOffered,
  restartGate,
  setLinkDown,
  setHostTroubleSince,
  setHostRestoring,
  cloudAsleep,
  runPendingAdoption,
  freshRef,
  inheritedFolderRef,
  modeForRef,
  setHandedFolder,
  automationPick,
  automationCompose,
  focusComposer,
}: PaneSnapshotArgs) {
  window.React = React;
  window.cmuxAcpmuxRegistry = {
    register(kind, renderer, options) {
      const registered = window.cmuxAcpmuxRegistry as unknown as Record<string, unknown>;
      if (registered[kind] === renderer && (!options?.measure || options.measure === renderer.measure)) return;
      if (options?.measure) renderer.measure = options.measure;
      registered[kind] = renderer;
      setRegistry(currentRegistry());
    },
    configure() {
      setRegistry(currentRegistry());
    },
  };
  let onboardingPinned = false;
  let hostSessionId: string | undefined;
  window.cmuxAcpmuxBridge = {
    toggleInspector,
    perfCapture: (options) =>
      chatPerfCapture.capture(options, undefined, () => ({
        rows: rowsRef.current.length,
        events: directClient.current?.eventSeq ?? null,
      })),
    lastCodeBlock: () => lastCodeBlock(snapshotRef.current?.rows ?? []) ?? null,
    composerState: () => {
      const draft = composerHandle.current?.draft();
      return draft ? composerReadback(draft) : null;
    },
    conversationMarkdown: async () => {
      const client = directClient.current;
      const sessionId = client?.selectedSession;
      if (!client || !sessionId) return null;
      const current = () =>
        directClient.current === client &&
        client.selectedSession === sessionId &&
        snapshotRef.current?.sessionId === sessionId;
      try {
        const events = await client.conversationEvents(current);
        if (!current()) return null;
        return recordedConversationMarkdown(sessionId, events) || null;
      } catch {
        return null;
      }
    },
    command(name, sessionId) {
      // FOCUS-RING: the app's key router took this key, so any focus it moves is code focus and earns
      // no ring, even right after a Tab.
      dismissFocusRing();
      if (name === "toggleSessionInfo") {
        toggleSessionInfo.current?.();
        return;
      }
      if (name.startsWith("header:")) {
        const separator = name.indexOf("|");
        if (separator < 0) return;
        const target = name.slice(separator + 1);
        // Live client and rendered callbacks must both still belong to the captured chat.
        if ((directClient.current?.selectedSession ?? "") !== target) return;
        const rendered = paletteCommands.current;
        if (rendered.sessionId !== target) return;
        rendered.commands[name.slice("header:".length, separator)]?.();
        return;
      }
      // A native terminal or browser open from a Cloud v2 chat (Ctrl-`, Cmd-Shift-L, the palette, the New Tab
      // page): the header's own path, for the chat the App named and no other.
      const cloudTool = cloudV2ToolCommand(name);
      if (cloudTool) {
        if ((directClient.current?.selectedSession ?? "") !== cloudTool.sessionId) return;
        const rendered = paletteCommands.current;
        if (rendered.sessionId !== cloudTool.sessionId) return;
        // One argument: a browser's address, or the command a terminal runs first.
        const open = rendered.commands[CLOUD_V2_TOOL_COMMANDS[cloudTool.tool]] as ((arg?: string) => void) | undefined;
        open?.(cloudTool.tool === "terminal" ? cloudTool.run : cloudTool.url);
        return;
      }
      // Native palette rows carry the session id focused when queued. Handle them after the render
      // installs its callbacks; the listener drops a command whose page switched session.
      if (name.startsWith("menu:")) {
        window.dispatchEvent(new CustomEvent("cmux-acpmux-menu-command", { detail: name }));
        return;
      }
      if (name === "createCheckpoint") showCheckpoint.current();
      // Stop Agent Turn: the composer owns the guarded cancel, so a palette call cannot race a
      // session switch with a stale client.
      if (name === "stopTurn") {
        // The page may hold chat A's snapshot while the client selected B; recheck so A cannot cancel B.
        if (directClient.current?.selectedSession !== sessionId) return;
        window.dispatchEvent(new CustomEvent("cmux-acpmux-stopTurn", { detail: { sessionId } }));
      }
      // Side Question: focus the composer with `/btw ` typed.
      if (name === "sideQuestion") {
        const shown = snapshotRef.current;
        const selected = directClient.current?.selectedSession;
        const side = shown?.sessions.some((entry) => entry.sessionId === sessionId && entry.side === true);
        if (
          !opensSideSessionsRef.current ||
          !sessionId ||
          selected !== sessionId ||
          shown?.sessionId !== sessionId ||
          side
        )
          return;
        composerHandle.current?.prefill("/btw ");
      }
      // Find, Find Next/Previous, Hide Find (Edit menu, Cmd-F); with the keyboard in the changes view
      // (or a view covering the transcript) they find there.
      const target = findRef.current;
      if (name === "find") target?.show();
      if (name === "findNext") target?.next();
      if (name === "findPrevious") target?.previous();
      if (name === "hideFind") target?.hide();
      // Switch Model… (Ctrl-Cmd-M): opens the picker via the shared opener path, keyboard in its search.
      if (name === "openModelPicker") openPicker(translate(PICKER_LABELS.model));
      // Other composer bar controls (composerControls.ts) open as a click does.
      if (name.startsWith("composer.")) openComposerControl(name.slice("composer.".length), translate);
      // Legacy showHarnesses bridge command: redirect live tabs to Settings > Models, keeping gallery verification intact.
      if (name === "showHarnesses") {
        if (galleryHost) setHarnessesOpen(true);
        else openAppLink(settingsLink("models"));
      }
      // A chat just opened from Fork Conversation: the composer takes the keyboard.
      if (name === "focusComposer") focusRoute(composerHandle.current, "system", "the host's focusComposer");
      // Files another app sent (Send to cmux Chat, image opened with cmux): the composer takes them as
      // a drop's unsent draft, with the keyboard (composer/externalAttach.ts).
      if (name === "attachExternal")
        externalWaiting.current = !takeExternalInto(() => composerHandle.current, callNative);
      // Archive Chat (Ctrl-Cmd-A), as in the Codex app: the chat menu's row; no-op if the menu has
      // none or the chat is archived.
      if (name === "archiveChat") archiveChatRef.current?.();
      // Commit and Push live in the diff tab's Commit form and Push button.
      if (name === "gitCommit" || name === "gitPush") openChangesTab.current();
      // A card mounting just after the click still takes it (`permissions/focusRequest.ts`).
      if (name === "permissionFocus") askPermissionFocus();
      if (
        [
          "permissionAllowOnce",
          "permissionAllowChat",
          "permissionDeny",
          "permissionExpand",
          "permissionRetry",
          "permissionRevoke",
          "permissionRefresh",
          // A click on an ask's notification: the waiting card takes the keyboard.
          "permissionFocus",
          // Previous/Next Turn (Ctrl-Opt-Up/Down) and Previous/Next Bookmarked Prompt: the thread minimap
          // steps the transcript.
          "previousTurn",
          "nextTurn",
          "previousBookmarkedPrompt",
          "nextBookmarkedPrompt",
          // Search Files… (palette; no default key, Cmd-P is native Go to): opens the composer file search.
          "searchFiles",
          // Show Verbose Transcript (palette): the chat on screen goes to Verbose and back (chatDetailChoice.ts).
          "toggleVerboseTranscript",
        ].includes(name)
      ) {
        window.dispatchEvent(new CustomEvent(`cmux-acpmux-${name}`));
      }
      if (
        name === "continueIn" &&
        snapshotRef.current?.canHandoff &&
        snapshotRef.current.handoff?.ready &&
        !snapshotRef.current.isWorking &&
        !snapshotRef.current.queue.length
      )
        setContinuing(true);
    },
    receive(given) {
      if (onboardingPinned) return;
      if (given.protocolVersion !== 1) return;
      const next = chrome.keep(snapshotRef.current ?? firstShown.current, given);
      harnessSwitch.reconcile(next);
      rowsRef.current = next.rows;
      snapshotRef.current = next;
      trustRouteSnapshot.current = next;
      const owner = directClient.current;
      trustRenderedOwner.current = {
        client: owner,
        generation: owner?.trustGeneration,
        sessionId: next.sessionId,
      };
      saveSnapshot(next);
      setSnapshot(next);
    },
    applyTheme(theme) {
      applyPaneTheme(theme);
    },
    applyShortcuts(labels) {
      setShortcuts(readShortcuts(labels));
    },
    cloudStartProgress(push) {
      // A host-pushed start end ends only a start this page did not send (cloudStartResume.ts); the
      // sender ends its own with its answer.
      setCloudStart((current) => {
        const ended = cloudStartEndPushed(current, push);
        return ended.ended ? ended.next : cloudStartPushed(current, push);
      });
    },
    applyPreview(on) {
      // The environment picker, Cloud (Move to Cloud, Cloud machines) and Sandboxed runs are not behind
      // Labs (Leo, 2026-10-30: "i dont like putting so much stuff in labs"). Cloud still needs policy
      // allowance, a signed-in account and an explicit pick; nothing creates a paid VM without one.
      setPromptSurfaces(on === true);
      setStartRecoveryPreview(on === true);
      // Computer Use preview dragging/full-size/chip is on by default (no longer behind Labs).
      // Workflows no longer follow Advanced > Labs; only applyWorkflowLabs switches them.
    },
    applyLiveTree(on) {
      setLiveTreeEnabled(on === true);
    },
    applyWorkflowLabs(on) {
      setWorkflowLabsEnabled(on === true);
    },
    applySidebarPreviewVariant(variant) {
      configureNativeSidebarPreviewVariant(variant);
    },
    applyExperiments(value) {
      setExperimentSwitches(value);
    },
    agentAvatarChanged(sessionId) {
      if (typeof sessionId === "string") agentAvatarChanged(sessionId);
    },
    applySuggestedTasks(on) {
      setSuggestedTasks(on === true);
    },
    applyRemoteControl(value) {
      setRemoteControl(value);
    },
    applyPaneNotices(value) {
      setPaneNotices(value);
    },
    applyHeaderState(state) {
      setHeaderState(state);
    },
    applyTabRow(row) {
      setTabRow(row);
    },
    applyFloatingState(state) {
      setFloatingState(state);
    },
    applyDeviceChats(chats) {
      setDeviceChats(chats);
    },
    applyRecentlyClosed(items) {
      setRecentlyClosed(items);
    },
    applyNowPlaying(track) {
      setNowPlaying(track);
    },
    applyReadAloud(state) {
      setReadAloudState(state);
    },
    applyAttentionTabs(tabs) {
      setAttentionTabs(tabs);
    },
    applyLinkPlaces(places) {
      setLinkPlaces(places);
    },
    applyLinkPlacesChanged(places) {
      updateLinkPlaces(places);
    },
    revealTurn(turnId, subagentTone, sessionId) {
      const agent = revealedSubagent(turnId);
      if (agent !== undefined && typeof subagentTone === "number") pinAgentTone(agent, subagentTone);
      revealRef.current(turnId, sessionId || hostSessionId || directClient.current?.boundSession || undefined);
    },
    togglePlace() {
      return togglePlace(counted.current.transcriptRows, transcriptAnchor.current?.());
    },
    placeToggle(at, until) {
      if (until !== undefined && Date.now() > until) return false;
      const rowId = at === null ? null : togglePromptRow(counted.current.transcriptRows, at);
      return rowId !== undefined && (placeTranscript.current?.(rowId) ?? false);
    },
    toggleDraft: () => toggleDraft(composerHandle.current?.draft()),
    takeToggleDraft: (text, until) => takeToggleDraft(composerHandle.current ?? undefined, text, until),
    putToggleDraft: (text, until) => putToggleDraft(composerHandle.current ?? undefined, text, until),
    applyCustomization(customization) {
      if ("themeCSS" in customization) {
        applyPaneThemeCSS(customization.themeCSS ?? "");
      }
      if (customization.registryJS) {
        try {
          (0, eval)(customization.registryJS);
          setRegistry(currentRegistry());
        } catch {
          /* a user renderer must not take down the transcript */
        }
      }
      if (customization.layout) {
        configureDictation(customization.layout);
        configureQuickActions(customization.layout);
        configureSidebarPreviewVariant(customization.layout.sidebarPreviewVariant);
        window.cmuxAcpmuxRegistry?.configure(customization.layout);
      } else configureSidebarPreviewVariant(undefined);
    },
    dictation(update) {
      deliverDictation(update);
    },
    designSelection(selection) {
      const removals = designSelectionRemovals(selection);
      if (removals.length) composerHandle.current?.detach(removals);
      for (const chip of designSelectionChips(selection)) composerHandle.current?.attach(chip);
    },
    annotations(change) {
      receiveViewerAnnotation(change);
    },
  };
  // In a shared pane document this chat's host events reach its bridge by view (viewBridges.ts);
  // window.cmuxAcpmuxBridge stays the document's.
  const unregisterViewBridge =
    paneView !== null && window.cmuxAcpmuxBridge ? registerViewBridge(paneView, window.cmuxAcpmuxBridge) : undefined;
  const queuedReveal = takePendingReveal(paneView);
  if (queuedReveal && typeof queuedReveal.turn === "string" && queuedReveal.turn.length > 0) {
    window.cmuxAcpmuxBridge?.revealTurn?.(queuedReveal.turn, queuedReveal.tone, queuedReveal.session);
  }
  const unsubscribeSuggestedTasks = subscribeSuggestedTasks(() => directClient.current?.suggestedTasksChanged());
  // On the shared page host, pushes arrive as events once the bridge exists.
  const pageHost = pageHostClient();
  if (pageHost) void startHostEvents(pageHost, paneView).catch(() => undefined);
  window.cmuxAcpmuxDebug = createAcpmuxDebug({
    replaceRows(rows, fields) {
      if (rows.some((r) => r.id.startsWith("onb-")) || document.documentElement.dataset.onboardingDemo === "true") {
        onboardingPinned = true;
      }
      rowsRef.current = rows;
      setSnapshot((current) => ({
        ...current,
        rows,
        connection: "debug",
        isWorking: fields?.isWorking ?? false,
        canLoadOlder: false,
        // Live steers name rows the seed replaced: only the fixture's own stand.
        waitingSteers: fields?.waitingSteers,
        newestOwnSteer: fields?.newestOwnSteer,
        sinceKey: fields?.sinceKey,
        sinceLands: fields?.sinceLands,
        ...(fields && current.summary && { summary: { ...current.summary, ...fields.summary } }),
      }));
    },
    rowCount: () => rowsRef.current.length,
    rowIds: () => rowsRef.current.map((row) => row.id),
    placeTranscript: (rowId) => placeTranscript.current?.(rowId) ?? false,
    sessionId: () => directClient.current?.selectedSession,
    toast: (text) => notices.transient(text),
    automation: {
      snapshot: () => automationView.current!.snapshot,
      // The chat's own actions only, once connected; never the native host (automation.ts pageAction).
      call: async (method, params) => (await pageAction(() => window.cmuxAcpmuxActions, method))(params ?? {}),
      ready: async (method) => void (await pageAction(() => window.cmuxAcpmuxActions, method)),
      selectSession: (sessionId) => automationView.current?.selectSession(sessionId),
      openDiff: (rowId) => automationView.current?.openDiff(rowId),
      pickFolder: (cwd) => automationPick.current?.(cwd),
      compose: {
        send: (text) => automationCompose.current?.send(text) ?? Promise.resolve(undefined),
        runMode: () => automationCompose.current?.runMode(),
        setRunMode: (mode) => automationCompose.current?.setRunMode(mode) ?? false,
        cloudStart: () => automationCompose.current?.cloudStart() ?? null,
        blocked: () => automationCompose.current?.blocked?.(),
        runPlace: () => automationCompose.current?.runPlace?.() ?? {},
      },
    },
  });
  let cancelled = false;
  /// The pane draws `next` (every bypass store restarts from it). A whole-pane redraw is a
  /// transition a key can go before, unless it answers the person's action or opens another chat
  /// (paneSnapshotLane.ts), or the live line ran ahead of an older-rows pass (`urgent`, liveCallLine.ts
  /// `flush`). `drawnReceived` is the client snapshot of the last redraw: while the one before the
  /// newest is it, no bypass store drew past the pane, so a same-data newest needs no redraw
  /// (paneSnapshotLane.ts `keepDrawnMembers`).
  let drawnReceived: AcpmuxSnapshot | undefined;
  const keptMembers = new KeptMembers();
  const redrawPane = (next: AcpmuxSnapshot, urgent: boolean) => {
    // Keep this pane's scripted onboarding replay immune to late daemon/auth snapshots
    // (e.g. fresh Macs with no Claude/Codex subscription or CLI configured).
    if (onboardingPinned) return;
    drawnReceived = receivedSnapshot.current;
    streamingRow.clear();
    liveSummary.clear();
    toolOutputEpoch.current = liveToolOutput.redraw();
    thoughtEpoch.current = liveThought.redraw();
    liveCallLine.redraw(next);
    hiddenReply.redraw(next);
    const drewBefore = drawnSnapshot.current;
    drawnSnapshot.current = next;
    const draw = () =>
      setSnapshot((previous) => {
        if (
          next.canHandoff &&
          !next.handoff?.ready &&
          next.sessionId === previous.sessionId &&
          previous.handoff?.record
        )
          return {
            ...next,
            handoff: { ...next.handoff, record: previous.handoff.record },
          };
        return next;
      });
    if (!urgent) return drawPaneSnapshot(drewBefore, next, pendingPaneDraw, draw);
    pendingPaneDraw.drew(next, true);
    draw();
  };
  /// A client record (`next`) after the pane published its rows: the row, line or overlay that
  /// draws what moved, else the pane (`redrawPane`).
  const drawRecord = (sent: AcpmuxSnapshot) => {
    // Members the pane kept as its drawn objects read as those, so equal data the client republished
    // does not knock each streamed chunk off the one-row paths (paneSnapshotLane.ts `KeptMembers`).
    const next = keptMembers.adopt(sent);
    // Only the streaming reply's text grew: its row draws it (streamingRow.ts); pane, composer and
    // Session Info keep their snapshot.
    const drawn = drawnSnapshot.current;
    const received = receivedSnapshot.current;
    receivedSnapshot.current = next;
    // Replay bench's per-kind table: records whose one changed row is hidden under the running turn's
    // closed fold vs. those that redraw the pane (drawnRows.ts).
    const hiddenChange = acpmuxPerf.enabled && received !== undefined && changeHidden(received, next);
    if (hiddenChange) acpmuxPerf.render("record:row-hidden");
    const at = drawn ? streamedOnly(drawn, next) : -1;
    if (drawn && at >= 0) {
      streamingRow.set(next.rows[at]!, drawn.rows[at]!);
      liveCallLine.follow(received, next);
      return;
    }
    // Only a background turn's reply grew while its line hides it (hiddenReply.ts): no visible row
    // changed; pane, transcript and composer keep what they drew.
    const hidden = drawn ? hiddenReplyOnly(drawn, next) : -1;
    if (drawn && hidden >= 0) {
      hiddenReply.set(next, hidden);
      liveCallLine.follow(received, next);
      return;
    }
    // Only a running command's output grew: its row reads it (liveToolOutput.ts); pane, header and
    // Session Info keep theirs. Not while the pane's draw is pending (paneSnapshotLane.ts `PendingPaneDraw`).
    const call =
      drawn && received && !streamingRowBlocked() && !pendingPaneDraw.pending
        ? toolOutputOnly(received, next)
        : undefined;
    if (call) {
      liveToolOutput.set(call.id, call.output, call.before);
      liveCallLine.follow(received, next);
      return;
    }
    // The reply's text and a running command's output moved on together (streamedOnly.ts
    // `streamedWithToolOutput`): each row draws its own store; the pane keeps what it drew.
    const both =
      drawn && received && !pendingPaneDraw.pending ? streamedWithToolOutput(drawn, received, next) : undefined;
    if (drawn && both) {
      streamingRow.set(next.rows[both.at]!, drawn.rows[both.at]!);
      if (both.call) liveToolOutput.set(both.call.id, both.call.output, both.call.before);
      liveCallLine.follow(received, next);
      return;
    }
    // Only a thought grew: its row reads it (liveThought.ts).
    const thought =
      drawn && received && !streamingRowBlocked()
        ? thoughtOnly(received, next, pendingPaneDraw.pending ? drawn.rows : undefined)
        : undefined;
    if (thought) {
      liveThought.set(thought.id, thought.before, thought.after);
      liveCallLine.follow(received, next);
      return;
    }
    // Only a quiet call under the running turn's closed fold started or ended: the live line reads it
    // (liveCallLine.ts); pane, transcript and composer keep theirs.
    const line =
      drawn && received && !streamingRowBlocked() && !pendingPaneDraw.pending
        ? callOnly(received, next, rowsRef.readersFollow)
        : undefined;
    if (line) {
      setOpenRows(line.rows);
      setLiveLine(line.line);
      return;
    }
    // Only usage numbers moved (context count, usage, time breakdown): the parts drawing them read
    // them (liveSummary.ts); pane, transcript and header keep theirs.
    if (drawn && !pendingPaneDraw.pending && usageOnly(drawn, next)) {
      liveSummary.set(drawn.summary!, next.summary!);
      liveCallLine.follow(received, next);
      return;
    }
    // Nothing drawn moved: same rows, other values same or only the streamed kind (liveToolOutput.ts
    // `sameButRows`). Each such record used to redraw the pane: 35 a replay window under load (bench
    // replay-under-load RENDERS=1, `redraw:none`/`redraw:connection`; goal renderer-main-busy).
    if (received && !pendingPaneDraw.pending && next.rows === received.rows && sameButRows(received, next)) {
      if (acpmuxPerf.enabled) acpmuxPerf.render("record:no-change");
      liveCallLine.follow(received, next);
      return;
    }
    // A draw is pending and this one need not draw at once: the newest owed draws on commit, through
    // the bypasses above (paneSnapshotLane.ts `PendingPaneDraw`).
    const pendingBase = drawnSnapshot.current;
    if (pendingPaneDraw.pending && pendingBase && !drawsAtOnce(pendingBase, next)) {
      if (acpmuxPerf.enabled) acpmuxPerf.render("record:owed");
      pendingPaneDraw.owe(replayOwed);
      return;
    }
    if (hiddenChange) acpmuxPerf.render("pane:row-hidden");
    if (acpmuxPerf.enabled && received) {
      const cause = redrawCause(received, next);
      acpmuxPerf.render(`redraw:${cause}`);
      if (cause.includes("rows(+0,1:activity)")) {
        const miss = `${callMiss(received, next)}|follow=${rowsRef.readersFollow}|${streamingRowBlocked() ? "blocked" : pendingPaneDraw.pending ? "pending" : callOnlyMiss()}`;
        acpmuxPerf.render(`miss:${miss}`);
        if (miss.includes("thought/")) acpmuxPerf.render(`thought:${thoughtMiss(received, next)}`);
      }
    }
    // Nothing drawn changed: no redraw, and same-data members keep the drawn objects so a redraw
    // rebuilds only what changed. If a bypass store drew past the pane, redraw anyway to clear it.
    const steady = drawn ? keepDrawnMembers(drawn, next, keptMembers) : next;
    if (steady === drawn && received === drawnReceived) {
      drawnReceived = next;
      acpmuxPerf.render("pane:same-snapshot");
      return;
    }
    redrawPane(steady === drawn ? next : steady, false);
  };
  /// The pending draw committed: the newest record since, told from what that draw drew.
  const replayOwed = () => {
    const newest = receivedSnapshot.current;
    const base = drawnSnapshot.current;
    if (cancelled || !newest || !base || newest === base) return;
    if (acpmuxPerf.enabled) acpmuxPerf.render("record:replayed");
    receivedSnapshot.current = base;
    drawRecord(newest);
  };
  // A pass drew the running turn from older rows while its line ran ahead on hidden calls
  // (liveCallLine.ts): draw the newest snapshot at once.
  const unregisterLineFlush = liveCallLine.onFlush(() => {
    const next = receivedSnapshot.current;
    if (!cancelled && next) redrawPane(next, true);
  });
  // A pass drew a background reply the pane skipped while its line hid it (hiddenReply.ts).
  const unregisterHiddenFlush = hiddenReply.onFlush(() => {
    const next = receivedSnapshot.current;
    if (!cancelled && next) redrawPane(next, true);
  });
  // New Tab closes (AgentPaneView.discardUnsentChat, cx-e2aa): a never-sent chat a chip pick
  // started behind it is discarded.
  const discardUnsent = () => harnessSwitch.cancelDeferred();
  window.addEventListener(NEW_TAB_CLOSE_EVENT, discardUnsent);
  let retryTimer: number | undefined;
  let retryDelay = 250;
  /// The last handshake named a socket this page opens itself (`acpmux-websocket`), which the browser
  /// holds back after many failed opens: no quick asks (hostRetry.ts `quickRetry`).
  let browserSocket = false;
  let galleryHost = false;
  /// When the last client connected: its loss restarts the backoff only if it stayed up
  /// (hostRetry.ts `lostRetryDelay`).
  let connectedAt = 0;
  // After a daemon loss, handshakes only look for one (the user may have stopped it); looking is
  // cheap, so a restarted daemon is found within seconds.
  let reconnect = false;
  let restoreCloudChat = false;
  /// The next ask is the starting `ready` handshake though the page reconnects: a reconnect was
  /// refused definitively, e.g. the agent service stopped (hostRetry.ts `reconnectRefusalStarts`),
  /// and only `ready` starts it.
  let startOnAsk = false;
  /// The chat the lost client held (direct.ts `CarriedChat`): the next client starts from it, so a
  /// reconnect keeps every row on screen.
  let carriedChat: CarriedChat | undefined;
  /// When handshakes began failing (cleared by a connect): recovery is said only after
  /// HOST_ERROR_DEADLINE_MS (hostRetry.ts).
  let failingSince: number | undefined;
  /// When the pane's trouble began: unlike `failingSince`, a connect lost again within
  /// CONNECTION_STABLE_MS does not end it (hostRetry.ts `troubleSinceAfterLoss`), so a chat that
  /// never stays open stops being a bare "Reconnecting…" past SELF_RETRY_SAID_MS.
  let troubleSince: number | undefined;
  let connecting = false;
  /// Stops the pane-level host tail observer (`observeHostTail`): draws a late saved-chat answer
  /// (`CloudSavedChat`) even when `connect()` already failed and rested on a paused Cloud machine.
  let stopHostTail: (() => void) | undefined;
  /// The loop's slow spell (hostRetry.ts `hostRetryStep` `slow`): its timer asks at most every
  /// REFUSED_RETRY_MAX_MS, an event (`HOST_WAKE_EVENTS`) asks now. Never stops.
  let stopped = false;
  /// The host's `acpmux-daemon-answered` already asked once this slow spell (hostRetry.ts `hostWakeAsks`).
  let answerSpent = false;
  /// The chat's Cloud machine is paused (hostRetry.ts `rest`, cloudSleep.ts): no timer asks, nothing
  /// is said, rows stay; the machine's wake asks again (`retryHost`).
  const restAsleep = () => {
    stopped = true;
    // A rest is no trouble: the wake starts a fresh recovery with its own quick asks and deadlines,
    // else its first failed ask would stop the loop and say the failure at once.
    failingSince = undefined;
    troubleSince = undefined;
    retryDelay = RETRY_FIRST_MS;
    setHostTroubleSince(undefined);
    setLinkDown(false);
    setHostErrorShown(false);
  };
  /// Nobody sees the pane (hostRetry.ts `retryWaitsForShow`): it rests as a paused machine's chat
  /// does, with no timer and nothing said, and its next show asks (`wake`, `visibilitychange`).
  const restUntilShown = () => restAsleep();
  /// Retry asked during an in-flight attempt; run a full one when it ends.
  let retryPending = false;
  // A seeded first prompt (onboarding's first task). Swift hands it out once, so keep it until a
  // connect succeeds; a failed first connect retries with it.
  let pendingPrompt: string | undefined;
  let pendingAttachments: ComposerAttachment[] | undefined;
  let pendingTicket: { promptId: string; ticket: string } | undefined;
  // The harness the seeded prompt starts on (`newTab.submit --agent`).
  let pendingHarness: string | undefined;
  let pendingModel: string | undefined;
  let pendingEffort: string | undefined;
  /// The connected client as the harness switch sees it.
  let switchPort: SwitchPort | undefined;
  /// Who sent each prompt a harness switch held, stamped when it sends into the session it opened:
  /// a trust refusal belongs to that selection, not the one the composer's send saw.
  const switchSendOwners = new Map<string, TrustRefusalOwner<AcpmuxDirectClient>>();
  /// Sessions a switch started whose first summary has not arrived; it names the model a new chat
  /// on that harness starts on.
  const startedSessions = new Set<string>();
  /// The summary the harness profiles last observed, and what the chat-list stores last got
  /// (`listInputOf`): a snapshot keeping both runs neither.
  let observedSummary: AcpmuxSnapshot["summary"] | null = null;
  let publishedList: ListInput | undefined;
  const lanes = pageLanes();
  /// Prompts a failed or cancelled switch held return to the composer with attachments, before
  /// newer typing; wait if no composer is mounted.
  /// The gesture of a send held for folder trust (heldPrompt.ts).
  const heldPrompt = heldPrompts((intent) =>
    postNative<{ ticket?: string }>("transport.gesture", { intent }).then((reply) => reply?.ticket),
  );
  holdPrompt.current = () => void heldPrompt.hold();
  /// Tickets of trust-held prompts (trustHeld.ts) that a harness switch holds, by prompt id, for
  /// its send.
  const trustTickets = new Map<string, string>();
  /// The gesture a failed prompt row kept for its Trust re-send, apart from `heldPrompt` (taken by
  /// the next ordinary send): a prompt typed before Trust never goes under the row's id.
  const heldRowPrompt = heldPrompts((intent) =>
    postNative<{ ticket?: string }>("transport.gesture", { intent }).then((reply) => reply?.ticket),
  );
  /// Where `client`'s chat runs, for `@computer-use` (CMUX-682): only a chat on this Mac has
  /// Computer Use tools. A not-yet-answered remote chat starts on its first send.
  const chatPlace = (client: AcpmuxDirectClient): ComputerUsePlace => {
    const shown = trustRouteSnapshot.current?.summary;
    if (shown?.hostKind === "cloud") return "cloud";
    return shown?.host || shown?.peer || client.startsOnSend ? "machine" : "here";
  };
  const restorePrompt = (text: string, attachments: ComposerAttachment[]) => {
    if (composerHandle.current) composerHandle.current.restore(text, attachments);
    else heldBack.current = [...(heldBack.current ?? []), { text, attachments }];
  };
  const connectHost = async () => {
    // A Restart acpmux is in flight: it asks again itself when it ends, so a timer queued before or during it asks nothing.
    if (connecting || !restartGate.mayAsk()) return;
    connecting = true;
    // Keep the Cloud route and destination picker mounted while reconnecting (wake-and-send recovery). This gate blocks typing hints until the new handshake installs its identity, without unmounting ComposerContext and losing a pending machine selection.
    reconnectingRef.current = true;
    let requestedSession: string | undefined;
    // A `reconnect` only looks for a daemon; after a definite refusal this ask starts one (`startOnAsk`).
    const asksReconnect = reconnect && !startOnAsk;
    restoreCloudChat = false;
    startOnAsk = false;
    try {
      acpmuxPerf.markAgent("handshakeStart");
      acpmuxPerf.markLaunch("handshakeStart");
      acpWire.lifecycle("handshake", { reconnect: asksReconnect });
      const answered = await callNative<{
        protocolVersion: number;
        transport?: string;
        /// Sent only by the browser dev slot (devHost.ts), never the app.
        endpoint?: string;
        token?: string;
        sessionId?: string;
        newSession?: boolean;
        newTab?: unknown;
        cwd?: string;
        draft?: string;
        prompt?: string;
        promptAttachments?: ComposerAttachment[];
        promptTicket?: { promptId?: unknown; ticket?: unknown };
        harness?: string;
        /// A Cloud start's picked effort (AgentPaneHandshake `effort`): the seeded chat starts on it.
        effort?: unknown;
        peer?: string;
        adopt?: unknown;
        surface?: unknown;
        linkScheme?: unknown;
        sessionMustExist?: boolean;
        revealTurn?: unknown;
        /// The subagent this tab's last page showed (AgentPaneShownSubagent.swift), for a fresh page.
        subagentPane?: unknown;
        /// The parent chat's identity tone for the opened subagent (`agentTones.ts`), pinned before render.
        subagentTone?: unknown;
        wake?: unknown;
        /// Where the reader left the chat in this tab (AgentPaneHandshake `place`): read with no
        /// host round trip (scrollAnchorHost.ts `openingAnchor`).
        place?: unknown;
        chooseFolder?: boolean;
        folderNeeded?: { reason?: unknown };
        pastTurns?: unknown;
        machineName?: unknown;
        localMachineName?: unknown;
        cloudMachineID?: unknown;
        cloudAccount?: unknown;
        cloudTeamMachine?: unknown;
        cloudRepositoryAvailable?: unknown;
        githubRepository?: unknown;
        harnesses?: unknown;
        /// New Cloud Chat opened this tab (AgentPaneHandshake `pickCloud`): it picks Cloud once offered.
        pickCloud?: unknown;
        /// Another chat's `/side --on cloud` or `/cd --on cloud` opened this tab (commandPlace.ts).
        cloudStartHandoff?: unknown;
        autoCloudStartKey?: string;
        /// A Cloud start an earlier page of this pane sent, running or ended unseen (cloudStartResume.ts).
        cloudStartResume?: unknown;
        model?: unknown;
        sandboxState?: unknown;
        /// The tab this page is (AgentPaneHandshake `tab`); an older app sends none.
        tab?: unknown;
      }>("ready", asksReconnect ? { reconnect: true } : {})
        // The host cleared its toast box for this handshake: it hears the mounted composer's again.
        .finally(resendToastAvoidance);
      if (cancelled) return;
      // What another chat handed this new Cloud chat, read once by token (commandPlace.ts).
      const received = receiveHandedCloudStart(answered, reconnect, handoffStore(), Date.now());
      const host = received.host;
      requestedSession = host.sessionId;
      hostSessionId = host.sessionId;
      if (received.folder) setHandedFolder(received.folder);
      // A started Cloud chat's agent pick: this chat's Cloud send starts on it (cloudAgentPick.ts); this Mac's own remembered pick is unchanged (cmux#51731).
      if (received.agent) holdCloudAgentPick({ ...received.agent, handed: true });
      // Before first draw: Session Info is this tab's, not another tab's of the chat.
      if (typeof host.tab === "string" && host.tab) {
        setSessionInfoTab(host.tab);
        setStashTab(host.tab);
      }
      // A pane opened on a subagent is the subagent's from the first frame: header and composer match (avoids the 41 px composer drop and 40 to 28 px header shift, Leo 2026-11-22: "they need to be able to load faster and without layout shifts"). The post-connect reveal changes nothing. A rebuilt page (hidden one released, crash, reload) gets no reveal: wake state, else host `subagentPane`, says which subagent it showed (subagentPanes.ts `paneReveal`).
      const subagentReveal = paneReveal(
        host.revealTurn,
        !reconnect
          ? {
              woken: readWake(host.wake)?.subagentPane,
              shown: host.subagentPane,
            }
          : undefined,
      );
      if (subagentReveal !== undefined) {
        const agent = revealedSubagent(subagentReveal);
        if (agent !== undefined && typeof host.subagentTone === "number") pinAgentTone(agent, host.subagentTone);
        revealRef.current(subagentReveal, host.sessionId || undefined);
      }
      acpmuxPerf.markAgent("handshakeReady");
      acpmuxPerf.markLaunch("handshakeReady");
      if (typeof host.autoCloudStartKey === "string") setAutoCloudStartKey(host.autoCloudStartKey);
      // A page rebuilt during its pane's Cloud start shows that start, not an empty New Tab (health reload, hibernated page shown again).
      const resume = !reconnect ? readCloudStartResume(host.cloudStartResume) : undefined;
      if (resume) setCloudStart((current) => resumedCloudStart(current, resume));
      setCloudTeamMachine(host.cloudTeamMachine === true);
      setCloudRepositoryAvailable(host.cloudRepositoryAvailable === true);
      setCloudMachineID(
        typeof host.cloudMachineID === "string" && host.cloudMachineID ? host.cloudMachineID : undefined,
      );
      cloudIdentityBound.current = true;
      const cloudChat =
        typeof host.cloudMachineID === "string" &&
        Array.isArray(host.cloudAccount) &&
        host.cloudAccount.every((part) => part === null || typeof part === "string")
          ? {
              id: host.cloudMachineID,
              account: host.cloudAccount as (string | null)[],
            }
          : undefined;
      setCloudChatIdentity(cloudChat);
      setNewSession(host.newSession === true && !host.sessionId);
      // The store's start folder: the app's same folder changes nothing, another replaces it, none clears it unless the person picked a folder meanwhile.
      if (host.newSession && !host.sessionId && typeof host.cwd === "string" && host.cwd) setProjectDraft(host.cwd);
      else if (host.newSession && !host.sessionId && !reconnect && startedFromHint.current !== undefined) {
        const hinted = startedFromHint.current;
        setProjectDraft((current) => reconciledProject(current, hinted, undefined));
      }
      if (!reconnect) startedFromHint.current = undefined;
      setChooseFolder(host.chooseFolder === true);
      setFolderNeeded(
        typeof host.folderNeeded?.reason === "string" && host.folderNeeded.reason
          ? { reason: host.folderNeeded.reason }
          : undefined,
      );
      setPastTurns(host.sessionId ? undefined : readPastTurns(host.pastTurns));
      setPastWaitsForTrust(host.adopt !== undefined && host.adopt !== null);
      if (!reconnect)
        setAwaitsChat(
          Boolean(host.sessionId) &&
            (host.transport === "mock" ||
              host.transport === "acpmux-bridge" ||
              (host.transport === "acpmux-websocket" && Boolean(host.endpoint && host.token))),
        );
      setHandshaken(true);
      // After a reload the host still holds this tab's Sandboxed send: read at every handshake and shown regardless of Labs, so a paid run's receipt stays reachable (sandboxRun.ts SandboxTab.read). An app without `sandbox.state` reads nothing.
      if (host.sandboxState === true) void sandbox.read();
      handshakenRef.current = true;
      reconnectingRef.current = false;
      if (
        !onboardingPinned &&
        ((host.newSession && !host.sessionId) ||
          (host.sessionId && snapshotRef.current?.sessionId && host.sessionId !== snapshotRef.current.sessionId))
      )
        // Chats list and peers stay (New Tab hero projects and Recents draw from them); the client's first frame replaces them.
        setSnapshot((previous) => ({
          ...emptySnapshot(),
          sessions: previous.sessions,
          peers: previous.peers,
        }));
      if (!reconnect) setSurface(readSurface(host.surface));
      setMachineName(typeof host.machineName === "string" && host.machineName ? host.machineName : undefined);
      setLocalMachineName(
        typeof host.localMachineName === "string" && host.localMachineName ? host.localMachineName : undefined,
      );
      // Before transcript rows arrive, open where the reader left it (cx-6bgzj); a woken page (last one released while hidden) returns as left.
      const wake = !reconnect ? readWake(host.wake) : undefined;
      if (wake) {
        // Each subagent's unsent prompt returns before its composer reads it.
        wakeIntoSubagentDrafts(wake.subagentDrafts);
        if (composerHandle.current) composerHandle.current.wake(wake.composer);
        else pendingWake.current = wake.composer;
        const folds = readWakeFolds(wake.folds, host.sessionId);
        if (folds && host.sessionId) setWokenFolds({ session: host.sessionId, folds });
      }
      if (!reconnect && host.sessionId) {
        // Ask for the chat's kept tail now, beside the reading place: the client draws it while its socket connects and waits on this read (#32735, tailCache.ts).
        // Observe the same read here too: on a paused Cloud machine `RemoteAcpmuxWire` fails before `CloudSavedChat` answers over HTTP and `restAsleep()` stops retrying, so the client is already closed when the tail arrives.
        if (host.transport !== "mock") {
          const tailSession = host.sessionId;
          stopHostTail?.();
          stopHostTail = observeHostTail(tailSession, (tail) => {
            if (
              cancelled ||
              directClient.current !== undefined ||
              snapshotRef.current?.openRefusal !== undefined ||
              (snapshotRef.current?.rows.length ?? 0) > 0 ||
              (snapshotRef.current?.sessionId !== undefined && snapshotRef.current.sessionId !== tailSession)
            )
              return;
            const retained = AcpmuxDirectClient.retainedSnapshot(tailSession, tail);
            if (!retained?.rows.length) return;
            const next = chrome.keep(snapshotRef.current ?? firstShown.current, retained);
            rowsRef.current = next.rows;
            snapshotRef.current = next;
            trustRouteSnapshot.current = next;
            drawRecord(next);
          });
        }
        // The released page's place is newer than the kept one (a scroll settled while hidden went unreported). Keep it for relaunch too.
        const woken = wake?.scrollAnchor;
        if (woken !== undefined) postScrollAnchor(host.sessionId, woken);
        const anchor = woken
          ? { sessionId: host.sessionId, ...woken }
          : woken === null
            ? undefined
            : await openingAnchor(host.sessionId, host.place);
        if (cancelled) return;
        setScrollAnchor(anchor);
      }
      // Reconnect handshakes for an existing session carry no cwd: keep the current repository until the snapshot effect sees a new session/origin/cwd. A fresh ready handshake has no prior context and must clear it when the host has no GitHub origin.
      if (typeof host.githubRepository === "string" && host.githubRepository) {
        setGithubRepository(host.githubRepository);
      } else if (!reconnect) {
        setGithubRepository(undefined);
      }
      // A tab opened as the new tab page shows it until it becomes something (#16620). A page that drew its New Tab frame before the handshake (useEarlyNewTabContext) keeps its state; one the user left stays a chat.
      if (!reconnect && !earlyNewTab.current) setNewTab(newTabHost(host));
      // The early context lacks the folder the handshake filled in (seed, start folder) and, on a
      // cold page, the palette's actions whose places event came before its listener: add them.
      else if (!reconnect) setNewTab((current) => withHandshakeNewTab(current, host));
      if (!reconnect) checkSharedPart(host.newTab);
      // A chat opened from another tab starts with its inherited draft (#16620). Swift hands it out once, so a retried `ready` after a failed connect has none and keeps this one.
      const seeded = composerDraft(host.draft);
      if (seeded) setDraft(seeded);
      // Integrate a Harness… redirects live tabs to Settings > Models instead of the legacy Harnesses screen.
      galleryHost = host.transport === "mock" || host.transport === "preview";
      if (host.harnesses === true) {
        if (galleryHost) setHarnessesOpen(true);
        else openAppLink(settingsLink("models"));
      }
      // New Cloud Chat from the palette opened this tab: it picks Cloud, like the Where menu's Cloud row.
      if (host.pickCloud === true) setCloudPickRequest((count) => count + 1);
      pendingPrompt = composerDraft(host.prompt) ?? pendingPrompt;
      pendingAttachments = host.promptAttachments ?? pendingAttachments;
      // A person-seeded prompt has a single-use host ticket bound to its promptId (cx-k21v gap 4); a CLI, MCP or script seed has none and the host refuses its send.
      if (
        (host.prompt || host.promptAttachments?.length) &&
        typeof host.promptTicket?.promptId === "string" &&
        typeof host.promptTicket.ticket === "string"
      )
        pendingTicket = {
          promptId: host.promptTicket.promptId,
          ticket: host.promptTicket.ticket,
        };
      if (typeof host.harness === "string" && host.harness) pendingHarness = host.harness;
      if (typeof host.model === "string" && host.model) pendingModel = host.model;
      if (typeof host.effort === "string" && host.effort) pendingEffort = host.effort;
      const mock = host.transport === "mock";
      setPreviewHost(host.transport === "preview");
      // Links copy in this build's scheme; only the hostless mock page falls back to Release's.
      setLinkScheme(host.linkScheme, mock ? FALLBACK_LINK_SCHEME : undefined);
      // Dev builds judge every layout move against the layout-motion contract (devMotionAudit.ts).
      if (!mock) startDevMotionAudit(host.linkScheme);
      if (mock) markMockPage();
      if (mock)
        setCheckpointVariant(
          new URLSearchParams(window.location.search).get("checkpointVariant") === "expanded" ? "expanded" : "compact",
        );
      // The app's host owns the socket (`acpmux-bridge`); the page gets no endpoint or token.
      const bridge = host.transport === "acpmux-bridge";
      // Only the dev slot opens its own WebSocket (hostRetry.ts `quickRetry`).
      browserSocket = !mock && !bridge;
      if (!mock && !bridge && !(host.transport === "acpmux-websocket" && host.endpoint && host.token)) {
        // With no daemon to reach, nothing can fail and no send waits.
        paneSends.noAcpmux = true;
        setHostError(undefined);
        setHostErrorShown(false);
        submitsReadyRef.current = true;
        for (const run of pendingSubmits.current.splice(0)) run();
        return;
      }
      paneSends.noAcpmux = false;
      // Native chats never load the in-page daemon or fixtures. Keep this await in the mock branch so the native handshake starts in the same turn.
      const mockModule = mock ? (preparedMockTransport() ?? (await import("../mock"))) : undefined;
      if (cancelled) return;
      // A new mock chat starts without a session, like a real daemon; a host naming a mock session (gallery scene) opens it.
      const config: AcpmuxHostConfig = mockModule
        ? host.newSession
          ? { ...mockModule.mockHost, sessionId: undefined, newSession: true }
          : {
              ...mockModule.mockHost,
              sessionId: host.sessionId || mockModule.mockHost.sessionId,
            }
        : (host as AcpmuxHostConfig);
      let connectingClient: AcpmuxDirectClient | undefined;
      acpmuxPerf.markLaunch("connectStart");
      const client = await AcpmuxDirectClient.connect(
        config,
        (given) => {
          const next = chrome.keep(snapshotRef.current ?? firstShown.current, given);
          harnessSwitch.reconcile(next);
          rowsRef.current = next.rows;
          snapshotRef.current = next;
          trustRouteSnapshot.current = next;
          if (connectingClient)
            trustRenderedOwner.current = {
              client: connectingClient,
              generation: connectingClient.trustGeneration,
              sessionId: next.sessionId,
            };
          // Harness reports feed the next switch's first frame (harnessProfiles.ts). Observe only when the summary changed (each observation serializes every profile), in the idle lane (schedule/), latest summary winning; durable, so a hiding page writes then. A switch's first summary is observed at once: it names the harness's start model, which later summaries must not override.
          const summary = next.summary;
          const started = summary?.model !== undefined && startedSessions.has(summary.sessionId);
          if (started) {
            observedSummary = summary;
            startedSessions.delete(summary!.sessionId);
            // A still-waiting older summary would land after it: drop it.
            lanes.idle("pane:harness-profiles", () => {});
            harnessProfiles.observe(summary, true);
          } else if (summary !== observedSummary) {
            observedSummary = summary;
            lanes.idle("pane:harness-profiles", () => harnessProfiles.observe(summary, false), { durable: true });
          }
          // The next New Tab page names the last-used project on its first frame (newtab/recentProject.ts); the mock daemon's chats aren't the app's. Reads only the chat list: compared by object, then run in the idle lane with the latest list.
          const listInput = listInputOf(next, showsNewTabRef.current);
          if (!mock && !sameListInput(publishedList, listInput)) {
            publishedList = listInput;
            const at = Date.now();
            lanes.idle(
              "pane:chat-list",
              () => {
                rememberRecentFolders(next);
                // Every page's New Tab lists one chat store (newtab/chatStore.ts).
                publishSessions(next, at);
                // The next New Tab page's first frame lists these chats (newtab/warmSnapshot.ts).
                publishWarmNewTab(
                  next,
                  (warm) => void postNative("newTab.warm", { warm }).catch(() => undefined),
                  listInput.showsNewTab,
                );
              },
              { durable: true },
            );
          }
          drawRecord(next);
        },
        () => {
          // The daemon went away. Ask Swift again: a restarted daemon has a new port and token.
          if (cancelled) return;
          reconnect = true;
          restoreCloudChat = Boolean(
            bridge &&
            cloudChat?.id &&
            cloudChat.account[0] &&
            host.sessionId &&
            host.sessionId === directClient.current?.selectedSession,
          );
          carriedChat = directClient.current?.takeCarried() ?? carriedChat;
          // A switch in flight runs again on the next client.
          harnessSwitch.disconnect(switchPort);
          setStartModeSource(undefined);
          catalogClientId.current += 1;
          chrome.clientLost();
          directClient.current = undefined;
          submitsReadyRef.current = false;
          delete window.cmuxAcpmuxActions;
          // A send made until the next client connects waits for it (sendWhenReady.ts `pageClientLink`).
          pageClientLink.lost();
          notifyDraftActionsChanged();
          // Until a client reconnects, an open handed to this page would wait for it.
          if (!mock) void postNative("pane.clientReady", { ready: false }).catch(() => undefined);
          // A drop alone says nothing; its reconnect usually lands. Only a failed attempt marks the link down (`linkDown`, quiet chip).
          failingSince = Date.now();
          troubleSince = troubleSinceAfterLoss(troubleSince, failingSince - connectedAt, failingSince);
          setHostTroubleSince(troubleSince);
          // A client lost soon after connecting keeps the backoff growing, so a daemon dropping the pane after every connect isn't asked every 250 ms. Jittered so tabs that lost one daemon together don't retry in lockstep.
          const lost = lostRetryDelay(retryDelay, Date.now() - connectedAt);
          // Never give up: past SELF_RETRY_SAID_MS of drops, ask at most every REFUSED_RETRY_MAX_MS; an event asks now (`stopped`). Nothing is said.
          const step = lostRetryStep({
            troubleForMs: failingSince - troubleSince,
            upForMs: failingSince - connectedAt,
            waitMs: lost.wait,
            asleep: cloudAsleep.current === true,
          });
          if (step.kind === "rest") {
            restAsleep();
            return;
          }
          stopped = step.kind === "retry" && step.slow === true;
          if (step.kind === "stop") return;
          // Out of sight: no timer; the next show asks (hostRetry.ts `retryWaitsForShow`).
          if (retryWaitsForShow(step, isPageHidden(document), sendsHeldForHost.get())) return restUntilShown();
          retryTimer = window.setTimeout(() => void connectHost(), jitteredDelay(step.waitMs));
          retryDelay = lost.next;
        },
        mockModule
          ? () => new mockModule.MockAcpmuxSocket(undefined, window.cmuxAcpmuxMockScript) as unknown as WebSocket
          : bridge
            ? () => new BridgeSocket() as unknown as WebSocket
            : undefined,
        mock ? "daemon" : "native",
        undefined,
        carriedChat,
      );
      carriedChat = undefined;
      if (cancelled) {
        client.close();
        return;
      }
      // One trace per user action, to the daemon's trace file when it writes one (actionTrace.ts).
      actionTrace.install();
      acpmuxPerf.markLaunch("connected");
      connectingClient = client;
      directClient.current = client;
      stopHostTail?.();
      stopHostTail = undefined;
      // Perf watch (perfReporter.ts): one status read on the page's first connect; off, nothing runs.
      perfReporter.attach((params) => client.perf(params));
      // Always-on frame tally (conversation/frameTally.ts): visible chat's frame gaps, to the daemon.
      frameTally.attach((params) => client.perf(params));
      client.setFollowing(followingTranscript.current);
      // A reader scrolled far up keeps the rows in view and the screens under them (direct.ts `shedNewerHeld`).
      client.readerView = () => transcriptInView.current?.();
      client.toastSink = (text, kind) => (kind === "error" ? notices.failed(text) : notices.transient(text));
      // A chat whose conversation a terminal holds asks the app for it back (direct.ts `takeOver`): the app's
      // Toggle Terminal and Chat, run from that terminal.
      // Outside the app no terminal holds one, and acpmux's own take over stays.
      if (hasNativeHost()) {
        client.heldTakeBack = (session) =>
          callNative("action.run", { id: TERMINAL_SWITCH_ACTION, session, mode: "chat" });
        // A chat that follows a terminal of this app (Claude Code, Codex) takes over the same way: asked at the
        // take over, as the App walks every machine's agents for the answer.
        client.terminalRunsHere = () =>
          callNative("pane.tabState", { terminalSwitch: true }).then(
            (state) => (state as { terminalRuns?: unknown } | null)?.terminalRuns === true,
          );
      }
      connectedClients.connected(client);
      // connect() may deliver its first snapshot before returning; associate it only after the client binding exists (avoids a TDZ read).
      if (snapshotRef.current)
        trustRenderedOwner.current = {
          client,
          generation: client.trustGeneration,
          sessionId: snapshotRef.current.sessionId,
        };
      // Attachments too large for inline upload at Send, under its ticket (sendUploads.ts).
      if (!mock) client.uploadForSend = (chips, prompt) => uploadForSend(chips, prompt, callNative);
      // Prompts no agent took outlive the page: the app keeps them and a relaunch redraws them as Not sent rows (unsentPrompts.ts).
      if (!mock) client.setUnsentPromptStore(nativeUnsentPrompts(callNative));
      setClientEpoch((epoch) => epoch + 1);
      // Minimap prompt bookmarks live in acpmux's session (threadMinimap/bookmarks.ts).
      setBookmarkTransport({
        get: (id) => client.readBookmarks(id),
        set: (id, seq, on) => client.setBookmark(id, seq, on),
      });
      // Saved prompts live in acpmux, one list for every chat on the machine (savedPrompts.ts).
      setSavedPromptsTransport({
        list: () => client.listPrompts(),
        save: (name, text) => client.savePrompt(name, text),
        remove: (name) => client.deletePrompt(name),
      });
      // Stashed drafts live in acpmux too, since the page's storage goes with it (draftStash.ts).
      setStashTransport({
        list: (chat) => client.listStash(chat),
        push: (chat, text, attachments, replaces) => client.pushStash(chat, text, attachments, replaces),
        get: (chat, id) => client.getStash(chat, id),
        drop: (chat, id) => client.dropStash(chat, id),
        move: (chat, to) => client.moveStash(chat, to),
      });
      // Every trust refusal (new, resumed, switch, prewarm, prompt) shows the folder's one question above the composer; Trust re-runs the refused step (cx-nn3e).
      client.onPeerSessionStarted = () => {
        if (directClient.current !== client) return;
        pendingTrustRefusal.current = undefined;
        peerTrustStarted.current?.();
      };
      client.onTrustRefused = (refusal, again, declined) => {
        if (directClient.current !== client) return;
        const shownSessionId = client.shownSession()?.sessionId;
        if (
          shownSessionId !== undefined &&
          sessionIdRef.current !== undefined &&
          shownSessionId !== sessionIdRef.current
        )
          return;
        const current = {
          client,
          generation: client.trustGeneration,
          sessionId: shownSessionId ?? sessionIdRef.current,
          cancelEpoch: trustCancelEpoch.current,
        };
        routeCurrentTrustRefusal(
          current,
          trustRouteOwner.current,
          () => trustRefused.current?.(refusal, again, declined) ?? false,
          () => {
            pendingTrustRefusal.current = {
              ...current,
              error: refusal,
              again,
              declined,
            };
          },
        );
      };
      // Only a connected client clears the error, so a stale endpoint doesn't flicker it away.
      setHostError(undefined);
      setHostErrorShown(false);
      stopped = false;
      answerSpent = false;
      failingSince = undefined;
      setLinkDown(false);
      setHostRestoring(undefined);
      setAcpmuxRestartOffered(false);
      catalogClientId.current += 1;
      setCatalogSource({ id: catalogClientId.current, client });
      // A refreshed harness list or live model list re-reads the catalog (no polling).
      followHarnessChanges(client, queryClient, catalogClientId.current, () => {
        if (cancelled || directClient.current !== client) return;
        void reloadModelCatalog().catch(() => undefined);
      });
      connectedAt = Date.now();
      // A mock session is not one the host can reopen.
      const persistSession = (sessionId?: string) => {
        if (!sessionId || mock) return Promise.resolve();
        markDocumentBecameChat();
        return callNative("chat.persistSession", { sessionId }).catch(() => undefined);
      };
      // A chat this client adopts later (live-chat choice, adopt retried after Trust).
      client.onAdopted = (sessionId) => void persistSession(sessionId);
      /// Opens a chat this one made in its own tab (`chat.openTab`); false when the host opens none.
      /// A mode pick holds for the shown chat only, never a new chat's start mode (hub/start_mode.rs; Leo 2026-10-21).
      const setMode = (modeId: string, ticket?: string) => client.setMode(modeId, ticket);
      /// `placement`: where the app opens it (AgentForkDestination: right, left, up, down,
      /// columnRight, columnLeft, row, tab, workspace, window); hand-offs retain a tab after this chat.
      const openOwnTab = (sessionId: string, placement?: string) =>
        mock ? Promise.resolve(false) : openInOwnTab(client, callNative, sessionId, placement);
      /// Settles when the turn ends. `accepted` runs once acpmux took the prompt; a sender passing it (the composer) holds the prompt until then, so a refusal loses nothing. Without it a refused prompt returns to the composer.
      const send = async (
        text: string,
        attachments: import("../attachments").ComposerAttachment[] = [],
        // `sessionId`: the chat acpmux took it in, once known (a held prompt binds to it).
        accepted?: (sessionId?: string) => void,
        steer = false,
        promptId?: string,
        expectedSessionId?: string,
        // Onboarding's seeded first task: no key or click of the person's sent it.
        seeded = false,
        // A prompt the folder's trust held (trustHeld.ts): its id and its own send's ticket.
        fromTrust?: HeldSend,
        // The gesture the composer bound at this send's Enter or click.
        gesture?: SendGesture,
        // Called once acpmux took the prompt (queued too), with no hold: a failed turn's Retry settles here, not at turn end (conversation/turnRetry.ts `sendUntilTaken`).
        taken?: () => void,
        // The id its row was drawn under before the chat started (startingSends.ts), when no other names it.
        drawnAs?: string,
      ) => {
        if (expectedSessionId && (directClient.current !== client || client.selectedSession !== expectedSessionId))
          throw startCancelled();
        // The reader sent it: by default the transcript jumps to the latest message, even scrolled up. With the preference off, only a reader already at the latest row follows; an up-scroll keeps its row and offset.
        if (shouldScrollToBottomAfterSend(scrollToBottomOnSendRef.current, followingTranscript.current)) {
          setSends((count) => count + 1);
        }
        // WEB-SWAP: until the client holds the prompt (its `swapHold`), only this call does.
        untakenSends.current += 1;
        let counted = true;
        const handedOn = () => {
          if (counted) untakenSends.current -= 1;
          counted = false;
        };
        try {
          return await sendThrough(
            text,
            attachments,
            accepted,
            steer,
            promptId ?? fromTrust?.promptId,
            handedOn,
            expectedSessionId,
            seeded,
            fromTrust,
            gesture,
            taken,
            drawnAs,
          );
        } finally {
          handedOn();
        }
      };
      /// The chat a trust refusal belongs to: client, selection generation and session.
      type TrustOwner = TrustRefusalOwner<AcpmuxDirectClient>;
      // A trust refusal belongs to the request's selection and cancellation epoch.
      const routeTrustFor = (owner: TrustOwner, error: unknown, again?: () => void, declined?: () => void): boolean => {
        if (!isTrustRefusal(error)) return false;
        return routeOwnedTrustRefusal(
          owner,
          {
            client: directClient.current,
            generation: owner.client.trustGeneration,
            sessionId: owner.client.selectedSession,
            cancelEpoch: trustCancelEpoch.current,
          },
          trustRouteOwner.current,
          pendingTrustRefusal,
          error,
          again,
          () => trustRefused.current?.(error, again, declined) ?? false,
          declined,
        );
      };
      // A failed row's Retry refused for the folder's trust shows the Trust question; Trust re-sends the run with the gesture the retry kept (heldPrompt.ts), like a refused send's row (failedRowTrustRetry.ts).
      const rowRetry = failedRowTrustRetry({
        retry: (rowIds, ticket, anchor) => client.retryPrompts(rowIds, ticket, anchor),
        runOf: (row) => lastFailedRuns.current?.get(row)?.rowIds ?? [row],
        hold: (row) => void heldRowPrompt.hold(client.promptDelivery(row)?.promptId),
        takeTicket: () => heldRowPrompt.take()?.ticket,
        copy: (rowIds) => client.failedPromptCopies(rowIds),
        restore: (copies) => client.restoreFailedPrompts(copies),
      });
      const sendThrough = async (
        text: string,
        attachments: import("../attachments").ComposerAttachment[],
        accepted: ((sessionId?: string) => void) | undefined,
        steer: boolean,
        promptId: string | undefined,
        handedOn: () => void,
        expectedSessionId?: string,
        seeded = false,
        fromTrust?: HeldSend,
        gesture?: SendGesture,
        taken?: () => void,
        drawnAs?: string,
      ) => {
        // The chat it is sent in; once a start made the session, that session (trustHeld.ts).
        let sentFrom = shownFrom.current();
        // A New Tab send may create/select its session inside ensureSession: route a refusal by the client's current selection generation, not a render-time closure, since ensureSession can select before React renders the new chat.
        let sendOwner: TrustOwner = {
          client,
          generation: client.trustGeneration,
          sessionId: client.shownSession()?.sessionId ?? sessionIdRef.current,
          cancelEpoch: trustCancelEpoch.current,
        };
        // `again` may be absent: a held prompt the hold puts back runs no step after Trust.
        const routeForSend = (error: unknown, again?: () => void, declined?: () => void): boolean =>
          routeTrustFor(sendOwner, error, again, declined);
        // acpmux holds the prompt while the folder's trust question is open (session/new or session/prompt): the question shows for the folder acpmux named, and Trust sends the kept prompt. `inComposer`: the composer still holds it (or got it back); else it goes back.
        const refused = (error: unknown, inComposer: boolean): never => {
          // A harness switch handed it back to the composer; Trust reruns that switch with its
          // prompts (`resumeAfterTrust`), so the step its start's refusal kept stays.
          const handedBack = (error as { handedBack?: unknown } | null)?.handedBack === true;
          if (isTrustRefusal(error)) {
            // A prompt kept as its own failed row: Trust resends that row (with its send's gesture,
            // under its own prompt id), never what the composer holds by then.
            const row = failedRowOf(error);
            // The send's gesture is kept for this prompt now, before the Trust click, whose gesture
            // goes to the trust answer (heldPrompt.ts).
            if (row) {
              // After Trust, the row's whole run goes again, as its card's Retry sends it.
              rowRetry.replayAfterTrust(error, routeForSend);
            } else if (fromTrust) {
              // A prompt the folder's trust held is the hold's to put back (trustHeld.ts): only the
              // question shows, and no step a refused start kept runs after Trust.
              routeForSend(error, handedBack ? undefined : heldGoesAfterTrust);
            } else if (!handedBack && !(newTabRetainsDraft.current && expectedSessionId)) {
              // It joins its chat's hold (trustHeld.ts) and goes, in order, after Trust with this send's
              // gesture; the composer lets it go (`heldRefusals`).
              if (routeForSend(error, heldGoesAfterTrust)) holdRefused.current(text, attachments, error, sentFrom);
            } else {
              const retry =
                newTabRetainsDraft.current && expectedSessionId
                  ? () =>
                      void send(text, attachments, accepted, steer, promptId, expectedSessionId).catch(() => undefined)
                  : () => composerHandle.current?.send();
              if (routeForSend(error, retry)) {
                void heldPrompt.hold();
                if (!newTabRetainsDraft.current && !inComposer) restorePrompt(text, attachments);
              }
            }
          }
          throw error;
        };
        const ownsSession = () =>
          !expectedSessionId || (directClient.current === client && client.selectedSession === expectedSessionId);
        if (!ownsSession()) throw startCancelled();
        // A harness switch holds the prompt in its own row until its session is ready, and hands
        // it back to the composer if the switch fails.
        const switchPromptId = promptId ?? gesture?.promptId ?? drawnAs ?? crypto.randomUUID();
        // Only the person's own send (not one with a seeded prompt id, whose host ticket is bound
        // to it) keeps its gesture for a prompt held behind a slow start (#23031).
        // A prompt held by the folder's trust keeps its id and ticket, and is taken once the
        // switch wrote it, in the session the switch started; the hold's other prompts follow
        // (trustHeld.ts).
        if (fromTrust?.ticket) trustTickets.set(fromTrust.promptId, fromTrust.ticket);
        const held = harnessSwitch.send(
          text,
          attachments,
          fromTrust ? () => accepted?.() : undefined,
          switchPromptId,
          !seeded && promptId === undefined,
          // A send the composer held for its files goes with the ticket its Enter bound.
          gesture?.promptId === switchPromptId ? gesture.ticket : undefined,
        );
        if (!held && fromTrust) trustTickets.delete(fromTrust.promptId);
        if (held) {
          if (!fromTrust) accepted?.();
          return held.then(
            (value) => {
              switchSendOwners.delete(switchPromptId);
              return value;
            },
            (error: unknown) => {
              // The switch selected its chat before sending: a refusal belongs to that selection (its
              // Trust re-sends the prompt with this send's gesture).
              const owner = switchSendOwners.get(switchPromptId);
              switchSendOwners.delete(switchPromptId);
              if (owner) sendOwner = owner;
              return refused(error, (error as { handedBack?: unknown }).handedBack === true);
            },
          );
        }
        // A prompt acpmux held goes with the gesture its first send kept. Otherwise bind this
        // send before waiting on chat creation, so rapid Enters each get their own host ticket.
        const sendPromptId = promptId ?? switchPromptId;
        // A trust-held prompt (trustHeld.ts) goes with its own send's ticket; a send the composer
        // held for its files goes with its own Enter or click gesture.
        const heldForTrust = fromTrust ?? gesture ?? heldPrompt.take();
        const kept = heldForTrust ?? (client.selectedSession ? client.bindSendGesture(sendPromptId) : undefined);
        // A chat starting while acpmux starts or reconnects waits for it (sendWhenReady.ts): the
        // composer keeps the prompt, saying "Sending when ready"; only past the deadline is the
        // send refused.
        // A retry belongs to the chat selected at the send: once another is selected it stops and
        // fails, rather than send the prompt there.
        let unhold: (() => void) | undefined;
        const movedOn = heldStartStop(client);
        const started = client.startedSession;
        // The agent this send starts, read before another chat can be selected.
        const startHarness = client.shownSession()?.harness ?? client.startHarness;
        // A chat already open answers now: no await stands between the click and the prompt's row,
        // so the frame that clears the composer draws the sent message too. An await here let
        // React's render of the click (the composer clearing, ~50 ms) run before the row was drawn.
        const sessionId =
          started ??
          (await untilHostAnswers(() => client.ensureSession(), {
            stop: () => movedOn() || !ownsSession(),
            waiting: () => {
              unhold ??= sendsHeldForHost.hold();
            },
          })
            .finally(() => unhold?.())
            .catch((error: unknown) => {
              // A folder harness waiting for Enable or Trust says so on its own card.
              const block = harnessBlock(error);
              setBlockedHarness(block);
              // A refused start (a chat on another machine, cx-k21v) says why in this page's view: the
              // host's localized typed refusal under "Not sent".
              if (isStartRefusal(error)) client.notice(failedSendText(error, false));
              // Any other failed start says why too, and its cause goes to the log (#44964). Not when
              // its card says it (Enable, Trust), it was cancelled, or another chat was selected while
              // it was out (`superseded`): the notice would land in that chat.
              else if (!block && !isTrustRefusal(error) && !isStartCancelled(error) && !isStartSuperseded(error)) {
                const line = startFailureNotice(translate, startHarness, error);
                if (line) client.notice(line);
              }
              return refused(error, Boolean(accepted));
            }));

        // ensureSession may create/select the New Tab's first chat. Transfer the send owner only
        // after that handoff; a later navigation must not rewrite it.
        sendOwner = {
          client,
          generation: client.trustGeneration,
          sessionId: sessionId ?? client.shownSession()?.sessionId,
          // Creating the first session must not renew a canceled send's intent.
          cancelEpoch: sendOwner.cancelEpoch,
        };
        if (sessionId) sentFrom = { ...sentFrom, chat: sessionId };
        if (!ownsSession()) throw startCancelled();
        // A chat this send started is the tab's before its prompt goes; a started one already is.
        // Its prompt goes in this task, so a prompt behind the turn draws as its queued row in the
        // frame the composer clears (Leo, 2026-11-11: "you sending
        // a message while I have things queued up, like that sort of slow growth is just... it gives
        // me the heebie-jeebies to look at").
        if (sessionId && sessionId === started) void persistSession(sessionId);
        else await persistSession(sessionId);
        if (!ownsSession()) throw startCancelled();
        if (client.trustGeneration !== sendOwner.generation || client.selectedSession !== sendOwner.sessionId) {
          if (!accepted) restorePrompt(text, attachments);
          throw new Error("agent_session.changed_during_send");
        }

        // A New Tab's session/new consumes the gesture into the transport's start credit, so
        // reserve the prompt ticket only after that start succeeds.
        const sendTicket = kept !== undefined ? kept.ticket : client.bindSendGesture(sendPromptId)?.ticket;

        // A Quick Composer handoff can close this page only after acpmux takes the prompt; a local
        // queued row is released earlier, while its gesture may still be pending.
        const turn = client
          .send(
            text,
            attachments,
            kept?.promptId ?? sendPromptId,
            accepted && (() => accepted(sessionId)),
            sendTicket,
            steer,
            () => {
              promptLanded.current();
              taken?.();
            },
          )
          .catch((error: unknown) => refused(error, Boolean(accepted)));
        // The client counts it from here (it registers the send before its first wait).
        handedOn();
        return turn;
      };
      let sendAgainPending = false;
      const runInterruptedResume = interruptedResumeRunner({
        read: () => {
          const state = readInterruptedResume();
          return {
            ...state,
            canResume: state.canResume && directClient.current === client,
          };
        },
        bind: () => client.bindSendGesture(),
        emptyTurn: (owner, promptId, ticket, current) => client.resumeInterrupted(owner, promptId, ticket, current),
        textTurn: (owner, gesture) =>
          send(CONTINUE_PROMPT, [], undefined, false, gesture.promptId, owner, false, undefined, gesture),
      });
      // A new chat's seeded start: the prompt that goes by itself, the harness and model the chat starts
      // on. The connect runs it with its handshake's seed; a prewarmed page that a new chat adopted after
      // its handshake runs it with the seed its adopt event carried (`chat.seed`, newtab/seedAdoption.ts).
      let seededStartRan = false;
      const startSeeded = async (seeded: { peer?: string; cwd?: string; sessionId?: string }) => {
        seededStartRan = true;
        // Onboarding's first task runs once without a Send press. If the chat cannot start, the
        // prompt waits in the composer.
        const prompt = pendingPrompt;
        const attachments = pendingAttachments ?? [];
        // A seeded prompt naming `@computer-use` while Computer Use is not ready on this Mac (or for
        // a chat on another machine, which has none) waits in the composer and the chat says why
        // (CMUX-682). Native New Tab and palette prompts seed ones that would otherwise go by themselves.
        const heldForComputerUse =
          !!prompt &&
          holdsForComputerUseSetupRef.current(
            prompt,
            false,
            seeded.peer || client.startsOnSend ? "machine" : "here",
            false,
          );
        if (heldForComputerUse) restorePrompt(prompt, attachments);
        const hasPrompt = !heldForComputerUse && Boolean(prompt || attachments.length);
        const harness = pendingHarness;
        const model = pendingModel;
        // The picker's effort with its model (a Cloud start), held under its kind's id (heldOptions.ts).
        const options = pendingEffort ? { [HELD_EFFORT_ID]: pendingEffort } : undefined;
        const ticket = pendingTicket;
        pendingPrompt = undefined;
        pendingAttachments = undefined;
        pendingHarness = undefined;
        pendingModel = undefined;
        pendingEffort = undefined;
        pendingTicket = undefined;
        // The seeded prompt goes with its ticket, under the ticket's promptId.
        if (hasPrompt && ticket) heldPrompt.keep(ticket);
        // A chat seeded with an agent starts on it, the prompt queued on the switch; a failed switch
        // hands it back to the composer.
        if (seeded.peer && !seeded.sessionId && !client.attachedSession() && !client.adopted) {
          // The Environment picker's action owns peer creation and persistence; an explicit host uses
          // it too, with no second session/new handler.
          await window.cmuxAcpmuxActions!["chat.new"]!({
            peer: seeded.peer,
            cwd: seeded.cwd,
            harness,
            model,
          }).catch((error: unknown) => {
            // The handshake succeeded. A rejected folder/model is a creation failure on this connection,
            // not a reason to reconnect and repeat session/new forever.
            console.warn("agent pane: the new chat on the machine did not start", error);
            if (!cancelled && directClient.current === client)
              // retry-prompt-ok: starting a chat again makes a new session.
              client.notice(knownRefusalText(error) ?? translate("chat.newFailed"));
          });
        } else if (harness && hasPrompt) {
          void harnessSwitch.switchTo(harness, seeded.cwd, {
            model,
            ...(options ? { options } : {}),
          });
          void send(prompt ?? "", attachments, undefined, false, ticket?.promptId, undefined, true).catch(
            () => undefined,
          );
        } else if (hasPrompt)
          void send(prompt ?? "", attachments, undefined, false, ticket?.promptId, undefined, true).catch(
            (error: unknown) => {
              if (!isTrustRefusal(error)) restorePrompt(prompt ?? "", attachments);
            },
          );
        // A new chat seeded with the harness/model starts on them with the first Send; no session opens before that.
        // A model-only seed stays sessionless until the first Send; AcpmuxDirectClient retains
        // it in its host config and ensureSession() carries it into session/new.
        else if (harness && !client.adopted && client.startsOnSend)
          void harnessSwitch.switchTo(harness, seeded.cwd, {
            model,
            ...(options ? { options } : {}),
          });
      };
      // The newest `chat.select` reading its chat's place: an older one still reading never switches.
      const selectPlace = { current: 0 };
      window.cmuxAcpmuxActions = {
        // In-page only: `accepted`: the composer holds the prompt until acpmux takes it.
        // `fromTrust`: a trust-held prompt, with its id and ticket.
        // `gesture`: the gesture bound at the Enter of a composer-held send.
        // `taken`: called once acpmux took the prompt; holds nothing, so a refusal still fails or
        // restores the prompt.
        // `drawnAs`: the prompt id a new chat's first prompt was drawn under (startingSends.ts
        // `withStartingPrompt`), so the chat's row is that same row.
        "chat.send": ({ text, attachments, accepted, steer, expectedSessionId, fromTrust, gesture, taken, drawnAs }) =>
          send(
            String(text ?? ""),
            Array.isArray(attachments) ? attachments : [],
            typeof accepted === "function" ? (accepted as (sessionId?: string) => void) : undefined,
            steer === true,
            undefined,
            typeof expectedSessionId === "string" ? expectedSessionId : undefined,
            false,
            heldPromptParams(fromTrust),
            sendGestureParam(gesture),
            typeof taken === "function" ? (taken as () => void) : undefined,
            typeof drawnAs === "string" ? drawnAs : undefined,
          ),
        "chat.resumeInterrupted": async ({ sessionId, rowId }) => {
          if (typeof sessionId !== "string" || typeof rowId !== "string") return false;
          try {
            return await runInterruptedResume({ sessionId, rowId });
          } catch (error) {
            if ((error as { taken?: unknown } | null)?.taken === true) return true;
            if (
              directClient.current === client &&
              client.selectedSession === sessionId &&
              shouldNoticeResumeFailure(error)
            )
              client.notice(failedSendText(error, false));
            return false;
          }
        },
        "chat.cancel": () => client.cancel(),
        "chat.planScopeDrift": ({ action, sessionId, path, area }) => {
          const id = typeof sessionId === "string" ? sessionId : undefined;
          if (!id || id !== client.selectedSession) return Promise.resolve(false);
          if (action === "keepGoing") {
            keepPlanScopeArea(id, typeof area === "string" ? area : "");
            return Promise.resolve(true);
          }
          dismissPlanScopeDrift(id);
          if (action === "stop") return client.cancel().then(() => true);
          return send(
            typeof path === "string"
              ? translate("planScopeDrift.replanPrompt", { path })
              : translate("planScopeDrift.replanPromptNoPath"),
            [],
            undefined,
            true,
            undefined,
            id,
          ).then(() => true);
        },
        "chat.typing": async ({ text, sessionId }) =>
          client.typing(typeof text === "string" ? text : "", typeof sessionId === "string" ? sessionId : undefined),
        "chat.queue.remove": ({ promptId }) => client.removeQueued(String(promptId)),
        "chat.queue.approve": ({ promptId, revision }) =>
          client.answerHeld(String(promptId), true, typeof revision === "number" ? revision : 0),
        "chat.queue.decline": ({ promptId }) => client.answerHeld(String(promptId), false),
        "chat.agentPair.resume": ({ peer }) => client.resumeAgentPair(String(peer)),
        // The transcript's queue controls (Send Now, an edit) are held as the composer's are
        // (CMUX-682), on the text this page has (a long queued prompt's preview may cut a later
        // mention: the agent's Computer Use tool still refuses while it is not set up).
        "chat.queue.edit": ({ promptId, ...edit }) => {
          const change = edit as QueueEdit;
          const queued =
            change.op === "update"
              ? change.text
              : change.op === "send_now" || change.op === "steer"
                ? // Send Now (and Steer) also releases the steers still waiting to be read: each is its own message.
                  [
                    trustRouteSnapshot.current?.queue.find((entry) => entry.id === String(promptId))?.prompt ?? "",
                    ...client.waitingSteerTexts(),
                  ].find((words) => computerUseGate(words, computerUseState(), chatPlace(client)) !== "free")
                : undefined;
          const place = chatPlace(client);
          if (queued && computerUseGate(queued, computerUseState(), place) !== "free") {
            holdsForComputerUseSetupRef.current(queued, false, place);
            // An edit's typed refusal keeps the editor's text; Send Now leaves the row queued.
            return change.op === "update"
              ? Promise.reject(
                  Object.assign(new Error("held"), {
                    code: "computer_use_held",
                  }),
                )
              : Promise.resolve(false);
          }
          return client.editQueued(String(promptId), change);
        },
        "chat.secret": ({ secretId, value, keepAs }) =>
          client.secret(
            String(secretId),
            typeof value === "string" ? value : undefined,
            typeof keepAs === "string" ? keepAs : undefined,
          ),
        "chat.permission": ({ permissionId, optionId, answers, annotations, sessionId }) =>
          client.permission(
            String(permissionId),
            optionId === undefined || optionId === null ? undefined : String(optionId),
            answers && typeof answers === "object" ? (answers as Record<string, unknown>) : undefined,
            // The Needs you list answers asks of other chats too.
            typeof sessionId === "string" && sessionId ? sessionId : undefined,
            annotations && typeof annotations === "object" ? (annotations as Record<string, unknown>) : undefined,
          ),
        "chat.plan.build": ({ permissionId, target, sessionId, plan }) =>
          client.planBuild(
            String(permissionId),
            planBuildTarget(target),
            typeof sessionId === "string" && sessionId ? sessionId : undefined,
            typeof plan === "string" && plan.trim() ? plan : undefined,
          ),
        "chat.plan.compare": ({ buildId, sessionId }) =>
          client.planCompare(String(buildId), typeof sessionId === "string" && sessionId ? sessionId : undefined),
        "chat.plan.keep": ({ buildId, keep, sessionId }) =>
          client.planKeep(
            String(buildId),
            String(keep),
            typeof sessionId === "string" && sessionId ? sessionId : undefined,
          ),
        "chat.permission_group.respond": ({ groupId, revision, decision }) =>
          client.permissionGroup(String(groupId), Number(revision), decision as PermissionDecision),
        "chat.permission_group.retry": () => client.permissions.retry(),
        "chat.permission_chat.revoke": () => client.permissions.revoke(),
        "chat.permission_groups.refresh": () => client.permissions.refresh(),
        // A model, mode or effort picked while a harness starts waits for its session; a model
        // picked in a live session draws at once (harnessSwitch.ts).
        "chat.model": ({ modelId, expectedSessionId }) => {
          const summary = snapshotRef.current?.summary;
          if (!configurationSessionMatches(expectedSessionId, summary?.sessionId))
            // l10n-allow: refusal for the host action's caller, which drops a stale pick; never shown.
            throw new Error("the agent chat session changed");
          // A failed Cloud start's pick covers a chat with no session or switch (its agent lives only
          // in that start): a same-agent model pick replaces the failed start's and goes with Retry
          // (#46874 review).
          const failedPick = shownCloudStartPickNow();
          if (!summary?.sessionId && !snapshotRef.current?.switching && failedPick)
            return harnessSwitch.switchTo(failedPick.harness, undefined, {
              model: String(modelId),
            });
          return harnessSwitch.pickModel(
            String(modelId),
            summary?.sessionId ? { sessionId: summary.sessionId, model: summary.model } : undefined,
          );
        },
        "chat.mode": async ({ modeId, expectedSessionId }) => {
          const sessionId = snapshotRef.current?.summary?.sessionId;
          if (!configurationSessionMatches(expectedSessionId, sessionId))
            // l10n-allow: refusal for the host action's caller, which drops a stale pick; never shown.
            throw new Error("the agent chat session changed");
          // Chat permissions never follow a pending model switch or a future chat.
          if (openCodePolicy(String(modeId))) {
            if (!sessionId || expectedSessionId !== sessionId || !snapshotRef.current?.summary?.openCodeAccess)
              // l10n-allow: discarded stale composer gesture, as above.
              throw new Error("the agent chat session changed");
            return setMode(String(modeId));
          }
          if (harnessSwitch.pickMode(String(modeId))) return;
          // A Cloud or other remote chat starts with its first send: an earlier pick is held, its
          // gesture taken now, and the send's new session takes it first.
          if (!sessionId && client.startsOnSend) {
            const ticket = postNative<{ ticket?: string }>("transport.gesture", {
              intent: {
                method: "session/set_mode",
                params: { modeId: String(modeId) },
              },
            }).then((reply) => reply?.ticket);
            ticket.catch(() => undefined);
            client.holdStartMode(String(modeId), ticket);
            return;
          }
          await setMode(String(modeId));
        },
        "chat.effort": (params) =>
          pickEffort(params, {
            summary: snapshotRef.current?.summary,
            switch: harnessSwitch,
            setConfig: (id, value) => client.setConfig(id, value),
          }),
        // A likely next switch (a hover over a chat's row in the host's lists): its newest page is
        // read now so the switch draws from memory (direct.ts `prefetch`).
        // `hover`: the native sidebar's pointer is on that row (no sessionId: on none); the page
        // decides if it rests long enough (hoverPrefetch.ts).
        "chat.prefetch": async ({ sessionId, sessionIds, hover, lowPower }) => {
          if (hover === true) {
            client.hoverPrefetch(typeof sessionId === "string" && sessionId ? sessionId : undefined, {
              lowPower: lowPower === true,
            });
            return;
          }
          const ids = Array.isArray(sessionIds) ? sessionIds : [sessionId];
          for (const id of ids) if (id) client.prefetch(String(id));
        },
        // The host's spare page taking a new chat's seed after its handshake (AgentPaneSeedAdopter.swift):
        // the client starts the chat as if handshaken with it. Before the connect's own seeded start ran
        // (an adoption that came while connecting), that start takes it.
        "chat.seed": async (params) => {
          const seed = seedAdoption(params);
          if (!seed) return undefined;
          newTabStartGeneration.current += 1;
          harnessSwitch.cancel();
          client.seedNewChat(seed);
          pendingPrompt = seed.prompt ?? pendingPrompt;
          pendingAttachments = seed.promptAttachments ?? pendingAttachments;
          pendingTicket = seed.promptTicket ?? pendingTicket;
          pendingHarness = seed.harness ?? pendingHarness;
          pendingModel = seed.model ?? pendingModel;
          pendingEffort = seed.effort ?? pendingEffort;
          if (seededStartRan) await startSeeded(seed.cwd ? { cwd: seed.cwd } : {});
          return true;
        },
        // The host's spare page taking a tab's chat (adoptSession): opened as a pick is.
        "chat.adopt": async ({ sessionId }) => {
          newTabStartGeneration.current += 1;
          harnessSwitch.cancel();
          const leaving = newChatLeftover.current();
          const selected = await client.adoptSession(String(sessionId)).catch((error: unknown) => {
            leaving?.cancel();
            throw error;
          });
          if (!selected || client.attachedSession() !== selected) {
            leaving?.cancel();
            return undefined;
          }
          // Posted before the pick's own, with no wait: a later pick still persists last.
          leaving?.leave();
          void persistSession(selected);
          return selected;
        },
        "chat.select": async ({ sessionId }) => {
          newTabStartGeneration.current += 1;
          harnessSwitch.cancel();
          const id = String(sessionId);
          // Clear any inert chat snapshot or prerendered boot overlay immediately on switch so
          // previous-tab DOM never stays painted over the newly selected chat.
          if (id !== client.selectedSession) {
            removeChatSnapshot();
            dismissNewTabBoot();
          }
          // Where the reader left the chat, before it draws, as an adoption reads it (App.tsx
          // `runAdoption`): the transcript opens at that place, never at the newest page first and then
          // scrolled up to it (Leo, 2026-12-10). A later pick while it is read stands.
          const reading = id !== client.selectedSession ? placeBeforeSwitch(id) : undefined;
          if (reading) {
            const ticket = ++selectPlace.current;
            // Cancel superseded switch waits, pause background read-ahead, and prefetch host tail
            // in parallel with the scroll-anchor read instead of serializing them.
            client.preemptSwitch(id);
            const place = await reading;
            if (ticket !== selectPlace.current) return undefined;
            setScrollAnchor(place);
          }
          const leaving = newChatLeftover.current();
          const selected = await client.select(id).catch((error: unknown) => {
            leaving?.cancel();
            throw error;
          });
          if (!selected || client.attachedSession() !== selected) {
            leaving?.cancel();
            return undefined;
          }
          // Posted before the pick's own, with no wait: a later pick still persists last.
          leaving?.leave();
          void persistSession(selected);
          return selected;
        },
        // A pick of another harness is a switch: drawn now, started behind it.
        // A new chat without a folder starts in the start folder (startFolder.tsx); a chat with no
        // project (`noProject`) or for a peer gets none.
        "chat.new": async ({
          harness,
          cwd,
          peer,
          cloudRegistryId,
          deferred,
          noProject,
          model,
          options,
          continueWithoutFolder,
          continueReadOnly,
        }) => {
          const readOnly = continueReadOnly === true;
          if ((noProject === true && continueWithoutFolder === true) || readOnly) {
            let generation = client.trustGeneration;
            const trustGeneration = trustRevision.current;
            const projectGeneration = continuationProjectGeneration.current;
            const holder = composerHandle.current;
            const summary = snapshotRef.current?.summary;
            const intent = switchViewRef.current.intent;
            const selectedHarness = intent?.harness ?? summary?.harness;
            const selectedModel = intent?.config.model ?? summary?.model;
            // Read-only stays in the declined folder (acpmux hub/restricted.rs); else no folder.
            const readOnlyFolder = readOnly && typeof summary?.cwd === "string" ? summary.cwd : undefined;
            if (readOnly && !readOnlyFolder) return;
            // A pending harness switch may hold prompts behind this folder's trust gate; recovery is a
            // different start, so retire that intent first.
            harnessSwitch.cancel();
            return folderContinuation.run({
              start: () =>
                readOnlyFolder
                  ? client.startSession(
                      selectedHarness,
                      readOnlyFolder,
                      undefined,
                      undefined,
                      false,
                      selectedModel,
                      undefined,
                      true,
                    )
                  : client.startSession(selectedHarness, undefined, undefined, undefined, true, selectedModel),
              current: () =>
                directClient.current === client &&
                client.trustGeneration === generation &&
                trustRevision.current === trustGeneration &&
                composerHandle.current === holder,
              copyText: (id) => writePersistedDraft(id, holder?.draftText() ?? ""),
              clearFolder: () => {
                if (!readOnlyFolder) setProjectDraft(undefined);
              },
              discard: (id) => client.discard(id),
              select: async (id) => {
                holder?.suppressAttachmentCarryFor(summary?.sessionId);
                try {
                  // select advances the visit synchronously. Adopt only this operation's bump before
                  // awaiting, so later navigation still invalidates us.
                  const selection = client.select(id);
                  generation = client.trustGeneration;
                  const selected = await selection;
                  if (
                    selected !== id ||
                    client.selectedSession !== id ||
                    directClient.current !== client ||
                    continuationProjectGeneration.current !== projectGeneration
                  ) {
                    holder?.clearAttachmentCarrySuppression();
                    return false;
                  }
                  void persistSession(selected);
                  return true;
                } catch {
                  holder?.clearAttachmentCarrySuppression();
                  return false;
                }
              },
            });
          }
          folderContinuation.invalidate();
          // One rule for every agent and caller (startFolderModel newChatFolder): the named folder
          // unless it is only the tab's inherited one, else the start folder; else none (`null`),
          // never an earlier start's folder.
          const chosen =
            peer || noProject === true
              ? cwd
                ? String(cwd)
                : undefined
              : newChatFolder({
                  ...(cwd ? { cwd: String(cwd) } : {}),
                  inherited: inheritedFolderRef.current,
                  startFolder: startFolderRef.current,
                  fresh: freshRef.current,
                });
          const folder = chosen ?? undefined;
          if (harness && !peer && noProject !== true) {
            // A new chat starts on its pick, else acpmux's saved default, else the model last picked on
            // that harness here. acpmux sets its start model itself (start_defaults.rs), so that one is
            // not sent again.
            const start = catalogRef.current.find((entry) => entry.id === String(harness))?.start;
            const asked = model
              ? String(model)
              : start?.modelSource === "saved" || start?.modelSource === "profile"
                ? undefined
                : lastOfferedModel(String(harness), catalogRef.current, folder);
            const picked = asked && asked !== start?.model ? asked : undefined;
            // A typed combo's effort and Fast (ComposerPickers `combo`), held for the new session.
            const held: Record<string, string> = {};
            let hasHeld = false;
            if (options && typeof options === "object") {
              const rawOptions = options as Record<string, unknown>;
              for (const key in rawOptions) {
                if (!Object.hasOwn(rawOptions, key)) continue;
                const val = rawOptions[key];
                if (typeof val === "string") {
                  held[key] = val;
                  hasHeld = true;
                }
              }
            }
            // The mode last picked for this harness in this bucket (newChatMode.ts), validated against
            // its own modes (harnessAccess.ts): restored only when switching from another harness.
            const targetHarness = String(harness);
            const bucket = snapshotRef.current ? modeBucket(snapshotRef.current) : undefined;
            const rememberedMode =
              bucket && modeForRef?.current
                ? harnessAccess(targetHarness, catalogRef.current, harnessProfiles, {
                    remembered: modeForRef.current(bucket, targetHarness),
                  })?.current
                : undefined;
            return harnessSwitch.switchTo(targetHarness, chosen, {
              deferred: deferred === true,
              ...(picked ? { model: picked } : {}),
              ...(hasHeld ? { options: held } : {}),
              ...(rememberedMode ? { rememberedMode } : {}),
            });
          }
          harnessSwitch.cancel();
          // Resolves to the chat it started (none: nothing started), so a caller can hold a prompt.
          const started = await client.create(
            harness ? String(harness) : undefined,
            folder,
            peer ? String(peer) : undefined,
            noProject === true,
            peer && model ? String(model) : undefined,
            newTabRetainsDraft.current,
            false,
            typeof cloudRegistryId === "string" ? cloudRegistryId : undefined,
          );
          await persistSession(started);
          return started;
        },
        "chat.fix_from_link": async ({ url, cwd, harness, model }) => {
          const sessionId = await client.fixFromLink(
            String(url ?? ""),
            typeof cwd === "string" ? cwd : undefined,
            typeof harness === "string" ? harness : undefined,
            typeof model === "string" ? model : undefined,
          );
          await persistSession(sessionId);
          return { sessionId };
        },
        "chat.harness.hint": async ({ harness }) => harnessSwitch.hint(harness ? String(harness) : undefined),
        "chat.harness.retry": async () => harnessSwitch.retry(),
        // The catalog acpmux uses, for a host without `models.catalog` (modelCatalogHost.ts): a
        // model the feed lists shows without a page update.
        "models.catalog": async ({ refresh }) => client.modelCatalog(refresh === true),
        // The picker's Refresh models: acpmux re-probes every agent, then the catalog re-reads.
        "models.refresh": async () => {
          try {
            await client.refreshModels();
          } finally {
            // A refused or failed probe still re-reads what acpmux has.
            await rereadHarnesses(queryClient);
          }
        },
        // Enables a folder profile, then starts the chat on it. The request goes out before any
        // await, in the click or key handler: the host's confirmation takes that gesture. A Cancel
        // (`transport.harness_not_confirmed`) changes nothing; acpmux refusing shows its reason
        // (cx-cuk4); acpmux giving none (down, too slow) says so (cx-nt39g).
        "chat.harness.enable": ({ folder, id }) =>
          client.harnessEnable(String(folder), String(id)).then(
            async (result) => {
              setBlockedHarness(undefined);
              await rereadHarnesses(queryClient);
              void harnessSwitch.switchTo(String(id));
              return result;
            },
            (error: unknown) => {
              const refused = error as {
                code?: unknown;
                detail?: unknown;
                reason?: unknown;
              } | null;
              // A Cancel changes nothing. Any refusal reads as one plain line with Try again; acpmux's
              // reason (no Trust answer, an invalid file) goes to the log.
              if (refused?.code === "transport.harness_not_confirmed") return undefined;
              console.warn("agent pane: enabling the harness was refused", refused?.detail ?? error);
              // retry-prompt-ok: enabling a harness changes the person's settings.
              notices.failed(translate("harnesses.enableUnavailable"));
              return undefined;
            },
          ),
        "chat.harness.cancelPrompt": async ({ promptId }) => harnessSwitch.cancelQueued(String(promptId)),
        // A failure card acts on its run of prompts (`rowIds`, in order; sendFailure.ts), else
        // `rowId`. Retry resends the run as one prompt: one click, one gesture (direct.ts
        // `retryPrompts`).
        "chat.retryPrompt": ({ rowId, rowIds }) => {
          // Retry holds a text naming `@computer-use` as a send does, whatever the state was when it
          // failed; the failure card stays (CMUX-682).
          const retried = failedRowIds(rowId, rowIds)
            .map((id) => client.failedPromptText(id) ?? "")
            .join("\n\n");
          const retryPlace = chatPlace(client);
          const retryGate = computerUseGate(retried, computerUseState(), retryPlace);
          if (retryGate !== "free" && holdsForComputerUseSetupRef.current(retried, false, retryPlace))
            throw new CmuxCommandRefused(translate(computerUseHoldText(retryGate).title));
          // The retry belongs to the chat it was clicked in: a trust refusal goes to that chat's
          // question, whose Trust resends the run (no second manual Retry).
          const owner: TrustOwner = {
            client,
            generation: client.trustGeneration,
            sessionId: client.shownSession()?.sessionId ?? sessionIdRef.current,
            cancelEpoch: trustCancelEpoch.current,
          };
          return retryAfterTrust.current(() =>
            rowRetry.retry(failedRowIds(rowId, rowIds), (error, again) => routeTrustFor(owner, error, again)),
          );
        },
        // Edit on unsent prompts: their rows go and the prompts return to the composer as one, in
        // order, ahead of what is typed now.
        "chat.editFailedPrompt": async ({ rowId, rowIds }) => {
          const ids = failedRowIds(rowId, rowIds);
          const inputs: string[] = [];
          const attachments: ComposerAttachment[] = [];
          for (let i = 0; i < ids.length; i += 1) {
            const failed = client.takeFailedPrompt(ids[i]!);
            if (!failed) continue;
            inputs.push(failed.input);
            for (let j = 0; j < failed.attachments.length; j += 1) attachments.push(failed.attachments[j]!);
          }
          if (!inputs.length) return;
          composerHandle.current?.restore(inputs.join("\n\n"), attachments);
        },
        "chat.recap.dismiss": async ({ rowId, key }) => client.dismissRecap(String(rowId), String(key)),
        // Post-install health + rescan for in-place picker installs (ComposerPickers -> harnessSetup.ts):
        // the native host has no `harness.health` handler; this Mac's acpmux answers it directly.
        "harness.health": async ({ id, refresh, rescan }) => {
          const snap = trustRouteSnapshot.current;
          const local =
            !snap?.summary?.peer &&
            snap?.summary?.hostKind !== "cloud" &&
            (snap?.sessionId !== undefined || !client.newChatPeer());
          if (!local) return {};
          const row = await client.harnessHealth(String(id ?? ""), {
            refresh: refresh === true,
            rescan: rescan === true,
          });
          return { health: row ?? null };
        },
        // Accept or Dismiss on a memory offer's facts (conversation/MemoryOfferCard.tsx).
        "chat.memory.resolve": async ({ offerId, accept, dismiss }) =>
          client.resolveMemory(
            String(offerId),
            Array.isArray(accept) ? accept.map(String) : [],
            Array.isArray(dismiss) ? dismiss.map(String) : [],
          ),
        // Approve or Not now on a no-prompt preset's card (conversation/PresetApprovalCard.tsx).
        "chat.presetApproval.answer": async ({ rowId, approve }) =>
          client.answerPresetApproval(String(rowId), approve === true),
        "chat.removeFailedPrompt": async ({ rowId, rowIds }) => {
          for (const id of failedRowIds(rowId, rowIds)) client.removeFailedPrompt(id);
        },
        "chat.sendPromptAgain": async ({ sessionId, rowId, model }) => {
          if (
            sendAgainPending ||
            typeof sessionId !== "string" ||
            typeof rowId !== "string" ||
            (model !== undefined && typeof model !== "string")
          )
            return false;
          sendAgainPending = true;
          try {
            return await sendPromptAgain(
              { sessionId, rowId, ...(model !== undefined ? { model } : {}) },
              {
                read: () => {
                  const state = readSendAgain();
                  return {
                    ...state,
                    canSend: state.canSend && directClient.current === client,
                  };
                },
                pickModel: (model, sessionId, currentModel) =>
                  harnessSwitch.pickModel(model, {
                    sessionId,
                    model: currentModel,
                  }),
                restore: (promptId, prompt) => client.resendPrompt(promptId, prompt),
                send: (draft, owner) =>
                  sendUntilTaken((taken) =>
                    send(
                      draft.input,
                      draft.attachments,
                      undefined,
                      false,
                      undefined,
                      owner,
                      false,
                      undefined,
                      undefined,
                      taken,
                    ),
                  ),
              },
            );
          } finally {
            sendAgainPending = false;
          }
        },
        // Retry with another model (cx-ncc.62): the chat moves to the model as the picker does,
        // then the prompt goes again with its attachments. A refused move sends nothing (its
        // notice says why).
        "chat.retryWith": async ({ rowId, prompt, model }) => {
          const summary = snapshotRef.current?.summary;
          const next = String(model ?? "");
          if (summary?.model !== next) {
            const live = summary?.sessionId ? { sessionId: summary.sessionId, model: summary.model } : undefined;
            if (!(await harnessSwitch.pickModel(next, live))) return;
          }
          const draft = await client.resendPrompt(String(rowId ?? ""), String(prompt ?? ""));
          await send(draft.input, draft.attachments);
        },
        // Edit and Resend (the message menu): the prompt returns to the composer before anything
        // typed since, with the caret in it.
        "chat.editPrompt": async ({ text }) => {
          restorePrompt(String(text ?? ""), []);
          focusComposer();
        },
        // Quote in Reply (the transcript selection menu): the Markdown quote goes after the
        // untouched draft, with the caret in an empty paragraph below. With no composer mounted (a
        // Sandboxed receipt), it waits for the composer to return.
        "chat.quoteReply": async ({ markdown }) => {
          quoteReply(String(markdown ?? ""));
        },
        // Selected transcript text attaches as a context chip without changing the draft; the
        // rail/menu owns only the gesture, the composer the chip rendering.
        "chat.attachSelection": async ({ text }) => {
          const attachment = transcriptSelectionAttachment(String(text ?? ""));
          if (!attachment) return;
          composerHandle.current?.attach(attachment);
          focusComposer();
        },
        // Pin as chapter is the native menu's rail action. Marking true is idempotent: the
        // bookmark transport publishes the tick to every rail on this session.
        "chat.pinChapter": async ({ rowId, sessionId }) => {
          const match = /^(?:user|summary)-(\d+)$/.exec(String(rowId ?? ""));
          const seq = match ? Number(match[1]) : NaN;
          const requestedSessionId = typeof sessionId === "string" ? sessionId : "";
          // The native menu can outlive its transcript: require both the client selection and the
          // drawn snapshot to still name the target session, else no-op.
          if (
            !messageMenuSessionMatches(requestedSessionId, client.selectedSession, snapshotRef.current?.sessionId) ||
            !Number.isSafeInteger(seq) ||
            seq <= 0
          )
            return;
          await client.setBookmark(requestedSessionId, seq, true);
        },
        "chat.history": () => client.loadOlder(),
        // Find in Chat (the app's Find commands on an agent pane).
        "chat.find": async ({ text }) => findRef.current?.show(typeof text === "string" ? text : undefined),
        "chat.findNext": async () => findRef.current?.next(),
        "chat.findPrevious": async () => findRef.current?.previous(),
        "chat.hideFind": async () => findRef.current?.hide(),
        // Composer drafts belong to the daemon session so every host can restore them.
        "chat.readDraft": ({ sessionId }) => client.readDraft(String(sessionId)),
        "chat.writeDraft": ({ sessionId, text }) => client.writeDraft(String(sessionId), String(text ?? "")),
        "chat.readDraftAttachments": ({ sessionId }) => client.readDraftAttachments(String(sessionId)),
        "chat.writeDraftAttachments": ({ sessionId, attachments }) =>
          client.writeDraftAttachments(String(sessionId), Array.isArray(attachments) ? attachments : []),
        "acp.trust.get": ({ cwd }) => client.trustGet(String(cwd)),
        "acp.trust.set": ({ cwd, level }) => client.trustSet(String(cwd), String(level)),
        "file.search": ({ path, query, limit }) =>
          client.fileSearch(
            typeof path === "string" ? path : undefined,
            String(query ?? ""),
            typeof limit === "number" ? limit : FILE_SEARCH_LIMIT,
          ),
        // The chat the choice leads to is kept as the tab's by `onAdopted`, only while shown.
        "chat.adoptLive": async ({ choice }) => {
          await client.adoptLive(choice === "fork" ? "fork" : "open");
        },
        // The native context menu's Open Image: the image the page reported under the pointer.
        "chat.menu.openImage": async () => openReportedImage(),
        // Its Copy Image, Save Image As…, Quick Look and Show in Finder: the reported image to the host.
        "chat.menu.copyImage": () => actOnReportedImage("image.copy"),
        "chat.menu.saveImage": () => actOnReportedImage("image.save"),
        "chat.menu.quickLookImage": () => actOnReportedImage("image.quickLook"),
        "chat.menu.revealImage": () => actOnReportedImage("image.reveal"),
        // Its Attachments Inline / at Top on a sent prompt: `agentPane.attachmentView`, written as
        // the composer's right-click writes it, so every bubble redraws at once.
        "chat.menu.attachmentView": async ({ view }) => setAttachmentView(view === "inline" ? "inline" : "strip"),
        // Its Open on a path: the path chip's open, which the host rechecks (link.openPath).
        "chat.menu.openPath": ({ path }) => callChipHost("link.openPath", { path: String(path ?? "") }),
        // A fork and a started Continue In… open in their own tab, so the chat keeps its tab and
        // sidebar entry (Leo 2026-10-13). A host that opens none (older app, floating chat) gets
        // the new chat in this tab.
        "chat.fork": async ({ throughSeq, placement }) => {
          harnessSwitch.cancel();
          const chat = client.selectedSession;
          const forked = await client.fork(Number(throughSeq), undefined, true);
          return openFork(forked, chat, placement, {
            open: openOwnTab,
            selected: () => client.selectedSession,
            select: (id) => client.select(id),
            persist: persistSession,
            focus: () => focusComposer(),
          });
        },
        // Fork Conversation from the app (palette, right-click menu, shortcut): a fork through the
        // latest finished turn, or of a working chat as it is, opened where `placement` names. A
        // chat that cannot fork says why in a toast (paneToasts.ts).
        "chat.forkTo": async ({ placement }) => {
          const shown = snapshotRef.current;
          const refusal = shown ? forkRefusal(shown) : "unavailable";
          const target = shown ? forkToTarget(shown) : undefined;
          if (refusal || target === undefined) {
            if (refusal === "nothingYet") notices.transient(translate("notice.forkNothingYet"));
            else notices.failed(translate("notice.forkFailed"));
            return undefined;
          }
          harnessSwitch.cancel();
          const chat = client.selectedSession;
          // A working chat forks as it is; its own turn goes on (acpmux `hub/fork.rs`).
          const forked = await client.fork("live" in target ? "live" : target.throughSeq, undefined, true);
          return openFork(forked, chat, placement, {
            open: openOwnTab,
            selected: () => client.selectedSession,
            select: (id) => client.select(id),
            persist: persistSession,
            focus: () => focusComposer(),
          });
        },
        // Edit and resend (cx-ncc.60): fork through the turn before the prompt, then send the edited
        // text with the prompt's attachments; the original chat is unchanged.
        "chat.editResend": async ({ rowId, throughSeq, text }) => {
          harnessSwitch.cancel();
          const draft = await client.resendPrompt(String(rowId ?? ""), String(text ?? ""));
          // A fork's edited prompt edits again from the chat it was forked from, at the same turn, so
          // all prompt versions are siblings (conversation/branches.ts).
          const current = snapshotRef.current;
          const anchor = current
            ? forkAnchor(current.summary?.sessionId, current.rows, current.sessions, current.forkedAtSeq)
            : undefined;
          const forked =
            anchor && anchor.row.id === rowId
              ? await client.fork(anchor.forkSeq, anchor.parentId)
              : await client.fork(Number(throughSeq));
          if (!forked) return false;
          await persistSession(forked);
          // The reader may open another chat while the fork saves; the edit belongs to the fork.
          if (client.selectedSession !== forked) return false;
          await send(draft.input, draft.attachments);
          return true;
        },
        // `/btw <question>`: acpmux starts the side session; the composer opens it.
        "chat.btw": ({ question }) => client.btw(String(question ?? "")),
        // New side chat and `/side [prompt]`: `live` forks a working chat mid-turn; `prompt` goes to
        // the side chat once opened (#38042). Resolves when the side chat is open, not when its turn
        // ends; rejects if none opened (composer keeps `/side <prompt>` and says why).
        // `splitRight`: `/side`'s, always a new split right (the menu's keeps the right column's
        // placement, AgentSidePanes).
        "chat.side": async ({ throughSeq, live, prompt, splitRight, attachments, gesture }) => {
          // `/side` with `@computer-use` forks nothing while Computer Use is not ready on this Mac or
          // the chat's machine has none (`holdsForComputerUseSetup`, #48541); the composer keeps it.
          if (typeof prompt === "string") {
            const side = snapshotRef.current;
            const place: ComputerUsePlace = !side?.sideChatOnMachine
              ? "here"
              : side.summary?.hostKind === "cloud"
                ? "cloud"
                : "machine";
            const gate = computerUseGate(prompt, computerUseState(), place);
            if (gate !== "free" && holdsForComputerUseSetupRef.current(prompt, false, place, false))
              throw new CmuxCommandRefused(translate(computerUseHoldText(gate).title));
          }
          // The chat it is beside, read before the fork (the reader may switch chats meanwhile).
          const chat = client.selectedSession;
          const split = splitRight === true ? { split: "right" } : {};
          // `/side`'s staged files (in-page only): the side chat's first prompt carries them (#40066).
          const files = Array.isArray(attachments) ? (attachments as ComposerAttachment[]) : [];
          // The Enter a held `/side` bound (Composer `onBindSideGesture`): its prompt spends it.
          const held = sendGestureParam(gesture);
          // The side prompt resolves when its turn ends, so nothing waits on it. acpmux's refusal
          // shows in the side chat; a host-made one never reached it.
          const sidePromptRefused = (error: unknown) => {
            const code = (error as { code?: unknown } | null)?.code;
            // Held at dispatch for Computer Use (direct.ts `sendHold`): show the reason as a send's bubble.
            if (code === "computer_use_held")
              return notices.failed(
                translate("prompt.notSent", {
                  reason: (error as Error).message,
                }),
              );
            if (typeof code === "string" && code.startsWith("transport."))
              notices.failed(
                translate("prompt.notSent", {
                  reason: knownRefusalText(error) ?? translate("transport.refused"),
                }),
              );
          };
          // A chat on a machine that opens side chats itself (Cloud, SSH): that machine forks, tags and
          // prompts in one call in the chat's folder there; the app opens it beside.
          if (snapshotRef.current?.sideChatOnMachine) {
            const text = typeof prompt === "string" ? prompt.trim() : "";
            const boundary = live === true ? "live" : Number(throughSeq);
            // That call takes only a text prompt; with files the side chat opens bare and the prompt
            // follows as any prompt, files included.
            const side = await client.sideChatOnMachine(boundary, files.length ? undefined : text || undefined);
            if (!side || !chat) throw new Error("");
            await postNative("chat.sideChat", {
              sessionId: side.sessionId,
              ...split,
            });
            if (files.length) {
              void client.promptSide(side.sessionId, text, files, held).catch(sidePromptRefused);
              return;
            }
            // The side chat is open; a prompt it did not take stays in the composer, which says why.
            if (side.notSent) throw new CmuxCommandRefused(translate("prompt.notSent", { reason: side.notSent }));
            return;
          }
          const sessionId = await client.forkAside(live === true ? "live" : Number(throughSeq));
          if (!sessionId || !chat) throw new Error("");
          try {
            // acpmux marks it the chat's side chat; the app opens it beside.
            await client.markSide(sessionId, chat);
            await postNative("chat.sideChat", { sessionId, ...split });
          } catch (error) {
            client.takeBackSide(sessionId);
            throw error;
          }
          const text = typeof prompt === "string" ? prompt.trim() : "";
          if (!text && !files.length) return;
          // Asked again after the fork opens (CMUX-682): Computer Use may have stopped. The composer
          // keeps `/side <prompt>` and files, the side chat opens empty, the chat says why.
          // The Enter's ticket first, so a hold found after its wait still reaches the composer.
          const ticket = held ? await held.ticket : undefined;
          const lateHold = text ? client.sendHold?.(text) : undefined;
          if (lateHold) throw new CmuxCommandRefused(lateHold);
          void client
            .promptSide(sessionId, text, files, held ? { ...held, ticket: Promise.resolve(ticket) } : undefined)
            .catch((error: unknown) => {
              // Held right before the wire (child attach outlasted Computer Use): words and files return
              // to the composer, not just a notice.
              if ((error as { code?: unknown } | null)?.code === "computer_use_held") restorePrompt(text, files);
              sidePromptRefused(error);
            });
        },
        // Review from link: a pull request link's Review (LinkHoverCard; the composer's URL chip
        // calls the same action, so params stay `{url}`). A side chat right of this one gets the
        // review prompt (prReview.ts); a chat with nothing to fork takes it as the person's own.
        "pr.review": async ({ url }) => {
          const pullRequest = pullRequestUrl(String(url ?? ""));
          // l10n-allow: a caller's bug; both entries offer Review on pull requests only.
          if (!pullRequest) throw new Error("pr.review takes a GitHub pull request URL");
          const prompt = reviewPrompt(pullRequest);
          const shown = snapshotRef.current;
          const target = shown ? forkToTarget(shown) : undefined;
          if (!target) {
            void send(prompt).catch(() => undefined);
            return;
          }
          try {
            await callNative("chat.side", {
              ...target,
              splitRight: true,
              prompt,
            });
          } catch (error) {
            const reason = errorMessage(error);
            notices.transient(
              reason ? translate("notice.forkFailedReason", { reason }) : translate("notice.forkFailed"),
            );
          }
        },
        // An offer's Start (cx-807da): the chat starts beside this one, which stays shown.
        // `worktree`: the task's Options > Worktree, else the agent's ask; `harness`, `model`,
        // `effort`, `mode`: its Options' picks (offer/offerChoice.ts), else new-chat defaults, with
        // the Effort and Permissions tickets.
        "chat.offer.start": async (params) => {
          const { offerId, worktree } = params;
          const chat = client.selectedSession;
          const offer = client.offer(String(offerId));
          if (!chat || !offer) throw new Error(translate("offer.failed"));
          const fresh = typeof worktree === "boolean" ? worktree : offer.worktree;
          const cwd = fresh ? await offerWorktree(callNative, offer) : offer.cwd;
          const started = await client.startOffer(chat, offer, cwd, offerPicks(params), openStartedOffer);
          if (fresh) releaseOfferWorktree(offer.offerId);
          return started;
        },
        // Do it here (cx-lo9yf): acpmux records the answer, then the task's prompt goes to this chat
        // as the person's own (queued behind a running turn).
        "chat.offer.here": async ({ offerId }) => {
          const chat = client.selectedSession;
          const offer = client.offer(String(offerId));
          if (!chat || !offer) throw new Error(translate("offer.failed"));
          await client.offerHere(chat, offer.offerId);
          releaseOfferWorktree(offer.offerId);
          void send(offer.prompt).catch(() => undefined);
        },
        "chat.offer.dismiss": async ({ offerId }) => {
          const chat = client.selectedSession;
          if (!chat) throw new Error(translate("error.notOpen"));
          await client.dismissOffer(chat, String(offerId));
          releaseOfferWorktree(String(offerId));
        },
        // Reply on another agent's message card: goes to the sending chat, in its thread
        // (conversation/IncomingMessageCard.tsx).
        "chat.message.reply": async ({ sessionId, msgId, threadId, text }) => {
          const str = (value: unknown) => (typeof value === "string" && value ? value : undefined);
          const [to, id, thread] = [str(sessionId), str(msgId), str(threadId)];
          await client.reply({ sessionId: to, msgId: id, threadId: thread }, String(text ?? ""));
        },
        // An inbox notice's thread the person opened: its messages, read without marking read
        // (conversation/InboxNoticeCard.tsx).
        "chat.inbox.thread": ({ threadId }) => client.inboxThread(String(threadId ?? "")),
        // The held surge's threads (session-info/agentSide.ts): the chat's inbox listing, on request.
        "chat.inbox.threads": () => client.inboxThreads(),
        // An agent link or `HOST/NAME` in a reply (conversation/sessionRefs.ts): the session it names.
        "chat.session.resolve": ({ query }) => client.resolveSession(String(query ?? "")),
        // Open a started offer or sub-session: the app shows its tab or opens it beside this chat
        // (AgentPaneOfferOpen); a host without that opens a side chat; else here.
        "chat.offer.open": async ({ sessionId, sender }) => {
          const id = String(sessionId);
          try {
            // `sender`: a message's sender, any listed chat (AgentPaneOfferOpen).
            await postNative("chat.offer.open", {
              sessionId: id,
              ...(sender === true && { sender: true }),
            });
          } catch (error) {
            // The app refused a session outside this chat's family: nothing opens, not even here.
            if (error instanceof NativeError && error.code === "chat.offer.refused") return;
            try {
              await postNative("chat.sideChat", { sessionId: id });
            } catch {
              await persistSession(await client.select(id));
            }
          }
        },
        // The review shows in this tab, which stays the chat's; Start opens the new chat in its own
        // tab and returns this one to the chat. Only where the chat cannot fork
        // (else `chat.switchModel`).
        "chat.handoff.prepare": async ({ harness }) => {
          harnessSwitch.cancel();
          return client.continueIn(String(harness));
        },
        // Switch to another harness's model in a started chat (forkHold.ts, the composer's send with
        // a held pick; the chat menu's Continue In… and `/continue`). Leo 2026-11-11: "if i
        // switch to a different model in a chat, it should just be able to seamlesly within the
        // same pane do stuff and stop asking so much nonsense ... across any and all conditions of
        // workspaces/folders/models/provides/harnesses". acpmux forks the chat onto that harness and
        // model (history by reference, carried with the first prompt); this pane opens the fork in
        // place, keeps it across reload, and sends it the typed message and attachments. No review,
        // question or tab. Resolves once acpmux took the message; rejects on fork or send failure so
        // the composer keeps the message.
        "chat.switchModel": async ({
          harness,
          model,
          effort,
          fast,
          mode,
          text,
          attachments,
          gesture,
          expectedSessionId,
        }) => {
          // A held send may reach this action after reconnect or navigation.
          // Refuse it before taking a gesture or starting a fork of a different chat.
          if (
            expectedSessionId !== undefined &&
            (typeof expectedSessionId !== "string" ||
              directClient.current !== client ||
              !client.matchesForkSource(expectedSessionId))
          )
            throw startCancelled();
          harnessSwitch.cancel();
          // The held mode (forkHold.ts `mode`: the access chip's pick for this harness, else its last
          // one) takes its gesture ticket now, in the send's handler, as a held start mode does.
          const heldMode = typeof mode === "string" && mode ? mode : undefined;
          const modeTicket = heldMode
            ? postNative<{ ticket?: string }>("transport.gesture", {
                intent: { method: "session/set_mode", params: { modeId: heldMode } },
              })
                .then((reply) => reply?.ticket)
                .catch(() => undefined)
            : undefined;
          const forked = await client.forkTo({
            harness: String(harness),
            ...(typeof model === "string" && model ? { model } : {}),
          });
          // l10n-allow: the composer's promise only; it keeps the text and never shows this.
          if (client.selectedSession !== forked) throw new Error("the fork is not shown");
          // Persist the tab's new session and apply held mode/effort/Fast in parallel before the first
          // message. A refused mode is said in the chat; the message still goes.
          const alreadyInHeldMode = !!heldMode && client.shownSession()?.modeId === heldMode;
          await Promise.all([
            persistSession(forked),
            ...(heldMode && modeTicket && !alreadyInHeldMode
              ? [
                  modeTicket.then((ticket) =>
                    setMode(heldMode, ticket).catch((error: unknown) =>
                      client.notice(switchFailedText("mode", heldMode, error)),
                    ),
                  ),
                ]
              : []),
            ...(typeof effort === "string" && effort
              ? [client.setConfig(HELD_EFFORT_ID, effort).catch(() => undefined)]
              : []),
            ...(fast === true ? [client.setConfig(HELD_FAST_ID, HELD_FAST_ON).catch(() => undefined)] : []),
          ]);
          // l10n-allow: the composer's promise only; it keeps the text and never shows this.
          if (client.selectedSession !== forked) throw new Error("the fork is not shown");
          const message = typeof text === "string" ? text : "";
          const files = Array.isArray(attachments) ? (attachments as ComposerAttachment[]) : [];
          if (!message.trim() && files.length === 0) return forked;
          await new Promise<void>((resolve, reject) => {
            send(
              message,
              files,
              () => resolve(),
              false,
              undefined,
              forked,
              false,
              undefined,
              gesture as SendGesture | undefined,
            ).then(() => resolve(), reject);
          });
          return forked;
        },
        "chat.handoff.get": () => client.refreshHandoff(),
        "chat.handoff.draft": ({ review }) => client.saveHandoff(review as HandoffReviewInput),
        "chat.handoff.start": async ({ review }) => {
          // Capture the source first: a failed target start must return to the forked conversation, not
          // leave the unprompted target selected. The source stays a live daemon session.
          const handoff = client.handoff.state.record;
          const source = handoff?.source.sessionId;
          const target = handoff?.target.sessionId;
          const handoffId = handoff?.handoffId;
          const selectionToken = client.selectionToken;
          try {
            const receipt = await client.startHandoff(review as HandoffReviewInput);
            const startedTarget = receipt?.targetSessionId;
            if (!startedTarget || !source || client.selectedSession !== startedTarget) return receipt;
            if (await openOwnTab(startedTarget)) {
              if (client.selectedSession === startedTarget) await persistSession(await client.select(source));
            } else await persistSession(startedTarget);
            return receipt;
          } catch (error) {
            await restoreForkSource({
              source,
              target,
              handoffId,
              selectionToken,
              currentSelectionToken: () => client.selectionToken,
              currentHandoffId: () => client.handoff.state.record?.handoffId,
              selectedSession: () => client.selectedSession,
              select: (id) => client.select(id),
              persist: (id) => persistSession(id),
            }).catch(() => undefined);
            throw error;
          }
        },
        "chat.handoff.discard": async () => persistSession(await client.discardHandoff()),
        "git.diff": ({ scope, paths, context_lines }) =>
          client.gitDiff(String(scope), {
            ...(Array.isArray(paths) ? { paths: paths.map(String) } : {}),
            ...(typeof context_lines === "number" ? { context_lines } : {}),
          }),
        "git.status": () => client.gitStatus(),
        "git.checkpoint.diff": ({ from, to }) => client.gitCheckpointDiff(String(from), String(to)),
        "git.commit": (params) => client.gitCommit(params),
        "git.push": (params) => client.gitPush(params),
        "git.stage": ({ paths, unstage }) =>
          client.gitStage(Array.isArray(paths) ? paths.map(String) : [], unstage === true),
        "git.stageHunk": ({ paths, hunk, unstage }) =>
          client.gitStageHunk(
            Array.isArray(paths) ? paths.map(String) : [],
            Array.isArray(hunk) ? hunk.map(String) : [],
            unstage === true,
          ),
        "git.pullRequest": ({ action, number, url }) =>
          action === "threads"
            ? client.gitPullRequest({ action })
            : action === "merge"
              ? // A merge names its pull request; one that does not is refused, never an Open.
                Number.isInteger(number) && typeof url === "string"
                ? client.gitPullRequest({
                    action,
                    number: number as number,
                    url,
                  })
                : Promise.reject(new Error(translate("header.prMergeFailed")))
              : client.gitPullRequest(),
        // What the agent works on, for a terminal or browser opened from this chat (#16620).
        "pane.context": async () => (snapshotRef.current ? paneContext(snapshotRef.current) : { urls: [] }),
        // What this page holds that acpmux does not: kept by the host when a hidden chat's page lets
        // go, handed back with the next page's handshake (`wake`).
        // Transcript place: an anchor, the latest message, or omitted when unknown (never in view, or a
        // subagent view open) so the kept anchor stands.
        // A quit (or update relaunch) asks this: the draft reaches the host first, waiting at most
        // DRAFT_SETTLE_MS so the host's one-second ask still gets the chips and place.
        "pane.wakeState": async ({ quitting, closing }) => {
          const held = trustHeldNow.current;
          // One wait for everything the page writes first, within the host's ask (wake-state.json).
          const until = Date.now() + DRAFT_SETTLE_MS;
          // The tab closes (AgentPageRetirer, bridge still answering): held prompts go into their
          // chats' drafts and kept chips, not the composer, which goes with it.
          if (closing === true) {
            // A subagent draft the storage refused lives only in this page: it goes into its chat's
            // draft and kept chips likewise, with a pasted chip's text in place.
            const subagents = takeUnsavedSubagentDrafts().map(({ chat, draft }) => ({
              id: crypto.randomUUID(),
              chat,
              cwd: undefined,
              text: subagentDraftMessage(draft),
              attachments: draft.attachments.filter((chip) => chip.kind !== "pasted"),
              ticket: Promise.resolve(undefined),
            }));
            const all = [...held.release(), ...subagents];
            if (all.length) await giveBackTrustHeld.current(all, false, true, until);
            return {};
          }
          // Prompts the folder's trust holds or sends keep a hidden page (AgentPageHibernation
          // `holdsPrompts`), as their tickets live with it. Quitting puts them back into drafts; a new
          // chat's that no composer took give their chips to the wake state.
          if (quitting !== true && held.holdsAny()) return { holdsPrompts: true };
          // As for a closing page, the shown chat's go into its draft with what acpmux holds (another
          // client's newer save kept), not through the composer's copy.
          const released = quitting === true ? held.release() : [];
          const chips = released.length ? await giveBackTrustHeld.current(released, false, true, until) : [];
          await settleDraftWithin(composerHandle.current, Math.max(0, until - Date.now()));
          // Only untouched New Tabs are capped. Keep their drafts, attachments, sends, composition and
          // popups; quit and close still hand back state.
          if (quitting !== true && newTabNow.current && pageReleaseHold()) return { holdsPageState: true };
          // A subagent draft the storage refused lives only in this page (subagentDrafts.ts).
          if (quitting !== true && subagentDraftUnsaved()) return { holdsPageState: true };
          const placed = transcriptAnchor.current?.();
          // With its row's record, so the page built again reads around it (scrollAnchorHost.ts `withRecord`).
          const anchor = placed ? withRecord(placed, directClient.current, counted.current.transcriptRows) : placed;
          const composer = composerHandle.current?.wakeState();
          const attachments = [...chips, ...(composer?.attachments ?? [])];
          // Subagents' unsent prompts have no acpmux session: the host keeps them with the tab, this
          // page's and its chat's.
          const subagentDrafts = wakeSubagentDrafts(subagentDraftChatRef.current);
          // The transcript's open folds, newest WAKE_FOLD_LIMIT of each (conversation/wakeFolds.ts).
          const folds = wakeFolds(foldsNow.current.session, foldsNow.current);
          const subagentPane = subagentPaneNow.current;
          return {
            ...composer,
            // An edit only this page holds (queued message being edited, unsaved send or draft): any
            // hidden-chat release keeps the page, so nothing typed is lost. The composer's draft is
            // already settled into acpmux and returns on reopen.
            ...(quitting !== true && pageEditHold() ? { holdsEdits: true } : {}),
            ...(attachments.length ? { attachments } : {}),
            ...(subagentDrafts ? { subagentDrafts } : {}),
            ...(folds ? { folds } : {}),
            ...(subagentPane ? { subagentPane } : {}),
            ...(anchor ? { scrollAnchor: anchor } : anchor === null ? { atLatest: true } : {}),
          };
        },
      };
      // The first catalog request can race the connection: useModelCatalogState subscribes before
      // this action table exists, so retry once the client can serve catalog.get.
      void reloadModelCatalog().catch(() => undefined);
      // An adoption that came while connecting runs on this client.
      runPendingAdoption.current();
      // The host may now hand this page (a prewarmed New Tab) to a tab opening an existing chat:
      // actions answer, so the switch attaches at once (NewTabSparePool.servesChat).
      if (!mock) void postNative("pane.clientReady", { ready: true }).catch(() => undefined);
      // The native context menu's Copy Message and Fork from Here act on the row under the pointer.
      setMessageMenuSource((rowId) => {
        const current = snapshotRef.current;
        if (!current) return undefined;
        const target = messageMenuTarget(current, rowId, opensSideChat.current, counted.current.childRows);
        return withSendPromptAgain(target, rowId, readSendAgain(), translate);
      });
      // The harness switch runs on this client; one waiting on a connection runs now.
      switchPort = {
        turnRunning: () => client.turnRunning(),
        shown: () => client.shownSession(),
        // The picker's rule is acpmux's, over its own catalog (pickRule.ts).
        nextPick: (current, change) => client.nextPick(current, change, pickOffers(snapshotRef.current?.catalog ?? [])),
        create: async (harness, cwd, model, noProject) => {
          // After a Trust answer, the waiting switch runs again with its prompts (trust route,
          // direct.ts; harnessSwitch.resumeAfterTrust).
          const again = () => harnessSwitch.resumeAfterTrust();
          const sessionId = await client
            .startSession(harness, cwd, undefined, again, noProject === true, model)
            .catch((error: unknown) => {
              setBlockedHarness(harnessBlock(error));
              throw error;
            });
          setBlockedHarness(undefined);
          if (sessionId) startedSessions.add(sessionId);
          return sessionId;
        },
        leave: () => client.leave(),
        startsOnSend: () => client.startsOnSend,
        open: (sessionId) => client.select(sessionId),
        attached: (sessionId) => client.shownAndAttached(sessionId),
        // A prompt held behind the trust question goes with the gesture its send kept.
        send: (text, attachments, promptId, ticket) => {
          // One the folder's trust held (trustHeld.ts) goes with its own send's ticket.
          const own = trustTickets.get(promptId);
          trustTickets.delete(promptId);
          if (own) ticket = own;
          const kept = own ? undefined : heldPrompt.take();
          // session/new has completed when HarnessSwitch hands the prompt back; the transport's start
          // credit now pays for this prompt ticket, remote starts included.
          const switchTicket =
            (kept?.promptId === promptId ? kept.ticket : undefined) ??
            ticket ??
            client.bindSendGesture(promptId)?.ticket;
          switchSendOwners.set(promptId, {
            client,
            generation: client.trustGeneration,
            sessionId: client.selectedSession,
            cancelEpoch: trustCancelEpoch.current,
          });
          return client.send(
            text,
            attachments,
            promptId,
            undefined,
            kept?.promptId === promptId ? kept.ticket : switchTicket,
            false,
            () => promptLanded.current(),
          );
        },
        setModel: (modelId) => client.setModel(modelId),
        setMode: (modeId, ticket) => setMode(modeId, ticket),
        setConfig: (configId, value, ticket) => client.setConfig(configId, value, ticket),
        discard: (sessionId) => client.discard(sessionId),
        prewarm: (harness, cwd) => client.prewarm(harness, cwd),
        // A function, not a getter: the React Compiler skips a component with a getter.
        prewarmSupported: () => client.prewarmSupported,
        // Where a start whose folder the pane refused restarts (harnessSwitch restartFolder).
        startFolder: () => startFolderRef.current,
      };
      // WEB-SWAP: a New Tab's prompt waits in its sender while its chat starts (screenActions.ts);
      // a web update's reload waits for the start too.
      const startChat = window.cmuxAcpmuxActions["chat.new"]!;
      window.cmuxAcpmuxActions["chat.new"] = (params) => {
        // The chat it starts takes the agent its typing warmed (newChatPrewarm.ts).
        newChatPrewarm.sent();
        untakenSends.current += 1;
        return startChat(params).finally(() => (untakenSends.current -= 1));
      };
      // A new chat's first send starts its chat, which takes the warm agent: nothing is released.
      const sendPrompt = window.cmuxAcpmuxActions["chat.send"]!;
      window.cmuxAcpmuxActions["chat.send"] = (params) => {
        newChatPrewarm.sent();
        return sendPrompt(params);
      };
      notifyDraftActionsChanged();
      // Sends made while no client was connected go now, on this one (sendWhenReady.ts).
      pageClientLink.back();
      // Sends made while the page connected go now, in order (sendWhenReady.ts).
      acpmuxSendsReady();
      harnessSwitch.setHandlers({
        restore: (text, attachments) => {
          // A failed New Tab start never surrendered this draft; restoring it into the future chat
          // composer too would duplicate the prompt and attachments after a retry.
          if (!newTabRetainsDraft.current) restorePrompt(text, attachments);
        },
        opened: (sessionId) => {
          void persistSession(sessionId);
          // The harness has started and probed its models: refresh the picker's catalog.
          void rereadHarnesses(queryClient);
        },
        notice: (text) => client.notice(text),
        // A held pick spends its gesture now (pane-native transport); the ticket goes with the pick's
        // frame when the switch applies it. A host without the op refuses.
        gesture: (intent) =>
          postNative<{ ticket?: string }>("transport.gesture", { intent }).then((reply) => reply?.ticket),
        holdPrompt: (promptId) => void heldPrompt.hold(promptId),
      });
      harnessSwitch.connect(switchPort);
      // A New Tab permission pick made before this connect runs now, chips mounted or not
      // (heldModePick.ts). It waits for the gesture handler above so its session/set_mode carries
      // the gesture ticket.
      flushHeldModePick();
      // Submits made on the New Tab page before acpmux connected go now, in order, once
      // `window.cmuxAcpmuxActions` and `harnessSwitch.connect` are installed.
      submitsReadyRef.current = true;
      for (const run of pendingSubmits.current.splice(0)) run();
      // A pending chat's access chip asks this client the mode acpmux starts it in.
      setStartModeSource((harness, cwd) => client.startMode(harness, cwd));
      // Asked again at dispatch, after a send's uploads (direct.ts `sendHold`, CMUX-682).
      client.sendHold = (text) => {
        const place = chatPlace(client);
        const gate = computerUseGate(text, computerUseState(), place);
        if (gate === "free" || !holdsForComputerUseSetupRef.current(text, false, place, false)) return undefined;
        return translate(computerUseHoldText(gate).title);
      };
      acpmuxPerf.markAgent("composerReady");
      client.snapshot();
      void client.warmRecentProjects();
      // New chats stay sessionless until folder trust is answered; `chat.send` creates the session
      // after Trust, so no harness hooks run first. A resumed chat is the tab's session from the
      // start, so restoring the tab reopens it.
      if (client.adopted) void persistSession(client.adopted);
      // A tab opened by a chat's name or harness session id is rebound to the chat it named.
      else if (client.rebound) void persistSession(client.rebound);
      // A `#turn-<turnId>` link that opened this tab: scroll once the turn's row renders.
      if (typeof host.revealTurn === "string") {
        revealRef.current(host.revealTurn, client.rebound ?? (host.sessionId || undefined));
      }
      await startSeeded(host);
    } catch (error) {
      if (!cancelled && !onboardingPinned) {
        acpWire.lifecycle("handshake failed", { message: String(error) });
        const refusal = chatOpenRefusal(error);
        // A browser with no device signs in (BrowserSignIn.tsx) instead of reading a refusal.
        noteBrowserChatRefusal(refusal);
        if (requestedSession && refusal) {
          stopHostTail?.();
          stopHostTail = undefined;
          const refused = {
            ...emptySnapshot(),
            connection: "failed",
            missingSession: requestedSession,
            openRefusal: refusal,
          };
          snapshotRef.current = refused;
          setSnapshot(refused);
          setHostError(undefined);
          setHostErrorShown(false);
          setAwaitsChat(false);
          return;
        }
        setSnapshot((current) => ({
          ...current,
          connection: `connecting: ${String(error)}`,
        }));
        // A chat too large to open says so plainly; the reply's byte count stays in the log.
        const tooLarge = hostRefusedTooLarge(error);
        // hostLine.ts words the line: only the pane's own text shows, the rest is Details.
        // retry-prompt-ok: "Update cmux to open this chat, then Retry": update comes first.
        setHostError(tooLarge ? translate("host.tooLarge") : errorMessage(error) || String(error));
        setHostFailure(error);
        const restoring = readHostRestoring((error as { details?: unknown } | null)?.details, Date.now());
        setHostRestoring(restoring);
        // Any failed attempt means the link is down, except a planned restart's (update handoff,
        // start under way), which ends when the restarted daemon answers.
        if (restoring || !hostPlannedRestart(error)) setLinkDown(true);
        failingSince ??= Date.now();
        troubleSince ??= failingSince;
        setHostTroubleSince(troubleSince);
        const recovering = hostIsReconnecting(error);
        if (!recovering && cloudAsleep.current !== true) {
          stopHostTail?.();
          stopHostTail = undefined;
        }
        // A sleeping Cloud machine is never "Can't reach"; an SSH peer of the same name still is.
        const asleep = (peer: string | undefined) =>
          peer !== undefined && snapshotRef.current?.peerKinds?.[peer] !== "ssh" && cloudMachineAsleep(peer);
        // A reconnect's definite refusal (stopped agent service) is not said: the starting ask that
        // follows clears it (`startOnAsk`) and reports only if refused too.
        const restartOffered = offersAcpmuxRestart(error);
        const startsNext = asksReconnect && reconnectRefusalStarts(error, restartOffered);
        if (startsNext) {
          startOnAsk = true;
          retryDelay = RETRY_FIRST_MS;
        }
        setHostErrorShown(hostErrorShows(error, Date.now() - failingSince, asleep, asksReconnect));
        // A refused chat of another machine still names it on the chip (cx-k21v).
        setMachineName((current) => refusedMachine(error) ?? current);
        // Another binary's daemon on this app's socket: the card offers Restart acpmux.
        setAcpmuxRestartOffered(restartOffered);
        // Back off so a daemon-less host isn't asked four times a second; a Restart acpmux in flight
        // asks again itself. Never given up (hostRetry.ts `hostRetryStep`): past SELF_RETRY_SAID_MS the
        // timer asks at most every REFUSED_RETRY_MAX_MS, an event asks now (`stopped`), a stopped
        // service is asked to start at once. A reply too large to send waits for the line's Retry.
        const step = startsNext
          ? { kind: "retry" as const, waitMs: RETRY_FIRST_MS }
          : hostRetryStep({
              error,
              troubleForMs: Date.now() - troubleSince,
              waitMs: retryDelay,
              asleep: cloudAsleep.current === true,
            });
        stopped = step.kind === "retry" && step.slow === true;
        // A paused Cloud machine's chat rests (cmux#57136): no timer, nothing said.
        if (step.kind === "rest") restAsleep();
        // Out of sight: no timer; the next show asks (hostRetry.ts `retryWaitsForShow`).
        else if (retryWaitsForShow(step, isPageHidden(document), sendsHeldForHost.get())) restUntilShown();
        else if (step.kind === "retry" && restartGate.mayAsk()) {
          retryTimer = window.setTimeout(() => void connectHost(), jitteredDelay(step.waitMs));
          retryDelay = nextRetryDelay(
            retryDelay,
            reconnect || recovering,
            quickRetry({
              shown: !isPageHidden(document),
              failingForMs: Date.now() - failingSince,
              browserSocket,
            }),
          );
        }
      }
    } finally {
      connecting = false;
      // The Retry this attempt ran for (`retryNow`) is answered.
      setRetryQueued(false);
      if (retryPending) {
        retryPending = false;
        // The attempt in flight may have connected; then nothing is left to retry.
        // A Restart acpmux in flight asks again itself.
        if (!cancelled && !directClient.current && restartGate.mayAsk()) retryNow();
      }
    }
  };
  // The user asked: try now, and start a daemon even after one was lost. Automatic retries use
  // `reconnect` (keeps crash-only restart); this explicit action sends `ready` to start a
  // cleanly stopped app-owned daemon.
  const retryNow = () => {
    if (retryTimer !== undefined) window.clearTimeout(retryTimer);
    retryTimer = undefined;
    reconnect = false;
    retryDelay = 250;
    // The line's Retry waits on this attempt; the line stays until a connect clears it.
    setRetryQueued(true);
    void connectHost();
  };
  cancelRetry.current = () => {
    if (retryTimer !== undefined) window.clearTimeout(retryTimer);
    retryTimer = undefined;
    retryPending = false;
    setRetryQueued(false);
  };
  retryHost.current = () => {
    if (cancelled || !restartGate.mayAsk()) return;
    if (!connecting) return retryNow();
    // An attempt is in flight (maybe a reconnect that can't start the daemon): run the user's
    // full attempt once it ends.
    retryPending = true;
    setRetryQueued(true);
  };
  // A slow loop asks now on an event, not at its next tick: window shown/focused, network back,
  // or the host saying its agent service changed.
  const wakeType = (type: string) => {
    if (cancelled || !restartGate.mayAsk() || directClient.current) return;
    if (
      !hostWakeAsks({
        event: type,
        stopped,
        connecting,
        hidden: isPageHidden(document),
        answerSpent,
        asleep: cloudAsleep.current === true,
      })
    )
      return;
    answerSpent = type === "acpmux-daemon-answered";
    if (retryTimer !== undefined) window.clearTimeout(retryTimer);
    retryTimer = undefined;
    void connectHost();
  };
  const wake = (event: Event) => {
    // A restored page can miss visibilitychange. Only look up an existing Cloud link,
    // never start a service on page load or while a machine is asleep.
    if (
      event.type === "pageshow" &&
      (!(event as PageTransitionEvent).persisted || !restoreCloudChat || !reconnect || startOnAsk)
    )
      return;
    wakeType(event.type);
  };
  const stopVisibilityWake = subscribePageVisibilityWake(() => wakeType("visibilitychange"), document);
  for (const name of HOST_WAKE_EVENTS.window) window.addEventListener(name, wake);
  // A browser that just signed in connects now, not at the retry loop's next tick.
  const unwatchSignIn = subscribeBrowserSignIn(() => {
    if (cancelled || directClient.current || browserSignInNeeded() !== undefined) return;
    retryHost.current?.();
  });
  // A send held for the link asks now, also in a pane resting out of sight (`restUntilShown`).
  const unsubscribeHeldSends = sendsHeldForHost.subscribe(() => {
    if (!sendsHeldForHost.get() || cancelled || connecting || !stopped || directClient.current) return;
    if (cloudAsleep.current === true || !restartGate.mayAsk()) return;
    if (retryTimer !== undefined) window.clearTimeout(retryTimer);
    retryTimer = undefined;
    void connectHost();
  });
  void connectHost();
  return () => {
    cancelled = true;
    stopHostTail?.();
    stopHostTail = undefined;
    unregisterLineFlush();
    pendingPaneDraw.forget();
    unregisterHiddenFlush();
    unregisterViewBridge?.();
    unsubscribeSuggestedTasks();
    stopVisibilityWake();
    for (const name of HOST_WAKE_EVENTS.window) window.removeEventListener(name, wake);
    unwatchSignIn();
    unsubscribeHeldSends();
    window.removeEventListener(NEW_TAB_CLOSE_EVENT, discardUnsent);
    harnessSwitch.disconnect();
    setStartModeSource(undefined);
    retryHost.current = undefined;
    cancelRetry.current = undefined;
    setHostErrorShown(false);
    if (retryTimer !== undefined) window.clearTimeout(retryTimer);
    directClient.current?.close();
    directClient.current = undefined;
    setBookmarkTransport(undefined);
    setSavedPromptsTransport(undefined);
    setStashTransport(undefined);
    delete window.cmuxAcpmuxActions;
    // No client is coming: a send waiting for one returns to its composer.
    pageClientLink.ended();
    notifyDraftActionsChanged();
  };
}

/// Why a record redrew the pane, for the replay bench's RENDERS table (perf only): snapshot
/// fields whose identity changed, plus row count and kinds for rows.
function redrawCause(before: AcpmuxSnapshot, after: AcpmuxSnapshot): string {
  const a = before as unknown as Record<string, unknown>;
  const b = after as unknown as Record<string, unknown>;
  const changedKeys: string[] = [];
  let rowsChanged = false;
  for (const key in a) {
    if (!Object.hasOwn(a, key) || Object.is(a[key], b[key])) continue;
    if (key === "rows") rowsChanged = true;
    else changedKeys.push(key);
  }
  for (const key in b) {
    if (!Object.hasOwn(b, key) || Object.hasOwn(a, key) || Object.is(a[key], b[key])) continue;
    if (key === "rows") rowsChanged = true;
    else changedKeys.push(key);
  }
  changedKeys.sort();
  const parts: string[] = [];
  for (let i = 0; i < changedKeys.length; i += 1) {
    const key = changedKeys[i]!;
    parts.push(key === "connection" ? `connection(${String(a[key])}>${String(b[key])})` : key);
  }
  if (rowsChanged) {
    const kinds = new Set<string>();
    let changed = 0;
    const n = Math.max(before.rows.length, after.rows.length);
    for (let i = 0; i < n; i++) {
      if (before.rows[i] === after.rows[i]) continue;
      changed++;
      kinds.add(after.rows[i]?.kind ?? "gone");
    }
    parts.push(
      `rows(${after.rows.length - before.rows.length >= 0 ? "+" : ""}${after.rows.length - before.rows.length},${changed > 3 ? "4+" : changed}:${[...kinds].sort().join("|")})`,
    );
  }
  return parts.join(",") || "none";
}
