import { sameJson } from "./sameJson";
import { subscribePageVisibilityWake } from "../../ui/pageVisibilityWake";
import { isPageHidden, startVisibleInterval } from "../../ui/visibleInterval";
import { loginTerminal } from "./loginTerminal";
import { watchLogin } from "./loginWatch";
import { agentKey } from "../shared/agentKey";
import { afterNextPaint } from "./afterNextPaint";
import { composerHealthHarness } from "./composerPickerEntries";
import { cloudStartGoes } from "./cloudStartJustGo.experiment";
import { useFold } from "./conversation/fold";
import { setKnownSessionRefHosts, setSessionRefResolver } from "./conversation/sessionRefs";
import { readUnread, subscribeUnread } from "./conversation/unreadState";
import { useHeightsSettledFor } from "./conversation/unsettledHeights";
import { PANE_PAINTED_MARK } from "./firstLoadWatch";
import { useStopThroughReconnect } from "./stopThroughReconnect";
import { useOpenedState } from "./transcript/openFade";
import { useSessionScopedState } from "./useSessionScopedState";
import { transcriptLoading } from "./transcript/transcriptLoading";
import React, {
  useCallback,
  useEffect,
  useEffectEvent,
  useLayoutEffect,
  useMemo,
  useReducer,
  useRef,
  useState,
  useSyncExternalStore,
} from "react";
import type { ReactNode } from "react";
import { useShareNudge } from "./share/shareNudgeModel";
import { paneTipHost } from "./featureTipsModel";
import { type CaptureMode, composerPlusSearchExtensions, PLUS_SEARCH_ACTIONS } from "./composerPlusRegistry";
import { takeCapture } from "./composer/screenCapture";
import { chatOnThisMac, chatPlace, chatMachine as chatMachineOf } from "./chatMachine";
import {
  CONNECT_ACTIONS,
  type ConnectKind,
  type OffloadKind,
  offloadReasonsOf,
  environmentReady,
} from "./environments";
import { machineHarnessVerdict, useMachineHarnessCheck, withMachineHarnesses } from "./machineHarnesses";
import { sayActionRefusal } from "./actionRefusal";
import { QueryClientProvider, useIsFetching, useQueryClient } from "@tanstack/react-query";
import {
  paneHeader,
  type AcpmuxPermission,
  type AcpmuxSecretAsk,
  type AcpmuxRow,
  type AcpmuxSnapshot,
  linkUp,
  SINCE_DIVIDER,
} from "./model";
import {
  lacksImageBytes,
  ownQueue,
  queuedAttachments,
  queuedMessageRows,
  useShownQueue,
} from "./conversation/queuedMessages";
import { pendingMessagesRow, searchablePendingRows, withWaitingRows } from "./conversation/pendingMessages";
import { type QueuedMessageActionsValue } from "./conversation/QueuedMessageCard";
import { AcpmuxDirectClient, type HarnessBlock, isTrustRefusal, type WarmedChat } from "./direct";
import { consumeInlineRestoredTail, restoredChatSession, watchRestoredTail } from "./restoredTail";
import { useHeldFork } from "./forkHold";
import { drawsCopy } from "./conversation/turnEndFold";
import {
  authBlocksSend,
  authText,
  composerAuthQuery,
  isAuthPreflightPending,
  sessionLogin,
  useRouteAuthSwitch,
  useSessionAuth,
} from "./sessionAuth";
import { hasNativeHost, postNative } from "./native";
import { reportToastAvoidance } from "./toastAvoidance";
import { OpenAppCard } from "./OpenAppCard";
import { afterLatestFooter } from "./afterLatestFooter";
import { setCloudPreviewContext, useCloudPreviewPorts } from "./cloudPreviewPorts";
import { useChatCloudEnvironment } from "./chatCloudEnvironment";
import { projectForCloudOptions, useChatCloudOptions } from "./cloudOptions/chatCloudOptions";
import { useDefaultCloudSize } from "./cloudOptions/defaultSize";
import { cachedCloudEnvironmentForStart, refreshCloudEnvironments } from "./cloudOptions/envQuick";
import { NativeError } from "./nativeError";
import { errorMessage, isStartCancelled, knownRefusalText, startErrorMessage } from "./transportErrors";
import { type PeerStartRefusal, peerStartRefused, standingPeerRefusal } from "./peerStartRefusal";
import { pageHostClient } from "./pageHost";
import { type NewTabChat, type NewTabHost, pickedNewTabApp } from "./newTabModel";
import type { NewTabScreenActions } from "./newtab/NewTabScreen";
import type { NewTabStartFailure } from "./newtab/StartFailure";
import { startFailureCause, startFailureCode } from "./startFailure";
import { HarnessesScreen } from "./lazyScreens";
import { PostOnboardingAgents } from "./newtab/PostOnboardingAgents";
import { ContextScreen } from "./lazyScreens";
import { contextAccess, contextSave } from "./context/contextAccess";
import { registerHarnessesPage } from "./harnesses/harnessesPage";
import {
  injectedNewTabContext,
  useEarlyNewTabContext,
  useLostSharedPart,
  NEW_TAB_ADOPT_EVENT,
  useNewTabAdoption,
  useNewTabPlaces,
  adoptionPlan,
  carriedAnchor,
  keepAdoptedTail,
  useSessionAdoption,
  type SessionAdoption,
} from "./newtab/adoption";
import { type SeedAdoption, useSeedAdoption } from "./newtab/seedAdoption";
import { sharesChatList, useSharedSessions } from "./newtab/chatStore";
import { storedProjectList, storeProjectList } from "./newtab/projectListStore";
import {
  heldPick,
  shownCloudStartPick,
  withDraftFolder,
  withCloudStartFolder,
  withCloudStartPick,
} from "./newtab/draftFolder";
import { clearCloudModePick, useCloudModePick } from "./cloudModePick";
import { refreshCloudLastPickForAdoption, useCloudLastPick } from "./cloudLastPick";
import { refreshLastPickForAdoption } from "./lastPick";
import { forgetNewChatMode, refreshNewChatModesForAdoption, useNewChatModes } from "./newChatMode";
import { cachedStartMode } from "./startMode";
import {
  cloudAgentPick,
  cloudPickShown,
  cloudStartPick,
  holdCloudAgentPick,
  rememberedCloudAgentPick,
  dropCloudAgentPickForAdoption,
  localPickForCloud,
  useCloudAgentPicked,
} from "./cloudAgentPick";
import { HELD_EFFORT_ID } from "./heldOptions";
import {
  askAppCloudPick,
  cloudPickChoices,
  rememberStartedProject,
  startedProjectChoices,
} from "./newtab/startedProject";
import { shownNewTabSessions, useWarmNewTabSessions } from "./newtab/warmSnapshot";
import { TaskGoalStrip } from "./TaskGoalStrip";
import { ApprovedPlanBand } from "./ApprovedPlanBand";
import { approvedPlanPlace } from "./approvedPlan.experiment";
import { CustomizeBar } from "./customizeBar/CustomizeBar";
import { customizeBarShows } from "./customizeBar/customizeBarShows";
import { customizeBarPlace } from "./customizeBar/customizeBar.experiment";
import { useCustomizeBar } from "./customizeBar/useCustomizeBar";
import { goalHatPlace } from "./goalHat.experiment";
import { jumpLatestPlace } from "./jumpPlace.experiment";
import { hatSide } from "./jumpPlace";
import { hatPillPlace } from "./hatPillPlace.experiment";
import { cloudV2CatalogCall, routeCloudCatalog } from "./cloudV2Catalog";
import { cloudV2GitHubCall } from "./cloudV2GitHub";
import { cloudV2MachinePick, cloudV2MachinesCall } from "./cloudV2Machines";
import {
  CLOUD_INFERENCE_OPTION,
  cloudInference,
  includedNeedsConsent,
  includedOffer,
  includedIsDefault,
  useCloudInference,
  useCloudInferenceKnown,
} from "./cloudV2Inference";
import { InferenceConsentHost } from "./InferenceConsentHost";
import { watchCloudV2Setup } from "./cloudV2SetupWatch";
import {
  CLOUD_V2_PREWARM_KEEP_MS,
  CloudV2Prewarm,
  cloudV2PrewarmValue,
  type CloudV2PrewarmTarget,
} from "./cloudV2Prewarm";
import { CloudV2TypeWake } from "./cloudV2TypeWake";
import { cloneFolderPickKept, githubFolder, isCloneFolder, routeGitHubPicker } from "./githubRepos";
import { setFolderUseTimes } from "./addedRepos";
import { useSendAfterCheckout } from "./sendAfterCheckout";
import type { HeldCloneDraft } from "./localCloneStart";
import { composerPlace } from "./composerPlace.experiment";
import { useSessionCommands } from "./newtab/useSessionCommands";
import { shownTemplate } from "./newtab/templates";
import {
  activeNewTabBoot,
  dismissNewTabBoot,
  markDocumentBecameChat,
  newTabBootOutlivesPage,
} from "./newtab/bootHandoff";
import { holdNewTabAttachments } from "./newtab/remoteAttachmentDraft";
import { startNewTabTransition } from "./newtab/startTransition";
import { useNewTabViewShown } from "./newtab/viewShown";
import { shouldShowNewTab } from "./newTabVisibility";
import { PendingPaneDraw } from "./paneSnapshotLane";
import {
  chatFolders,
  FolderRecency,
  pickedFolder,
  folderFields,
  isAgentHome,
  isInternalFolder,
  isTemporaryFolder,
  placeFields,
  projectLabel,
  SessionsBy,
  sessionTitle,
  type AcpmuxSessionEntry,
} from "./sessionList";
import { findSession } from "./sessionIndex";
import { useHeldChats, useSettledToasts } from "./settledToasts";
import {
  DRAFT_SETTLE_MS,
  useDraftActionsVersion,
  hasPendingDraftWrite,
  readDurableDraftState,
  readPersistedDraft,
  settlePendingDraftWrites,
  writePersistedDraft,
} from "./composerDraft";
import {
  createPaneQueryClient,
  harnessCatalogKey,
  rereadHarnesses,
  useHarnessCatalog,
  useHarnessesListed,
  type HarnessCatalogSource,
  useMachineHarnesses,
} from "./catalog";
import { usePickerCatalog } from "./modelCatalogHost";
import { workedProfiles } from "./modelCatalogData";
import { isDefaultChoice } from "./defaultChoice";
import { applySwitch, browserSwitchClock, HarnessSwitch } from "./harnessSwitch";
import { liveAsk } from "./liveAsk";
import { NewChatPrewarm, type PrewarmTarget } from "./newChatPrewarm";
import { harnessModeName, highestMode } from "./harnessModes";
import { cloudIdentityKept, type CloudIdentityView, sameNewChat } from "./cloudRun";
import { useComposerKeyboard } from "./composerFocus";
import { type AutomationCompose } from "./automation";
import { acpmuxPerf } from "./perf";
import { type PerfSend } from "./perfReporter";
import type { ReadInspectorHistory } from "./InspectorTiming";
import { startFromContext } from "./newtab/startHint";
import { sameValue, useSameValue } from "./session-info/sameValue";
import { setStreamingRowBlocked } from "./streamingRow";
import { liveToolOutput } from "./liveToolOutput";
import { liveThought } from "./liveThought";
import { remoteComposer } from "./remoteEditing";
import { type ComposerHandle, type ComposerRelay, type ComposerWake } from "./Composer";
import { noteStartRefused, takeExternalInto } from "./composer/externalAttach";
import {
  FolderContinuation,
  folderContinuationRequest,
  readOnlyContinuationRequest,
  readOnlyHarness,
} from "./folderContinuation";
import type { BrowseRequest } from "./browseProject";
import { cloudRepositoryPick, cloudV2ChipFolder } from "./sourcePickerModel";
import { noteHandedBack, onHandedBackRecorded, wasRecorded } from "./handedBack";
import {
  handBackQuotes,
  QueueReturns,
  quoteIntoComposer,
  replayHeldForComposer,
  restoreComposerDraft,
} from "./composerRestore";
import {
  linkAttachment,
  linkItems,
  type ComposerAttachment,
  type DroppedKind,
  recordingAttachment,
  recordingLeftOutNotice,
  remoteRecordingAttachment,
} from "./attachments";
import { keptChips } from "./composer/keptAttachments";
import { chatAccessGrants } from "./header/grantsMenu";
import { SIGN_IN_REQUIRED } from "./startRefusal";
import { type EmptyStateProjects } from "./EmptyState";
import { isNewChat, projectName } from "./emptyStateModel";
import type { TourTask } from "./repoTour/tourModel";
import { useCloudChatRecovery } from "./useCloudChatRecovery";
import { cloudChatAsleep, cloudSleepingMachine, cloudWakeAsksAgain } from "./cloudSleep";
import { useMachineLink } from "./machineLink";
import { cloudChatRecoveryActive, cloudChatUnavailable, type CloudChatIdentity } from "./cloudChatRecovery";
import { cloudSendWakes, cloudTypingWakes, cloudWakeStillPaused, type CloudWakeState } from "./cloudWake";
import { type PastTurn } from "./pastChatModel";
import type { Project } from "./ProjectChooser";
import { byRecentUse, parseProjectRepos } from "./projectRepos";
import { lastChange, turnFiles, turnPathsOnly, turnRows, type PathRef, type TurnFile } from "./diff";
import { opensTurn } from "./turnStart";
import { TrustAsk } from "./TrustAsk";
import { trustedLabel } from "./trustAskModel";
import { ElevationCard } from "./ElevationCard";
import { SecretCard } from "./SecretCard";
import { ToolCards } from "./toolCards/ToolCards";
import { type UploadCancelled, type UploadProgressReport, uploadToMachine } from "./cloudUploads";
import { droppedPaths } from "./composer/intakeFiles";
import { pushedDropPaths, pushedPastePaths, uploadDropped } from "./composer/dropPush";
import { useToolCards } from "./toolCards/toolCardStore";
import { useComputerUsePreview, useComputerUsePreviewRoom } from "./computerUse/computerUsePreview";
import {
  computerUseGate,
  computerUseHold,
  computerUseHoldText,
  computerUseState,
  holdOpensSetup,
  useComputerUseState,
  type ComputerUsePlace,
} from "./computerUse/computerUseState";
import { toolSlashCommands } from "./toolMentions";
import { askOnSingleCard, cardTakesShortcuts, heldOnCard } from "./permissionKeys";
import { agentName, chatAgentName } from "./agents";
import { startFailureClearsByItself } from "./startFailure";
import { useAutoRetry } from "./autoRetry";
import { translate, usePaneLanguage, useT } from "./i18n";
import { chatCloudMachine, createStopWaiter } from "./cloudMachineMenu";
import {
  refreshCloudMachines,
  routeCloudMachines,
  useCloudMachines,
  useCloudSignedIn,
  type CloudMachine,
} from "./cloudMachines";
import {
  AUTO_LOOK,
  autoAddingMachineLine,
  autoTargets,
  decideAuto,
  landingMove,
  takeCloudLanding,
  whenSendRefused,
  type AutoLanding,
} from "./autoWhereModel";
import { usePeerCloudMachine } from "./peerCloudMachine";
import { inThisVisit, trustQuestionDrawn, useFolderTrustAsk, visitOf } from "./useFolderTrustAsk";
import {
  movedOn,
  sentIn as sentInHeld,
  useTrustHeldPrompts,
  wakingStartingSends,
  whereHeldGoes,
  type TrustHeldPrompt,
} from "./trustHeld";
import { type SendGesture } from "./heldPrompt";
import {
  StartingSends,
  type StartingSend,
  startingQueueEntry,
  queuedStartingSends,
  withStartingPrompt,
  withWakingPrompts,
  startingIn,
} from "./startingSends";
import { FILE_SEARCH_LIMIT, type FileSearchSource } from "./fileSearchModel";
import { SummaryCard } from "./summary/SummaryCard";
import { transcriptBackground, type TranscriptBackground } from "./summary/sessionSummary";
import { openSourceFile } from "./session-info/sourcesSectionModel";
import { openSessionInfoUrl } from "./session-info/sessionInfoLinks";
import { useSessionInfo } from "./session-info/useSessionInfo";
import { useSessionInfoCloud } from "./hybrid/useSessionInfoCloud";
import {
  type BackgroundCommand,
  backgroundCommands,
  backgroundSection,
  type ProcessSource,
  useProcessRegistry,
  backgroundRowCount,
} from "./session-info/processes";
import {
  type SessionInfoSectionId,
  setSessionInfoOpen as setSessionInfoPanelOpen,
  setSessionInfoSection,
  useSessionInfoOpen,
  sessionInfoPaneKey,
} from "./session-info/sessionInfoState";
import { chatProcessesHere, openCommand, opensProcessTerminal } from "./processTerminal";
import {
  descendants,
  subagentChangesFolder,
  subagentProcesses,
  subagentSummary,
  withChatEnds,
  type SubagentScope,
  callIds,
} from "./session-info/subagentScope";
import { pendingToolCalls, waitingSubagents } from "./summary/subagentStatusListModel";
import { SubagentTray } from "./lazyScreens";
import { tuckTray } from "./subagents/trayPullTabModel";
import { agentProgressSource } from "./subagents/agentProgressSource";
import { AgentProgressContext, AgentProgressStore } from "./subagents/agentProgressStore";
import {
  BACKGROUND_PANE,
  type BackgroundPanel,
  backgroundPanelFor,
  isBackgroundPane,
  openBackgroundPane,
} from "./backgroundTasks/backgroundPane";
import {
  OpenBackgroundTasks,
  requestBackgroundFocus,
  syncBackgroundFocus,
  useBackgroundFocus,
  type BackgroundTaskTarget,
} from "./backgroundTasks/openBackgroundTasks";
import { backgroundGroups, type TaskCache } from "./backgroundTasks/backgroundTasks";
import { splitSilentTurns, type SilentTurn } from "./conversation/silentTurns";
import { useListedSubagents } from "./backgroundTasks/useListedSubagents";
import { settleTrayExit } from "./subagents/trayMotionModel";
import { useStopPresence } from "./composer/turnPresence";
import { configureWorkflowCardOpen, configureWorkflowCardSideTab } from "./summary/workflowCardModel";
import {
  chatHatShows,
  type DoneLineCache,
  finishedTrayItems,
  type TrayItem,
  trayItemKey,
  trayItems,
  withSubagentLines,
  endedInFailure,
} from "./subagents/runningTray";
import { lingeringTrayItems, trayItemEnd, useTrayLinger, TRAY_LINGER_MS } from "./subagents/trayLinger";
import { useSubagentTrayPlacement } from "./subagents/subagentTrayPlacement";
import { AnnotationLayer } from "./annotations/AnnotationLayer";
import { setQuoteReplySink } from "./conversation/selectionReplyModel";
import { agentTone, agentTones, pinAgentTone } from "./subagents/agentTones";
import { useSummaryCard, useSummaryColumn } from "./summary/cardState";
import { chatHasSummaryContent } from "./summary/summaryContent";
import { createWorkflowAdapter, workflowDetailRequest } from "./summary/foldWorkflows";
import { workflowPaneId, workflowPaneRequest, type SubagentTranscriptRequest } from "./summary/workflowTranscript";
import {
  shouldPullSubagentTranscript,
  useSubagentTranscript,
  useWorkflowTranscript,
} from "./summary/useWorkflowTranscript";
import { SubagentViewCorner } from "./subagents/SubagentViewCorner";
import { releaseReaderScroll, useHeldWhileScrolling } from "./summary/heldWhileScrolling";
import type { WorkflowAgent, WorkflowSummary } from "./summary/workflow";
import {
  backToOpeningChat,
  showSubagent as showSubagentIn,
  revealedSubagent,
  subagentTabTitle,
  paneHeading,
  useAutoOpenSubagents,
  useOpenNewSubagents,
  subagentRowMark,
} from "./subagents/subagentPanes";
import { shownSubagentFacts, useShownSubagent } from "./subagents/subagentShown";
import { turnCounts } from "./changes/turnCheckpoint";
import { TurnCountsContext, type TurnCountsFor } from "./changes/TurnCountsContext";
import { shotTurnId, TurnShotCache, type TurnShotsReader } from "./turnChanges/turnShots";
import { SessionEditsAndShots } from "./turnChanges/TurnShotsPair";
import { setCustomizeRunner } from "./conversation/customizeRun";
import { FramesDock } from "./liveFrames/FramesDock";
import { framesPaneKey } from "./liveFrames/dockState";
import { TurnFramesCache } from "./liveFrames/framesCache";
import type { TurnFramesReader } from "./liveFrames/turnFrames";
import { useTurnCheckpoints } from "./changes/useTurnCheckpoints";
import { latestTurnCheckpointPair, readTurnFromRows } from "./changes/turnCheckpointSource";
import { useComposerSettings } from "./composerSettings";
import { restoredDecisions, type HunkDecision, type HunkReview } from "./changes/hunkReview";
import { useDictation, type DictationField } from "./dictation";
import { DictationMic } from "./DictationMic";
import { useComposerView } from "./composer/composerView";
import type { MarkdownFieldHandle } from "./MarkdownField";
import { agentNames, agentViews } from "./conversation/agentNames";
import { loadEditDiffHunks } from "./conversation/editDiffModel";
import { loadHighlightedCode } from "./conversation/codeBlockModel";
import { BackgroundTaskOutputContext, type BackgroundTaskOutputReader } from "./conversation/backgroundTaskOutput";
import { SessionCwdContext, sessionEdits, type SessionEdits, setSessionBranch } from "./turnChanges/sessionRows";
import { startedNames, SubsessionNamesProvider, type StartedNames } from "./conversation/startedNames";
import {
  headerChangesInPlace,
  repositoryRoot,
  viewChangesBeside,
  viewChangesFiles,
  viewChangesPatch,
  viewChangesTurn,
} from "./turnChanges/viewChanges";
import { type SendPromptAgainState } from "./conversation/sendPromptAgain";
import { interruptedResumeTarget, type InterruptedResumeState } from "./conversation/resumeInterrupted";
import {
  TurnActionsContext,
  chatLoginCommand,
  compactThrough,
  failureRouteForTurn,
  offersCompact,
  answerThrough,
  type TurnActions,
} from "./conversation/turnActions";
import {
  RunInBackgroundContext,
  backgroundsWork,
  foregroundCalls,
  useBackgroundKey,
} from "./conversation/runInBackground";
import { SkillWordsContext, useSkillWords } from "./conversation/skillWords";
import { TranscriptChief } from "./conversation/sentFrom";
import { trackEditableTurns, type EditableTurns, trackPromptTurns, type PromptTurns } from "./conversation/editPrompt";
import { isFindRow, type ChatFind } from "./conversation/chatFind";
import { revealedSaid, saidRows, type SaidReveal } from "./conversation/saidReveal";
import { ChatFindScope } from "./conversation/ChatFindScope";
import {
  NO_MESSAGE_BREAKS,
  messageRevealTarget,
  openViewTurnFold,
  toggleTurnFold,
  toggleViewTurnFold,
  hiddenRowFolds,
  type TurnView,
  waitingAsks,
  closeTurnRuns,
  turnInsideIds,
} from "./conversation/turns";
import { PendingAsks, useLeavingAsks } from "./conversation/PendingAsks";
import { forgetInsideTurn, KeepThoughtsContext } from "./conversation/transcriptDisclosureModel";
import {
  answerState,
  bottomAsks,
  claimAnswer,
  dismissAsk,
  dismissedAsks,
  setAnswerState,
  shownAsks,
  answeredAsks,
  givenAnswer,
  subscribeAnswers,
  withAnswered,
} from "./conversation/waitingAskStore";
import { turnPreviewUrl, turnServedUrl } from "./conversation/previewUrl";
import { canFork, forksAnyTurn, forkRefusal, latestForkSeq, canForkTurn } from "./conversation/messageMenu";
import { callChipHost, tryChipHost } from "./chips/host";
import { type SaveDocument } from "./conversation/ArtifactPanel";
import { useArtifactCoversPane } from "./conversation/artifactPanelModel";
import { pullRequestRef } from "./chips/pullRequestCardModel";
import { ArtifactContext, type Artifact } from "./conversation/artifactPreview";
import { artifactVersionsForSession, visibleArtifact, type OpenedArtifact } from "./conversation/artifactPin";
import { writtenArtifactVersions } from "./conversation/writtenArtifactsModel";
import { artifactVersions, finishedReplyDocuments } from "./conversation/artifactVersions";
import { artifactLiveSource, mergeArtifactVersions } from "./conversation/artifactLive";
import { RenderPages, renderPages, renderVersions } from "./conversation/renderCall";
import { RenderActionContext, type RenderActionPayload } from "./conversation/renderFrame";
import { ShortcutsContext, type ShortcutLabels } from "./shortcuts";
import { revealedAsk, runRevealedAsk } from "./needsYou/askReveal";
import {
  notifyRevealRowsChanged,
  openAppLink,
  revealedMessage,
  revealMessageWhenShown,
  revealTurnWhenShown,
  settingsLink,
} from "./links";
import { useNeedsYou } from "./needsYou/useNeedsYou";
import type { ChatImage } from "./conversation/chatImages";
import { viewerImages } from "./summary/chatGallery";
import { ImageViewer } from "./conversation/ImageViewer";
import { ImageViewerContext } from "./conversation/imageViewerContext";
import { noteTranscriptFollowing, useStreamAppendDeclaration } from "./devMotionAudit";
import { HEADER_ACTIONS, filesFolder, type ChatMenuItem } from "./header/chatHeaderToolsModel";
import { headerBreadcrumb, setHeaderState, setPagePlace, useHeaderState } from "./header/headerState";
import { useTabRow, useTabRowRoot, useTabRowTools } from "./header/tabRow";
import { useHasLivePresence } from "./multiplayer/useLivePresence";
import {
  draftMessage as subagentDraftMessage,
  keepSubagentDraft,
  restoreSubagentDraft,
  sendingSubagentDraft,
  subagentDraft,
  subscribeSubagentDraft,
} from "./subagents/subagentDrafts";
import { afterFailedSend } from "./subagents/subagentComposerModel";
import {
  subagentRelayPrompt,
  subagentRelaySteers,
  subagentTarget,
  workflowAgentTarget,
} from "./subagents/subagentMessage";
import { SubagentForkChips, type SubagentForkTarget } from "./subagents/SubagentForkChips";
import { openInOwnTab } from "./conversation/openFork";
import { subagentChipFacts } from "./subagents/subagentForkChipsModel";
import { sessionModels } from "./modelCatalog";
import { subagentForkChipsLook } from "./subagents/subagentForkChips.experiment";
import { useExperimentArm } from "../../experiments/useExperimentArm";
import { useShellCardHeaderHeight } from "./header/shellCard";
import { runsUnderTabRow, type UnderHeaderLines } from "./header/underHeader";
import { AutoSessionBanner } from "./autoSession/AutoSessionBanner";
import { autoUnderHeader } from "./autoSession/autoSession";
import type { LocalCommand } from "./localCommands";
import {
  composerAgentLocal,
  cloudFolderGrants,
  CLOUD_FOLDER_GRANT_WAIT_MS,
  cloudStartFolder,
  cloudStartTeam,
  makeCloudSignInRetry,
  cloudStartKeys as makeCloudStartKeys,
  type CloudStart,
  type CloudStartAnswer,
  cloudSendAfterCheck,
  pageOnOtherMachine,
  pickOnlyNewChat,
} from "./cloudRun";
import { promptBeforeTyped, type CloudStartDraft } from "./cloudStartCarry";
import {
  cloudChatNotShown,
  cloudStartClockFor,
  cloudStartClockKept,
  cloudStartOpenedSettled,
  cloudStartWaitsForFirstPage,
  watchCloudChatShow,
  withCloudStartClock,
  type CloudStartClock,
} from "./cloudStartOpened";
import { folderRunLocation, newChatRunLocation, defaultFolderFor, runLocationPeer } from "./runLocationDefault";
import {
  lastNewChatPlace,
  pickedRunLocation,
  pickedStartMachine,
  placeOfRunMode,
  rememberNewChatPlace,
} from "./lastNewChatPlace";
import {
  cloudStartBegun,
  cloudStartPushed,
  cloudStartStalled,
  heldCloudSetup,
  watchCloudStartStall,
  type CloudStartProgress,
} from "./cloudStartProgress";
import { createCloudPlanSubscribe } from "./cloudPlanSubscribe";
import { type CloudSignInWait } from "./cloudSignIn";
import { retryWithSetUpPick, type CloudSetupAction, type CloudSetupNeed } from "./cloudSetup";
import { ClaudeConnectContext, openClaudeCloudSettings, setupConnect } from "./claudeConnect";
import {
  CLOUD_V2_HARNESS,
  cloudV2Agent,
  cloudV2Model,
  cloudV2On,
  cloudV2Start,
  cloudV2StartHeld,
  cloudV2StartPush,
  cloudV2Icon,
  cloudV2Sessions,
  cloudV2Summary,
  cloudV2BrowserOpen,
  type CloudV2Meta,
  cloudV2Terminal,
  CLOUD_V2_TOOL_COMMANDS,
  cloudV2TerminalOpen,
  isCloudV2Chat,
} from "./cloudV2";
import {
  cloudV2LocalHarness,
  cloudV2RefusalCarded,
  cloudV2RefusedCard,
  cloudV2ConsentAgreed,
  cloudV2ConsentCard,
  cloudV2ConsentDeclined,
  cloudV2RefusedConnected,
  cloudV2SetupAwaited,
  cloudV2SetupConnected,
  cloudV2RefusedKey,
  cloudV2StartRefused,
  cloudV2TurnRefusal,
} from "./cloudV2StartRefused";
import {
  CLOUD_V2_OPTION,
  cloudV2Meta,
  cloudV2MoveGrant,
  cloudV2Offload,
  cloudV2SetPolicy,
  splitCloudV2Options,
  type CloudV2MovePort,
} from "./cloudV2Moves";
import { setCloudV2Chat, setCloudV2Move, setCloudV2Mover } from "./cloudV2Place";
import { type QuickActionMode } from "./header/quickActions";
import {
  useAutoCloudLab,
  useChangesPillOn,
  useChatDisplay,
  useChatMinimap,
  useEnvironmentCardOn,
  useFeatureTipsOn,
  useHeaderBreadcrumb,
  useOwnHarnessUpdatesOnly,
  useSubagentOf,
  useTrayHandle,
  useTrayTucked,
  useUnreadBannerMode,
} from "./chatDisplay";
import { ChangesPill, EnvironmentCard } from "./session-info/EnvironmentCard";
import { environmentCardFits, useCardBranch, usePaneWidth } from "./session-info/environmentCardModel";
import { useChangeCounts } from "./session-info/changeCounts";
import { usePullRequestAction } from "../../diff-viewer/PullRequestAction";
import { useChatDetail, useVerboseToggleCommand } from "./conversation/chatDetailChoice";
import { presentationOfDetail, showsHooks, showsThoughts, transcriptViewOfDetail } from "./chatDetail";
import { withHookRuns } from "./conversation/hookRun";
import { PresentationContext } from "./conversation/presentationContextModel";
import { thinkingVerbsFor, ThinkingVerbsContext } from "./conversation/thinkingVerbs";
import { useStatusVerbConfig } from "./statusVerbs";
import { mergeInboxNotices } from "./conversation/inboxNotice";
import {
  agentLoginSupported,
  cloudAgentLogin,
  type CloudSignIn,
  localAgentLogin,
  localApiKeyLogin,
  SIGN_IN_ON_MACHINE,
} from "./cloudAgentLogin";
import { cloudGitHubSignIn } from "./cloudGitHubSignIn";
import { archiveRow, markUnreadRow } from "./header/archiveRow";
import { archiveClosesTab, deleteClosesTab } from "./header/archiveClose";
import { avatarRows } from "./header/avatarRow";
import { removeAgentAvatar, setAgentAvatar, useAgentAvatar } from "./agentAvatar";
import { instructionsRow, projectFilesRow } from "./header/instructionsRow";
import { sideChatPlace, sideChatRefusal, sideChatRow } from "./header/sideChatRow";
import { isCurrentMenuCommand, parseMenuCommand } from "./header/menuCommands";
import { errorRecovery, lastFailedTurn } from "./conversation/errorRecovery";
import { type WorkingCounts, WorkingCountsContext } from "./conversation/workingForModel";
import { setAgentSignatureSource } from "./conversation/agentSignatureModel";
import { type PreviewChips, PreviewChipsContext, previewsOf } from "./conversation/previewChipModel";
import {
  type RunElsewhere,
  RunElsewhereContext,
  type RunOutput,
  type RunPlan,
  RunElsewhereStore,
  useRunElsewhereOn,
} from "./conversation/runElsewhereModel";
import { NewestSteerContext, SteerChatContext } from "./conversation/pendingSteerModel";
import { CapacityWaitContext } from "./capacityWait";
import { chatWaitsOn, WaitingOnContext } from "./conversation/waitingOn";
import {
  LiveLinkProgressContext,
  LiveReconnectingContext,
  useLiveReconnectingLabel,
} from "./conversation/reconnectingLine";
import { CloudAgentStartContext } from "./conversation/CloudAgentStartLine";
import type { TranscriptView } from "./conversation/transcriptView";
import { isWorkedFold, NO_FOLD_TOGGLES, viewFolds, type Folds } from "./conversation/viewFolds";
import { FOLD_AWAY_RESET_MS, foldsAfterTimeAway, type PaneFolds } from "./conversation/wakeFolds";
import { type ClosedTurn, TurnEndWatch } from "./conversation/turnEndClose";
import { type HarnessHealth, type UpdateOffer, UpdateOfferContext } from "./harnessHealthNoticeModel";
import { HarnessUpdatesContext, useHarnessUpdateList } from "./harnessUpdateList";
import { Notice, NoticeSlot } from "./NoticeSlot";
import { createPaneToasts, paneNotices, postNativePaneToast } from "./paneToasts";
import { turnPhase } from "./turnPhase";
import { type ForumRule, forumRules } from "./rulesNoticeModel";
import {
  type SignIn,
  SignInContext,
  boundFamilyRoutes,
  harnessAuthStates,
  isHarnessUnsigned,
  listedHarnessesKey,
  shortUnsignedBrand,
  signedOutHarnesses,
} from "./signIn";
import { ACCESS_ACTIONS, type AccessOffer } from "./accessOffer";
import { type ChatAccounts, ChatAccountsContext, readChatAccounts } from "./chatAccounts";
import { buildPeerChatAccounts, canSwitchPeerChatAccounts } from "./peerAccountSwitch";
import { ModelSwitchCatalog } from "./modelSwitch";
import { localAccountSignIn, openAccountLogin } from "./localAccountSignIn";
import { ForkPendingLine } from "./ForkPendingLine";
import { HostError, HostLineSlot, HostRecoveringLine, HostUnavailableLine } from "./HostError";
import { hostLineText, peerLinkFailure } from "./hostLine";
import {
  AcpmuxRestartGate,
  type HostRestoring,
  hostRefusedTooLarge,
  hostSelfRetrying,
  readHostRestoring,
} from "./hostRetry";
import { newTabPaintReady, pageShowsWhatItIs } from "./firstPaint";
import { ShellRuns } from "./shell/shellRuns";
import { answerBlock, restartOwner, restartReaches } from "./subagents/restart";
import { bridgedWatch } from "./watchBannerModel";
import { type SubagentRows, runningGroups, subagentFooter, subagentsIn } from "./subagents/subagentRows";
import { foldOwnLog, subagentPaneView, useOwnLog, needsOwnLog, type OwnLogRecord } from "./subagents/subagentOwnLog";
import { keptPaneSubagent, paneSubagentShowsUnder } from "./subagents/subagentPaneKeep";
import { lastReply as lastSubagentReply, SubagentReplyContext } from "./subagents/wholeReport";
import { knownMark } from "../shared/AgentMark";
import { useSenderIconLook } from "./subagents/senderIconLook";
import {
  SubagentHarnessContext,
  SubagentNavContext,
  SubagentPaneContext,
  SubagentClockContext,
  SubagentStopContext,
  SubagentViewsContext,
  running,
} from "./subagents/subagentGroupModel";
import { useEscapeClosesSubagent } from "./subagents/subagentEscape";
import { endedEditRow, markRows, type RowMarks } from "./rowMarks";
import { ShellActionsContext, type ShellActions } from "./shell/shellRowModel";
import { useBackgroundNotice } from "./conversation/backgroundNotice";
import { type InstructionsFailure } from "./header/InstructionsNotice";
import { showsFolderChoice } from "./folderChoiceModel";
import { ownMachineFolders, type ExtraFolderDraft } from "./extraFolders";
import { type FolderAsk, confirmFolder, newChatInWorktree, newWorktree, pickFolder } from "./startFolderModel";
import { useSyncedRef } from "../../diff-viewer/useSyncedRef";
import { useWorktreeSetupStart } from "./worktreeSetupModel";
import { NewTabFolderAsk } from "./NewTabFolderAsk";
import { chiefOf, isTakenOver, managedBy, managerDrivingUntil, takeOverManaged } from "./managedBy";
import { handoffStrings } from "./handoff/strings";
import { useExtensionCommands, withExtensionCommands, withToolCommands } from "./composer/extensionCommands";
import {
  CmuxCommandRefused,
  continueTargets,
  mergedCommands,
  type CmuxCommand,
  type CmuxCommandResult,
} from "./cmuxCommands";
import { handleCmuxCommand as runCmuxCommand } from "./pane/cmuxCommands";
import { chatMenuItems } from "./pane/chatMenu";
import { newChatRunsElsewhere } from "./customizeCommand";
import { dropHandedCloudStart, handCloudStart, handoffStore } from "./commandPlace";
import { canContinueIn, reviewingHandoff } from "./handoff/continueIn";
import { importedPrompt, parseImportedSession } from "./importSession";
import { useCheckpoints } from "./checkpoints/controller";
import { PermissionPanel } from "./permissions/Panel";
import { groupAskedCalls, groupsHoldStack } from "./permissions/askRows";
import { usePermissionUpkeep } from "./permissions/upkeep";
import { shapeThoughts, withTurnEndKept } from "./conversation/thoughts";
import { TurnEndKeep, withoutTurnEndHidden } from "./conversation/turnEndKeep";
import { checkpointStrings } from "./checkpoints/strings";
import { QUICK_MESSAGES, useEscapeToDismiss, type PaneSurface } from "./paneSurface";
import { QuickSurface } from "./QuickSurface";
import { chiefDock } from "./chiefDock.experiment";
import { contextAttachment, floatingStatus, type QuickFloating } from "./floatingChatModel";
import { setFloatingState, useFloatingState } from "./floatingState";
import { FailedSendsContext, type FailedSends } from "./conversation/promptDeliveryModel";
import { failedRuns, type FailedRun } from "./sendFailure";
import { clientWaiter, lostPrompt, resentAfterLoss } from "./lostPrompt";
import { sessionReplay } from "./replay/replay.experiment";
import { readSteerLog, type SteerAct } from "./steerQueue/log";
import { isSteerQueueToggleKey } from "./steerQueue/model";
import { SteerQueueReader } from "./sessionReaders";
import { type SteerActions } from "./steerQueue/SteerQueue";
import { steerQueueExperiment } from "./steerQueue/steerQueue.experiment";
import { statusIslandExperiment } from "./statusIsland/statusIsland.experiment";
import { useStatusIsland } from "./statusIsland/useStatusIsland";
import { BtwNotes } from "./aside/btwNotes";
import { supportsBtwGuest } from "./btwCapability";
import { OfferDefaultsContext, offerDefaults } from "./offer/offerChoice";
import { queueingOn, setQueueing } from "./queueing";
import { NO_MENTIONS, StartedMentionsContext, type StartedMentions } from "./started/startedSessionCardModel";
import {
  buildHelperLinks,
  descendantSessions,
  findSessionByConversationId,
  helperLinksKey,
  type HelperLinkIndex,
} from "./conversation/helperLinks";
import { type SessionHover, SessionHoverContext } from "./started/sessionHoverCardModel";
import { SessionHoverStore, startedMentionsKey, withSessionIds } from "./started/sessionHover";
import { pageChatStore, setPageChats } from "./chips/cmuxLinkResolve";
import { SubsessionStore, type Subsessions, subsessionRows } from "./subagents/subsessions";
import {
  type StartedCache,
  type StartedSession,
  offerChildren,
  spawnedSessions,
  sessionMentions,
  startedCardsShown,
  startedSessions,
} from "./started/startedSessions";
import { experimentArm } from "../../experiments/experiment";
import { usePaneView } from "./paneViewStore";
import { useExperimentSwitch } from "../../experiments/switches";
import { useReleaseFlag } from "../../experiments/releaseFlags";
import { afterSwapRestored } from "../../pages/shared/swapHandoff";
import { holdWebSwap } from "../../pages/shared/webSwap";
import { useWebSwapHold } from "../../pages/shared/useWebSwapHold";
import {
  SandboxTab,
  newTabRunModeRows,
  type AutoRow,
  sandboxAgent,
  sandboxPageRefusal,
  sandboxRetryable,
  type RunMode,
} from "./sandboxRun";
import { cloudChatHintDue, cloudChatHintShown, useCloudChatHint, useCloudChatHintClaim } from "./cloudChatHintModel";
import { includedZdrHintTimes, useIncludedZdrHintClosed } from "./includedZdrHintModel";
import { withCloudMachineSummary } from "./cloudSummary";
import { callNative } from "./callNative";
import { nativeUnsentPrompts } from "./unsentPrompts";
import { OfflineSends, lostToLink, untilLinked, withOfflineSends, type OfflineSend } from "./offlineSends";
import { evacuateActions } from "./place/usePlace";
import { awaitsProjectPreview, takeProjectPreview } from "./newtab/newProject";
import {
  chatSnapshotAnswered,
  copyShowsRunningTurn,
  noteDraftWaitEnd,
  promptMatchesChatSnapshot,
  removeChatSnapshot,
  showsChatSnapshot,
  swapChatSnapshot,
  watchChatSnapshot,
} from "./chatSnapshot/live";
import { SNAPSHOT_TRANSIENT_ATTRIBUTE } from "./chatSnapshot/shared";
import { snapshotDraft } from "./chatSnapshot/restoredDraft";
import { watchLaunchSettle } from "./launchSettle";
import { watchLaunchInputEcho } from "./launchInputEcho";
import { type NativeRegistry, type OpenDiff } from "./rows/rowProps";
import { editQueued, openOfferChat, openSenderChat } from "./rows/rowActions";
import { PermissionAsk } from "./rows/PermissionAsk";
import { ChildAsk } from "./subagents/ChildAsk";
import { childAsks } from "./subagents/childAsks";
import { hatQuestions, sameHatQuestions, type HatQuestion } from "./question/hatModel";
import { hatSeenKey, hatQuestionsShown, stackCardKeys } from "./question/hatSeen";

import { defaultRegistry } from "./rows/registry";
import { chatRowsState } from "./rows/chatSource";
import { ReadOnlyRecapRow } from "./rows/RecapRow";
import { filterPermissionRows } from "./conversation/filterPermissionRows";
import { oneRecap } from "./conversation/oneRecap";
import { dismissedRecapKeys, subscribeRecapDismissed } from "./conversation/recapDismissed";
import { ReadOnlyMemoryOfferRow } from "./rows/MemoryOfferRow";
import { ReadOnlyPresetApprovalRow } from "./rows/PresetApprovalRow";
import { MEMORY_OFFER } from "./conversation/memoryInbox";
import { PRESET_APPROVAL } from "./conversation/presetApproval";
import { type ScrollAnchor, VirtualTranscript } from "./VirtualTranscript";
import { NativeTranscript } from "./nativeTranscript/NativeTranscript";
import { layoutAhead } from "./transcriptKeptLayouts";
import { NO_ROWS, rowKind } from "./virtualTranscriptModel";
import { turnEndedBetween, cachedSnapshot } from "./snapshotCache";
import { shownChrome } from "./shownChrome";
import { newestTurnSummary, useFinishMoments } from "./finish/useFinishMoments";
import { useDraftWaitOver } from "./draftSettleHold";
import { focusRoute } from "../../ui/focusRoute";
import { paneSnapshotEffect } from "./pane/paneSnapshot";
import {
  createRowsStore,
  type RowsStore,
  sameList,
  sameShallowList,
  TranscriptRowsContext,
  useRowsValue,
} from "./pane/rowsStore";
const QUEUED_PROMPTS_ROW: AcpmuxRow = {
  id: "pane-queued-prompts",
  kind: "queuedPrompts",
  version: 0,
  at: 0,
};

export { VirtualTranscript } from "./VirtualTranscript";
export type { ScrollAnchor } from "./VirtualTranscript";
import "./pane/bridgeGlobals";
import {
  keptInChat,
  cancelTurn,
  removeQueued,
  reserveHeldPrompt,
  heldRefusals,
  heldRefusal,
  heldGoesAfterTrust,
  type SentFrom,
  type HeldSend,
  isPersonQueuedRow,
  answerHeld,
} from "./pane/sendHost";
import { keepLeftoverChips, takeLeftoverChips } from "./composer/leftoverChips";
import { stashTab } from "./composer/draftStash";
import { postTyping, newChatDraft, postNewChatDraft, keptAttachments } from "./pane/draftHost";
import { postScrollAnchor, fetchScrollAnchor, withRecord } from "./pane/scrollAnchorHost";
import {
  beginCloudSendWith,
  sendHeldForPlanWith,
  sendToCloudWith,
  type BeginCloudSend,
  type CloudPlanHeld,
  type CloudSendDeps,
  type SendToCloud,
} from "./pane/useCloudSend";
import { postOpenInWindow, quickChatName, postStartInBackground } from "./pane/quickHost";
import { knownHarnessHealth, knownGithubRepositories, trustSource } from "./pane/trustHost";
import { notifyHarnessHealthChanged, subscribeHarnessHealth } from "./harnessHealthStore";
import { rememberRepositories } from "../../githubReferences";
import { readFolderStatus, checkpointDiff } from "./pane/hostBindings";
import { letGoHeldWorked, shapeAhead, turnActionsFrom, turnRowsShownFrom } from "./pane/useTurnActions";
import { replyElsewhere } from "./homeInboxModel";
import { quoteInReply } from "./conversation/selectionReplyModel";
import { answerPrompt, askQuote } from "./conversation/nextStepAsk";
import { type HatQuestionActions } from "./question/HatQuestions";
import { reply as questionReply, replyParams, selection } from "./question/model";
export { NewTabComposerChips, ChatComposerChips } from "./pane/ComposerChips";
import { DefaultComposerChips } from "./pane/ComposerChips";
import { drawPaneComposer } from "./pane/PaneComposer";
import { drawPaneBody } from "./pane/PaneBody";
import { usePaneHeld } from "./pane/paneHeld";
import { preloadNewTabWhenIdle, useNewTabChunkDrawn } from "./newtab/newTabLoader";

/// The changes view is its own chunk (bd cx-z9kz0): it carries the diff and file-tree packages a New Tab page never shows.
/// It loads after first paint, with the transcript's code and edit cards (conversation/CodeBlock.tsx, conversation/EditDiff.tsx), so opening it waits on nothing.

/// A page action: the connected client's (chat actions run against acpmux), else the native host.

/** Saves a side panel document via `pane.saveFile`; a host without it, or a failed write, is unavailable (the panel copies instead). */
const saveDocumentNatively: SaveDocument = async (text, suggestedName, kind) => {
  try {
    return (await callNative<boolean>("pane.saveFile", {
      text,
      suggestedName,
      kind,
    })) === true
      ? "saved"
      : "cancelled";
  } catch {
    return "unavailable";
  }
};

/// The live composer watched by the draft-settle hold (draftSettleHold.ts): its prompt plus the attachments, queued prompts and picks restored after it.
const composerPromptRoot = (): Node | null => document.querySelector("#root .acpmux-composer");

/// `promise`'s value, or undefined if `until` (Date.now() time) passes first.
const settledBy = <T,>(promise: Promise<T>, until: number): Promise<T | undefined> =>
  Promise.race([promise, new Promise<undefined>((settled) => setTimeout(settled, Math.max(0, until - Date.now())))]);

/// The width the header's tools take in the pane's tab row, so the App narrows the tabs (header/tabRow.ts).
// `need`: the width less the row's accessories (header/tabRow.ts TAB_ROW_ACCESSORY), what decides whether the pane offers the row.
const reportTabRowTools = (width: number, need: number) =>
  void callNative("pane.tabRowTools", { width, need }).catch(() => undefined);
/// Longest the host's loading state waits for acpmux's attach of a handshake-named chat. Last resort: the page reports first paint once rows are in (`chatRead`) or the open failed. A shorter hold showed a busy daemon's chat as an empty page (Leo 2026-10-21: "I LOAD IN AND IT'S A BLACK SCREEN").
const CHAT_DRAW_HOLD_MS = 10_000;

/// The connection each trust-held prompt a dropped connection lost went on (`sendTrustHeldNow`); the hold waits for the host's resend on a later one (lostPrompt.ts `resentAfterLoss`).
const trustHeldLostOn = new WeakMap<object, AcpmuxDirectClient | undefined>();

/// How many turns back the header's Preview looks for a page.
const PREVIEW_TURNS = 8;
/// How long a reveal holds a run open while its row draws.
const REVEAL_HOLD_MS = 2_000;
/// The longest the header's tools wait unseen for the host's first snapshot (`headerToolsWait`): a host
/// that sends none still shows them.
const HEADER_TOOLS_WAIT_MS = 250;
/// An inbox notice's thread the person opened (`chat.inbox.thread`): its messages, oldest first.
// Agent links and `HOST/NAME` refs in replies resolve through the page's acpmux client.
setSessionRefResolver((query) => callNative<unknown>("chat.session.resolve", { query }));
const NO_STARTED: readonly StartedSession[] = [];
const NO_EXPANDED: ReadonlySet<string> = new Set();
const NO_CALLS: readonly string[] = [];
let lastPaneClient: AcpmuxSnapshot | undefined;
let lastWatched: Record<string, unknown> | undefined;

/// The session's edit rows for the edited-files card, read from the rows store below the pane root: the root read them, so every call after an edit drew the whole pane (273 of 871 pane renders in a replay window under load; bench replay-under-load RENDERS=1, `rows-value:edits`; goal renderer-main-busy). Now only the card's readers draw.
function SessionEditsFromRows({
  store,
  shown,
  client,
  shots,
  frames,
  children,
}: {
  store: RowsStore;
  shown: readonly AcpmuxRow[];
  client: readonly AcpmuxRow[];
  shots: TurnShotsReader | undefined;
  frames: TurnFramesReader | undefined;
  children: ReactNode;
}) {
  const last = useRef<SessionEdits | undefined>(undefined);
  const select = useCallback((rows: readonly AcpmuxRow[]) => {
    const edits = sessionEdits(rows, last.current);
    last.current = edits;
    return edits.edits;
  }, []);
  const edits = useRowsValue(store, select, Object.is, shown, client, "edits");
  return (
    <SessionEditsAndShots edits={edits} shots={shots} frames={frames}>
      {children}
    </SessionEditsAndShots>
  );
}
/// Same background shells and wakeups (summary/sessionSummary.ts `transcriptBackground`), compared per task: a call's record makes new task objects, and only a real change redraws the pane.
function sameTranscriptBackground(a: TranscriptBackground, b: TranscriptBackground): boolean {
  return a.scheduled === b.scheduled && sameShallowList(a.tasks, b.tasks);
}
const NO_SPAWNED: readonly AcpmuxSessionEntry[] = [];
const NO_SILENT: readonly SilentTurn[] = [];
const NO_HAT_QUESTIONS: readonly HatQuestion[] = [];

const sameItems = <T,>(a: readonly T[], b: readonly T[]) =>
  a.length === b.length && a.every((item, index) => item === b[index]);

/// Answers a secret card (`chat.secret`); the value goes to acpmux only.
/// A provided value's failure reaches the card (it keeps the secret); a decline stays quiet.
/// `keep`: "keep as key NAME"; acpmux also stores it as key `ask.name`.
const answerSecret = (ask: AcpmuxSecretAsk) => (value?: string, keep?: boolean) => {
  const sent = callNative("chat.secret", {
    secretId: ask.secretId,
    ...(value ? { value } : {}),
    ...(value && keep ? { keepAs: ask.name } : {}),
  });
  return value ? sent : sent.catch(() => undefined);
};

/// A peer's chat, reached over this Mac's acpmux (server/peer_forward.rs), as ComposerPickers' `onThisMac` reads it: its summary or listed row names the peer. The peer takes only a signed one-time Allow and a Deny from this Mac (mac_approvers.rs).
function chatOnPeer(snapshot: AcpmuxSnapshot): boolean {
  const summary = snapshot.summary;
  const listedPeer = summary?.sessionId ? findSession(snapshot.sessions, summary.sessionId)?.peer : undefined;
  return snapshot.origin === "peer" || !!summary?.peer || !!listedPeer;
}

/// Native label of the current mode when it is its family's highest (Claude Code's Bypass permissions, Codex's Full access), else nothing.
function fullAccessModeName(summary: AcpmuxSnapshot["summary"]): string | undefined {
  const current = summary?.modes?.currentModeId;
  if (!current || highestMode(summary?.family, summary?.harness)?.id !== current) return undefined;
  return harnessModeName(summary?.family, summary?.harness, current);
}

/// The host closes a New Tab page (`AgentPaneView.discardUnsentChat`).
export const NEW_TAB_CLOSE_EVENT = "acpmux-newtab-close";

/** Static preview boot state, not a production host handshake. The gallery still delivers the
 * snapshot through receive() after ready to initialize trust, harness and persistence state. */
/// A tagged ask's answer from the hat, as its transcript card sends one (NextStepCard.tsx): it claims
/// the answer and shares the card's state under the card's key, so the card and the hat never send it
/// twice, and one already on its way from the card is not sent again.
/// It goes as the card's does: a reply quoting the ask under `asker`'s name (nextStepAsk.ts `answerPrompt`).
function answerNextStep(question: HatQuestion, label: string, asker: string | undefined): Promise<unknown> {
  const key = question.answerKey;
  const text = answerPrompt(question.prompt, label, asker);
  if (!key) return answerThrough(callNative)(text);
  if (givenAnswer(answerState(key)) !== undefined) return Promise.resolve();
  claimAnswer(key, label);
  setAnswerState(key, { sending: label });
  return answerThrough(callNative)(text).then(
    () => setAnswerState(key, { sent: label }),
    (error: unknown) => {
      setAnswerState(key, { failed: true });
      throw error;
    },
  );
}

/// What the hat's buttons do (question/HatQuestions.tsx): the chat's own question is answered as its card does; a tagged ask as the person's reply, with its card's reach; a started chat's opens that chat, the only place it can be answered.
const hatActions = (
  focusComposer: () => void,
  reaches: (owner: string) => boolean,
  asker: () => string | undefined,
  dismiss: (question: HatQuestion) => void,
): HatQuestionActions => ({
  dismiss,
  answer: (question, answer) => {
    // A tagged ask's answer goes as its card's does: only to the chat it was read for (`restartReaches`), never the next during a switch's hold, and via `answerThrough`: a refused send rejects so the band takes input again; one acpmux already took counts as sent.
    if (question.source === "nextStep")
      return question.sessionId && reaches(question.sessionId)
        ? answerNextStep(question, answer.label, asker())
        : Promise.reject(new Error("unreachable"));
    const asked = question.question;
    const item = asked?.items[0];
    if (!asked || !item) return Promise.reject(new Error("unanswerable"));
    const sent = questionReply(asked, {
      selections: { [item.id]: selection([answer.id]) },
    });
    // A started chat's question is answered as its card would, sent by the host for the chat this pane doesn't show; a host that can't opens that chat (`replyElsewhere`).
    if (question.source === "child") return replyElsewhere(callNative, sent, () => openAsker(question));
    return callNative("chat.permission", replyParams(sent));
  },
  // A started chat's question in the person's own words: its Other, sent the same way.
  reply: (question, text) => {
    const asked = question.question;
    const item = asked?.items[0];
    if (question.source !== "child" || !asked || !item) return Promise.reject(new Error("unanswerable"));
    return replyElsewhere(callNative, questionReply(asked, { selections: { [item.id]: selection([], text) } }), () =>
      openAsker(question),
    );
  },
  // A tagged ask's typed answer is a reply too: the draft first takes the ask's quote, as Quote in Reply does.
  type: (question) => {
    if (question.source === "nextStep") quoteInReply(askQuote(question.prompt, asker()));
    focusComposer();
  },
  showCard: () => {
    const card = document.querySelector<HTMLElement>(".acpmux-asks-stack .acpmux-question");
    card?.scrollIntoView({ block: "nearest" });
    card?.querySelector<HTMLElement>("input, button")?.focus({ preventScroll: true });
  },
  open: openAsker,
});
/// Opens a started chat's question in its chat, beside this one (`chat.asks.open`).
function openAsker(question: HatQuestion) {
  if (question.sessionId) void callNative("chat.asks.open", { sessionId: question.sessionId }).catch(() => undefined);
}

export type InitialChat = {
  snapshot: AcpmuxSnapshot;
  machineName?: string;
  workflowLabs?: boolean;
  liveTree?: boolean;
};

/// Newest turn end among a settled view's fork points, if any.
function newestSettledForkSeq(settled: AcpmuxSnapshot["settled"]): number | undefined {
  if (!settled || settled.forkSeqs.length === 0) return undefined;
  return Math.max(...settled.forkSeqs);
}

export function AcpmuxApp({ initialChat }: { initialChat?: InitialChat } = {}) {
  const [queryClient] = useState(createPaneQueryClient);
  return (
    <QueryClientProvider client={queryClient}>
      <AcpmuxPane initialChat={initialChat} />
    </QueryClientProvider>
  );
}

/// No projects known (stable value, so memos keyed on it hold).
const NO_PROJECTS: Project[] = [];

/// Folders of a `project.list` answer (or the kept one), each with its repository (projectRepos.ts): pickers fold worktrees under it and name it by the repository.
function listedProjects(answer: { projects?: unknown; repos?: unknown } | undefined): Project[] {
  const repos = parseProjectRepos(answer?.repos);
  const paths = Array.isArray(answer?.projects) ? answer.projects : [];
  return paths
    .filter((cwd): cwd is string => typeof cwd === "string" && cwd.length > 0)
    .map((cwd): Project => {
      const repo = repos[cwd];
      return { cwd, label: projectName(cwd) ?? cwd, ...(repo ? { repo } : {}) };
    });
}

/// A chat view parked under a New Tab page (AcpmuxPane `parked`): laid out and drawn but unseen, over the page's area, taking no pointer. `opacity: 0` as well as `visibility: hidden`: a descendant with `visibility: visible` (composer fit labels, composerLocation.css) draws through a hidden parent; the parked composer's "Med" flickered at the bottom edge.
const PARKED_STYLE = {
  visibility: "hidden",
  opacity: 0,
  position: "absolute",
  inset: 0,
  pointerEvents: "none",
} as const satisfies React.CSSProperties;

/// A New Tab start the host refused, as the page's failure line says it (NewTabScreen's `failed`).
function newTabStartFailureOf(error: unknown, harness?: string): Omit<NewTabStartFailure, "retry"> {
  const code = startFailureCode(error);
  const cause = startFailureCause(error);
  return {
    ...(harness ? { harness } : {}),
    error: startErrorMessage(error) || translate("switch.unknownError"),
    ...(code ? { code } : {}),
    ...(cause ? { cause } : {}),
    local: true,
  };
}

/// The turn `watch` last saw end, the shown chat as this render reads it (turnEndClose.ts).
function closedTurnOf(
  watch: TurnEndWatch,
  session: string | undefined,
  working: boolean,
  rows: readonly AcpmuxRow[],
): ClosedTurn | undefined {
  return watch.see(session, working, rows);
}

/// The open folds once `closed`'s keys leave them, the first time the pane reads it (turnEndClose.ts).
function foldsWithoutTurn(
  watch: TurnEndWatch,
  closed: ClosedTurn | undefined,
  folds: ReadonlySet<string>,
): Set<string> | undefined {
  return watch.foldsWithout(closed, folds);
}

function AcpmuxPane({ initialChat }: { initialChat?: InitialChat }) {
  // This chat's pane view in a shared document (paneViewStore.ts); null on a page of its own.
  const paneView = usePaneView();
  // Debug measurement (acpmuxPerf): the pane's own render, before its children.
  const paneRenderStart = acpmuxPerf.enabled ? performance.now() : 0;
  acpmuxPerf.render("pane");
  const t = useT();
  const { scrollToBottomOnSend, newChatsIn, emptyChatComposerPosition } = useComposerSettings();
  const scrollToBottomOnSendRef = useRef(scrollToBottomOnSend);
  scrollToBottomOnSendRef.current = scrollToBottomOnSend;
  /// A new chat's Run as (hq#3367): Persistent is the usual chat; Sandboxed runs the first message once on a throwaway Cloud VM and shows its receipt (sandboxRun.ts SandboxTab). The host holds the tab's one Sandboxed send; a refused send's prompt returns to the composer or waits for it (`heldBack`).
  /// A Sandboxed refusal moved a draft into the chat composer: the chat view stays (a New Tab page would remount without it) until a chat starts here or the host hands the page another new chat.
  const [sandboxDraftMoved, setSandboxDraftMoved] = useState(false);

  const [sandbox] = useState(
    () =>
      new SandboxTab(callNative, (text) => {
        setSandboxDraftMoved(true);
        if (composerHandle.current) composerHandle.current.restore(text, []);
        else heldBack.current = [...(heldBack.current ?? []), { text, attachments: [] }];
      }),
  );
  useSyncExternalStore(sandbox.subscribe, sandbox.snapshot);
  /// Claude workflows (transcript card, Session Info, side tab) are on by default, not behind Labs: Leo asked (2026-10-24, "leo dynamic workflows ... idk how we
  /// wanna display but here"). A host `workflowLabs` push of false turns them off.
  const [workflowLabsEnabled, setWorkflowLabsEnabled] = useState(initialChat?.workflowLabs !== false);
  /// The first live-tree slice is opt-in from Settings > Advanced > Labs; the default pane is unchanged.
  const [liveTreeEnabled, setLiveTreeEnabled] = useState(initialChat?.liveTree === true);
  /// What a chat opened from another tab inherited (#16620); the composer starts with it.
  const [draft, setDraft] = useState<string | undefined>();
  /// Where this New Tab page's new chat starts, as the app knew it at load (AgentPaneNewTabStart): the first frame draws its project with no acpmux round trip.
  const [injectedStart] = useState(() => startFromContext(injectedNewTabContext()?.start));
  const [newSession, setNewSession] = useState(injectedStart?.newSession === true);
  /// The chat whose recorded history plays back read-only in its place (chat menu Replay, cx-osmw).
  const [replaying, setReplaying] = useState<string | undefined>();
  // Steer queue (steerQueue/, experiment): open state, the clock its ages read, and the person's record of where they stepped in.
  const [steering, setSteering] = useState(false);
  const [steerNow, setSteerNow] = useState(0);
  const [steerLog, setSteerLog] = useState<SteerAct[]>([]);

  // Why the last `/btw` didn't start its side session, for the chat it was asked in; "" when acpmux gave no reason.
  const [btwFailure, setBtwFailure] = useState<{
    sessionId: string;
    reason: string;
  }>();

  // The host answered the handshake: the page shows what it is (a new chat's hero, a session).
  const [handshaken, setHandshaken] = useState(false);
  const handshakenRef = useRef(false);
  // True once `window.cmuxAcpmuxActions` and `harnessSwitch.connect` (or no-acpmux fallback) are ready
  // to serve New Tab prompt submits; prevents cold submits from firing before client actions exist.
  const submitsReadyRef = useRef(false);
  const reconnectingRef = useRef(false);
  /// The handshake named a chat acpmux still has to attach: the page draws it once the client's first frame (rows, title, modes) is in, or the open's hold has passed.
  const [awaitsChat, setAwaitsChat] = useState(false);
  /// New Tab submits made before acpmux client actions are installed, run in order once ready (never dropped).
  const pendingSubmits = useRef<Array<() => void>>([]);
  const whenHandshaken = (run: () => void) => {
    if (handshakenRef.current && submitsReadyRef.current) run();
    else pendingSubmits.current.push(run);
  };
  /// New Tab screen actions with submits (a prompt, a recent session) held until the handshake: the field types from first render, a chat needs acpmux.
  const withSubmitAfterHandshake = (actions: NewTabScreenActions): NewTabScreenActions => ({
    ...actions,
    onAsk: (...args) => {
      setNewTabStartPage(newTabGeneration);
      newTabRetainsDraft.current = true;
      return new Promise<void>((resolve, reject) => {
        whenHandshaken(() => {
          try {
            Promise.resolve(actions.onAsk(...args)).then(() => resolve(), reject);
          } catch (error) {
            reject(error);
          }
        });
      });
    },
    onOpenSession: (...args) => whenHandshaken(() => actions.onOpenSession(...args)),
  });
  // An unsent chat can pick its folder before an agent is available.
  const [projectDraft, setProjectDraft] = useState<string | undefined>(injectedStart?.projectDraft);
  /// A GitHub repository picked for a new chat with This Mac picked: the chip's choice only, never a `projectDraft` folder. Return checks it out here (checkOutGitHubOnSend, cmux#53226); `candidates` are local folders whose remote names it. Any other pick drops it.
  const [deferredGitHub, setDeferredGitHub] = useState<{
    repo: string;
    candidates: string[];
  }>();
  /// The checkout Return started (its `folderPick`) and the folder it landed in, where the held prompt goes.
  const heldGitHubSend = useRef<number | undefined>(undefined);
  const [heldGitHubFolder, setHeldGitHubFolder] = useState<string>();
  /// The prompt Return sent while its repository is cloned (cmux#76281): it leaves the composer at once and shows in the
  /// chat with the clone as its first step (LocalCloneStart), then goes to the agent once the folder is the chat's.
  const [heldGitHubDraft, setHeldGitHubDraft] = useState<HeldCloneDraft>();
  const heldGitHubDraftRef = useRef<HeldCloneDraft | undefined>(undefined);
  const holdGitHubDraft = useCallback((draft: HeldCloneDraft | undefined) => {
    heldGitHubDraftRef.current = draft;
    setHeldGitHubDraft(draft);
  }, []);
  /// A held checkout that will not land (failed, replaced, cleared): its prompt goes back into the composer, before
  /// anything typed meanwhile, so nothing the person sent is lost.
  const giveBackGitHubDraft = useCallback(() => {
    const held = heldGitHubDraftRef.current;
    if (!held) return;
    holdGitHubDraft(undefined);
    composerHandle.current?.restore(held.text, held.attachments);
  }, [holdGitHubDraft]);
  const dropDeferredGitHub = useCallback(() => {
    heldGitHubSend.current = undefined;
    setHeldGitHubFolder(undefined);
    setDeferredGitHub(undefined);
    giveBackGitHubDraft();
  }, [giveBackGitHubDraft]);
  /// The folder the app's start named (`NewTabHost.start`), until the handshake answers: a handshake naming none clears it only if the person hasn't picked another.
  const startedFromHint = useRef(injectedStart?.projectDraft);
  /// Folders an unsent chat sees beside its own (Add folder…, extraFolders.ts), on the machine they were added for; its `session/new` carries them (direct.ts `setNewChatFolders`).
  const [extraFolderDraft, setExtraFolderDraft] = useState<ExtraFolderDraft>();
  /// The host offers Choose Folder… (a new chat in a workspace without a folder).
  const [chooseFolder, setChooseFolder] = useState(injectedStart?.chooseFolder === true);
  /// A chat that opened without its folder (cx-nn3e.1): acpmux's reason, until a pick works.
  const [folderNeeded, setFolderNeeded] = useState<{
    reason: string;
    error?: string;
  }>();
  const [pastTurns, setPastTurns] = useState<PastTurn[]>();
  /// Past turns are an adopted chat's own, replayed once its folder's trust question is answered; shown only while that question is up, so a trusted folder never flashes them.
  const [pastWaitsForTrust, setPastWaitsForTrust] = useState(false);
  /// The host's localized refusal of the last Choose Folder… click.
  const [folderError, setFolderError] = useState<string | undefined>();
  /// A picked folder awaiting the user's answer (startFolder.tsx): the question shows above the composer; `use` runs with the folder on Use Home Folder.
  /// `sessionId` is the chat the pick was for; a chat that started or changed meanwhile drops it.
  const [folderAsk, setFolderAsk] = useState<{
    ask: FolderAsk;
    use(cwd: string): void;
    cancel?(): void;
    sessionId?: string;
    /// The client's visit it was asked in (`trustVisit`): another fresh chat has the same no-id.
    visit?: string;
    error?: string;
  }>();
  const folderConfirmGeneration = useRef(0);
  const folderConfirmInFlight = useRef(false);
  /// The chat whose folder answer is saving (Use clicked), or false: only it waits.
  /// `visit` is the client's selection identity (`trustVisit`), telling apart fresh chats, which have no session id.
  const [folderConfirming, setFolderConfirming] = useState<false | { sessionId?: string; visit?: string }>(false);
  const [importError, setImportError] = useState<string | undefined>();

  /// Shell mode's commands (shell/shellRuns.ts), across the chats this page showed.
  const [shellRuns] = useState(() => new ShellRuns(callNative));
  const allShellRuns = useSyncExternalStore(shellRuns.subscribe, shellRuns.snapshot, shellRuns.snapshot);
  /// This Mac's name, from the handshake.
  const [machineName, setMachineName] = useState<string | undefined>(initialChat?.machineName);
  // This Mac's own name (`localMachineName`): `machineName` names a seeded chat's machine instead.
  const [localMachineName, setLocalMachineName] = useState<string | undefined>();
  const [cloudMachineID, setCloudMachineID] = useState<string | undefined>();
  const [cloudRepositoryAvailable, setCloudRepositoryAvailable] = useState(false);
  const [cloudChatIdentity, setCloudChatIdentity] = useState<CloudChatIdentity>();
  // A fresh composer can select a paused Cloud machine before it has a session. Keep only that explicit picker choice; never guess from account inventory. Null records a non-Cloud destination, suppressing the previous identity until the handshake catches up.
  const cloudDraftMachineID = useRef<string | null | undefined>(undefined);
  const cloudDraftPeer = useRef<string | null | undefined>(undefined);
  const [, setCloudDraftHasPeer] = useState(false);
  // Whether `cloudChatIdentity` still names the shown chat (cloudIdentityKept): set by the handshake that gave it, cleared when the pane moves to another chat or New Tab page.
  const cloudIdentityBound = useRef(false);
  // A team Cloud machine started with no personal login (handshake `cloudTeamMachine`): sign-in
  // failures say so (failureCopy.ts isTeamMachineSignIn).
  const [cloudTeamMachine, setCloudTeamMachine] = useState(false);
  const [scrollAnchor, setScrollAnchor] = useState<(ScrollAnchor & { sessionId: string }) | undefined>();
  const [githubRepository, setGithubRepository] = useState<string | undefined>();
  /// Retained tail inlined into `__snapshot/chat.js` so a relaunched chat mounts straight into its
  /// restored rows on render 1 without an empty first render or `chat.tail.get` IPC round trip.
  const [inlineRestored] = useState(() => (initialChat ? undefined : consumeInlineRestoredTail()));
  /// Last report of the direct client (or host); `snapshot` draws a pending harness/model switch over it (harnessSwitch.ts).
  const [clientSnapshot, setSnapshot] = useState<AcpmuxSnapshot>(
    () => initialChat?.snapshot ?? inlineRestored?.snapshot ?? cachedSnapshot(),
  );
  // The header's tools wait for the first chats (the copy this page held, the host's, or a beat after
  // the handshake at most): the Needs you badge widens by its count when the chats come in, and drawn before them it
  // shoved every tool beside it left in the next frame (gallery app.window#environment-picker, the
  // tools box 624 -> 580 px). Unseen for that frame, they first draw where they stay.
  // Keyed on the chats, not on a snapshot coming in: a new chat resets its snapshot on the handshake
  // (still no chats) a task before the host's arrives.
  const [toolsBeatOver, setToolsBeatOver] = useState(false);
  if (!toolsBeatOver && clientSnapshot.sessions.length > 0) setToolsBeatOver(true);
  const headerToolsWait = !toolsBeatOver && !initialChat && clientSnapshot.sessions.length === 0;
  // Publish known host/peer names to `sessionRefs` once the local machine name is known so inline
  // code spans like `org/repo` or `dir/subdir` do not spam `_acpmux/resolve`.
  useEffect(() => {
    if (!localMachineName) return;
    const hosts: string[] = ["local", localMachineName];
    if (clientSnapshot.peers) hosts.push(...clientSnapshot.peers);
    for (const session of clientSnapshot.sessions) {
      if (session.peer) hosts.push(session.peer);
      if (session.host) hosts.push(session.host);
    }
    setKnownSessionRefHosts(hosts);
  }, [localMachineName, clientSnapshot.peers, clientSnapshot.sessions]);
  useEffect(() => () => setKnownSessionRefHosts(undefined), []);
  // The beat counts from the handshake, which the snapshot follows: a page still loading its chunks
  // spent it before the tools ever drew. A host that never answers still shows them after the reveal hold.
  useEffect(() => {
    if (!headerToolsWait) return;
    const beat = window.setTimeout(() => setToolsBeatOver(true), handshaken ? HEADER_TOOLS_WAIT_MS : REVEAL_HOLD_MS);
    return () => window.clearTimeout(beat);
  }, [headerToolsWait, handshaken]);
  if (acpmuxPerf.enabled) {
    // Debug (replay bench RENDERS=1): pane render with a new vs same client snapshot.
    acpmuxPerf.render(clientSnapshot === lastPaneClient ? "pane:same-snapshot" : "pane:new-snapshot");
    lastPaneClient = clientSnapshot;
  }
  // Rows as a store (pane/rowsStore.ts): each `rowsRef.current =` publishes to the transcript and `useRowsValue` readers.
  const [rowsRef] = useState(() => createRowsStore(initialChat?.snapshot.rows ?? inlineRestored?.snapshot.rows ?? []));
  const [harnessSwitch] = useState(() => new HarnessSwitch());
  const switchView = useSyncExternalStore(harnessSwitch.subscribe, harnessSwitch.view, harnessSwitch.view);
  const switchViewRef = useRef(switchView);
  switchViewRef.current = switchView;
  // Typing in a new chat (fresh composer or New Tab page) warms the agent Enter starts (newChatPrewarm.ts).
  // Silent: a folder without a Trust answer asks at Enter.
  const [newChatPrewarm] = useState(
    () =>
      new NewChatPrewarm(
        {
          supported: () => directClient.current?.prewarmSupported === true,
          prewarm: (target) => directClient.current?.typingPrewarm(target.harness, target.cwd),
          release: (target) => directClient.current?.releasePrewarm(target.harness, target.cwd),
        },
        browserSwitchClock,
      ),
  );
  // Typing in a Cloud draft asks the bridge for a standby machine (cloudV2Prewarm.ts). `catalogRef` and the client
  // are read when a key is typed.
  const [cloudV2Prewarm] = useState(
    () =>
      new CloudV2Prewarm({
        on: () => cloudV2On(catalogRef.current),
        ask: (value) =>
          directClient.current?.cloudV2Ask(
            CLOUD_V2_HARNESS,
            CLOUD_V2_OPTION.prewarm,
            value,
            CLOUD_V2_PREWARM_KEEP_MS,
          ) ?? Promise.reject(new Error("")), // l10n-allow: never shown.
      }),
  );
  // Typing in a Cloud v2 chat asks the bridge to wake its machine, if it sleeps (cloudV2TypeWake.ts).
  const [cloudV2TypeWake] = useState(
    () =>
      new CloudV2TypeWake({
        ask: (sessionId) => directClient.current?.cloudV2Hint(sessionId, CLOUD_V2_OPTION.wake, "typing"),
      }),
  );
  /// The Cloud v2 draft's start as it stands (a new machine of this size and agent), or false: not a Cloud draft,
  /// or one on a machine the person picked.
  const cloudV2DraftTarget = useRef<false | CloudV2PrewarmTarget>(false);
  useEffect(() => {
    const gone = () => newChatPrewarm.abandon();
    window.addEventListener("pagehide", gone);
    return () => {
      window.removeEventListener("pagehide", gone);
      gone();
    };
  }, [newChatPrewarm]);
  const queryClient = useQueryClient();
  // Each Cmd-T adoption (newtab/adoption.ts) re-reads the folder's trust and harnesses with the tab's roots (a parked spare had none, SHORTCUT FRAMES F2).
  const [newTabAdoptions, setNewTabAdoptions] = useState(0);
  // The pane keeps the last client's catalog until the next arrives; ids only grow, so a new client never reads an older entry.
  const catalogClientId = useRef(0);

  const directClient = useRef<AcpmuxDirectClient | undefined>(undefined);
  /// `_acpmux/perf` via the connected client (Inspector Perf tab, perfReporter.ts).
  const sendPerf = useCallback<PerfSend>(
    (params) =>
      directClient.current ? directClient.current.perf(params) : Promise.reject(new Error(translate("error.notOpen"))),
    [],
  );
  /// `_acpmux/history` via the connected client (Inspector Timing tab, InspectorTiming.tsx).
  const readInspectorHistory = useCallback<ReadInspectorHistory>(
    (sessionId) =>
      directClient.current
        ? directClient.current.inspectorHistory(sessionId)
        : Promise.reject(new Error(translate("error.notOpen"))),
    [],
  );
  /// The pane's toasts (paneToasts.ts): click feedback goes here, never into the transcript.
  const [paneToasts] = useState(createPaneToasts);
  /// Anchor for the toasts' top (ToastLayer.tsx).
  const [toastTop, setToastTop] = useState<HTMLDivElement | null>(null);
  const notices = useMemo(
    () =>
      paneNotices({
        transcript: () => directClient.current,
        toasts: paneToasts,
        native: postNativePaneToast,
      }),
    [paneToasts],
  );
  const chatListPlace = useMemo(() => evacuateActions(notices.transient), [notices]);
  const chatListEvacuate = useHeaderState().evacuate;
  /// Computer Use on this Mac for a send naming `@computer-use` (toolMentions.ts, CMUX-682), and the notice it raised
  /// (ComputerUseSetupNotice.tsx): where the held send's chat runs; undefined with no notice.
  const computerUse = useComputerUseState();
  const [computerUseAsked, setComputerUseAsked] = useState<ComputerUsePlace | undefined>();
  // Set up since: the notice has nothing left to say. A chat off this Mac keeps it until dismissed or the next send.
  const computerUseAsk = computerUseAsked && computerUseHold(computerUse, computerUseAsked);
  const setUpComputerUse = () => {
    setComputerUseAsked(undefined);
    void callNative("action.run", { id: "palette.computerUse.setup" }).catch(sayActionRefusal(notices.transient));
  };
  /// Whether a send of `text` to a chat in `place` waits for Computer Use: `@computer-use` while `computerUseState()` is not `ready`, or always off this Mac (no Computer Use tools, #48541); decided at once.
  /// Not set up, or build cannot run it (`holdOpensSetup`): the send's own Enter/click opens setup (Lucas 2026-11-21: "when they hit send, we want to show the computer use setup page"; its grant credit stays unspent) and the message stays.
  /// Org-disabled, off this Mac, or host did not open the page: the chat says why, plus `toast` where no notice slot shows (New Tab).
  /// `opensSetup` false (check after the send's own key press, e.g. upload, fork, handshake, seeded prompt): holds and says why, never opens setup, which would spend a later key press.
  const holdsForComputerUseSetup = (
    text: string,
    toast = false,
    place: ComputerUsePlace = "here",
    opensSetup = true,
  ): boolean => {
    const gate = computerUseGate(text, computerUseState(), place);
    if (gate === "free") return false;
    const say = () => {
      setComputerUseAsked(place);
      if (toast) notices.transient(translate(computerUseHoldText(gate).title), "computerUseSetup");
    };
    // Always say why the send waits, also when setup opens: a window that opens behind another app, or
    // that the person closes without setting up, otherwise leaves a Return that seems to do nothing.
    say();
    if (opensSetup && holdOpensSetup(gate))
      void callNative("action.run", { id: "palette.computerUse.setup" }).catch(() => {});
    return true;
  };
  /// Where the shown chat runs for `@computer-use`: the route-aware check of the Session Info row (chatMachine.ts), so a chat on another daemon over the app's wire is that machine's.
  const shownChatPlace = (): ComputerUsePlace => {
    const shown = snapshotRef.current;
    const kind = shown ? chatMachineOf(shown.summary, undefined, shown.peerKinds, chatPlace(shown)).kind : "local";
    return kind === "cloud" ? "cloud" : kind === "local" ? "here" : "machine";
  };
  // Long-lived bridge handlers (`chat.side`) read the newest one, not the first render's.
  const holdsForComputerUseSetupRef = useRef(holdsForComputerUseSetup);
  holdsForComputerUseSetupRef.current = holdsForComputerUseSetup;
  /// Connected clients in order: a prompt a connection lost waits on the next one, where the host's journal resends it (lostPrompt.ts).
  const [connectedClients] = useState(() => clientWaiter<AcpmuxDirectClient>());
  const [catalogSource, setCatalogSource] = useState<{
    id: number;
    client: HarnessCatalogSource;
  }>();

  /// A chat acpmux would not start: its folder harness needs Enable or the folder's Trust first (`harness.needs_enable` / `harness.needs_trust`).
  const [blockedHarness, setBlockedHarness] = useState<HarnessBlock | undefined>();
  // The chat's folder on this Mac, whose harness profiles the catalog also lists; while a folder harness awaits Enable/Trust (new chat), that folder.
  // A GitHub repo picked for a Cloud chat (githubRepos.ts) is no folder here.
  const catalogFolder =
    clientSnapshot.summary?.hostKind !== "cloud" && !clientSnapshot.summary?.host
      ? (clientSnapshot.summary?.cwd ?? projectDraft ?? blockedHarness?.folder) || undefined
      : undefined;
  const catalogCwd = isCloneFolder(catalogFolder) ? undefined : catalogFolder;
  const catalog = useHarnessCatalog(catalogSource, clientSnapshot.catalog, undefined, catalogCwd);
  // A Cmd-T adoption re-reads the folder's harnesses when the adopted folder differs from the last one
  // (the parked spare had no roots); when adopting into the same folder, skip the redundant re-fetch.
  const adoptedCatalog = useRef(newTabAdoptions);
  const adoptedCatalogCwd = useRef(catalogCwd);
  useEffect(() => {
    if (adoptedCatalog.current === newTabAdoptions || !catalogSource) return;
    const prevCwd = adoptedCatalogCwd.current;
    adoptedCatalog.current = newTabAdoptions;
    adoptedCatalogCwd.current = catalogCwd;
    if (prevCwd === catalogCwd) return;
    void queryClient.invalidateQueries({
      queryKey: harnessCatalogKey(catalogSource.id, catalogCwd),
      exact: true,
    });
  }, [newTabAdoptions, catalogSource, catalogCwd, queryClient]);
  // For host actions that read it when they run (`chat.new`'s remembered model).
  const catalogRef = useRef(catalog);
  catalogRef.current = catalog;
  /// Prompts sent while a new chat starts, until acpmux takes each, in order (startingSends.ts): the first is the chat's first row, later ones queued rows. A refused one returns to the composer with those behind it.
  const [startingRows, setStartingRows] = useState<readonly StartingSend[]>([]);
  /// Prompts waiting for the shown chat's Cloud machine to wake (trustHeld.ts `wakingSends`), as rows (startingSends.ts `withWakingPrompts`); set from the hold below.
  const [wakingSends, setWakingSends] = useState<readonly StartingSend[]>([]);
  // Only the chat they were sent in draws them (startingSends.ts `startingIn`); the client's visit moves with its snapshot's chat, so the snapshot says when to re-read.
  const shownStarting = useMemo(
    () =>
      startingIn(
        startingRows,
        {
          chat: clientSnapshot.sessionId || undefined,
          visit: directClient.current?.selectionToken ?? 0,
        },
        directClient.current?.startedChat,
      ),
    [startingRows, clientSnapshot],
  );
  /// Prompts sent while the pane has no acpmux link (offlineSends.ts): shown at once as pending rows, kept on disk, sent once in order when the link returns.
  const [offlineSends] = useState(() => new OfflineSends(nativeUnsentPrompts(callNative)));
  // Stable subscribe: a new one per render made React resubscribe on every streamed commit.
  const subscribeOffline = useCallback((listener: () => void) => offlineSends.subscribe(listener), [offlineSends]);
  const offlineVersion = useSyncExternalStore(
    subscribeOffline,
    () => offlineSends.version,
    () => offlineSends.version,
  );
  const shownOffline = useMemo(
    () => offlineSends.in(clientSnapshot.sessionId || undefined),
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- offlineVersion names when the queue changed.
    [offlineSends, offlineVersion, clientSnapshot.sessionId],
  );
  const [cloudStart, setCloudStart] = useState<CloudStartProgress>();
  /// A Cloud start's clock, carried into the chat it opened so its first turn's "Working for" counts from Send
  /// (cloudStartOpened.ts `withCloudStartClock`): read on the hand-off render itself (no 0s flash), persisted as the
  /// start's card settles, and dropped when that turn ends.
  const [cloudStartClock, setCloudStartClock] = useState<CloudStartClock>();
  /// A Cloud v2 chat (cloudV2.ts) is a session of the bridge harness in this computer's acpmux: every pane view
  /// reads it as the Cloud chat it is. Any other chat's summary is the client's own object, untouched.
  const cloudV2Label = t("composer.cloud");
  const cloudV2Shown = useMemo(() => {
    const summary = cloudV2Summary(clientSnapshot.summary, cloudV2Label);
    const sessions = cloudV2Sessions(clientSnapshot.sessions, cloudV2Label) as AcpmuxSnapshot["sessions"];
    return summary === clientSnapshot.summary && sessions === clientSnapshot.sessions
      ? clientSnapshot
      : { ...clientSnapshot, summary, sessions };
  }, [clientSnapshot, cloudV2Label]);
  // The App's `place` is this Mac's for a v2 chat (a bridge session here): the place controls read the chat's own
  // machine instead (header/headerState.ts `setPagePlace`), before the frame paints.
  const cloudV2Placed = isCloudV2Chat(clientSnapshot.summary);
  useLayoutEffect(() => setPagePlace(cloudV2Placed, paneView), [cloudV2Placed, paneView]);
  // A v2 chat carries its agent's mark in acpmux, so the tab, the sidebar row and the tab's card draw Claude or
  // Codex, never the bridge profile's "Cloud v2" monogram (cloudV2.ts `cloudV2Icon`). Once per chat.
  const cloudV2IconFor = cloudV2Icon(clientSnapshot.summary);
  const cloudV2IconChat = cloudV2IconFor ? clientSnapshot.summary?.sessionId : undefined;
  const cloudV2IconAsked = useRef(new Set<string>());
  useEffect(() => {
    if (!cloudV2IconFor || !cloudV2IconChat || cloudV2IconAsked.current.has(cloudV2IconChat)) return;
    cloudV2IconAsked.current.add(cloudV2IconChat);
    void directClient.current?.setSessionIcon(cloudV2IconChat, cloudV2IconFor).catch(() => undefined);
  }, [cloudV2IconFor, cloudV2IconChat]);
  // The client's snapshot never carries the catalog: all pane views read the fetched one from here.
  const baseSnapshot = useMemo(
    () =>
      liveAsk(
        withWakingPrompts(
          withOfflineSends(
            withStartingPrompt(
              applySwitch(
                catalog === cloudV2Shown.catalog ? cloudV2Shown : { ...cloudV2Shown, catalog },
                switchView,
                catalog,
              ),
              shownStarting,
            ),
            shownOffline,
          ),
          wakingSends,
        ),
      ),
    [cloudV2Shown, switchView, catalog, shownStarting, shownOffline, wakingSends],
  );
  const handoffCloudStartClock = useMemo(
    () =>
      cloudStartClock ??
      cloudStartClockFor(cloudStart, {
        sessionId: baseSnapshot.sessionId,
        rows: baseSnapshot.rows,
        isWorking: baseSnapshot.isWorking,
      }),
    [cloudStartClock, cloudStart, baseSnapshot.sessionId, baseSnapshot.rows, baseSnapshot.isWorking],
  );
  const snapshot = useMemo(
    () => withCloudStartClock(baseSnapshot, handoffCloudStartClock),
    [baseSnapshot, handoffCloudStartClock],
  );
  useEffect(
    () => setCloudStartClock((clock) => cloudStartClockKept(clock, snapshot)),
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- only the chat and whether it works decide the clock.
    [snapshot.sessionId, snapshot.isWorking],
  );
  // Unsettle (settle toast Undo, home's Settled shelf): Unarchive by id (direct.ts `unsettle`); a refusal toasts in the pane's words (plainErrors.test.ts).
  const unsettleChat = useCallback(
    (entry: AcpmuxSessionEntry) => {
      const client = directClient.current;
      if (!client) return notices.failed(translate("error.notOpen"));
      client
        .unsettle(entry.sessionId)
        .catch((error: unknown) => notices.failed(knownRefusalText(error) ?? translate("settle.unsettleFailed")));
    },
    [notices],
  );
  // Chats this pane has shown, the ones it may unsettle (settledToasts.ts `useHeldChats`).
  const holdsChat = useHeldChats(snapshot.sessionId);
  /// A new chat's start another machine refused (peerStartRefusal.ts): said in the machine's words, and Send
  /// waits while it stands (`blockSend`), since the chat shown is still this Mac's. It belongs to the chat it
  /// was refused on: another chat has no refused start. Before, the refusal was dropped and the prompt ran here.
  const [peerRefusal, setPeerRefusal] = useSessionScopedState<PeerStartRefusal | undefined>(
    snapshot.sessionId,
    undefined,
  );
  const peerStartPick = useRef(0);
  /// A place was picked for the new chat: a refusal of the last pick no longer stands.
  const placePicked = useCallback(() => {
    peerStartPick.current += 1;
    setPeerRefusal(undefined);
  }, [setPeerRefusal]);
  /// Starts the new chat on `peer`, in `cwd` or (none given) the folder the machine makes for it. The one way
  /// a fresh chat's pick reaches another machine, so no pick can drop a refusal: it is shown, and Send holds.
  const startOnMachine = useCallback(
    (peer: string, cwd?: string) => {
      peerStartPick.current += 1;
      const pick = peerStartPick.current;
      setPeerRefusal(undefined);
      void callNative("chat.new", cwd === undefined ? { peer } : { cwd, peer }).catch((error: unknown) => {
        const refusal = peerStartRefused(peer, pick, errorMessage(error), translate("transport.refused"));
        // A newer pick's answer is the one that counts.
        if (!standingPeerRefusal(refusal, peerStartPick.current)) return;
        setPeerRefusal(refusal);
        notices.failed(refusal.text);
      });
    },
    [notices, setPeerRefusal],
  );
  /// The Share dialog, opened by the chat menu's Share… (share/ShareControl.tsx). Belongs to the chat it opened on: switching chats closes it immediately on render 1 without a render-phase setState retry.
  const [shareOpen, setShareOpen] = useSessionScopedState(snapshot.sessionId, false);
  // Updated by the client before React renders, so a late Trust save cannot replay into a new route. Catalog generation changes only with the client.
  const trustRouteSnapshot = useRef(snapshot);
  // Owner captured when the client publishes the snapshot. During a selection hold the client may point at B while the pane paints A; never label A with B's generation or let its Trust action target B.
  const trustRenderedOwner = useRef<
    { client?: AcpmuxDirectClient; generation?: number; sessionId?: string } | undefined
  >(undefined);
  const trustAuthority = useCallback(() => {
    const current = trustRouteSnapshot.current;
    const peer = directClient.current?.trustPeer ?? current.summary?.peer;
    const origin = current.origin;
    const hostKind = current.summary?.hostKind;
    const host = current.summary?.host;
    return (
      `${catalogClientId.current}|` +
      `${origin === undefined ? "u" : `s${origin.length}:${origin}`}|` +
      `${current.answersTrust === undefined ? "u" : current.answersTrust ? "1" : "0"}|` +
      `${peer === undefined ? "u" : `s${peer.length}:${peer}`}|` +
      `${hostKind === undefined ? "u" : `s${hostKind.length}:${hostKind}`}|` +
      `${host === undefined ? "u" : `s${host.length}:${host}`}`
    );
  }, []);
  const trustVisit = useCallback(() => {
    const client = directClient.current;
    const rendered = trustRenderedOwner.current;
    // A held snapshot is actionable only while its owner is the client's live selection. A stale render returns a fresh sentinel so useFolderTrustAsk's sameVisit fence rejects Trust/save/refusal callbacks.
    // Native/gallery previews have no direct client; keep unbound visit semantics so their Trust card stays interactive.
    if (!client) return undefined;
    if (
      !rendered ||
      rendered.client !== client ||
      rendered.generation !== client.trustGeneration ||
      rendered.sessionId !== client.selectedSession
    )
      return Symbol("stale-trust-visit");
    const gen = rendered.generation;
    const sid = rendered.sessionId;
    return `${gen === undefined ? "u" : `n${gen}`}|${sid === undefined ? "u" : `s${sid.length}:${sid}`}`;
  }, []);
  // The chat's Cloud machine while unresponsive: paused offers Resume, starting spins. An ssh peer is never an account's Cloud machine.
  const offlinePeer = snapshot.peerCopy?.offline ? snapshot.peerCopy.peer : undefined;
  const peerMachine = usePeerCloudMachine(
    offlinePeer && snapshot.peerKinds?.[offlinePeer] !== "ssh" ? offlinePeer : undefined,
  );
  /// The focused pane's rail visibility. The experiment still picks compact/full; this local switch is only the command-palette toggle and writes no shared state.
  const [minimapVisible, setMinimapVisible] = useSessionScopedState(snapshot.sessionId, true);
  // The queue as drawn (queuedMessages.ts `useShownQueue`): an entry that comes and goes within TRANSIENT_SHOW_MS never paints, in the composer queue or waiting card (Leo, 2026-11-17: "i also dont like seeing the flicker flash of the Queued blah blah blah something"). Both read this list, so they match per frame.
  const shownQueue = useShownQueue(snapshot.queue, snapshot.sessionId ?? snapshot.summary?.sessionId);
  // The person's own queued prompts: another agent's message never draws in the composer's queue.
  // Another chat ends the replay: returning opens it live.
  if (replaying && snapshot.sessionId !== replaying) setReplaying(undefined);
  // A /btw failure belongs to its chat: another chat drops it.
  if (btwFailure && snapshot.sessionId !== btwFailure.sessionId) setBtwFailure(undefined);
  /// A Cloud v2 chat's later turn refused by a rule (cloudV2StartRefused.ts `cloudV2TurnRefusal`): a line above the
  /// composer until dismissed or the chat's next prompt.
  const [cloudV2TurnDismissed, setCloudV2TurnDismissed] = useState<string | undefined>();
  // A preview follows its source chat; a deliberate Pin keeps an immutable snapshot while browsing, and the original chat stays the only source of new versions.
  // Each Open is a fresh panel (`opened`), starting on its preview.
  const [artifact, setArtifact] = useState<OpenedArtifact>();
  if (artifact && !visibleArtifact(artifact, snapshot.sessionId)) setArtifact(undefined);
  // Background tasks panel (BackgroundTasksPanel.tsx), opened from the chat's ⋯ menu: right column, docked under the side panel when open. Belongs to the open chat; another chat closes it.
  // `dismissed` holds ended groups Clear finished cleared. Groups are derived only while open.
  const [backgroundPanel, setBackgroundPanel] = useState<BackgroundPanel>();
  /// This page is the chat's Background tasks tab in the right column (`subagent:` reveal of the reserved pane id, backgroundPane.ts): shows the panel alone.
  const [ownBackgroundPane, setOwnBackgroundPane] = useState(false);
  // One idempotent step, not two guarded sets undoing each other (a during-render pair stopped the pane drawing when Background tasks opened in its split; Leo, 2026-11-22).
  const reconciledBackgroundPanel = backgroundPanelFor(backgroundPanel, snapshot.sessionId, ownBackgroundPane);
  if (reconciledBackgroundPanel !== backgroundPanel) setBackgroundPanel(reconciledBackgroundPanel);
  const backgroundOpen = backgroundPanel !== undefined;
  const backgroundCache = useRef<TaskCache>(new WeakMap());
  const artifactSession = snapshot.sessionId;
  // Its versions (cx-ncc.64): the chat's finished replies' documents of its kind and title.
  const artifactRows = artifact ? snapshot.rows : undefined;
  const artifactRowsRef = useRef(snapshot.rows);
  artifactRowsRef.current = snapshot.rows;
  const artifactLive = useRef<ReturnType<typeof artifactLiveSource>>(undefined);
  if (!artifact) {
    artifactLive.current?.dispose();
    artifactLive.current = undefined;
  }
  useEffect(() => () => artifactLive.current?.dispose(), []);
  // A pinned preview from another chat does not follow this chat's rows.
  const liveDocument = useMemo(
    () =>
      (artifact?.identity || artifact?.path) && artifactRows && artifact.sessionId === snapshot.sessionId
        ? artifactLive.current?.read(artifactRows)
        : undefined,
    [artifact, artifactRows, snapshot.sessionId],
  );
  // An open artifact follows its fence in the rows: chunks draw through the pane meanwhile.
  useLayoutEffect(() => {
    setStreamingRowBlocked(artifact !== undefined, "artifact");
    return () => setStreamingRowBlocked(false, "artifact");
  }, [artifact]);
  const liveArtifact = liveDocument?.artifact ?? artifact;
  // Render cards by id (cx-ncc.94): a render naming an earlier one's id shows in that card.
  const pages = useRowsValue(rowsRef, renderPages, Object.is, snapshot.rows, clientSnapshot.rows, "pages");
  const artifactVersionList = useMemo(() => {
    if (!artifact) return undefined;
    // A pinned preview from another chat must not use this chat's rows (unrelated documents can share a <title>); keep the versions captured at Pin.
    if (artifact.sessionId !== snapshot.sessionId) return artifactVersionsForSession(artifact, snapshot.sessionId);
    const current = liveArtifact ?? artifact;
    const scanned = artifactRows
      ? current.path
        ? writtenArtifactVersions(artifactRows, current.path)
        : (renderVersions(pages, current) ?? artifactVersions(finishedReplyDocuments(artifactRows), current))
      : undefined;
    // The live source holds the opened fence's streamed slot; versions finished after opening (later rewrite, newly paged reply) still join.
    const versions = liveDocument ? mergeArtifactVersions(liveDocument.versions, scanned) : scanned;
    return artifactVersionsForSession(artifact, snapshot.sessionId, versions);
  }, [artifact, liveArtifact, artifactRows, pages, snapshot.sessionId, liveDocument]);
  const openArtifact = useCallback(
    (next: Artifact) => {
      artifactLive.current?.dispose();
      artifactLive.current = artifactLiveSource(next, artifactRowsRef.current);
      setArtifact((current) => ({
        ...next,
        sessionId: artifactSession,
        sourceTitle: snapshot.summary?.title || snapshot.summary?.name,
        opened: (current?.opened ?? 0) + 1,
      }));
    },
    [artifactSession, snapshot.summary?.title, snapshot.summary?.name],
  );
  // Repository context follows session, origin and cwd. A reconnect handshake for an existing session omits cwd, so key from the live snapshot rather than clear a valid repo while the daemon is replaced.
  const githubRepositoryContext =
    snapshot.origin === "local" && snapshot.summary?.cwd
      ? `${snapshot.sessionId ?? snapshot.summary.sessionId}:local:${snapshot.summary.cwd}`
      : undefined;
  const githubCwd = snapshot.summary?.cwd;
  const [trackedGithubContext, setTrackedGithubContext] = useState(() => ({
    context: githubRepositoryContext,
    cwd: githubCwd,
  }));
  if (trackedGithubContext.context !== githubRepositoryContext || trackedGithubContext.cwd !== githubCwd) {
    setTrackedGithubContext({ context: githubRepositoryContext, cwd: githubCwd });
    const immediateRepo = githubRepositoryContext && githubCwd ? knownGithubRepositories.get(githubCwd) : undefined;
    if (githubRepository !== immediateRepo) setGithubRepository(immediateRepo);
  }
  useEffect(() => {
    const cwd = githubCwd;
    if (!githubRepositoryContext || !cwd) return;
    let current = true;
    void callNative<{ repository?: unknown }>("git.githubRepository", { cwd })
      .then((value) => {
        const repository = typeof value?.repository === "string" && value.repository ? value.repository : undefined;
        knownGithubRepositories.set(cwd, repository);
        rememberRepositories([repository]);
        if (current) setGithubRepository(repository);
      })
      .catch(() => {});
    return () => {
      current = false;
    };
  }, [githubRepositoryContext, snapshot.summary?.cwd]);
  const handoffLabels = useMemo(() => handoffStrings(t), [t]);
  const checkpointLabels = useMemo(() => checkpointStrings(t), [t]);
  const [checkpointVariant, setCheckpointVariant] = useState<"compact" | "expanded">("compact");
  // Footer actions and checkpoints show only while acpmux is reachable. The client reports failures in the transcript; nothing to add here.
  const connected = linkUp(snapshot.connection);
  const checkpoints = useCheckpoints({
    request: callNative,
    target: snapshot.summary?.cwd
      ? {
          cwd: snapshot.summary.cwd,
          sessionId: snapshot.sessionId,
          hostKind: snapshot.summary.hostKind,
        }
      : undefined,
    online: connected,
    strings: checkpointLabels,
    variant: checkpointVariant,
  });
  const showCheckpoint = useRef(checkpoints.show);
  showCheckpoint.current = checkpoints.show;
  useEffect(() => {
    void callNative("pane.checkpointAvailability", {
      available: checkpoints.supported,
    }).catch(() => undefined);
  }, [checkpoints.supported, snapshot.sessionId]);
  const [continuing, setContinuing] = useSessionScopedState(snapshot.sessionId, false);
  const [reviewReload, setReviewReload] = useState(0);
  // Each time the pane reports a tab's chat unavailable, the app log records chat and reason (`chat.missing`, os_log category agentPane) so views can be counted (Lawrence 2026-10-21).
  useEffect(() => {
    if (!snapshot.missingSession) return;
    void callNative("chat.missing", {
      session: snapshot.missingSession,
      reason: snapshot.missingReason ?? "unknown",
    }).catch(() => undefined);
  }, [snapshot.missingSession, snapshot.missingReason]);
  const stopContinuing = useCallback(() => setContinuing(false), [setContinuing]);
  const [expanded, setExpanded] = useState<Set<string>>(new Set());
  /// Rows in the shown transcript's view (VirtualTranscript `inViewNow`), and the folds a turn's end holds open over them until `expanded` has them (turnEndHold.ts).
  const transcriptInView = useRef<(() => readonly string[] | null) | undefined>(undefined);
  const heldFolds = useRef<{ session?: string; keys: ReadonlySet<string> }>({
    keys: new Set(),
  });
  const foldsSeen = useRef<{ session?: string; folds?: Folds }>({});
  /// Commands the live line let go while the reader was scrolled up, kept out of their runs until the view follows (turnEndHold.ts `withoutHeldCalls`, cmux#33200), and the call the line named out of its run at the last shaping.
  const heldCalls = useRef<{
    session?: string;
    keys: ReadonlySet<string>;
    lined?: string;
  }>({ keys: new Set() });
  /// Finished runs that returned between rows a scrolled-up reader had in view, kept out until the view follows (turnEndHold.ts `rowsToHold`).
  const heldRuns = useRef<{
    session?: string;
    keys: ReadonlySet<string>;
    asked?: true;
  }>({ keys: new Set() });
  /// The ended turn's "Worked for" over rows a scrolled-up reader had in view: open until the view follows, then closed (turnEndHold.ts `foldsToHold`; cmux#24569's turn_end rows).
  const heldWorked = useRef<{
    session?: string;
    keys: ReadonlySet<string>;
    letGo?: ReadonlySet<string>;
  }>({
    keys: new Set(),
  });
  /// Set when the next shaped rows close that Worked for with the view at the latest row: the transcript folds it in the turn's end motion (VirtualTranscript `heldWorkedClosing`).
  const heldWorkedClosing = useRef(false);
  /// What a turn's end keeps on screen for a reader at the latest row until it is off it: the thought
  /// the live turn drew and the folds the end would close (conversation/turnEndKeep.ts).
  const turnEndKeep = useRef<TurnEndKeep | null>(null);
  turnEndKeep.current ??= new TurnEndKeep();
  /// The rows on screen now, following or not (VirtualTranscript `onScreenNow`).
  const transcriptOnScreen = useRef<(() => readonly string[] | null) | undefined>(undefined);
  /// Bumps when the turn end's keep lets go, so the rows shape again without it.
  const [turnEndLetGo, letGoTurnEnd] = useReducer((count: number) => count + 1, 0);
  /// Lets go of the turn end's keep once none of it is on screen (set below, read by `seenRows`).
  const turnEndOffScreen = useRef<(() => void) | undefined>(undefined);
  // Reset once the render handing over those rows has committed; the transcript read it there.
  useLayoutEffect(() => {
    heldWorkedClosing.current = false;
  });
  /// Bumps when the view follows again with commands or runs held out, returning them.
  const [callRelease, releaseCalls] = useReducer((count: number) => count + 1, 0);
  /// A held run the reader asks for (Find match, link to a call or message) goes back in with every run held with it: an undrawn row cannot be shown.
  const showHeldRuns = useCallback((rowId: string) => {
    if (!heldRuns.current.keys.has(rowId)) return;
    heldRuns.current = { ...heldRuns.current, asked: true };
    releaseCalls();
  }, []);
  /// "Worked for" folds toggled per view. Thinking and Verbose open every finished turn's fold (conversation/viewFolds.ts), so a toggle there closes one.
  const [viewToggles, setViewToggles] = useState<ReadonlyMap<TranscriptView, ReadonlySet<string>>>(() => new Map());
  /// The subagent whose own view the transcript shows (its line in a group opens it), or none.
  const [subagentView, setSubagentView] = useState<string>();
  /// The subagent this pane was opened on (a `subagent:` reveal, subagents/subagentPanes.ts), shown
  /// once its chat is. It shows the chat's other subagents in place, never in more panes.
  const [requestedSubagent, setRequestedSubagent] = useState<string>();
  const subagentPane = useRef(false);
  /// The chat this pane's subagent showed under (subagents/subagentPaneKeep.ts): a chat change the
  /// link made (the chat gone and back on a loaded Mac) keeps the subagent shown, never its chat.
  const paneSubagentHome = useRef<string | undefined>(undefined);
  /// Pane opened on a subagent (`subagent:` reveal): while showing one, it uses the subagent's
  /// composer, not the chat's (`readOnlySubagent`).
  const [ownSubagentPane, setOwnSubagentPane] = useState(false);
  /// Brings a message's row into the transcript and returns the row id; undefined while this chat
  /// has no row for it. Set below, where the rows are.
  const showMessage = useRef<(messageId: string) => string | undefined>(() => undefined);
  const showTimelineTurn = useRef<(turnId: string) => void>(() => undefined);
  /// ``showMessage`` for a message the chats page found by its words (a `said:` reveal).
  const showSaid = useRef<(said: SaidReveal) => string | undefined>(() => undefined);
  /// Starts this chat's Ask about this side chat (Needs you's `sideSession`), set where Needs you is.
  const askAboutChat = useRef<(sessionId: string, question: string) => Promise<unknown>>(async () => {
    // l10n-allow: a bug message for a caller, never shown
    throw new Error("not ready");
  });
  /// `chat`: the chat the host opened this pane for, when the reveal came with it (the handshake's,
  /// an adoption's). A subagent reveal shows only under that chat (subagents/subagentPaneKeep.ts).
  const reveal = (value: string, chat?: string) => {
    // Another pane's Needs you asked about one of this chat's asks (needsYou/askReveal.ts): this pane
    // scrolls to the asking turn and starts the side chat once it shows that chat. A refusal shows as the composer's does.
    const asked = revealedAsk(value);
    if (asked !== undefined) {
      if (asked.turnId) void revealTurnWhenShown(asked.turnId);
      void runRevealedAsk(asked, {
        ready: (sessionId) => directClient.current?.selectedSession === sessionId,
        sideSession: (sessionId, question) => askAboutChat.current(sessionId, question),
      }).catch((error: unknown) =>
        setBtwFailure({
          sessionId: asked.sessionId,
          reason: knownRefusalText(error) ?? "",
        }),
      );
      return;
    }
    // The command palette's chats page opens a chat at the newest row of that kind holding the words
    // found, as a `message=<id>` link does.
    const said = revealedSaid(value);
    if (said !== undefined) {
      return void revealMessageWhenShown(value, () => showSaid.current(said), document, {
        chat: () => shownView.current,
      });
    }
    // A `message=<id>` link (schemas/deeplinks/agent-link.json): bring the row in once the transcript
    // has it; leave the view alone if this session never saw it.
    const message = revealedMessage(value);
    if (message !== undefined) {
      // Tied to the view: row ids restart per session and subagent rows share the shape, so a pending
      // row is dropped, never scrolled in, if the reader moves to another chat or subagent.
      return void revealMessageWhenShown(message, (id) => showMessage.current(id), document, {
        chat: () => shownView.current,
      });
    }
    const agent = revealedSubagent(value);
    if (agent === undefined) return void revealTurnWhenShown(value);
    if (isBackgroundPane(agent)) {
      syncBackgroundFocus();
      setOwnBackgroundPane(true);
      return;
    }
    subagentPane.current = true;
    setOwnSubagentPane(true);
    setRequestedSubagent(agent);
    if (chat) paneSubagentHome.current = chat;
  };
  const revealRef = useRef(reveal);
  revealRef.current = reveal;
  const forkable = canFork(snapshot);
  const turnForkable = canForkTurn(snapshot);
  // Until the rows hold a turn end, the settled view's one (acpmux opened the chat from it) stands in
  // (cmuxterm-hq#9655), so the fork is offered from the first settled frame.
  const forkSeq = latestForkSeq(snapshot.rows) ?? newestSettledForkSeq(snapshot.settled);
  /// Whether `/side` and `/fork` can fork into a new tab where no side chat opens beside it: Fork
  /// Conversation's rule (`forkRefusal`); a working chat now, an idle one via its latest finished
  /// turn (`forkSeq`, cmuxterm-hq#9655).
  const tabForkable = forkRefusal(snapshot) !== "unavailable" && (snapshot.isWorking || forkSeq !== undefined);
  const forkAny = forksAnyTurn(snapshot);
  // Edit and resend (cx-ncc.60): rebuilt when editable prompts change, not per streamed row.
  // A running chat still allows editing an earlier completed prompt: editResend forks through its
  // preceding turn while this branch keeps running. Same served/connected gate as forks, but not
  // `forkable`, which excludes a working chat (Leo, 2026-10-24). A chat on another machine forks
  // only into its own tab (RemoteAcpmuxWire), never in this pane, so it edits nothing.
  const editsServed = snapshot.canFork && connected && snapshot.origin !== "remote";
  const lastEditTurns = useRef<EditableTurns | undefined>(undefined);
  const rowsForEdits = editsServed ? snapshot.rows : NO_ROWS;
  // acpmux's answer for the chat (a Claude Code profile under any family name edits every turn).
  const editFamily = forkAny;
  const stableEditSeqs = useMemo(
    () => (lastEditTurns.current = trackEditableTurns(rowsForEdits, editFamily, lastEditTurns.current)).seqs,
    [rowsForEdits, editFamily],
  );
  // Each prompt's own turn, for the Fork under its bubble; rebuilt only when turns change.
  // Tracked across snapshots so a streamed row reads only the rows after it (cmux#48711). The cache
  // is state-held, not a ref written in render: a replayed or dropped render only re-derives it.
  const [promptTurnsCache] = useState<{ last?: PromptTurns }>(() => ({}));
  const rowsForPromptTurns = turnForkable ? snapshot.rows : NO_ROWS;
  const stablePromptSeqs = useMemo(
    () => (promptTurnsCache.last = trackPromptTurns(rowsForPromptTurns, promptTurnsCache.last)).seqs,
    [rowsForPromptTurns, promptTurnsCache],
  );
  // Retry with another model (cx-ncc.62): models the composer's picker lists for the chat's harness
  // (hidden left out, aliases folded, session's own added) that it can run now; same array while unchanged.
  const pickerSession = useMemo(
    () => ({
      harness: snapshot.summary?.harness,
      model: snapshot.summary?.model,
      configOptions: snapshot.summary?.configOptions,
    }),
    [snapshot.summary?.harness, snapshot.summary?.model, snapshot.summary?.configOptions],
  );
  const pickerState = usePickerCatalog(snapshot.catalog, pickerSession, snapshot.sessions);
  const pickerCatalog = pickerState.catalog;
  // The chat's agent CLI health (cx-ny85), from this Mac's acpmux on the pane's own connection
  // (cx-jlzsf); none for a chat on another machine or in the cloud.
  const [readHealth, setHarnessHealth] = useState<HarnessHealth>();
  const [signInNoticeVisible, setSignInNoticeVisible] = useState(false);
  /// An agent CLI update on offer (hq#2569 #12): the model chip's dot and picker row, not a banner.
  const [updateOffer, setUpdateOffer] = useState<UpdateOffer>();
  // A fresh chat has no summary but its composer names a harness: read that harness's health so
  // Log In works before the first send. Before acpmux lists harnesses, the catalog's first is read.
  const harnessesListed = useHarnessesListed();
  const healthHarness = composerHealthHarness(snapshot, pickerCatalog, harnessesListed);
  const healthLocal =
    !snapshot.summary?.peer &&
    snapshot.summary?.hostKind !== "cloud" &&
    (snapshot.sessionId !== undefined || !directClient.current?.newChatPeer());
  /// The composer's agent runs on this Mac (composerAgentLocal), not with Cloud picked for a new chat.
  /// Health and sign-in are read only then; the folder's trust, rules and accounts stay `healthLocal`'s.
  /// An empty chat opened local still starts on Cloud when picked (`emptyLocalChat`).
  const agentLocal = composerAgentLocal(
    healthLocal,
    sandbox.mode,
    isNewChat(snapshot, newSession) ? undefined : snapshot.sessionId,
  );
  // A new chat starting on another of the person's machines: whether the composer's agent is set up
  // there (machineHarnesses.ts; Austin, 2026-11-12: "ideally we should check if the
  // model that is selected is supported on that machine as well but this should just work").
  const machinePeer = snapshot.sessionId
    ? undefined
    : snapshot.summary?.peer || directClient.current?.newChatPeer() || undefined;
  const machineReady =
    machinePeer !== undefined &&
    environmentReady({
      id: machinePeer,
      label: machinePeer,
      kind: "ssh",
      ...(snapshot.peerConnected?.[machinePeer] !== undefined
        ? { connected: snapshot.peerConnected[machinePeer] }
        : {}),
      ...(snapshot.peerStates?.[machinePeer] !== undefined ? { state: snapshot.peerStates[machinePeer] } : {}),
    });
  const machineAgents = useMachineHarnesses(catalogSource, machinePeer, machineReady);
  const machineSelected = switchView.intent?.harness ?? healthHarness;
  const machineCheck = useMachineHarnessCheck({
    peer: machinePeer,
    selected: machineSelected,
    verdict: machineHarnessVerdict(machineSelected, machineAgents),
    switching: switchView.intent !== undefined,
    // The model picker's pick of that agent (DefaultComposerChips `onHarness`).
    switchTo: (harness) => void callNative("chat.new", { harness }).catch(() => undefined),
  });
  /// `harness.health {id, refresh?, rescan?}` answered by this Mac's acpmux (the Harnesses page asks
  /// by that name); `{}` for a chat on another machine or with no acpmux connection. Stable per chat;
  /// the Harnesses page re-reads when it changes.
  const readHarnessHealth = useCallback(
    async (params: Record<string, unknown>): Promise<{ health?: HarnessHealth | null }> => {
      const client = directClient.current;
      // This Mac's CLIs, for the Harnesses page too; the composer's own read below also needs `agentLocal`.
      if (!client || !healthLocal) return {};
      const row = await client.harnessHealth(String(params.id ?? ""), {
        refresh: params.refresh === true,
        rescan: params.rescan === true,
      });
      return { health: (row as HarnessHealth | undefined) ?? null };
    },
    [healthLocal],
  );
  /// The Harnesses page's host calls; `harness.health` goes to acpmux (above).
  const harnessesNative = useCallback(
    (method: string, params: Record<string, unknown> = {}) =>
      method === "harness.health" ? readHarnessHealth(params) : callNative(method, params),
    [readHarnessHealth],
  );
  // After a Log In in a terminal tab, or after signing in via Settings > Models while blocked,
  // returning to the chat rechecks health and session auth; so does a host-run `harness.update`.
  const healthStale = useRef(false);
  const authBlockedRef = useRef(false);
  const lastAuthFocusRecheck = useRef(0);
  const [healthRecheck, setHealthRecheck] = useState(0);
  const [authRouteVersion, setAuthRouteVersion] = useState(0);
  const recheckHealth = useCallback(() => setHealthRecheck((count) => count + 1), []);
  useEffect(() => subscribeHarnessHealth(recheckHealth), [recheckHealth]);
  const harnessUpdated = useCallback(() => notifyHarnessHealthChanged(), []);
  const recheckAuth = useCallback(() => {
    setAuthRouteVersion((version) => version + 1);
    setHealthRecheck((count) => count + 1);
  }, []);
  const healthRechecked = useRef(0);
  useEffect(() => {
    const recheck = () => {
      if (isPageHidden(document)) return;
      if (healthStale.current) {
        healthStale.current = false;
        lastAuthFocusRecheck.current = Date.now();
        recheckAuth();
        return;
      }
      if (!authBlockedRef.current) return;
      const now = Date.now();
      if (now - lastAuthFocusRecheck.current < 1000) return;
      lastAuthFocusRecheck.current = now;
      recheckAuth();
    };
    window.addEventListener("focus", recheck);
    const stopVisibility = subscribePageVisibilityWake(recheck);
    return () => {
      window.removeEventListener("focus", recheck);
      stopVisibility();
    };
  }, [recheckAuth]);
  useEffect(() => {
    if (!healthHarness || !agentLocal) {
      setHarnessHealth(undefined);
      return;
    }
    // Reconnecting keeps the last answer on screen; the read follows the connect.
    if (!connected) return;
    let live = true;
    // Only a recheck's fetch asks acpmux to check again.
    const refresh = healthRecheck !== healthRechecked.current;
    healthRechecked.current = healthRecheck;
    void readHarnessHealth({
      id: healthHarness,
      ...(refresh ? { refresh: true } : {}),
    })
      .then((reply) => {
        // A reply a newer read replaced changes nothing, the remembered answer included.
        if (!live) return;
        knownHarnessHealth.set(healthHarness, reply.health ?? undefined);
        setHarnessHealth(reply.health ?? undefined);
      })
      .catch(() => undefined);
    return () => {
      live = false;
    };
  }, [connected, healthHarness, agentLocal, healthRecheck, readHarnessHealth]);
  // Another chat's harness draws its last known health this render (no notice popping in late).
  const harnessHealth =
    healthHarness && agentLocal
      ? readHealth?.id === healthHarness
        ? readHealth
        : knownHarnessHealth.has(healthHarness)
          ? knownHarnessHealth.get(healthHarness)
          : readHealth
      : undefined;
  // Every harness this Mac's acpmux last found signed out, for the model picker's rail (cx-ae9eb):
  // read once the direct client connects (a restored pane connects after first render) and after a Log In.
  const [signedOut, setSignedOut] = useState<Record<string, string>>({});
  // The same rows, for Harness updates available (harnessUpdateList.ts): every outdated agent CLI.
  const [healthRows, setHealthRows] = useState<readonly unknown[]>([]);
  const healthRowsRef = useRef(healthRows);
  healthRowsRef.current = healthRows;
  // The chat's folder, where a login terminal opens.
  const cwdRef = useRef(snapshot.summary?.cwd);
  cwdRef.current = snapshot.summary?.cwd;
  const loginCatalog = useRef(pickerState.catalog);
  loginCatalog.current = pickerState.catalog;
  // A Log In's terminal is followed until the harness reads signed in or lists models, each look
  // re-reading the lists (acpmux re-probes a harness whose sign-in files changed), then auth is
  // read at once: a login in a split beside the composer never takes the pane's focus.
  const followLogin = useCallback(
    (harness: string) =>
      watchLogin(harness, {
        check: async (id) => {
          const { health } = await readHarnessHealth({ id, refresh: true });
          await rereadHarnesses(queryClient).catch(() => undefined);
          return health ?? undefined;
        },
        // Ollama lists its local models signed out too: only its own check shows the sign-in took.
        listed: (id) =>
          id !== "ollama" &&
          loginCatalog.current.harnesses.some((h) => (h.acpmuxHarness ?? h.id) === id && h.models.length > 0),
        signedIn: recheckAuth,
      }),
    [readHarnessHealth, recheckAuth, queryClient],
  );
  const openLogIn = useCallback(
    (harness: string, login: string) => {
      healthStale.current = true;
      followLogin(harness);
      return callNative("tab.open", loginTerminal(login, cwdRef.current)).then(
        () => true,
        () => false,
      );
    },
    [followLogin],
  );
  const signedOutRechecked = useRef(0);
  // A sign-in in any terminal re-probes its harness, which then lists models: read the rows again.
  const listedKey = listedHarnessesKey(pickerState.catalog);
  useEffect(() => {
    const client = directClient.current;
    // A read matching what the pane holds keeps its objects: each new copy redrew the whole pane,
    // three times as a restored chat opened.
    if (!connected || !client || !agentLocal) {
      setSignedOut((held) => (Object.keys(held).length ? {} : held));
      setHealthRows((held) => (held.length ? [] : held));
      return;
    }
    let live = true;
    // After a Log In, acpmux rechecks: its last rows would still say signed out.
    const refresh = healthRecheck !== signedOutRechecked.current;
    signedOutRechecked.current = healthRecheck;
    void Promise.resolve()
      .then(() => client.harnessHealthRows(refresh ? { refresh: true } : {}))
      .then((rows) => {
        if (!live) return;
        const read = signedOutHarnesses(rows);
        setSignedOut((held) => (sameValue(held, read) ? held : read));
        setHealthRows((held) => (sameValue(held, rows) ? held : rows));
      })
      .catch(() => undefined);
    return () => {
      live = false;
    };
  }, [connected, agentLocal, healthRecheck, catalogSource, listedKey]);
  // Every outdated agent CLI on this Mac for the model menus (Leo 2026-11-12, ask-3fdf0982ec): the
  // chat's own via its offer (Restart Chat follows), others updated in place.
  const harnessName = useCallback(
    (id: string) => agentName(id, catalog.find((entry) => entry.id === id)?.name),
    [catalog],
  );
  // Menus list only offered harnesses: not hidden ones (the `cmux` router fallback runs Claude
  // Code's `claude`, updated by its row), terminals or model routers.
  const harnessOffered = useCallback(
    (id: string) => catalog.find((entry) => entry.id === id)?.pickable !== false,
    [catalog],
  );
  const ownHarnessUpdatesOnly = useOwnHarnessUpdatesOnly();
  const harnessUpdates = useHarnessUpdateList({
    rows: healthRows,
    offer: updateOffer,
    own: healthHarness,
    nameFor: harnessName,
    native: callNative,
    onUpdated: harnessUpdated,
    offered: harnessOffered,
    // A one-agent app look (Claude Code app profile) offers only the chat's own agent's update.
    ownOnly: ownHarnessUpdatesOnly,
  });
  // The forum's current rules on this Mac (hq#2570), pinned above the composer: read on connect or
  // chat open and at each turn's start and end, when the agent is told unread rules. None for a
  // chat on another machine or in the cloud.
  const [rules, setRules] = useState<ForumRule[]>([]);
  const turnWorking = snapshot.isWorking;
  // A streaming reply grows the transcript at its end: a declared layout move.
  useStreamAppendDeclaration(turnWorking);
  // Only once the summary says where the chat runs: a remote chat never shows this Mac's rules.
  const rulesLocal = snapshot.summary !== undefined && healthLocal;
  useEffect(() => {
    const client = directClient.current;
    // Equal rules (every chat switch reads them) keep the held list: a new equal list rerendered the
    // whole pane before a switch's first frame painted.
    const show = (next: ForumRule[]) => setRules((held) => (sameJson(held, next) ? held : next));
    if (!connected || !client || !rulesLocal) {
      show([]);
      return;
    }
    let live = true;
    void Promise.resolve()
      .then(() => client.forumRules())
      .then((reply) => live && show(forumRules(reply)))
      // An older acpmux without the forum, or a failed read: no rules rather than stale ones.
      .catch(() => live && show([]));
    return () => {
      live = false;
    };
  }, [connected, rulesLocal, snapshot.sessionId, turnWorking]);
  // Add Credits… (accessOffer.ts): the app's paid-plan path, run on click. An older app that did
  // not run it says so rather than nothing happening.
  const access = useMemo<AccessOffer>(
    () => ({
      addCredits: () =>
        void callNative("action.run", { id: ACCESS_ACTIONS.addCredits }).catch(
          sayActionRefusal(notices.transient, () =>
            translate("composer.offloadNotRun", {
              action: translate("access.addCredits"),
            }),
          ),
        ),
    }),
    [notices],
  );
  // A page without a session checks its own selected target (NewTabScreen), never a guessed one.
  const setChatRoute = useCallback(async (sessionId: string, routeId: string | null): Promise<string | void> => {
    const client = directClient.current;
    if (!client) throw new Error("acpmux.notConnected");
    try {
      await client.setChatRoute(sessionId, routeId);
    } catch (error) {
      const candidate =
        error && typeof error === "object" ? (error as { reason?: unknown; data?: { reason?: unknown } }) : undefined;
      const reason = typeof candidate?.reason === "string" ? candidate.reason : candidate?.data?.reason;
      if (reason !== "route.account_home_mismatch") throw error;
      const forked = await client.forkToAccount(sessionId, routeId);
      markDocumentBecameChat();
      await callNative("chat.persistSession", { sessionId: forked }).catch(() => undefined);
      return forked;
    }
  }, []);
  const { routeChanging, routeAuthPending, settleRoute, switchRoute } = useRouteAuthSwitch(
    setChatRoute,
    useCallback(() => setAuthRouteVersion((version) => version + 1), []),
  );
  // The read keeps its identity across drops and reconnects: a new `read` is a new selection to
  // useSessionAuth, which drops its answer and reads "Checking…" (authBlock), drawing the composer
  // twice with Send disabled (Leo, 2026-11-22: "idk if the waiting for agent service nonsense has anything to do with it").
  // With no connection the read fails, keeping the chat's answer; the reconnect rereads it
  // (`authObservation`) and replaces it only if it differs.
  const authConnected = useRef(connected);
  authConnected.current = connected;
  const readAuth = useCallback<NonNullable<SignIn["readSessionAuth"]>>(
    (query, refresh) =>
      authConnected.current && directClient.current
        ? directClient.current.sessionAuth(query, refresh)
        : Promise.reject(new Error("acpmux.notConnected")),
    [],
  );
  const authEpoch = authRouteVersion;
  // A turn's start or end and the link returning each reread the chat's sign-in, keeping the answer meanwhile.
  const authObservation = (snapshot.isWorking ? 1 : 0) + (connected ? 2 : 0);
  // Before the first prompt there is no session id: ask acpmux about the composer's displayed
  // harness. An unknown target stays unknown, never a sign-in card. A started chat whose next message
  // runs on another harness (held fork pick, pending switch) asks about that one: the chat it leaves
  // never blocks the send that leaves it (cmux#65995).
  const heldForkPick = useHeldFork(snapshot.sessionId);
  const waitingSwitch = switchView.intent && !switchView.intent.shown ? switchView.intent.harness : undefined;
  const authQuery = composerAuthQuery({
    ...(snapshot.sessionId ? { sessionId: snapshot.sessionId } : {}),
    ...(healthHarness ? { harness: healthHarness } : {}),
    ...((heldForkPick?.harness ?? waitingSwitch) ? { next: heldForkPick?.harness ?? waitingSwitch } : {}),
    ...(snapshot.summary?.cwd ? { cwd: snapshot.summary.cwd } : {}),
    local: agentLocal,
  });
  const {
    auth: sessionAuth,
    pending: authPending,
    revalidating: authRevalidating,
    recheck: recheckSession,
  } = useSessionAuth(authQuery, readAuth, authEpoch, healthRecheck, authObservation);
  // Unsigned local accounts now render in the fused composer top strip rather than a floating notice card.
  const targetSignInHealth: HarnessHealth | undefined = undefined;
  useEffect(() => {
    settleRoute(snapshot.sessionId, authRevalidating);
  }, [authRevalidating, settleRoute, snapshot.sessionId]);
  const harnessAuth = useMemo(() => harnessAuthStates(healthRows), [healthRows]);
  const [activeFamilyRoutes, setActiveFamilyRoutes] = useState<ReadonlySet<string>>(() => new Set());
  useEffect(() => {
    const client = directClient.current;
    if (!connected || !client || !healthLocal) {
      setActiveFamilyRoutes((held) => (held.size ? new Set() : held));
      return;
    }
    let live = true;
    void Promise.resolve()
      .then(() => client.routes())
      .then((reply) => {
        if (!live) return;
        const next = boundFamilyRoutes(reply);
        setActiveFamilyRoutes((held) =>
          held.size === next.size && [...next].every((id) => held.has(id)) ? held : next,
        );
      })
      .catch(() => undefined);
    return () => {
      live = false;
    };
  }, [connected, healthLocal, healthRecheck, authRouteVersion]);
  const authPreflightPending = isAuthPreflightPending(routeChanging, routeAuthPending, snapshot.sessionId, authPending);
  const healthFamily =
    snapshot.summary?.family ??
    catalog.find((entry) => entry.id === healthHarness)?.family ??
    (healthHarness ? agentKey(healthHarness) : undefined);
  const healthHasActiveRoute = Boolean(
    (healthFamily && activeFamilyRoutes.has(healthFamily)) || (healthHarness && activeFamilyRoutes.has(healthHarness)),
  );
  const healthUnsigned = isHarnessUnsigned(healthHarness, sessionAuth, harnessAuth, {
    ...(healthFamily ? { accountFamily: healthFamily } : {}),
    pending: authPreflightPending,
    local: agentLocal,
    hasSignIn: Boolean(snapshot.summary?.authSource),
    hasActiveRoute: healthHasActiveRoute,
  });
  useEffect(() => {
    authBlockedRef.current = authBlocksSend(sessionAuth) || healthUnsigned;
  }, [sessionAuth, healthUnsigned]);
  const healthUnsignedBlock = healthUnsigned
    ? (() => {
        const brand = shortUnsignedBrand(healthHarness, healthHarness ? harnessName(healthHarness) : undefined);
        return brand ? `No ${brand} account connected. Add an account to send messages.` : t("harnesses.signIn");
      })()
    : undefined;
  const authBlock = authPreflightPending
    ? t("harnesses.checking")
    : authBlocksSend(sessionAuth)
      ? authText(sessionAuth, t)
      : healthUnsignedBlock;
  const signIn = useMemo<SignIn>(
    () => ({
      signedOut,
      harnessAuth,
      activeFamilyRoutes,
      sessionAuth,
      authPending: authPreflightPending,
      recheckSession,
      recheckHealth,
      recheckAuth,
      readSessionAuth: readAuth,
      authEpoch,
      authRefresh: healthRecheck,
      authObservation,
      loginSession: (auth = sessionAuth) => {
        healthStale.current = true;
        void sessionLogin(
          auth,
          (params) => callNative("tab.open", params),
          snapshot.summary?.cwd,
          () => callNative("action.run", { id: CONNECT_ACTIONS.cloudSignIn }),
        ).catch(() => undefined);
      },
      logIn: (harness, login) => void openLogIn(harness, login),
      openLogIn,
    }),
    [
      signedOut,
      harnessAuth,
      activeFamilyRoutes,
      sessionAuth,
      authPreflightPending,
      recheckSession,
      recheckHealth,
      recheckAuth,
      readAuth,
      authEpoch,
      healthRecheck,
      authObservation,
      snapshot.summary?.cwd,
      openLogIn,
    ],
  );
  // The composer's Account menu: local chats use this Mac's acpmux routes; owner-connected peer /
  // Cloud V3 chats use a scoped handle that only lists and switches routes on that peer machine.
  const peerAccountsAllowed = canSwitchPeerChatAccounts({
    connected,
    healthLocal,
    origin: snapshot.origin,
    sessionId: snapshot.sessionId,
    summary: snapshot.summary,
    peerConnected: snapshot.peerConnected,
    daemonSupportsPeerAccountSwitch: snapshot.canSwitchPeerAccount === true,
  });
  const chatAccounts = useMemo<ChatAccounts | undefined>(
    () =>
      connected && healthLocal
        ? {
            list: async (sessionId) => {
              const client = directClient.current;
              if (!client) throw new Error("acpmux.notConnected");
              return readChatAccounts(await client.routes(sessionId));
            },
            listFamily: async (family) => {
              const client = directClient.current;
              if (!client) throw new Error("acpmux.notConnected");
              return readChatAccounts(await client.routes(), family);
            },
            set: switchRoute,
            setDefault: async (family, routeId) => {
              const client = directClient.current;
              if (!client) throw new Error("acpmux.notConnected");
              await client.setFamilyRoute(family, routeId);
              recheckAuth();
            },
            add: async (account) => {
              await postNative("account.add", account);
              // A new route can serve other models: acpmux reads the harnesses again (cmux#68911).
              recheckAuth();
            },
            // A new Claude or ChatGPT login signs in in place; once it did, acpmux checks the
            // harnesses again and the picker's models follow (cmux#68911).
            signIn: localAccountSignIn({
              client: () => directClient.current ?? undefined,
              openURL: (url) => {
                void tryChipHost("browser.openIn", { url, browserId: "default" }).then((ok) => {
                  if (!ok) void callChipHost("browser.openIn", { url, browserId: "cmux" }).catch(() => undefined);
                });
              },
              onSignedIn: recheckAuth,
            }),
            // A CLI with one login of its own signs in with the command acpmux names for it, in a
            // terminal tab on this click; coming back to the chat checks the harnesses again.
            logIn: (harness) => {
              healthStale.current = true;
              followLogin(harness);
              return openAccountLogin(
                healthRowsRef.current,
                catalogRef.current,
                harness,
                cwdRef.current || undefined,
                callNative,
              );
            },
          }
        : peerAccountsAllowed
          ? buildPeerChatAccounts({
              routes: (sessionId) => {
                const client = directClient.current;
                if (!client) throw new Error("acpmux.notConnected");
                return client.routes(sessionId);
              },
              set: switchRoute,
            })
          : undefined,
    [connected, healthLocal, peerAccountsAllowed, switchRoute, recheckAuth, followLogin],
  );
  const loginCommand = chatLoginCommand(catalog, snapshot.summary?.harness, harnessHealth);
  // A new chat centers its composer under the hero.
  const handoff = snapshot.handoff?.record;
  const reviewing = reviewingHandoff(snapshot);
  // Until the handoff is read the pane draws no review (rare): the composer and a new chat's hero
  // stay, and an arriving review replaces them (Leo 2026-10-19: the composer left for the read on
  // every open, switch and reconnect).
  const freshChat = !reviewing && isNewChat(snapshot, newSession);
  /// The chat's start folder (startFolder.tsx): host's folder for a new chat or the user's pick, for
  /// every start (agent row, harness pick, first Send). Undefined: the host fills the agent-home folder.
  const startFolder = freshChat && !snapshot.sessionId ? projectDraft || undefined : undefined;
  const startFolderRef = useRef(startFolder);
  startFolderRef.current = startFolder;
  /// The folder question, while the chat it was asked for is still shown.
  const visitNow = trustVisit();
  const pendingFolder = inThisVisit(folderAsk, snapshot.sessionId, visitNow) ? folderAsk : undefined;
  // One hard stop for composer sends and every callback released by Trust. Confirmation hides the
  // question before the host answers, so it stays blocked while that saves. Another chat shown
  // meanwhile has no folder question and is not held.
  const confirmingHere = inThisVisit(folderConfirming, snapshot.sessionId, visitNow);
  // A machine that refused the new chat's start holds Send too: the chat shown is this Mac's, not its.
  const blockSend = Boolean(pendingFolder) || confirmingHere || Boolean(authBlock) || Boolean(peerRefusal);
  // `snapshot.catalog` is `catalog` (the snapshot carries the fetched one).
  const continueAvailable = canContinueIn(snapshot);
  /// Takes acpmux's trust refusal of a prompt (useFolderTrustAsk.ts): the question shows for the
  /// named folder; `again` sends the held prompt after Trust.
  const peerTrustStarted = useRef<(() => void) | undefined>(undefined);
  const trustRefused = useRef<((error: unknown, again?: () => void, declined?: () => void) => boolean) | undefined>(
    undefined,
  );
  const trustCancelEpoch = useRef(0);
  const pendingTrustRefusal = useRef<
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
  >(undefined);
  const trustRouteOwner = useRef<
    | {
        client: AcpmuxDirectClient;
        generation: number;
        sessionId?: string;
        cancelEpoch: number;
      }
    | undefined
  >(undefined);

  /// Keeps a send's gesture for the prompt acpmux held behind the trust question (heldPrompt.ts).
  const holdPrompt = useRef<(() => void) | undefined>(undefined);
  /// Puts a prompt refused for folder trust into the pane's hold (trustHeld.ts) with its gesture, in
  /// the chat it was sent in: shown in that chat's queue, sent in order after Trust.
  const holdRefused = useRef<
    (text: string, attachments: ComposerAttachment[], error: unknown, sentFrom: SentFrom) => void
  >(() => undefined);
  /// The chat and folder shown, read when a prompt goes (a refusal may come after the person moved on).
  const shownFrom = useRef<() => SentFrom>(() => ({
    chat: undefined,
    cwd: undefined,
  }));
  // A folder without a trust answer is asked about beside the chat's other permission asks once
  // known (a new chat's chosen one before its first prompt). No prompt goes until Trust; acpmux
  // refuses one (`trust_gate.rs`).
  const lastMarks = useRef<RowMarks | undefined>(undefined);
  const marks = useMemo(() => (lastMarks.current = markRows(snapshot.rows, lastMarks.current)), [snapshot.rows]);
  const promptCount = marks.prompts.length;
  const cloudV2TurnSaid = cloudV2TurnRefusal(
    snapshot.sessionId ?? undefined,
    snapshot.summary,
    promptCount,
    snapshot.isWorking,
  );
  const cloudV2TurnNotice = cloudV2TurnSaid?.key === cloudV2TurnDismissed ? undefined : cloudV2TurnSaid;
  const dismissCloudV2TurnNotice = () => setCloudV2TurnDismissed(cloudV2TurnSaid?.key);
  const answersTrust = snapshot.origin !== "remote" || snapshot.answersTrust === true;
  const trustAsk = useFolderTrustAsk(
    trustSource,
    {
      sessionId: snapshot.sessionId,
      cwd: snapshot.summary?.cwd ?? (snapshot.sessionId ? undefined : projectDraft),
      family: snapshot.summary?.family || snapshot.summary?.harness,
      prompts: promptCount,
      authority: trustAuthority,
      visit: trustVisit,
      reread: newTabAdoptions,
      runs: promptCount > 0 || snapshot.isWorking || (snapshot.summary?.turnCount ?? 0) > 0,
    },
    answersTrust,
    !directClient.current?.trustPeer && healthLocal && snapshot.origin !== "remote" && snapshot.origin !== "peer",
    blockSend,
  );
  // A no-folder recovery must not beat a trust answer made during its session switch. Trust/Undo
  // and trust refusals advance the revision, read via ref because the host action handler outlives
  // the installing render.
  const trustRevision = useRef(trustAsk.revision);
  trustRevision.current = trustAsk.revision;
  const trustRoute = trustAsk.refused;
  trustRefused.current = trustRoute;
  peerTrustStarted.current = trustAsk.started;
  // The connection's action table outlives renders; Retry must read the current folder/auth gate.
  const retryAfterTrust = useRef(trustAsk.retry);
  retryAfterTrust.current = trustAsk.retry;
  const cancelTrustResend = useCallback(() => {
    const client = directClient.current;
    client?.cancelTrustRefusals();
    trustCancelEpoch.current += 1;
    pendingTrustRefusal.current = undefined;
    trustAsk.cancelResend();
  }, [trustAsk]);
  const routeClient = trustRenderedOwner.current?.client;
  trustRouteOwner.current = routeClient
    ? {
        client: routeClient,
        generation: trustRenderedOwner.current?.generation ?? routeClient.trustGeneration,
        sessionId: trustRenderedOwner.current?.sessionId ?? snapshot.sessionId,
        cancelEpoch: trustCancelEpoch.current,
      }
    : undefined;
  useEffect(() => {
    const pending = pendingTrustRefusal.current;
    const client = directClient.current;
    const owner = trustRouteOwner.current;
    if (
      !pending ||
      !client ||
      pending.client !== client ||
      pending.generation !== client.trustGeneration ||
      pending.cancelEpoch !== trustCancelEpoch.current ||
      !owner ||
      owner.client !== client ||
      owner.generation !== pending.generation ||
      (pending.sessionId !== undefined && client.shownSession()?.sessionId !== pending.sessionId)
    )
      return;
    if (trustRoute(pending.error, pending.again, pending.declined)) pendingTrustRefusal.current = undefined;
  }, [trustRoute]);
  /// The ask whose card has a deny's instructions open: it stays the single card (`heldOnCard`).
  const [draftAsk, setDraftAsk] = useState<AcpmuxPermission>();
  const individualPermission =
    heldOnCard(draftAsk, snapshot.permission, snapshot.permissionGroups) ??
    (askOnSingleCard(snapshot.permission, snapshot.permissionGroups) ? snapshot.permission : undefined);
  // Asks of sub-sessions below this chat (subagents/childAsks.ts): the oldest shows here, answered
  // through this chat, while the chat has no ask of its own.
  const belowAsks = useMemo(
    () => childAsks([...(snapshot.asks ?? []), ...(snapshot.groupedAsks ?? [])], snapshot.sessions, snapshot.sessionId),
    [snapshot.asks, snapshot.groupedAsks, snapshot.sessions, snapshot.sessionId],
  );
  const childAsk = individualPermission ? undefined : belowAsks[0];
  // Search files reads the session's folder through whoever runs it: the acpmux client (or mock
  // daemon), else the native host.
  const fileRoot = snapshot.summary?.cwd;
  // The + menu's Attach Screenshot…, Attach Window… and Record Screen… (composer/screenCapture.ts):
  // a still returns to the composer as an image, a recording as a video link chip, only to the chat
  // the capture started in.
  const captureChat = useRef(snapshot.sessionId);
  useLayoutEffect(() => {
    captureChat.current = snapshot.sessionId;
  }, [snapshot.sessionId]);
  const captureScreen = useCallback(async (mode: CaptureMode) => {
    const taken = await takeCapture(mode, callNative, () => captureChat.current);
    if (taken?.kind === "recording") composerHandle.current?.attach(taken.attachment);
    return taken?.kind === "still" ? taken.file : undefined;
  }, []);
  const uploadFiles = useCallback(
    (files: File[], cancelled?: UploadCancelled, progress?: UploadProgressReport) =>
      uploadDropped(
        files,
        callNative,
        (rest, restCancelled, restProgress) => uploadToMachine(rest, callNative, restCancelled, restProgress),
        cancelled,
        progress,
      ),
    [],
  );
  // A chat on this Mac links a dropped or pasted folder, or a file no block takes, in place.
  const localPaths = useCallback(
    (kind: DroppedKind, files: File[], gestureAt?: number) =>
      kind === "drop"
        ? pushedDropPaths(files, () => droppedPaths(kind, files, callNative, gestureAt))
        : kind === "paste"
          ? pushedPastePaths(files, () => droppedPaths(kind, files, callNative, gestureAt))
          : droppedPaths(kind, files, callNative, gestureAt),
    [],
  );
  const searchFiles = useCallback<FileSearchSource>(
    (query) =>
      callNative("file.search", {
        ...(fileRoot ? { path: fileRoot } : {}),
        query,
        limit: FILE_SEARCH_LIMIT,
      }),
    [fileRoot],
  );
  const chatShellRuns = useMemo(
    () => allShellRuns.filter((run) => run.sessionId === snapshot.sessionId),
    [allShellRuns, snapshot.sessionId],
  );
  // Shell output does not move its block. Keep fold boundaries stable until a command starts or
  // leaves this chat, so output chunks cannot invalidate historical folds.
  const lastMessageBreaks = useRef<readonly number[]>([]);
  const messageBreaks = useMemo(() => {
    const next = chatShellRuns.map((run) => run.startedAt).sort((a, b) => a - b);
    // One shared empty array for chats with no command (`shapeAhead` used it).
    if (next.length === 0) return (lastMessageBreaks.current = NO_MESSAGE_BREAKS);
    const previous = lastMessageBreaks.current;
    if (next.length === previous.length && next.every((at, index) => at === previous[index])) return previous;
    return (lastMessageBreaks.current = next);
  }, [chatShellRuns]);
  // Inline `/btw` asides (aside/btwNotes.ts): rows of their chat's transcript, not acpmux's.
  const [btwNotes] = useState(() => new BtwNotes());
  const btwSnapshot = useSyncExternalStore(btwNotes.subscribe, btwNotes.snapshot, btwNotes.snapshot);
  const hasBtwNotes = btwSnapshot.some((note) => note.sessionId === snapshot.sessionId);
  /// True while a New Tab prompt start is handing off into the chat view so the premounted
  /// transcript never unmounts to flash EmptyState and remount before the first prompt row lands.
  const [startingPrompt, setStartingPrompt] = useState(false);
  useEffect(() => {
    if (startingPrompt && snapshot.rows.length > 0) setStartingPrompt(false);
  }, [startingPrompt, snapshot.rows.length]);
  /// A fresh chat shows its empty state until it holds a prompt, a command it ran, or a
  /// side question (its aside is a transcript row).
  const freshView = freshChat && chatShellRuns.length === 0 && !hasBtwNotes && !startingPrompt;
  // The chat's name as the chat list shows it: never acpmux's generated name (`claude-2`);
  // "New chat" before it has a title.
  const chatName = snapshot.summary ? sessionTitle(snapshot.summary, t) : t("sidebar.newChat");
  // Header Path (Settings > Agent Chat, agentPane.display.headerBreadcrumb; off by default): the
  // title leads with the chat's repository and branch as a slash path (header/ThreadTitle.tsx).
  const headerBreadcrumbOn = useHeaderBreadcrumb();
  const titleCwd = snapshot.summary?.cwd;
  const titleWorktree = snapshot.summary?.worktree;
  const titleBranch = snapshot.summary?.branch;
  const titleOnCloud = snapshot.summary?.hostKind === "cloud";
  const titleTrail = useMemo(
    () =>
      headerBreadcrumbOn
        ? headerBreadcrumb({
            cwd: titleCwd,
            worktree: titleWorktree,
            branch: titleBranch,
            cloud: titleOnCloud,
          })
        : undefined,
    [headerBreadcrumbOn, titleCwd, titleWorktree, titleBranch, titleOnCloud],
  );
  // One stable caller per place for the draw functions' inline callbacks, per chat (pane/paneHeld.ts).
  const held = usePaneHeld(snapshot.sessionId);
  // Running subagents sit in the tray above the composer; one that ended leaves a line where it
  // ended (subagents/runningTray.ts).
  const trayPlacement = useSubagentTrayPlacement();
  const [goalHatPlaceArm] = useState(() => experimentArm(goalHatPlace));
  const [approvedPlanArm] = useState(() => experimentArm(approvedPlanPlace));
  // A live customization's Apply / Discard / Undo / Save as profile (customizeBar/), off by default.
  const [customizeBarArm] = useState(() => experimentArm(customizeBarPlace));
  const customizeBar = useCustomizeBar(customizeBarArm !== "off", snapshot.isWorking);
  const doneLines = useRef<DoneLineCache>(new Map());
  const childDoneLines = useRef<DoneLineCache>(new Map());
  const shownSessionId = snapshot.sessionId ?? snapshot.summary?.sessionId;
  // The native transcript's socket (nativeTranscript/, Experiments `nativeTranscript`, default off).
  const nativeLink = useCallback(() => directClient.current?.nativeLink(), []);
  // The turn as the composer hat reads it, through the Stop hysteresis (composer/turnPresence.ts):
  // a turn ending and the next starting a few hundred ms later (queued prompt, steer, subagent
  // notice) must not redraw the running lines. Leo, 2026-11-24: "composer hat seems to be getting a lot of flickers recently. it
  // needs to stay tight like the composer".
  const hatWorking = useStopPresence(snapshot.isWorking, shownSessionId).shown;
  // Open folds as the transcript view draws them: Normal is `expanded`; Thinking and Verbose also
  // open each finished turn's "Worked for" (conversation/viewFolds.ts). One object per change, so
  // turns are not reshaped per event.
  // The chat's detail level (chatDetail.ts): Messages draws bubbles only; Normal, Thinking and
  // Verbose draw the transcript, opening more.
  const chatDetail = useChatDetail(shownSessionId);
  // Show Verbose Transcript (palette): this chat to Verbose and back.
  useVerboseToggleCommand(shownSessionId);
  const chatPresentation = presentationOfDetail(chatDetail);
  // Normal (default) draws no thoughts for most harnesses; Thinking, Verbose, and Gemini /
  // Antigravity sessions keep thoughts so tool calls do not strip them (thoughts.ts).
  const listedSession = shownSessionId
    ? snapshot.sessions.find((entry) => entry.sessionId === shownSessionId)
    : undefined;
  const configModel = snapshot.summary?.configOptions?.find(
    (opt) => opt.category === "model" || opt.id === "model",
  )?.currentValue;
  const chatThoughts = showsThoughts(chatDetail, {
    family: snapshot.summary?.family,
    harness: snapshot.summary?.harness ?? snapshot.summary?.sessionStart?.harness ?? listedSession?.harness,
    model:
      snapshot.summary?.model ??
      snapshot.summary?.confirmedModel ??
      snapshot.summary?.sessionStart?.model ??
      configModel ??
      listedSession?.model,
  });
  // Verbose draws each hook's run (conversation/hookRun.ts); the other levels leave them out.
  const chatHooks = showsHooks(chatDetail);
  // Leo's alternate -ing verbs need the explicit Rotate setting; otherwise this context stays
  // empty and the live line is the bare translated Thinking label.
  const statusVerbConfig = useStatusVerbConfig();
  const language = usePaneLanguage();
  const thinkingVerbs = statusVerbConfig.mode === "rotate" ? thinkingVerbsFor(language) : undefined;
  const chatView = transcriptViewOfDetail(chatDetail);
  const chatViewRef = useRef(chatView);
  chatViewRef.current = chatView;
  const viewToggled = viewToggles.get(chatView) ?? NO_FOLD_TOGGLES;
  const folds = useMemo(() => viewFolds(chatView, expanded, viewToggled), [chatView, expanded, viewToggled]);
  // Who runs this chat when not the person (managedBy.ts): the line over the composer shows only
  // while that manager drives (`managerDrivingUntil`), not on a chat it only dispatched or that went
  // quiet (Leo, 2026-11-03: "i feel like it's put out there too often").
  const [takenOverAt, setTakenOverAt] = useState(0);
  const chatManager = useMemo(
    () => (isTakenOver(shownSessionId) ? undefined : managedBy(shownSessionId, snapshot.sessions)),
    // takenOverAt: the person's Hide, read back from the store.
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [shownSessionId, snapshot.sessions, takenOverAt],
  );
  const drivingUntil = useMemo(() => {
    const now = Date.now();
    // Rows carry a peer's clock (SSH, Cloud): local time is the peer's plus the offset.
    const peerUntil = managerDrivingUntil(
      chatManager,
      snapshot.rows,
      snapshot.queue.map((entry) => entry.message),
    );
    const until = peerUntil === undefined ? undefined : peerUntil + (snapshot.clockOffsetMs ?? 0);
    return until !== undefined && until > now ? until : undefined;
  }, [chatManager, snapshot.rows, snapshot.queue, snapshot.clockOffsetMs]);
  // One timer to the window's end clears the line; cleared when chat, rows or window change and on
  // unmount.
  const [drivingExpired, setDrivingExpired] = useState<number | undefined>(undefined);
  useEffect(() => {
    // A queued manager message keeps it (Infinity) until the queue changes: no timer.
    if (drivingUntil === undefined || !Number.isFinite(drivingUntil)) return;
    const timer = setTimeout(() => setDrivingExpired(drivingUntil), Math.max(0, drivingUntil - Date.now()));
    return () => clearTimeout(timer);
  }, [drivingUntil]);
  const manager = drivingUntil !== undefined && drivingExpired !== drivingUntil ? chatManager : undefined;
  // The Chief whose prompts this chat draws "Sent from" (conversation/sentFrom.ts).
  const chatChief = useMemo(() => chiefOf(shownSessionId, snapshot.sessions), [shownSessionId, snapshot.sessions]);
  const freshAgents = useMemo(
    () => [...subagentsIn(snapshot.rows, snapshot.subagentViews).values()],
    [snapshot.rows, snapshot.subagentViews],
  );
  /// A subagent's pane tab name (subagentPanes.ts subagentTabTitle): its own, else its task, else "Subagent".
  const subagentTitle = (id: string) =>
    subagentTabTitle(
      freshAgents.find((agent) => agent.id === id),
      t("tray.kind.subagent"),
    );
  // The mark its row draws, also drawn by its pane's tab (subagentPanes.ts `subagentRowMark`).
  const senderBadge = useSenderIconLook().badge;
  const chatMark = knownMark(snapshot.summary?.harness, snapshot.summary?.family);
  const subagentMark = (id: string) =>
    subagentRowMark(
      freshAgents.find((agent) => agent.id === id),
      chatMark,
      senderBadge,
    );
  // For callbacks with a stable identity (showSubagent names a pane's tab and icon with them).
  const subagentTitleRef = useRef({ title: subagentTitle, mark: subagentMark });
  subagentTitleRef.current = { title: subagentTitle, mark: subagentMark };
  const workflowAdapter = useMemo(createWorkflowAdapter, []);
  const workflows = useMemo(
    () => (workflowLabsEnabled && shownSessionId ? workflowAdapter(freshAgents, shownSessionId) : []),
    [workflowLabsEnabled, workflowAdapter, freshAgents, shownSessionId],
  );
  const workflowRequest = useMemo(() => workflowPaneRequest(subagentView), [subagentView]);
  const selectedWorkflowAgent = useMemo(
    () =>
      [...workflows]
        .reverse()
        .find((workflow) => workflow.runId === workflowRequest?.runId)
        ?.agents.find((agent) => agent.agentId === workflowRequest?.agentId),
    [workflows, workflowRequest],
  );
  const readWorkflowAgent = useCallback(
    (request: SubagentTranscriptRequest & { before?: number; after?: number }) =>
      // l10n-allow: internal transport error; the transcript surface renders its own localized state.
      directClient.current?.readWorkflowAgent(request) ?? Promise.reject(new Error("Not connected")),
    [],
  );
  const workflowTranscript = useWorkflowTranscript(
    subagentView,
    shownSessionId,
    workflowLabsEnabled,
    selectedWorkflowAgent,
    readWorkflowAgent,
    snapshot.connection,
  );
  // A subagent's own transcript for a line needing its whole reply (SubagentReportLine.tsx), read
  // via one stable getter so a streaming subagent wakes no transcript row.
  const subagentViewsRef = useRef(snapshot.subagentViews);
  subagentViewsRef.current = snapshot.subagentViews;
  const readSubagentView = useCallback((id: string) => subagentViewsRef.current?.[id], []);
  // A subagent the loaded rows do not hold whole (old, or its stop kept but not its work): its pane
  // reads its own records (subagents/subagentOwnLog.ts `needsOwnLog`), loading until they come,
  // empty if none, never the chat's rows (Leo, 2026-11-07: "is this your sub-agent, or is this
  // literally just a duplicate of you?"; 2026-11-12: "NO MESSAGES DISPLAYED?").
  const subagentReadsOwnLog = useMemo(
    () =>
      !!subagentView &&
      needsOwnLog(subagentView, {
        rows: snapshot.rows,
        views: snapshot.subagentViews,
        wholeHistory: !snapshot.canLoadOlder,
      }),
    [subagentView, snapshot.rows, snapshot.subagentViews, snapshot.canLoadOlder],
  );
  const readSubagentLog = useCallback(
    (id: string, onNewest?: (records: OwnLogRecord[]) => void) =>
      // l10n-allow: internal transport error; the subagent pane renders its own localized state.
      directClient.current?.readSubagentLog(id, onNewest) ?? Promise.reject(new Error("Not connected")),
    [],
  );
  // A finished subagent's whole last reply from its own records, for a report card's Show more when
  // loaded rows no longer hold it (subagents/wholeReport.ts).
  const subagentHarness = snapshot.summary?.harness;
  const readSubagentReply = useCallback(
    async (id: string) =>
      lastSubagentReply(
        foldOwnLog(id, await readSubagentLog(id), {
          session: shownSessionId,
          harness: subagentHarness,
        }).views[id],
      ),
    [readSubagentLog, shownSessionId, subagentHarness],
  );
  const selectedSubagent = subagentView ? freshAgents.find((agent) => agent.id === subagentView) : undefined;
  const chatFamilyOrHarness = (
    snapshot.summary?.family ??
    snapshot.summary?.harness ??
    snapshot.summary?.sessionStart?.harness ??
    listedSession?.harness ??
    ""
  ).toLowerCase();
  const isAntigravityChat =
    chatFamilyOrHarness === "antigravity" ||
    chatFamilyOrHarness === "agy" ||
    chatFamilyOrHarness.startsWith("antigravity-") ||
    chatFamilyOrHarness.startsWith("antigravity_") ||
    chatFamilyOrHarness.startsWith("agy-") ||
    chatFamilyOrHarness.startsWith("agy_");
  const subagentPullsTranscript = shouldPullSubagentTranscript({
    paneId: subagentView,
    isWorkflowRequest: Boolean(workflowRequest),
    canPullTranscript: isAntigravityChat && Boolean(shownSessionId),
    kind: selectedSubagent?.kind,
    agentId: selectedSubagent?.agentId,
  });
  const awaitingAntigravityAgentId = Boolean(
    subagentView &&
    !workflowRequest &&
    isAntigravityChat &&
    selectedSubagent &&
    selectedSubagent.kind !== "workflow" &&
    selectedSubagent.state === "running" &&
    !selectedSubagent.agentId &&
    !snapshot.subagentViews?.[subagentView]?.length,
  );
  const subagentTranscript = useSubagentTranscript(
    subagentPullsTranscript ? subagentView : undefined,
    shownSessionId,
    subagentPullsTranscript ? selectedSubagent?.agentId : undefined,
    selectedSubagent,
    readWorkflowAgent,
    snapshot.connection,
    subagentView ? snapshot.subagentViews?.[subagentView]?.length : undefined,
  );
  const pulledTranscript = workflowTranscript.rows
    ? workflowTranscript
    : subagentTranscript.rows
      ? subagentTranscript
      : undefined;
  // The background tasks panel's drill-in reads a subagent's records by the same rule.
  const backgroundOwnLogReads = useMemo(
    () => ({
      chat: { session: shownSessionId, harness: subagentHarness },
      read: readSubagentLog,
      connected,
      ...(isAntigravityChat ? { readTranscript: readWorkflowAgent, connection: snapshot.connection } : {}),
    }),
    [
      shownSessionId,
      subagentHarness,
      readSubagentLog,
      connected,
      isAntigravityChat,
      readWorkflowAgent,
      snapshot.connection,
    ],
  );
  const { log: ownLogged, loading: ownLoading } = useOwnLog(
    subagentView && !workflowRequest && !subagentPullsTranscript && !awaitingAntigravityAgentId && subagentReadsOwnLog
      ? subagentView
      : undefined,
    { session: shownSessionId, harness: snapshot.summary?.harness },
    readSubagentLog,
    connected,
  );
  const childThoughts =
    selectedSubagent && (selectedSubagent.harness || selectedSubagent.model || selectedSubagent.spawnModel)
      ? showsThoughts(chatDetail, {
          harness:
            selectedSubagent.harness ??
            snapshot.summary?.harness ??
            snapshot.summary?.sessionStart?.harness ??
            listedSession?.harness,
          model: selectedSubagent.model ?? selectedSubagent.spawnModel,
        })
      : chatThoughts;
  const childRows = useMemo(() => {
    if (pulledTranscript?.rows) {
      if (!workflowRequest && selectedSubagent && pulledTranscript.rows.length > 0) {
        const footer = subagentFooter(selectedSubagent, pulledTranscript.rows);
        return footer ? [...pulledTranscript.rows, footer] : pulledTranscript.rows;
      }
      return pulledTranscript.rows;
    }
    if (awaitingAntigravityAgentId) return [];
    if (!subagentView) return undefined;
    const chat = { rows: snapshot.rows, views: snapshot.subagentViews };
    const own = { log: ownLogged, loading: ownLoading };
    const view = subagentPaneView(subagentView, chat, own, NO_EXPANDED);
    return withSubagentLines(view, childDoneLines.current, workflowLabsEnabled) as AcpmuxRow[];
  }, [
    subagentView,
    snapshot.rows,
    snapshot.subagentViews,
    ownLogged,
    ownLoading,
    workflowLabsEnabled,
    pulledTranscript?.rows,
    workflowRequest,
    selectedSubagent,
    awaitingAntigravityAgentId,
  ]);
  // The changes card names the branch under the Transcript Work Log (turnChanges/sessionRows.ts).
  useEffect(() => setSessionBranch(snapshot.summary?.branch), [snapshot.summary?.branch]);
  // Transcript Work Log (Settings > Advanced > Experiments): recolors key off the root attribute
  // (conversation/transcriptWorkLog.css).
  const workLog = useExperimentSwitch("transcriptWorkLog");
  useEffect(() => void document.documentElement.toggleAttribute("data-transcript-work-log", workLog), [workLog]);
  // Names this chat's start calls gave its sub-sessions, for a "Sent to" row whose chat left the
  // session list (conversation/startedNames.ts); same map while no start was added.
  const lastStartedNames = useRef<StartedNames | undefined>(undefined);
  const subsessionNames = useRowsValue(
    rowsRef,
    useCallback((rows: readonly AcpmuxRow[]) => {
      const started = startedNames(rows, lastStartedNames.current);
      lastStartedNames.current = started;
      return started.names;
    }, []),
    Object.is,
    snapshot.rows,
    clientSnapshot.rows,
    "started",
  );
  // Same set while it holds the same calls: memoized parts (Session Info, summary card) read it,
  // and its rows are new on every snapshot.
  const askedToolCalls = useSameValue(
    useMemo(
      () => pendingToolCalls(snapshot),
      // oxlint-disable-next-line react-hooks/exhaustive-deps -- the asks' inputs, not the whole snapshot
      [snapshot.rows, snapshot.permission, snapshot.permissionGroups],
    ),
  );
  // Rows before turns fold their work and silent turns go to the hat. A kept tail's open turn draws
  // as running until acpmux says whether it runs (direct.ts `tailMidTurn`), so the attach moves no
  // row. Composer, Stop and clock read `isWorking`.
  const rowsWorking = snapshot.isWorking || snapshot.tailMidTurn === true;
  // A recap dismissed with no client to drop its row (a sleeping Cloud chat) leaves the list here.
  const recapsDismissed = useSyncExternalStore(subscribeRecapDismissed, dismissedRecapKeys, dismissedRecapKeys);
  const allSourceRows = useMemo(() => {
    const rows = filterPermissionRows(snapshot.rows, snapshot.permissionGroups, individualPermission?.permissionId);
    // Consecutive thoughts per step merge, empty ones drop; at levels with no thoughts (Normal) only
    // the streaming one stays (conversation/thoughts.ts); one newest "While you were away" card
    // (conversation/oneRecap.ts).
    const recapped = oneRecap(withHookRuns(rows, chatHooks), () => recapsDismissed);
    // An ended turn's rows keep the thought the live turn drew until it is off screen, so the end
    // takes nothing out from under a reader (conversation/turnEndKeep.ts). Shaped again when it lets go.
    void turnEndLetGo;
    // The rows on screen now (the live turn's, while it works): the end draws only the work rows
    // the reader saw while it ran, until they are off screen (turnEndKeep.ts `undrawnTurnRows`).
    const keep = turnEndKeep.current!;
    const kept = keep.keptFor(shownSessionId, rowsWorking, recapped, transcriptOnScreen.current?.());
    return shapeThoughts(withTurnEndKept(withoutTurnEndHidden(recapped, keep.hidden), kept), rowsWorking, chatThoughts);
  }, [
    snapshot.rows,
    snapshot.permissionGroups,
    individualPermission,
    rowsWorking,
    chatThoughts,
    recapsDismissed,
    chatHooks,
    shownSessionId,
    turnEndLetGo,
  ]);
  // A call the permission panel asks about is drawn by the panel's row while waiting
  // (withoutAskedCalls).
  const panelAsks = useMemo(() => groupAskedCalls(snapshot.permissionGroups), [snapshot.permissionGroups]);
  // Chats this agent started: cards in its transcript, chips in replies (started/startedSessions.ts),
  // with the started-session-cards experiment on. An offer's started task stays on its suggested
  // tasks card. The list keeps its object while its content is the same, so the transcript and
  // reply chips (a context) do not redraw.
  const startedOn = startedCardsShown();
  // Kept while each entry is the same object (direct.ts keeps an unchanged session's entry), so a
  // streamed snapshot neither searches the transcript nor rebuilds the list. Always read: the
  // summary card and tray list them, experiment or not.
  const spawnedFresh = snapshot.sessionId ? spawnedSessions(snapshot.sessions, snapshot.sessionId) : NO_SPAWNED;
  const spawnedKept = useRef<readonly AcpmuxSessionEntry[]>(NO_SPAWNED);
  if (!sameItems(spawnedKept.current, spawnedFresh)) spawnedKept.current = spawnedFresh;
  const spawned = spawnedKept.current;
  // Every chat it started, offers' included, with live state: Session Info's Subagents rows (the
  // summary card's with it off) and the tray. A chat on a Cloud VM or other machine lists the
  // children its daemon reports with its session (RemoteAcpmuxWire `_acpmux/watch`). New list only
  // when an entry changes.
  const childSessions = useMemo(
    () => (spawned.length ? startedSessions(spawned, snapshot.sessionId, { doing: true }) : NO_STARTED),
    [spawned, snapshot.sessionId],
  );
  // Only a chat it started can be an offer's started task: rows are read only when there is one.
  const offered =
    startedOn && spawned.length
      ? [...offerChildren(snapshot.rows)].filter((id) => spawned.some((entry) => entry.sessionId === id)).join("\n")
      : "";
  const startedFresh = useMemo(
    () =>
      startedOn && spawned.length
        ? startedSessions(spawned, snapshot.sessionId, {
            exclude: new Set(offered.split("\n")),
          })
        : NO_STARTED,
    [startedOn, spawned, offered, snapshot.sessionId],
  );
  const startedKept = useRef<{
    fresh: readonly StartedSession[];
    started: readonly StartedSession[];
  }>({
    fresh: NO_STARTED,
    started: NO_STARTED,
  });
  if (startedKept.current.fresh !== startedFresh) {
    const nextStarted = startedFresh.length ? startedFresh : NO_STARTED;
    startedKept.current = sameJson(startedKept.current.started, nextStarted)
      ? { ...startedKept.current, fresh: startedFresh }
      : {
          fresh: startedFresh,
          started: nextStarted,
        };
  }
  const started = startedKept.current.started;
  const startedCache = useRef<StartedCache>(new Map());
  // Every listed session's full id in a reply is a chip too (started/sessionHover.ts).
  const otherIds = useMemo(
    () => (startedOn ? withSessionIds([], snapshot.sessions, snapshot.sessionId) : []),
    [startedOn, snapshot.sessions, snapshot.sessionId],
  );
  const mentionsKey = useMemo(() => startedMentionsKey(startedOn, started, otherIds), [startedOn, started, otherIds]);
  const startedMentions = useMemo<StartedMentions>(
    () => {
      const mentions = startedOn ? withSessionIds(sessionMentions(started), snapshot.sessions, snapshot.sessionId) : [];
      return mentions.length ? { mentions, open: openOfferChat } : NO_MENTIONS;
    },
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- what the chips name, not each status change
    [mentionsKey],
  );
  // Each session reference's hover card reads one store (started/SessionHoverCard.tsx). Every
  // reference to one of the reader's chats has it (agent link, session name, sender name; Leo,
  // 2026-11-05), experiment on or off: the experiment draws cards and name chips, not the hover.
  const hoverStore = useRef<SessionHoverStore | null>(null);
  hoverStore.current ??= new SessionHoverStore();
  useLayoutEffect(() => {
    hoverStore.current!.set(snapshot.sessions);
  }, [snapshot.sessions]);
  // The draft's pasted chat links name their chats from the same list (composer/deeplinkTitles.ts).
  useLayoutEffect(() => {
    const store = hoverStore.current!;
    setPageChats(store);
    return () => {
      if (pageChatStore() === store) setPageChats(undefined);
    };
  }, []);
  const sessionHover = useMemo<SessionHover>(() => ({ store: hoverStore.current!, open: openOfferChat }), []);
  // Sub-session cards read state from one store, so a change never redraws a turn
  // (subagents/subsessions.ts); a name opens its chat beside this one.
  const subsessionStore = useRef<SubsessionStore | null>(null);
  if (!subsessionStore.current) {
    // Made holding the first snapshot's list: the effect runs after the first render, and a received
    // line fixes its sender machine's slot when drawn (SenderChip, #50242), so an effect-filled store
    // left lines drawn at open without their machine. Nothing reads it yet, so no notify.
    subsessionStore.current = new SubsessionStore();
    subsessionStore.current.set(snapshot.sessions);
  }
  useLayoutEffect(() => {
    subsessionStore.current!.set(snapshot.sessions);
  }, [snapshot.sessions]);
  // A hidden chat keeps the session list, not stores made from it (hq#21290: 100 open chats each
  // held a card and name index per listed chat). Shown again, stores are rebuilt from the latest
  // list before the first frame, without redrawing the pane.
  useLayoutEffect(() => {
    const stores = [hoverStore.current!, subsessionStore.current!];
    const sync = () => {
      const hidden = isPageHidden(document);
      for (const store of stores) {
        if (hidden) store.release();
        else store.restore();
      }
    };
    sync();
    const stopVisibility = subscribePageVisibilityWake(sync);
    return () => {
      stopVisibility();
      for (const store of stores) store.restore();
    };
  }, []);
  const subsessions = useMemo<Subsessions>(
    () => ({
      store: subsessionStore.current!,
      open: openOfferChat,
      openSender: openSenderChat,
      // A sender chip whose name acpmux resolves to no chat says so in a toast.
      senderMissing: notices.senderMissing,
    }),
    [notices],
  );
  /// The Quick Composer panel (`"surface": "quick"` in the host's ready reply) or a tab's pane.
  const [surface, setSurface] = useState<PaneSurface>("pane");
  const [previewHost, setPreviewHost] = useState(false);
  const quick = surface === "quick";
  // A turn started by something other than the person that said nothing to them leaves the
  // transcript for the composer hat as a finished line (conversation/silentTurns.ts; Leo,
  // 2026-11-25: "so...
  // why were these 0 text output from you (is that a personal setting on my end)"). Quick
  // Composer has no hat, so it keeps them.
  const silentSplit = useMemo(
    () => (quick ? { rows: allSourceRows, silent: NO_SILENT } : splitSilentTurns(allSourceRows, rowsWorking)),
    [quick, allSourceRows, rowsWorking],
  );
  // Rows before turns fold their work; Find searches them (closed folds included).
  const sourceRows = silentSplit.rows;
  // The last snapshot's turns and subagent rows: the next builds on them (turnViewFrom).
  const lastTurns = useRef<
    | {
        sessionId: string | undefined;
        turns: TurnView;
        subagents: SubagentRows;
      }
    | undefined
  >(undefined);
  const leftChatTurns = useRef(
    new Map<
      string,
      {
        sessionId: string | undefined;
        turns: TurnView;
        subagents: SubagentRows;
      }
    >(),
  );
  // Each chat folded ahead while idle (direct.ts `warmRows`) is shaped into turns now, so its first
  // open reuses them like a switch back (settled-page bench, chat_switch). Normal view only: other
  // views fold by an object built at open.
  const aheadFolds = useRef(new Map<string, Set<string>>());
  const shapeAheadFrom = useRef<(warmed: WarmedChat) => void>(() => undefined);
  shapeAheadFrom.current = (warmed) => {
    if (chatView !== "normal" || chatPresentation === "messages" || warmed.sessionId === shownSessionId) return;
    if (chatFolds.has(warmed.sessionId) || leftChatTurns.current.has(warmed.sessionId)) return;
    const expanded = new Set<string>();
    const live = shapeAhead(warmed, {
      expanded,
      doneLines: doneLines.current,
      workflowLabsEnabled,
      splitSilent: !quick,
      clockOffset: snapshot.clockOffsetMs,
      pastTurns: leftChatTurns.current,
    });
    aheadFolds.current.set(warmed.sessionId, expanded);
    // Rows as the transcript draws them (`turnRowsShownFrom`: no shell run or ask known yet),
    // measured ahead in an idle slot (transcriptKeptLayouts.ts `layoutAhead`).
    const shaped = leftChatTurns.current.get(warmed.sessionId);
    // A running turn draws live rows (turns.ts `warmLiveTurn`), not its folded shape: measured too,
    // after the rest, so a row of both takes its live height (settled-page bench, chat_switch stream:
    // live rows' text was prepared in the switch).
    if (shaped) layoutAhead(warmed.sessionId, shaped.subagents.rows, live);
    // Each pass deletes the oldest key, so the map holds at most the turns kept ahead
    while (aheadFolds.current.size > 8) aheadFolds.current.delete(aheadFolds.current.keys().next().value!);
  };
  const warmingClient = directClient.current;
  useEffect(() => warmingClient?.onWarmed((warmed) => shapeAheadFrom.current(warmed)), [warmingClient]);
  const supersededReplyIds = useMemo(
    () => (snapshot.supersededRows?.length ? new Set(snapshot.supersededRows) : undefined),
    [snapshot.supersededRows],
  );
  const turnRowsShown = useMemo(
    () =>
      turnRowsShownFrom({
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
        pastTurns: leftChatTurns,
        shownSessionId,
        heldCalls,
        callRelease,
        transcriptInView,
        heldRuns,
        heldWorked,
        heldWorkedClosing,
        turnEndKeep,
        transcriptOnScreen,
        snapshot: {
          isWorking: rowsWorking,
          canLoadNewer: snapshot.canLoadNewer,
          clockOffsetMs: snapshot.clockOffsetMs,
          turnStartedAtMs: snapshot.turnStartedAtMs,
          turnModelHeardAtMs: snapshot.turnModelHeardAtMs,
          summary: { family: snapshot.summary?.family },
          waitingSteers: snapshot.waitingSteers,
          heldFromAt: snapshot.heldFromAt,
        },
        messageBreaks,
        supersededReplyIds,
        foldsSeen,
        folds,
        heldFolds,
        chatShellRuns,
      }),
    [
      chatPresentation,
      chatThoughts,
      childThoughts,
      chatHooks,
      childRows,
      sourceRows,
      started,
      folds,
      rowsWorking,
      snapshot.canLoadNewer,
      snapshot.clockOffsetMs,
      snapshot.turnStartedAtMs,
      snapshot.turnModelHeardAtMs,
      snapshot.summary?.family,
      snapshot.waitingSteers,
      supersededReplyIds,
      snapshot.heldFromAt,
      messageBreaks,
      chatShellRuns,
      panelAsks,
      workflowLabsEnabled,
      shownSessionId,
      callRelease,
    ],
  );
  // The agent's newest question to the person, still waiting after another turn (turns.ts
  // `waitingAsks`, at most one per chat): pinned in the asks stack above the composer
  // (PendingAsks.tsx) until answered, followed up, or dismissed. Leo, 2026-11-06, on a question
  // another agent's message pushed out of reach: "perhaps persistent at the bottom".
  const waitingAskRows = useMemo(
    () => {
      const last = lastTurns.current;
      if (childRows || chatPresentation === "messages" || !last || last.sessionId !== shownSessionId) return NO_ROWS;
      return waitingAsks(last.turns);
    },
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- the view turnRowsShown shaped, read from its ref
    [turnRowsShown, childRows, chatPresentation, shownSessionId],
  );
  const [askDismissals, setAskDismissals] = useState(() => ({
    sessionId: shownSessionId,
    keys: dismissedAsks(shownSessionId),
  }));
  const activeAskDismissals =
    askDismissals.sessionId === shownSessionId ? askDismissals.keys : dismissedAsks(shownSessionId);
  // A card answered from this page leaves in the click's frame, before its prompt settles
  // (waitingAskStore.ts `givenAnswer`): the answer may queue behind a running turn.
  const answered = useSyncExternalStore(subscribeAnswers, answeredAsks, answeredAsks);
  const askedAway = useMemo(() => withAnswered(activeAskDismissals, answered), [activeAskDismissals, answered]);
  const pinnedAsks = useMemo(() => shownAsks(waitingAskRows, askedAway), [waitingAskRows, askedAway]);
  const dismissPinnedAsk = useCallback(
    (key: string) =>
      setAskDismissals({
        sessionId: shownSessionId,
        keys: dismissAsk(shownSessionId, key),
      }),
    [shownSessionId],
  );
  // All messages other sessions sent that the agent has not read (untaken steers, messages queued
  // behind the turn) form one group at the end (conversation/pendingMessages.ts), never loose rows
  // or composer-queue rows. A chat with none keeps its rows; otherwise the list is copied once per
  // change.
  const lastQueuedRows = useRef<readonly AcpmuxRow[] | undefined>(undefined);
  const queuedRows = useMemo(() => {
    if (childRows) return NO_ROWS;
    return (lastQueuedRows.current = queuedMessageRows(shownQueue, lastQueuedRows.current));
  }, [childRows, shownQueue]);
  // Find searches queued messages too: each is its own row in the waiting group (its `joined`
  // names them, chatFind.ts findRowIndex).
  const findRows = useMemo(() => searchablePendingRows(sourceRows, queuedRows), [sourceRows, queuedRows]);
  const lastPending = useRef<AcpmuxRow | undefined>(undefined);
  // Adjacent acpmux inbox notices draw as one (conversation/inboxNotice.ts); rows with none in a
  // run return unchanged.
  // The hat tucked to its pull tab (chatDisplay.ts TRAY_TUCKED_KEY; Leo, 2026-11-04).
  const trayTucked = useTrayTucked();
  // Where its tuck chevron and pull tab sit on the composer's top edge (chatDisplay.ts TRAY_HANDLE_KEY).
  const trayHandle = useTrayHandle();
  // Where the jump stack stands over the composer (jumpPlace.experiment.ts; Leo, 2026-11-21: "didn't
  // we say we wanted to move these to the side or smth?"): beside the hat's handle, never on it.
  const [jumpPlaceArm] = useState(() => experimentArm(jumpLatestPlace));
  // Hat handle placement: with the jump stack on the center line, the middle handle moves aside
  // (hatPillPlace.experiment.ts; Leo, 2026-11-22: "the composer hat hidden bit was the one to
  // move to the right. or left.").
  const [hatPillArm] = useState(() => experimentArm(hatPillPlace));
  const hatHandle = hatSide(jumpPlaceArm, trayHandle, hatPillArm);
  // Whether the bottom stack overlays the transcript's foot (today) or sits outside the scroller
  // (composerPlace.experiment.ts): off by default.
  const [composerPlaceArm] = useState(() => experimentArm(composerPlace));
  const transcriptRows = useMemo(() => {
    const last = lastTurns.current;
    let steers: readonly AcpmuxRow[] = NO_ROWS;
    if (!childRows && chatPresentation !== "messages" && last && last.sessionId === shownSessionId)
      steers = last.turns.pending ?? NO_ROWS;
    // A guest's prompt is a person's, not another session's message: it draws on its own with
    // Approve and Decline in view (conversation/QueuedMessageCard.tsx), never folded into the group.
    const people = queuedRows.filter(isPersonQueuedRow);
    const agents = people.length ? queuedRows.filter((row) => !isPersonQueuedRow(row)) : queuedRows;
    const group = pendingMessagesRow(steers, agents, lastPending.current);
    lastPending.current = group;
    const merged = mergeInboxNotices(turnRowsShown);
    // Waiting messages follow the chat's latest row, not a window's last (direct.ts `newerLeft`).
    const rows = snapshot.canLoadNewer ? merged : withWaitingRows(merged, group ? [...people, group] : people);
    return childRows ? rows : btwNotes.rows(rows, snapshot.sessionId, btwSnapshot);
  }, [
    chatPresentation,
    childRows,
    turnRowsShown,
    queuedRows,
    btwNotes,
    btwSnapshot,
    snapshot.sessionId,
    snapshot.canLoadNewer,
    shownSessionId,
  ]);
  // Consecutive failed prompts with one cause share a card (sendFailure.ts); a trust failure's card
  // offers Trust folder while untrusted, and its Retry waits while the folder's question is open
  // (acpmux would refuse it).
  const lastFailedRuns = useRef<ReadonlyMap<string, FailedRun> | undefined>(undefined);
  const runs = useMemo(
    () => (lastFailedRuns.current = failedRuns(transcriptRows, lastFailedRuns.current)),
    [transcriptRows],
  );
  // Card context changes only when what it shows does: Trust is a new function each render.
  const trustNow = useRef(trustAsk.trust);
  trustNow.current = trustAsk.trust;
  const canTrustFolder = answersTrust && !trustAsk.trusted && trustAsk.ask?.state !== "remote";
  const trustBlock = trustAsk.blocked?.reason;
  const failedSends = useMemo<FailedSends>(
    () => ({
      runs,
      ...(trustBlock ? { trustBlock } : {}),
      ...(canTrustFolder ? { trustFolder: () => trustNow.current() } : {}),
    }),
    [runs, trustBlock, canTrustFolder],
  );
  // A wide pane reserves a right summary column; a narrow one shows the summary as a popover under
  // the header button so it never covers the composer controls.
  // Leo, 2026-10-21: "no layout shift then a fast fade in, instant if cached". Switching in place
  // (chat.select) to a cold-read chat fades its transcript in; one drawn from a kept tail
  // (direct.ts drawKeptTail) shows on the landing frame. The page's first chat is revealed by the
  // host (pane.painted).
  const forkSwitching = snapshot.forkPending?.switching === true;
  // A chat read with nothing in it (a new chat: its first prompt enters as a live row) has nothing
  // to fade in, an in-place account/model-switch fork already renders the chat in place, and a chat
  // whose kept tail drew after the switch's hold gave up (a slow host read under load, a reconnect)
  // is cached all the same: it shows at once. Rows that show before the chat is read (a live event,
  // or a prompt sent, while a slow attach is out) are on screen already: the fade never takes them
  // back to nothing, and what the read adds under them shows as it lands.
  const { opened, coldOpenShown } = useOpenedState({
    shownSessionId,
    drewKeptTail: snapshot.drewKeptTail === true,
    chatRead: snapshot.chatRead === true,
    freshView,
    rows: transcriptRows,
    forkSwitching,
  });
  /// The shown chat, read by a permission card's deny with instructions (PermissionAsk) after the
  /// deny goes, never a render's stale copy.
  const shownChat = useRef(shownSessionId);
  useLayoutEffect(() => {
    shownChat.current = shownSessionId;
  }, [shownSessionId]);
  /// What the transcript shows now (the chat, or the subagent whose rows replace its own), for a
  /// `?message=` link's row awaiting draw (`reveal`). A row the reader leaves within the wait is
  /// dropped, not scrolled in: ids restart per session and a subagent's rows have chat-shaped ids.
  const shownSubagent = childRows ? subagentView : undefined;
  const shownView = useRef<string | undefined>(undefined);
  useLayoutEffect(() => {
    shownView.current = shownSubagent === undefined ? shownSessionId : `${shownSessionId}:subagent:${shownSubagent}`;
  }, [shownSessionId, shownSubagent]);
  // Sub-sessions this chat's agent started, for the summary card's Subagents list.
  const chatSubsessions = useMemo(
    () => ({
      rows: subsessionRows(snapshot.sessions, shownSessionId),
      onOpen: openOfferChat,
    }),
    [snapshot.sessions, shownSessionId],
  );
  const [workflowSideTabId, setWorkflowSideTabId] = useState<string>();
  const workflowSideTabOpener = useRef<HTMLElement | undefined>(undefined);
  const workflowSideTabFocusOnClose = useRef(false);
  const workflowSideTab = useMemo(
    () => (workflowLabsEnabled ? workflows.find((workflow) => workflow.id === workflowSideTabId) : undefined),
    [workflowLabsEnabled, workflows, workflowSideTabId],
  );
  const clearWorkflowSideTab = useCallback(() => {
    workflowSideTabFocusOnClose.current = false;
    workflowSideTabOpener.current = undefined;
    setWorkflowSideTabId(undefined);
  }, []);
  // The Background tasks panel opens from the chat's ⋯ menu and the running tray header
  // (SubagentTray.tsx `onOpenPanel`). A workflow side tab would cover it, so it closes; if already
  // open it stays as is. It opens as (or focuses) a tab in the chat's right column (Leo, 2026-11-03:
  // "it should be opening up on the
  // right pane as a tab instead of this"); a host with no tabs (gallery, Quick Chat's panel, older
  // app) keeps it in this pane's right column.
  const panelSession = snapshot.sessionId;
  const backgroundTabTitle = t("backgroundTasks.title");
  const openBackgroundHere = useCallback(() => {
    clearWorkflowSideTab();
    setBackgroundPanel(
      (panel) =>
        panel ?? {
          sessionId: panelSession,
          expanded: false,
          dismissed: new Set<string>(),
        },
    );
  }, [clearWorkflowSideTab, panelSession]);
  const openBackgroundPanel = useCallback(() => {
    if (ownBackgroundPane) return openBackgroundHere();
    void openBackgroundPane(callNative, backgroundTabTitle).then((opened) => {
      if (!opened) openBackgroundHere();
    });
  }, [ownBackgroundPane, openBackgroundHere, backgroundTabTitle]);
  // Composer hat, Session Info, and summary command rows open the deduped Background tasks panel
  // directly into that command's Background Task Output view (openBackgroundTasks.ts).
  const openBackgroundTask = useCallback(
    (target: BackgroundTaskTarget) => {
      if (panelSession) requestBackgroundFocus(panelSession, target);
      openBackgroundPanel();
    },
    [panelSession, openBackgroundPanel],
  );
  const backgroundFocus = useBackgroundFocus(backgroundPanel ? panelSession : undefined);
  const closeWorkflowSideTab = useCallback(() => {
    workflowSideTabFocusOnClose.current = true;
    setWorkflowSideTabId(undefined);
  }, []);
  useLayoutEffect(() => {
    if (workflowSideTabId !== undefined) return;
    if (!workflowSideTabFocusOnClose.current) return;
    workflowSideTabFocusOnClose.current = false;
    const opener = workflowSideTabOpener.current;
    workflowSideTabOpener.current = undefined;
    if (opener && document.contains(opener)) focusRoute(opener, "system", "focus the opener back after a dialog");
  }, [workflowSideTabId]);
  useEffect(() => {
    clearWorkflowSideTab();
  }, [shownSessionId, workflowLabsEnabled, clearWorkflowSideTab]);
  // Rows for the right-hand card (Summary, Session Info): the chat's rows as of scroll start, until
  // the scroll settles (summary/heldWhileScrolling.ts; Leo, 2026-10-25: "session summary on top right flickers when im scrolling thru the chat").
  const cardRows = useHeldWhileScrolling(snapshot.rows, shownSessionId);
  // Another chat, or the pane going, releases an unsettled scroll.
  useEffect(() => releaseReaderScroll, [shownSessionId]);
  const cardSnapshot = useMemo(
    () => (cardRows === snapshot.rows ? snapshot : { ...snapshot, rows: cardRows }),
    [snapshot, cardRows],
  );
  const sessionInfoSnapshot = useMemo(() => {
    const summary = withCloudMachineSummary(cardSnapshot.summary, cloudMachineID);
    return summary === cardSnapshot.summary ? cardSnapshot : { ...cardSnapshot, summary };
  }, [cardSnapshot, cloudMachineID]);
  const cloudRouteHostKind = cloudMachineID ? "cloud" : snapshot.summary?.hostKind;
  // The card also follows the newest rows, so a record the pane skips (a call under a closed fold)
  // that gives the card content redraws the pane (paneSnapshot.ts `callOnly`).
  const rowsHaveSummary = useRowsValue(
    rowsRef,
    chatHasSummaryContent,
    Object.is,
    cardRows,
    clientSnapshot.rows,
    "summary",
  );
  const summaryHasContent = rowsHaveSummary || chatSubsessions.rows.length > 0 || workflows.length > 0;
  const [shell, setShell] = useState<HTMLElement | null>(null);
  /// The chat's bottom stack (bottomStack.css): the transcript runs under it, its end kept above.
  const [dock, setDock] = useState<HTMLElement | null>(null);
  // A focused composer lifts every part of the stack's edge (composerStates.css) via the dock's
  // `data-focused`, set when the composer reports focus-visible while its prompt isn't the shell's
  // (Composer.tsx `onFocusEdge`); not a `.acpmux-dock:has(... :focus-visible)` rechecked per inserted
  // node (transcript-motion-model step 7).
  const dockLit = useRef(false);
  const dockNow = useRef<HTMLElement | null>(null);
  const prewarmOnComposerFocus = useRef<() => void>(() => undefined);
  const markDockEdge = useCallback((lit: boolean) => {
    dockLit.current = lit;
    dockNow.current?.toggleAttribute("data-focused", lit);
    if (lit) prewarmOnComposerFocus.current();
  }, []);
  useLayoutEffect(() => {
    dockNow.current = dock;
    dock?.toggleAttribute("data-focused", dockLit.current);
  }, [dock]);
  // A chat whose agent started others has content too: their rows under Subagents.
  const summaryCard = useSummaryCard(
    // The side panel and Background tasks take the right column: the Summary stays a popover then.
    useSummaryColumn(shell, artifact !== undefined || backgroundPanel !== undefined || freshView),
    summaryHasContent || childSessions.length > 0,
  );
  // Another chat closes the subagent view in the render that shows it, not in an effect (one frame
  // paired the old subagent id with the new chat's rows: an empty child view).
  const [subagentChat, setSubagentChat] = useState(shownSessionId);
  // Groups opened automatically, once each: a group the person closes stays closed.
  const [openedGroups, setOpenedGroups] = useState<ReadonlySet<string>>(() => new Set());
  // Open folds are per chat (row ids like `subagents-<seq>` repeat across chats); earlier chats'
  // folds are kept for switching back.
  const [chatFolds, setChatFolds] = useState<
    ReadonlyMap<
      string,
      {
        expanded: Set<string>;
        opened: ReadonlySet<string>;
        viewToggles: ReadonlyMap<TranscriptView, ReadonlySet<string>>;
        leftAt?: number;
      }
    >
  >(() => new Map());
  if (subagentChat !== shownSessionId) {
    setSubagentChat(shownSessionId);
    setSubagentView(undefined);
    // A pane opened on a subagent keeps it across a chat change the link made (a dropped socket, a
    // refused or timed-out attach: the chat goes away and comes back). It shows again in the render
    // that shows its chat (below) and waits on it meanwhile; only another chat shows that chat.
    const keptSubagent = ownSubagentPane
      ? keptPaneSubagent(
          requestedSubagent ?? subagentView,
          paneSubagentHome.current,
          shownSessionId,
          requestedSubagent !== undefined || subagentView === undefined,
        )
      : requestedSubagent;
    if (keptSubagent !== requestedSubagent) setRequestedSubagent(keptSubagent);
    const nowMs = Date.now();
    const keptRaw = shownSessionId === undefined ? undefined : chatFolds.get(shownSessionId);
    const kept = keptRaw ? foldsAfterTimeAway(keptRaw, keptRaw.leftAt, nowMs) : undefined;
    if (subagentChat !== undefined)
      setChatFolds(
        new Map(chatFolds).set(subagentChat, {
          expanded,
          opened: openedGroups,
          viewToggles,
          leftAt: nowMs,
        }),
      );
    // A never-shown chat opens with the folds its turns were shaped with (`shapeAhead`), since
    // turnViewFrom reuses turns only under the same folds object.
    const ahead = shownSessionId === undefined ? undefined : aheadFolds.current.get(shownSessionId);
    if (shownSessionId !== undefined) aheadFolds.current.delete(shownSessionId);
    setExpanded(kept ? new Set(kept.expanded) : (ahead ?? new Set()));
    setViewToggles(kept?.viewToggles ?? new Map());
    setOpenedGroups(kept?.opened ?? new Set());
  }
  // Returning to a hidden tab/pane after time away closes stale manually-opened tool/turn folds
  // while leaving auto-opened subagent history and Thinking/Verbose view toggles intact.
  const foldsHiddenAtRef = useRef<number | undefined>(undefined);
  useEffect(() => {
    return subscribePageVisibilityWake(() => {
      if (isPageHidden(document)) {
        foldsHiddenAtRef.current = Date.now();
        return;
      }
      const leftAt = foldsHiddenAtRef.current;
      foldsHiddenAtRef.current = undefined;
      if (leftAt !== undefined && Date.now() - leftAt >= FOLD_AWAY_RESET_MS) {
        setExpanded((current) => (current.size ? new Set() : current));
      }
    });
  }, []);
  // A page rebuilt after a hidden release restores its chat's folds (wake `folds`).
  const [wokenFolds, setWokenFolds] = useState<{ session: string; folds: PaneFolds } | undefined>(undefined);
  if (wokenFolds && shownSessionId !== undefined && subagentChat === shownSessionId) {
    setWokenFolds(undefined);
    if (wokenFolds.session === shownSessionId) {
      setExpanded(new Set([...wokenFolds.folds.expanded, ...expanded]));
      setOpenedGroups(new Set([...wokenFolds.folds.opened, ...openedGroups]));
      if (viewToggles.size === 0) setViewToggles(wokenFolds.folds.viewToggles);
    }
  }
  const foldsNow = useRef<{ session?: string } & PaneFolds>({
    expanded,
    opened: openedGroups,
    viewToggles,
  });
  foldsNow.current = {
    session: shownSessionId,
    expanded,
    opened: openedGroups,
    viewToggles,
  };
  // A subagent group starts open while its agents run in the working turn, in the render that first
  // draws it (agents left "running" by a cancel or reconnect in an earlier turn open none).
  const liveGroups = useMemo(
    () => (snapshot.isWorking ? runningGroups(snapshot.rows, snapshot.subagentViews) : []),
    [snapshot.isWorking, snapshot.rows, snapshot.subagentViews],
  );
  const newGroups = subagentChat === shownSessionId ? liveGroups.filter((id) => !openedGroups.has(id)) : [];
  if (newGroups.length > 0) {
    setOpenedGroups(new Set([...openedGroups, ...newGroups]));
    setExpanded((current) => new Set([...current, ...newGroups]));
  }
  // After the reset above: a pane opened on a subagent shows it in the render that first shows its
  // chat, not an effect later, so no frame draws the chat's rows first.
  // A pane opened on a subagent shows it only under the chat it was opened for, never under a chat the
  // page showed before switching to it.
  if (
    requestedSubagent &&
    shownSessionId &&
    subagentChat === shownSessionId &&
    (!ownSubagentPane || paneSubagentShowsUnder(paneSubagentHome.current, shownSessionId))
  ) {
    setSubagentView(requestedSubagent);
    setRequestedSubagent(undefined);
    if (ownSubagentPane) paneSubagentHome.current = shownSessionId;
  }
  // A subagent's pane shows the subagent with the composer relayed to it (Composer.tsx `relay`),
  // never the chat's queue, pull request or turn controls. Once it shows a chat ("Subagent of", a
  // branch pill, another harness), that chat's composer returns: prompts go to the chat shown.
  const readOnlySubagent =
    workflowRequest !== undefined ||
    (ownSubagentPane && (subagentView !== undefined || requestedSubagent !== undefined));
  // Find in Chat over the transcript (ChatFindScope); page actions read it via `findRef`.
  const findRef = useRef<ChatFind | undefined>(undefined);
  const openFold = useCallback((fold: string) => {
    const view = chatViewRef.current;
    // Thinking and Verbose open a turn's fold unless the reader closed it: forget that close.
    if (view !== "normal" && isWorkedFold(fold))
      setViewToggles((current) => {
        const toggled = current.get(view);
        if (!toggled) return current;
        const next = openViewTurnFold(turnRowsRef.current, toggled, fold);
        return next === toggled ? current : new Map(current).set(view, next);
      });
    else setExpanded((current) => (current.has(fold) ? current : new Set(current).add(fold)));
  }, []);
  // Folds a turn's end held open (turnRowsShown) become the reader's own before paint, so they
  // close only when the reader closes them.
  useLayoutEffect(() => {
    const { keys } = heldFolds.current;
    if (keys.size === 0) return;
    heldFolds.current = { session: heldFolds.current.session, keys: new Set() };
    for (const key of keys) openFold(key);
  });
  // A turn's "Worked for" always closes when the turn ends (Lucas, 2026-11-11:
  // "the Worked for should ALWAYS collapse when the turn has ended"): when the shown chat goes from
  // working to idle, its last turn's keys leave the open folds; the reader can reopen it. Read in
  // render (turnEndClose.ts: a turn's start and end draw the pane once each) so the folds close with
  // no extra frame; lines the reader opened in it are forgotten in a layout effect before paint.
  const [turnEnds] = useState(() => new TurnEndWatch());
  const closedTurn = closedTurnOf(turnEnds, shownSessionId, snapshot.isWorking, snapshot.rows);
  const foldsAfterTurn = foldsWithoutTurn(turnEnds, closedTurn, expanded);
  if (foldsAfterTurn) setExpanded(foldsAfterTurn);
  useLayoutEffect(() => {
    if (!closedTurn) return;
    // All keys name one turn (its prompt's and each steer's): resolve once, by the last key.
    const edits = new Set<string>();
    forgetInsideTurn(closedTurn.session, turnInsideIds(closedTurn.rows, closedTurn.keys.at(-1)!, edits), edits);
  }, [closedTurn]);
  const [inspectorOpen, setInspectorOpen] = useState(false);
  // Jump to latest shows over the stage's foot (VirtualTranscript); the bottom toast deck stands
  // above it meanwhile (toastLayer.css), so toasts never cover it. Written straight onto the pane's
  // main element, not pane state: the button toggles while scrolling and a render per scroll would
  // redraw Session Info and the rest.
  const paneMain = useRef<HTMLDivElement | null>(null);
  const jumpLatestShown = useRef(false);
  const jumpLatestUnderInspector = useRef(false);
  const markJumpLatest = useCallback(() => {
    paneMain.current?.toggleAttribute("data-jump-latest", jumpLatestShown.current && !jumpLatestUnderInspector.current);
  }, []);
  const setJumpLatestShown = useCallback(
    (shown: boolean) => {
      jumpLatestShown.current = shown;
      markJumpLatest();
    },
    [markJumpLatest],
  );
  const setPaneMain = useCallback(
    (element: HTMLDivElement | null) => {
      paneMain.current = element;
      markJumpLatest();
    },
    [markJumpLatest],
  );
  // The ··· menu's Text & Width popover (ChatDisplaySettings.tsx), anchored to the menu button.
  const [displayAnchor, setDisplayAnchor] = useState<HTMLElement | null>(null);
  const [deleteConfirmOpen, setDeleteConfirmOpen] = useState(false);
  const [deleteConfirmSession, setDeleteConfirmSession] = useState<string>();
  const deleteInFlight = useRef<{
    target: string;
    client: AcpmuxDirectClient;
    harness?: string;
  }>(undefined);
  const inspectorOpener = useRef<HTMLElement | undefined>(undefined);
  const inspectorOpenRef = useRef(false);
  const inspectorHiddenSurfaceRef = useRef(false);
  const closeInspector = useCallback(() => {
    inspectorOpenRef.current = false;
    setInspectorOpen(false);
  }, []);
  useLayoutEffect(() => {
    jumpLatestUnderInspector.current = inspectorOpen;
    markJumpLatest();
  }, [inspectorOpen, markJumpLatest]);
  useLayoutEffect(() => {
    if (inspectorOpen || !inspectorOpener.current) return;
    focusRoute(inspectorOpener.current, "system", "the inspector closed: its opener");
    inspectorOpener.current = undefined;
  }, [inspectorOpen]);
  const toggleInspector = useCallback(
    (open?: boolean) => {
      if (inspectorHiddenSurfaceRef.current) {
        inspectorOpenRef.current = false;
        setInspectorOpen(false);
        return false;
      }
      const next = typeof open === "boolean" ? open : !inspectorOpenRef.current;
      inspectorOpenRef.current = next;
      if (next) {
        clearWorkflowSideTab();
        inspectorOpener.current ??= document.activeElement instanceof HTMLElement ? document.activeElement : undefined;
      }
      setInspectorOpen(next);
      return next;
    },
    [clearWorkflowSideTab],
  );
  const sessionIdRef = useRef(snapshot.sessionId);
  sessionIdRef.current = snapshot.sessionId;
  // Chat part of its subagents' draft keys (subagents/subagentDrafts.ts), for the wake state.
  const subagentDraftChat = shownSessionId ?? chatName;
  const subagentDraftChatRef = useRef(subagentDraftChat);
  subagentDraftChatRef.current = subagentDraftChat;
  // The subagent (opened in place, else the one the pane opened on) or background tasks now shown,
  // for the wake state: a page rebuilt after a hidden release shows it, not the chat
  // (pane/paneSnapshot.ts).
  const subagentPaneNow = useRef<string | undefined>(undefined);
  subagentPaneNow.current = ownBackgroundPane
    ? BACKGROUND_PANE
    : ownSubagentPane
      ? (subagentView ?? requestedSubagent)
      : undefined;
  /// Opens the turn's changes in a diff tab right of the chat, like the header's Changes (Lawrence
  /// 2026-10-13: "when i click diff viewer it opens in new pane to right, not in a split in
  /// same webpage"; Leo, 2026-11-03: "just put it in a tab???"): the chat folder's diff on the chat's
  /// machine, or, for a folder outside a repository or a turn that changed a file outside it, the
  /// turn's own patch (turnChanges/viewChanges.ts). It never opens over the chat in this page
  /// (Lawrence 2026-11-03: "get rid of legacy code that opens
  /// in same webview as split"); with nothing diffable, nothing opens. Quick Chat's panel moves the
  /// chat into the main window first. Set below, once the header's actions exist.
  const diffBeside = useRef<(rowId: string, path?: string, mode?: QuickActionMode) => Promise<boolean>>(
    async () => false,
  );
  /// The header's Changes, opened (not toggled): the palette's Commit and Push land in its diff tab.
  const openChangesTab = useRef<() => void>(() => undefined);
  const openDiff = useCallback<OpenDiff>((rowId, path) => {
    void diffBeside.current(rowId, path).catch(() => false);
  }, []);
  // An output in the summary opens the changes of the last turn that wrote it (any spelling), at
  // that file.
  const openOutput = useCallback(
    (path: string) => {
      const change = lastChange(snapshot.rows, path);
      if (change) openDiff(change.rowId, change.path);
    },
    [snapshot.rows, openDiff],
  );
  // The Inspector's Background tasks and Servers read acpmux's process registry via the pane's
  // client; a reconnect makes a new client, so the source changes and they relist.
  const [clientEpoch, setClientEpoch] = useState(0);
  const [folderContinuation] = useState(() => new FolderContinuation());
  // The next new chat's extra folders reach the client that starts it (new after a reconnect).
  // The composer names the pane's own Cloud or peer machine, but a start there names no peer, so
  // the client knows it as `local` (ownMachineFolders).
  const paneMachine =
    snapshot.summary?.peer || (snapshot.summary?.hostKind === "cloud" && snapshot.summary.host) || "local";
  // Only a start here takes them: a Cloud or Sandboxed start carries no extra folders (cmux#34403).
  const extraFoldersSent = sandbox.mode === "persistent" ? extraFolderDraft : undefined;
  useEffect(() => {
    directClient.current?.setNewChatFolders(ownMachineFolders(extraFoldersSent, paneMachine));
  }, [extraFoldersSent, paneMachine, clientEpoch]);
  const continuationProject = useRef(projectDraft);
  const continuationProjectGeneration = useRef(0);
  useLayoutEffect(() => {
    if (continuationProject.current !== projectDraft) continuationProjectGeneration.current += 1;
    continuationProject.current = projectDraft;
  }, [projectDraft]);
  // Session changes are fenced by the live client generation, even before React renders;
  // invalidating on snapshot.sessionId would cancel recovery on its own destination render.
  useLayoutEffect(() => {
    folderContinuation.invalidate();
    return () => folderContinuation.invalidate();
  }, [folderContinuation, projectDraft, clientEpoch]);

  const processSource = useMemo<ProcessSource>(
    () => ({
      listProcesses: (sessionId, recent, endedWithin) =>
        directClient.current?.listProcesses(sessionId, recent, endedWithin) ?? Promise.reject(new Error()),
      listFinishedPage: (sessionId, limit, cursor) =>
        directClient.current?.listFinishedProcessesPage(sessionId, limit, cursor) ?? Promise.reject(new Error()),
      listProcessCalls: (sessionId, calls) =>
        directClient.current?.listProcessCalls(sessionId, calls) ?? Promise.reject(new Error()),
      watchProcesses: (listener) => directClient.current?.watchProcesses(listener) ?? (() => undefined),
    }),
    // eslint-disable-next-line react-hooks/exhaustive-deps -- a new client is a new source
    [clientEpoch],
  );
  const stopProcess = useCallback(
    (id: string) => directClient.current?.killProcess(id) ?? Promise.reject(new Error()),
    [],
  );
  // The Inspector's running-limit stepper (session-info/SubagentLimitStepper.tsx).
  const setRunningLimit = useCallback(
    (sessionId: string, maxRunning: number | null, from?: number) =>
      directClient.current?.setRunningLimit(sessionId, maxRunning, from) ?? Promise.reject(new Error()),
    [],
  );
  const reconnectMcp = useCallback(
    (server: string) => directClient.current?.reconnectMcp(server) ?? Promise.reject(new Error()),
    [],
  );
  // Session Info shows: every listed chat's usage is read now (direct.ts `refreshUsage`).
  const refreshUsage = useCallback(() => directClient.current?.refreshUsage(), []);
  // Session Info's Changes row reads the folder's git changes (session-info/changeCounts.ts).
  const readLiveTree = useCallback(
    () =>
      snapshot.sessionId
        ? (directClient.current?.liveTreeStatus(snapshot.sessionId) ?? Promise.resolve(undefined))
        : Promise.resolve(undefined),
    [snapshot.sessionId],
  );
  const readChanges = useCallback(
    (scope: string) => directClient.current?.gitDiffCounts(scope) ?? Promise.reject(new Error()),
    [],
  );
  const reconnectPeer = useCallback(
    (peer: string) => directClient.current?.reconnectPeer(peer) ?? Promise.reject(new Error()),
    [],
  );
  // An opened background task note reads the task's output tail from the same registry
  // (conversation/backgroundTaskOutput.ts), once, on open.
  const backgroundTaskOutput = useMemo<BackgroundTaskOutputReader | undefined>(
    () =>
      shownSessionId
        ? {
            sessionId: shownSessionId,
            source: {
              listProcesses: processSource.listProcesses,
              tailProcess: (processId, maxBytes) =>
                directClient.current?.tailProcess(processId, maxBytes) ?? Promise.reject(new Error()),
              tailTask: (taskId, maxBytes) =>
                directClient.current?.bgTail(shownSessionId, taskId, maxBytes) ?? Promise.reject(new Error()),
            },
          }
        : undefined,
    [processSource, shownSessionId],
  );
  // The chat's background commands (session-info/processes.ts `backgroundCommands`): the
  // transcript's still-running ones plus the registry's, read while the Inspector or summary card
  // shows, a turn runs, or a known command runs (the hook stays on so its end arrives). One registry
  // for the pane: Inspector, card, tray and counts read it. The tray shows a registry command
  // between turns while the hook knows it runs; a quiet chat sends one `_acpmux/process/list` on
  // open (so a command left from an earlier turn is in the hat before the next send), then none
  // unless that finds one running. The same pass feeds Session Info's Background tasks (the
  // palette's Show Background Tasks).
  const transcriptWork = useRowsValue(
    rowsRef,
    transcriptBackground,
    sameTranscriptBackground,
    snapshot.rows,
    clientSnapshot.rows,
    "shells",
  );
  const transcriptTasks = transcriptWork.tasks;
  const transcriptRunning = useMemo(
    () => transcriptTasks.filter((task) => task.state === "running"),
    [transcriptTasks],
  );
  const sessionInfoOn = useHeaderState().sessionInfo;
  // A pane opened beside another chat (a subagent's pane, a chat its agent started) has its own
  // Session Info, closed until opened there (sessionInfoState.ts `sessionInfoPaneKey`).
  const shownEntry = shownSessionId ? findSession(snapshot.sessions ?? [], shownSessionId) : undefined;
  const sessionInfoSplit = ownSubagentPane || !!(shownEntry?.startedBy || shownEntry?.spawnedBy);
  const sessionInfoOpened = useSessionInfoOpen(sessionInfoPaneKey(shownSessionId, sessionInfoSplit));
  // A subagent view's own records, when the pane read them (`needsOwnLog`) and they exceed the
  // chat's page.
  const scopedRows = useMemo(() => {
    if (shownSubagent === undefined) return undefined;
    const fromPulled = shownSubagent === subagentView ? subagentTranscript.rows : undefined;
    if (fromPulled?.length) return fromPulled;
    const fromChat = snapshot.subagentViews?.[shownSubagent];
    const fromOwn = shownSubagent === subagentView ? ownLogged?.views[shownSubagent] : undefined;
    return (fromOwn?.length ?? 0) > (fromChat?.length ?? 0) ? fromOwn : fromChat;
  }, [shownSubagent, snapshot.subagentViews, subagentView, ownLogged, subagentTranscript.rows]);
  // Background tasks stays windowed and streams older finished pages on demand so opening it with
  // tens of thousands of finished commands never drains the whole process table over IPC.
  const wholeProcessList = (sessionInfoOn && sessionInfoOpened) || (!sessionInfoOn && summaryCard.shown);
  // Otherwise the registry holds running processes, those ended last or within the tray's linger
  // (plus a minute for clocks, subagents/trayLinger.ts), and those of every call the transcript's
  // tasks and a subagent view's rows name, so the tray, running line and counts (`backgroundRows`,
  // with `omitted`) match the whole history (session-info/processes.ts `RegistryWindow`).
  const registryCalls = useMemo(() => {
    const calls = new Set(transcriptTasks.map((task) => task.id));
    if (scopedRows) for (const call of callIds(scopedRows)) calls.add(call);
    return [...calls];
  }, [transcriptTasks, scopedRows]);
  const registryWindow = useMemo(
    () => (wholeProcessList ? undefined : { calls: registryCalls, endedWithin: TRAY_LINGER_MS + 60_000 }),
    [wholeProcessList, registryCalls],
  );
  const processRegistry = useProcessRegistry(
    processSource,
    shownSessionId,
    (sessionInfoOn && sessionInfoOpened) ||
      summaryCard.shown ||
      backgroundOpen ||
      snapshot.isWorking ||
      transcriptRunning.length > 0,
    registryWindow,
  );
  const runningCommandList = useMemo(
    () =>
      backgroundCommands(processRegistry.processes, transcriptRunning, processRegistry.listed).filter(
        (command) => command.state === "running",
      ),
    [processRegistry, transcriptRunning],
  );
  const cardBackground = useMemo(
    () => ({
      ...processRegistry,
      running: transcriptRunning,
      onStop: stopProcess,
    }),
    [processRegistry, transcriptRunning, stopProcess],
  );
  const cardSessions = useMemo(() => ({ list: childSessions, onOpen: openOfferChat }), [childSessions]);
  // The Background tasks panel's commands (ended too) and groups: only while it is open.
  const panelCommands = useMemo(
    () =>
      backgroundOpen ? backgroundCommands(processRegistry.processes, transcriptTasks, processRegistry.listed) : [],
    [backgroundOpen, processRegistry, transcriptTasks],
  );
  const backgroundDismissed = backgroundPanel?.dismissed;
  // Every subagent acpmux lists for the chat, which the panel's rows (the page's newest records)
  // may miss (backgroundTasks/listedSubagents.ts).
  const listSubagents = useCallback(() => directClient.current?.listSubagents() ?? Promise.resolve(undefined), []);
  const listedSubagents = useListedSubagents(
    connected && clientEpoch > 0 ? listSubagents : undefined,
    backgroundOpen,
    shownSessionId,
  );
  const backgroundList = useMemo(
    () =>
      backgroundOpen
        ? backgroundGroups(
            {
              rows: snapshot.rows,
              views: snapshot.subagentViews,
              commands: panelCommands,
              sessions: childSessions,
              chatName,
              sessionId: shownSessionId,
              dismissed: backgroundDismissed,
              listed: listedSubagents.list,
            },
            backgroundCache.current,
          )
        : [],
    [
      backgroundOpen,
      snapshot.rows,
      snapshot.subagentViews,
      panelCommands,
      childSessions,
      chatName,
      shownSessionId,
      backgroundDismissed,
      listedSubagents.list,
    ],
  );
  // A workflow agent's transcript in the panel reads like the workflow pane's (Labs only).
  const backgroundWorkflowReads = useMemo(
    () =>
      workflowLabsEnabled
        ? {
            sessionId: shownSessionId,
            chat: chatName,
            connection: snapshot.connection,
            read: readWorkflowAgent,
          }
        : undefined,
    [workflowLabsEnabled, shownSessionId, chatName, snapshot.connection, readWorkflowAgent],
  );
  // Hunk decisions outlive the view, so a reopened turn shows what was decided.
  const [hunkDecisions, setHunkDecisions] = useState<ReadonlyMap<string, HunkDecision>>(() => new Map());
  const hunkReview = useMemo<HunkReview>(() => {
    const mark = (keys: string[], decision: HunkDecision, only?: HunkDecision) =>
      setHunkDecisions((current) => {
        const next = new Map(current);
        for (const key of keys) if (!only || next.get(key) === only) next.set(key, decision);
        return next;
      });
    return {
      decisions: hunkDecisions,
      decide: (key, decision) =>
        setHunkDecisions((current) => {
          const next = new Map(current);
          if (decision) next.set(key, decision);
          else next.delete(key);
          return next;
        }),
      requestRevert: (keys, prompt) => {
        const previous = keys.map((key) => [key, hunkDecisions.get(key)] as const);
        mark(keys, "requested");
        callNative("chat.send", { text: prompt }).catch(() =>
          setHunkDecisions((current) => restoredDecisions(current, previous)),
        );
      },
    };
  }, [hunkDecisions]);
  // Tool call ids belong to one session.
  useEffect(() => setHunkDecisions((current) => (current.size ? new Map() : current)), [snapshot.sessionId]);
  const [statusCardOpen, setStatusCardOpen] = useSessionScopedState(snapshot.sessionId, false);
  // First open after launch: acpmux hasn't listed its harnesses yet, so none counts as missing.
  const harnessesChecking = useIsFetching({ queryKey: ["acpmux", "harnesses"] }) > 0 && snapshot.catalog.length === 0;
  // Add harness (cx-uj5g8): the Harnesses page, replacing what the pane shows.
  const [harnessesOpen, setHarnessesOpen] = useSessionScopedState(snapshot.sessionId, false);
  const setupContinuation = useRef<((harness: string) => void) | undefined>(undefined);
  const setupStart = useRef<{ harness: string; resume: (harness: string) => void } | undefined>(undefined);
  // Session Info's View Prompt: the Context screen (context/ContextScreen.tsx), replacing the chat.
  const [contextOpen, setContextOpen] = useSessionScopedState(snapshot.sessionId, false);
  // Another chat in this pane (sidebar, link) shows that chat, not the page.
  useEffect(() => {
    setupContinuation.current = undefined;
    setupStart.current = undefined;
  }, [snapshot.sessionId]);
  useEffect(() => {
    if (harnessesOpen) return;
    const start = setupStart.current;
    setupStart.current = undefined;
    // Child effects reconnect first, including the attachment waiter's scope effect; queueing the
    // send before revealing Activity would let it discard the pending send.
    start?.resume(start.harness);
  }, [harnessesOpen]);
  // A chat's start and login go to the chat's folder (a new chat's start folder).
  const harnessFolder = snapshot.summary?.cwd ?? startFolder;
  const retryHarness = pickerCatalog.harnesses.find(
    (entry) => entry.acpmuxHarness === snapshot.summary?.harness || entry.id === snapshot.summary?.harness,
  );
  const runningModel = snapshot.summary?.model;
  const hasRunningModel = typeof runningModel === "string" && runningModel.length > 0;
  // Named as the composer's picker names them (short name under its harness, "Opus 5.5").
  const retryModelsKey = (retryHarness?.models ?? [])
    .filter(
      (model) =>
        (!model.unavailable || (hasRunningModel && (model.id === runningModel || model.release === runningModel))) &&
        !isDefaultChoice(model),
    )
    .map(
      (model) =>
        `${model.id}\t${model.shortName || model.name || model.id}\t${model.release ?? ""}\t${model.family ?? ""}`,
    )
    .join("\n");
  const retryHarnessName = retryHarness?.name;
  const retryTop = retryHarness?.topModels;
  const retryModels = useMemo(
    () =>
      retryModelsKey
        ? retryModelsKey.split("\n").map((line) => {
            const [id = "", name = "", release = "", family = ""] = line.split("\t");
            return {
              id,
              name: name || id,
              ...(release ? { release } : {}),
              ...(family ? { family } : {}),
            };
          })
        : [],
    [retryModelsKey],
  );
  // Retry sends the turn's prompt as the composer would; a failed send shows in the transcript.
  const restartChatInput = {
    connected,
    sessionId: snapshot.sessionId,
    watching: Boolean(snapshot.summary?.watching),
    readOnly: readOnlySubagent,
    canSend: remoteComposer(snapshot).canSend,
  };
  const restartChat = restartOwner(restartChatInput);
  // Why the pane takes no answer (an ask's card says it): the same tests as restartOwner.
  const answerBlocked = answerBlock({
    ...restartChatInput,
    note: remoteComposer(snapshot).note,
    bridged: bridgedWatch(snapshot.summary),
  });
  // Questions waiting on the person, in the composer hat (question/hatModel.ts): this chat's own, its
  // last turn's tagged ask, and those of chats it started. Identity is kept while it draws the same,
  // so a streamed chunk never redraws the hat.
  const hatQuestionsKept = useRef<readonly HatQuestion[]>(NO_HAT_QUESTIONS);
  const hatQuestionsRead = useMemo(
    () =>
      childRows || quick
        ? NO_HAT_QUESTIONS
        : hatQuestions({
            ...(shownSessionId ? { sessionId: shownSessionId } : {}),
            ...(individualPermission ? { permission: individualPermission } : {}),
            ...(snapshot.permissionsQueued ? { queued: snapshot.permissionsQueued } : {}),
            rows: chatPresentation === "messages" ? sourceRows : turnRowsShown,
            messages: chatPresentation === "messages",
            ...(restartChat ? { nextStepOwner: restartChat } : {}),
            sessions: snapshot.sessions,
            asks: snapshot.asks ?? [],
          }),
    [
      childRows,
      quick,
      shownSessionId,
      individualPermission,
      snapshot.permissionsQueued,
      chatPresentation,
      sourceRows,
      turnRowsShown,
      restartChat,
      snapshot.sessions,
      snapshot.asks,
    ],
  );
  // Questions the person put away (hat's × or Escape, question/hatSeen.ts) leave the hat; they share the
  // pinned asks' dismissals. Asks already shown as a card in the stack above (pinned tagged ask,
  // sub-session's ask) are left out too: one ask renders once (`hatQuestionsShown`).
  const onStackCards = useMemo(() => stackCardKeys(pinnedAsks, childAsk), [pinnedAsks, childAsk]);
  const hatQuestionsUnseen = useMemo(
    () => hatQuestionsShown(hatQuestionsRead, askedAway, onStackCards),
    [hatQuestionsRead, askedAway, onStackCards],
  );
  const hatQuestionList = sameHatQuestions(hatQuestionsKept.current, hatQuestionsUnseen)
    ? hatQuestionsKept.current
    : (hatQuestionsKept.current = hatQuestionsUnseen);
  // Who asks in this chat: its agent by name, as the trust card names it. An answer quotes the ask
  // under this name (nextStepAsk.ts `answerPrompt`).
  const asker = snapshot.summary?.harness
    ? chatAgentName(
        { harness: snapshot.summary.harness, model: snapshot.summary.model },
        catalog.find((entry) => entry.id === snapshot.summary?.harness)?.name,
      )
    : undefined;
  const askerRef = useRef(asker);
  askerRef.current = asker;
  // The hat's × reaches the shown chat's dismissals; the ref follows after each commit (never in render).
  const dismissPinnedAskRef = useRef(dismissPinnedAsk);
  useLayoutEffect(() => {
    dismissPinnedAskRef.current = dismissPinnedAsk;
  }, [dismissPinnedAsk]);
  const hatQuestionActions = useMemo(
    () =>
      hatActions(
        () => focusRoute(composerHandle.current, "system", "the composer, after a panel"),
        (owner) => restartReaches(owner, sessionIdRef.current, directClient.current?.selectedSession),
        () => askerRef.current,
        (question) => dismissPinnedAskRef.current(hatSeenKey(question)),
      ),
    [],
  );
  // A subagent's pane sends to the chat, which relays the message (subagents/subagentMessage.ts): the
  // chat Restart would send to.
  const subagentRelayChat = restartOwner({
    connected,
    sessionId: snapshot.sessionId,
    watching: Boolean(snapshot.summary?.watching),
    readOnly: false,
    canSend: remoteComposer(snapshot).canSend,
  });
  const shownSubagentId = subagentView ?? requestedSubagent;
  const shownSubagentTarget = useMemo(() => {
    if (!readOnlySubagent) return undefined;
    if (workflowRequest)
      return selectedWorkflowAgent && workflowAgentTarget(selectedWorkflowAgent, translate("tray.kind.subagent"));
    const agent = freshAgents.find((entry) => entry.id === shownSubagentId);
    return agent && subagentTarget(agent, snapshot.summary?.family ?? snapshot.summary?.harness?.split(/[-_/]/)[0]);
  }, [
    readOnlySubagent,
    workflowRequest,
    selectedWorkflowAgent,
    freshAgents,
    shownSubagentId,
    snapshot.summary?.family,
    snapshot.summary?.harness,
  ]);
  // Only to the chat the pane shows and the client selected, once the pane knows its subagent: a prompt
  // never goes to a target the composer does not name.
  const relaySteers = subagentRelaySteers(snapshot);
  const sendToSubagent =
    subagentRelayChat && shownSubagentTarget
      ? ((owner: string, target: NonNullable<typeof shownSubagentTarget>) => (message: string) => {
          if (!restartReaches(owner, sessionIdRef.current, directClient.current?.selectedSession))
            return Promise.reject(new Error(translate("error.notOpen")));
          // `@computer-use` relayed to a subagent is held like the chat's own send (CMUX-682): the composer
          // keeps the message, and setup opens on this key press when that helps.
          const place = shownChatPlace();
          const gate = computerUseGate(message, computerUseState(), place);
          if (gate !== "free" && holdsForComputerUseSetup(message, false, place))
            return Promise.reject(new CmuxCommandRefused(translate(computerUseHoldText(gate).title)));
          // A steer only into a running turn (subagentRelaySteers), else a prompt of its own. A refusal the chat
          // keeps as a row (Retry, Edit) never also returns to this composer. Settles when the chat accepts
          // the message (`accepted`), not when the turn ends (subagentDrafts.ts).
          return new Promise<void>((resolve, reject) => {
            callNative("chat.send", {
              text: subagentRelayPrompt(target, message, translate),
              expectedSessionId: owner,
              steer: relaySteers,
              accepted: () => resolve(),
            }).then(
              () => resolve(),
              (error: unknown) => (keptInChat(error) ? resolve() : reject(error)),
            );
          });
        })(subagentRelayChat, shownSubagentTarget)
      : undefined;
  // Another agent's waiting-message ⋯ menu actions (conversation/QueuedMessageCard.tsx), made below
  // where the side chat is known; cards read them as they draw.
  const queuedMessageActionsRef = useRef<QueuedMessageActionsValue | undefined>(undefined);
  // The chat's Codex skills, for sent prompts' `/$name` (conversation/skillWords.ts).
  const skillWords = useSkillWords(snapshot.commands);
  const queueRunsNext = snapshot.queue.some((entry) => !entry.heldByStop && !entry.held && !entry.awaitingOwner);
  // The waiting tagged-ask card's first answer, sent by the composer's ⌘↩ on an empty prompt
  // (NextStepCard.tsx, TurnActions `nextStepKey`).
  const [nextStepFire, setNextStepFire] = useState<{ fire: () => void }>();
  const nextStepKey = useCallback((fire: () => void) => {
    setNextStepFire({ fire });
    return () => setNextStepFire((now) => (now?.fire === fire ? undefined : now));
  }, []);
  // A background command's Bash call in the transcript (`showToolRow` below, needs what the Inspector
  // draws): opened by its task row where its terminal cannot (peer or Cloud chat) and by a turn's
  // waterfall bar (conversation/TurnWaterfall.tsx).
  const showCallRef = useRef<(toolCallId: string, startedAt?: number) => boolean>(() => false);
  const showCall = useCallback(
    (toolCallId: string, startedAt?: number) => showCallRef.current(toolCallId, startedAt),
    [],
  );
  // A chat on another machine (Cloud, peer, or the app's wire machine) signs its agent in there with the
  // one-click card, never a terminal login command (Leo 2026-11-14:
  // "and how are the ergonomics of cmux remote tho esp in the gui?").
  const chatElsewhere =
    cloudMachineID !== undefined ||
    chatMachineOf(snapshot.summary, undefined, snapshot.peerKinds, chatPlace(snapshot)).kind !== "local";
  // The chat's machine runs its agent's login, not only the acpmux this page talks to.
  const loginSupported = agentLoginSupported(
    directClient.current?.supportsAgentLogin === true,
    snapshot.summary,
    snapshot.peerKinds,
    chatPlace(snapshot),
    directClient.current?.peerAgentLogin,
  );
  // A Cloud chat's agent signs in on its own machine (Leo 2026-11-01: "yes those are
  // important"), never this Mac's; its page opens as a link click does. A local chat whose built-in
  // Claude Code or Codex is not signed in offers Use an API key
  // (Leo 2026-10-26: "if user picks a model they don't have api key, we offer them to add
  // credits or add their own api key").
  const chatSignIns = useMemo(() => {
    const login: Parameters<typeof cloudAgentLogin>[0] = {
      connected,
      machineID: cloudMachineID,
      elsewhere: chatElsewhere,
      sessionId: snapshot.sessionId,
      harness: snapshot.summary?.harness,
      model: snapshot.summary?.model,
      supported: loginSupported,
      gesture: (intent) =>
        postNative<{ ticket?: string }>("transport.gesture", { intent }).then((reply) => reply?.ticket),
      openURL: (url) => {
        void tryChipHost("browser.openIn", { url, browserId: "default" }).then((ok) => {
          if (!ok) void callChipHost("browser.openIn", { url, browserId: "cmux" }).catch(() => undefined);
        });
      },
      // Claude's automatic page opens in a Chromium tab whose localhost is the chat's machine
      // (AgentPaneSignInPage.swift); where the host refuses, the card pastes instead.
      openOnMachine: (url) =>
        postNative("browser.openIn", {
          url,
          browserId: SIGN_IN_ON_MACHINE,
        }).then(
          () => true,
          () => false,
        ),
      isCurrent: (owner) => restartReaches(owner, sessionIdRef.current, directClient.current?.selectedSession),
      currentClient: () => directClient.current ?? undefined,
    };
    // A local sign-in that succeeded rechecks the agent's health, so its notice goes too.
    const rechecked = (signIn: CloudSignIn | undefined): CloudSignIn | undefined =>
      signIn && {
        ...signIn,
        finish: (loginId, code) => signIn.finish(loginId, code).then((done) => (done && recheckHealth(), done)),
        apiKey: (key) => signIn.apiKey(key).then((saved) => (saved && recheckHealth(), saved)),
        gateway: () => signIn.gateway().then((used) => (used && recheckHealth(), used)),
      };
    // A start refused because its agent is not signed in on the machine (hq#11225): offers that agent's
    // sign-in there, which the failed start's card leads with (SwitchNotice.tsx).
    const refused =
      snapshot.switching?.phase === "failed" && snapshot.switching.code === SIGN_IN_REQUIRED
        ? snapshot.switching.harness
        : undefined;
    // GitHub's sign-in on the chat's machine: only for a chat elsewhere that names its chat, which
    // acpmux forwards to that machine (cloudGitHubSignIn.ts).
    const cloudSignIn = cloudAgentLogin(login);
    const owner = snapshot.sessionId;
    return {
      ...(connected &&
        cloudMachineID &&
        !cloudTeamMachine && {
          openClaudeCloudSettings: openClaudeCloudSettings(callNative, cloudMachineID),
        }),
      cloudSignIn:
        cloudSignIn && owner
          ? {
              ...cloudSignIn,
              github: cloudGitHubSignIn({
                sessionId: owner,
                currentClient: () =>
                  restartReaches(owner, sessionIdRef.current, directClient.current?.selectedSession)
                    ? (directClient.current ?? undefined)
                    : undefined,
                openURL: login.openURL,
              }),
            }
          : cloudSignIn,
      apiKeySignIn: localApiKeyLogin(login),
      // A new chat has no session yet: its machine signs the agent in with none where its daemon can
      // (`agent_login_machine`); elsewhere the card says to sign in on that machine.
      refusedSignIn: refused
        ? cloudAgentLogin({
            ...login,
            harness: refused,
            machineLogin: directClient.current?.supportsMachineLogin === true,
          })
        : undefined,
      // The same card for an agent on this Mac (localAgentLogin), for the refused start and the signed-out
      // notice (the composer's agent, or the chat's when it is the chat's).
      localRefusedSignIn: refused
        ? rechecked(
            localAgentLogin({
              ...login,
              harness: refused,
              machineLogin: directClient.current?.supportsMachineLogin === true,
            }),
          )
        : undefined,
      healthSignIn:
        healthLocal && healthHarness
          ? rechecked(
              localAgentLogin({
                ...login,
                harness: healthHarness,
                sessionId: healthHarness === snapshot.summary?.harness ? snapshot.sessionId : undefined,
                machineLogin: directClient.current?.supportsMachineLogin === true,
              }),
            )
          : undefined,
    };
  }, [
    healthLocal,
    healthHarness,
    recheckHealth,
    harnessUpdated,
    connected,
    cloudMachineID,
    cloudTeamMachine,
    chatElsewhere,
    loginSupported,
    snapshot.sessionId,
    snapshot.summary?.harness,
    snapshot.summary?.model,
    snapshot.switching?.phase,
    snapshot.switching?.code,
    snapshot.switching?.harness,
  ]);
  // Declared before the turn actions, which read them (pane/useTurnActions.ts `turnActionsFrom`).
  const composerHandle = useRef<ComposerHandle | null>(null);
  // The prerendered New Tab composer can focus before React knows this tab is a chat. Once the
  // hydrated composer mounts, return focus to the chat composer after dismissing that boot field.
  const focusChatComposerAfterBoot = useRef(false);
  // A prompt that timed out and returned to the composer, then was taken by acpmux, leaves it again.
  useEffect(() => onHandedBackRecorded((back) => composerHandle.current?.withdraw(back.text, back.attachments)), []);
  /// The newest snapshot, for host requests (pane.context).
  const snapshotRef = useRef<AcpmuxSnapshot | undefined>(initialChat?.snapshot ?? inlineRestored?.snapshot);
  /// Chrome drawn before the attach answered stays until then (shownChrome.ts): the page's first show
  /// (reload copy) until the first frame, then the last one.
  const [chrome] = useState(() => shownChrome());
  const firstShown = useRef<AcpmuxSnapshot | undefined>(clientSnapshot);
  const turnActions = useMemo<TurnActions>(
    () =>
      turnActionsFrom({
        showCall,
        holdsRetry: (prompt) => holdsForComputerUseSetupRef.current(prompt, false, shownChatPlace()),
        restartChat,
        answerBlock: answerBlocked,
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
        snapshot: {
          sessionId: snapshot.sessionId,
          commands: snapshot.commands,
          summary: {
            hostKind: snapshot.summary?.hostKind,
            cwd: snapshot.summary?.cwd,
            harness: snapshot.summary?.harness,
            model: snapshot.summary?.model,
            backgroundsWork: snapshot.summary?.backgroundsWork,
          },
        },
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
      }),
    [
      access,
      showCall,
      chatSignIns,
      snapshot.sessionId,
      turnForkable,
      forkSeq,
      forkAny,
      stablePromptSeqs,
      stableEditSeqs,
      connected,
      hunkReview,
      loginCommand,
      cloudMachineID,
      cloudRouteHostKind,
      cloudTeamMachine,
      snapshot.summary?.hostKind,
      snapshot.summary?.cwd,
      snapshot.summary?.harness,
      snapshot.summary?.model,
      snapshot.summary?.backgroundsWork,
      retryModels,
      retryHarnessName,
      retryTop,
      catalog,
      restartChat,
      answerBlocked,
      subagentRelayChat,
      snapshot.commands,
      queueRunsNext,
      nextStepKey,
      asker,
    ],
  );
  // Each turn's checkpoint pair, named by the row starting the turn: checkpoints acpmux recorded on its
  // summary, diffed on the session host.
  const turnRowsRef = useRef(snapshot.rows);
  turnRowsRef.current = snapshot.rows;
  const shownSessionRef = useRef(shownSessionId);
  useLayoutEffect(() => {
    shownSessionRef.current = shownSessionId;
  }, [shownSessionId]);
  // The image viewer holds the chat's images from when it opened; another chat closes it immediately on render 1.
  const [imageView, setImageView] = useSessionScopedState<{ images: ChatImage[]; index: number } | undefined>(
    snapshot.sessionId,
    undefined,
  );
  const openImage = useCallback(
    (src: string, alt: string, path?: string) => setImageView(viewerImages(turnRowsRef.current, src, alt, path)),
    [setImageView],
  );
  // A queued prompt's image, read from acpmux by id (ComposerQueue's thumbnails).
  const readQueuedImage = useCallback(
    (id: string) => directClient.current?.promptImage(id) ?? Promise.resolve(undefined),
    [],
  );
  const readTurn = useCallback(
    ({ rowId }: { rowId: string }) => readTurnFromRows(turnRowsRef.current, rowId, checkpointDiff),
    [],
  );
  // A turn's before/after picture of the chat's page (turnChanges/turnShots.ts), read once per turn by
  // drawing cards. The reader is new when a turn ends, so a just-ended card reads its pair; the scan
  // stops at the newest summary, a few rows from the end.
  const [turnShotCache] = useState(() => new TurnShotCache());
  const latestSummary = useMemo(() => {
    const rows = snapshot.rows;
    for (let at = rows.length - 1; at >= 0; at -= 1) if (rows[at]!.kind === "turnSummary") return rows[at]!.id;
    return undefined;
  }, [snapshot.rows]);
  const turnShots = useMemo<TurnShotsReader>(() => {
    const sessionId = snapshot.sessionId;
    const turnOf = (rowId: string) => (sessionId ? shotTurnId(turnRowsRef.current, rowId) : undefined);
    return {
      version: latestSummary,
      peek: (rowId) => {
        const turnId = turnOf(rowId);
        return turnId ? turnShotCache.peek(`${sessionId}\u0000${turnId}`) : {};
      },
      read: (rowId) => {
        const turnId = turnOf(rowId);
        if (!turnId) return Promise.resolve(undefined);
        return turnShotCache.read(
          `${sessionId}\u0000${turnId}`,
          () => directClient.current?.turnShots(turnId) ?? Promise.resolve(undefined),
        );
      },
    };
  }, [turnShotCache, latestSummary, snapshot.sessionId]);
  // A turn's frames (liveFrames/): read once per turn by the strip under its edited-files card; the
  // preview window polls the newest while a turn runs. Both settle empty on an acpmux without
  // `turn-frames-v1`.
  const [turnFramesCache] = useState(() => new TurnFramesCache());
  const turnFrames = useMemo<TurnFramesReader>(() => {
    const sessionId = snapshot.sessionId;
    const turnOf = (rowId: string) => (sessionId ? shotTurnId(turnRowsRef.current, rowId) : undefined);
    return {
      version: latestSummary,
      peek: (rowId) => {
        const turnId = turnOf(rowId);
        return turnId ? turnFramesCache.peek(`${sessionId}\u0000${turnId}`) : { frames: [] };
      },
      read: (rowId) => {
        const turnId = turnOf(rowId);
        if (!turnId) return Promise.resolve([]);
        return turnFramesCache.read(
          `${sessionId}\u0000${turnId}`,
          () => directClient.current?.turnFrames(turnId) ?? Promise.resolve([]),
        );
      },
      full: async (rowId, index) => {
        const turnId = turnOf(rowId);
        if (!turnId) return undefined;
        return directClient.current?.turnFrameFull(turnId, index).catch(() => undefined);
      },
    };
  }, [turnFramesCache, latestSummary, snapshot.sessionId]);
  const latestFrame = useCallback(
    (since: number) => directClient.current?.latestFrame(since) ?? Promise.resolve({ seq: since }),
    // A new identity per session restarts the preview's poll on the new chat's client.
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [snapshot.sessionId],
  );
  // A wrap-up card's Try it on, Keep and Revert run through the chat's acpmux.
  useEffect(() => {
    setCustomizeRunner({
      available: () => directClient.current?.servesCustomizeRun === true,
      run: (run) => directClient.current?.customizeRun(run) ?? Promise.resolve({ ok: false, output: "" }),
    });
    return () => setCustomizeRunner(undefined);
  }, []);
  const turnCheckpoints = useTurnCheckpoints(readTurn, snapshot.sessionId);
  const { request: requestTurnCheckpoint, get: turnCheckpoint } = turnCheckpoints;
  const turnKey = useCallback((rowId: string) => turnRows(turnRowsRef.current, rowId)[0]?.id ?? rowId, []);
  // The latest edited-files card shows its checkpoint counts once the turn has ended.
  const endedEditTurn = endedEditRow(marks);
  useEffect(() => {
    if (endedEditTurn) requestTurnCheckpoint(turnKey(endedEditTurn));
  }, [endedEditTurn, requestTurnCheckpoint, turnKey]);
  const turnCountsFor = useCallback<TurnCountsFor>(
    (rowId, toolFiles, pathsOnly) => turnCounts(toolFiles, turnCheckpoint(turnKey(rowId)), pathsOnly),
    [turnCheckpoint, turnKey],
  );
  // The header's Changes: the last turn that edited files, with checkpoint counts once loaded.
  const lastEdit = useRef<{
    key: string;
    rowId: string;
    files: TurnFile[];
    pathsOnly: PathRef[];
  }>(undefined);
  const lastEditTurn = useMemo(() => {
    const rows = snapshot.rows;
    let at = rows.length - 1;
    while (at >= 0 && rowKind(rows[at]!) !== "editedFiles") at -= 1;
    if (at < 0) return undefined;
    const edit = rows[at]!;
    // Its turn: from its prompt to the next, past steers (diff.ts turnRows).
    let start = at;
    while (start > 0 && !opensTurn(rows[start]!)) start -= 1;
    let end = at + 1;
    while (end < rows.length && !opensTurn(rows[end]!)) end += 1;
    const activity = rows.slice(start, end).filter((row) => row.kind === "activity");
    // Keyed by chat too: another chat's rows never read as this one's.
    const key = `${snapshot.sessionId}\u0000${edit.id}\u0000${activity.map((row) => `${row.id}:${row.version}`).join("|")}`;
    if (lastEdit.current?.key !== key)
      lastEdit.current = {
        key,
        rowId: edit.id,
        files: turnFiles(activity),
        pathsOnly: turnPathsOnly(activity),
      };
    return lastEdit.current;
  }, [snapshot.rows, snapshot.sessionId]);
  // Its files are the diff's own (the checkpoint's once loaded), so each opens at its file there.
  const lastChanges = useMemo(
    () => (lastEditTurn ? turnCountsFor(lastEditTurn.rowId, lastEditTurn.files, lastEditTurn.pathsOnly) : undefined),
    [lastEditTurn, turnCountsFor],
  );
  // The card's Changes reads the same history as its rows: an older edit paged in under the reader's
  // scroll lands once the scroll settles (summary/heldWhileScrolling.ts). Its turn is held too, so a
  // click on a held file opens that turn's diff.
  const liveCardEdit = useMemo(() => ({ turn: lastEditTurn, changes: lastChanges }), [lastEditTurn, lastChanges]);
  const cardEdit = useHeldWhileScrolling(liveCardEdit, shownSessionId);
  // The header's Preview: the local page of the latest of the last few turns that started or mentioned
  // one. A turn is rescanned only when its rows change (new object), so streaming rescans just the live
  // turn, reading only new texts (previewUrl.ts `turnPreviewUrl`).
  const previewTurns = useRef(new Map<string, { rows: readonly AcpmuxRow[]; url: string | undefined }>());
  const previewUrl = useRowsValue(
    rowsRef,
    useCallback((rows: readonly AcpmuxRow[]) => {
      const seen = new Map<string, { rows: readonly AcpmuxRow[]; url: string | undefined }>();
      let found: string | undefined;
      let end = rows.length;
      for (let index = rows.length - 1, turns = 0; index >= 0 && turns < PREVIEW_TURNS && !found; index -= 1) {
        const user = rows[index];
        if (user.kind !== "user") continue;
        const turn = rows.slice(index, end);
        const cached = previewTurns.current.get(user.id);
        const entry =
          cached && cached.rows.length === turn.length && cached.rows.every((row, at) => row === turn[at])
            ? cached
            : { rows: turn, url: turnPreviewUrl(user, turn.slice(1)) };
        seen.set(user.id, entry);
        found = entry.url;
        end = index;
        turns += 1;
      }
      previewTurns.current = seen;
      return found;
    }, []),
    Object.is,
    snapshot.rows,
    clientSnapshot.rows,
    "preview",
  );
  // The summary's Changes toggles the turn's diff; a file of it opens the diff at that file.
  const toggleLastChanges = (path?: string) => {
    const turn = cardEdit.turn;
    if (turn) openDiff(turn.rowId, path);
  };
  const [registry, setRegistry] = useState<NativeRegistry>(defaultRegistry);
  const [queueTranscriptTarget, setQueueTranscriptTarget] = useState<HTMLDivElement | null>(null);
  const chatRegistry = useMemo<NativeRegistry>(
    () => ({
      ...registry,
      queuedPrompts: function QueuedPromptsSlot() {
        return <div ref={setQueueTranscriptTarget} />;
      },
    }),
    [registry],
  );
  /// For a transcript acting on nothing live (replay, read-only subagent): recaps draw no × (ReadOnlyRecapRow),
  /// memory offers no Accept or Dismiss, preset approvals no Approve or Not now.
  const noDismissRegistry = useMemo(
    () => ({
      ...registry,
      recap: ReadOnlyRecapRow,
      [MEMORY_OFFER]: ReadOnlyMemoryOfferRow,
      [PRESET_APPROVAL]: ReadOnlyPresetApprovalRow,
    }),
    [registry],
  );
  const [newTab, setNewTab] = useState<NewTabHost | undefined>(injectedNewTabContext);
  const [postOnboardingAgentsOpen, setPostOnboardingAgentsOpen] = useState(() => {
    const initial = injectedNewTabContext();
    return initial?.postOnboardingAgents === true && !initial?.parked;
  });
  const postOnboardingAgentsConsumed = useRef(false);
  useEffect(() => {
    if (newTab?.postOnboardingAgents === true && !newTab?.parked && !postOnboardingAgentsConsumed.current) {
      postOnboardingAgentsConsumed.current = true;
      setPostOnboardingAgentsOpen(true);
      void callNative("newTab.remember", { postOnboardingAgents: "dismissed" }).catch(() => undefined);
    }
  }, [newTab?.postOnboardingAgents, newTab?.parked]);
  /// The New Tab page a queued start left, until that start opens a chat or fails (then it returns with
  /// `newTabStartFailure`, not the chat view's empty-chat hero).
  const startLeftNewTab = useRef<NewTabHost | undefined>(undefined);
  const [newTabStartFailure, setNewTabStartFailure] = useState<Omit<NewTabStartFailure, "retry">>();
  const restoredAfterFailedStart = useRef(false);
  /// The prompt a Classic New Tab start sent, until it opens a chat or fails; the returning page takes it
  /// when the chat composer is empty (the switch hands it back later).
  const startLeftDraft = useRef<{ text: string; attachments: ComposerAttachment[] } | undefined>(undefined);
  const returnedDraft = useRef<{ text: string; attachments: ComposerAttachment[] } | undefined>(undefined);
  const newTabStartGeneration = useRef(0);
  const [sessionSelection, setSessionSelection] = useState<
    { sessionId: string; state: "pending" | "failed" } | undefined
  >();
  const sessionSelectionToken = useRef(0);
  // Only a New Tab page posts the chats it hears for the next one (newtab/warmSnapshot.ts).
  const showsNewTabRef = useRef(newTab !== undefined);
  showsNewTabRef.current = newTab !== undefined;
  /// The New Tab context whose leftover the field already showed (``takeNewChatLeftover``).
  const leftoverShownFor = useRef<NewTabHost | undefined>(undefined);
  /// The New Tab field's text, as edited since, while it holds a shown leftover: what a pick from the
  /// page leaves again. undefined when no leftover (a search query is not left).
  const leftoverInField = useRef<string | undefined>(undefined);
  // A prewarmed spare page gets its real context when Cmd-T adopts it; the generation remounts the screen
  // unless the spare already draws that context (sameNewTabScreen).
  // The spare's own handshake named the spare's start folder: the adopting tab's folder replaces it
  // (the host names a folder below home, AgentPaneStartFolders), so Cmd-T on a spare names the tab's
  // project on its first frame instead of "Choose folder".
  /// The project the person picked in this pane's project picker, until they send in it: that send
  /// makes it the New Tab default (newtab/startedProject.ts). A folder the host or an agent named
  /// is no pick. With Cloud picked it is the one folder of this Mac a Cloud start copies
  /// (`cloudSourcePick`), so every adoption (a New Tab, a session) drops it: a reused page's pick is no pick of
  /// the tab it now shows (cmux#53226).
  const pickedProject = useRef<string | undefined>(undefined);
  /// This Mac's folder on the chip when Cloud was picked, for the way back (Cloud's default is not This
  /// Mac's); a reused page's is no folder of its new tab.
  const localDraftBeforeCloud = useRef<{ draft: string | undefined } | undefined>(undefined);
  /// Counts folder choices made here (pick, No folder, worktree, repository held for the send). A Cloud
  /// default asked before the latest choice never replaces it: No folder clears draft and pick, and a local
  /// pick names no folder until the host answers, so neither differs from no choice (cmux#53226).
  const folderChoice = useRef(0);
  /// `folderChoice` when Cloud's default last applied (mode became Cloud): the app's late Cloud pick
  /// counts only later choices; earlier ones were already replaced by Cloud's default.
  const cloudDefaultChoice = useRef(0);
  // Cloud's last pick as the app keeps it, for a chat page (no New Tab context): an unstarted Cloud chat
  // takes it when the answer comes, unless a folder was chosen meanwhile.
  useEffect(() => {
    const choiceAtAsk = folderChoice.current;
    askAppCloudPick(callNative, () => {
      if (composerModeNow.current !== "cloud" || !freshRef.current) return;
      if (folderChoice.current !== Math.max(choiceAtAsk, cloudDefaultChoice.current)) return;
      cloudFolderDefaultLatest.current(true);
    });
  }, []);
  const adoptNewTab = useCallback((host: NewTabHost) => {
    pickedProject.current = undefined;
    localDraftBeforeCloud.current = undefined;
    // The adopted tab's start is measured from its own first frame (perf.ts noteStartState).
    acpmuxPerf.resetStartState();
    newTabStartGeneration.current += 1;
    leftoverInField.current = undefined;
    setStartingPrompt(false);
    setNewTabAdoptions((count) => count + 1);
    setNewTab(host);
    // The host's start for the adopting tab (its project, or none with Choose Folder…), as its handshake
    // would answer; an older host's context has none, so the tab's folder stands in.
    const start = startFromContext(host.start);
    if (start) {
      startedFromHint.current = start.projectDraft;
      setProjectDraft(start.projectDraft);
      setChooseFolder(start.chooseFolder);
      return;
    }
    const cwd = host.cwd;
    const named = cwd && !isAgentHome(cwd) && !/^\/(?:(?:Users|home)(?:\/[^/]+)?)?\/?$/.test(cwd) ? cwd : undefined;
    setProjectDraft(named);
  }, []);
  // The screen shown now: an adopt drawing the same one keeps it mounted (SHORTCUT FRAMES F2).
  const newTabNow = useRef(newTab);
  newTabNow.current = newTab;
  const currentNewTab = useCallback(() => newTabNow.current, []);
  // A Cmd-T adoption is another tab taking this page: Cloud picks (agent, level, mode) from a prior tab
  // were that tab's and never start this one's chat (cmux#59716: a page holding Claude for Cloud started
  // Claude for a Codex tab). The page's own Empty project keeps them (adoptNewTab).
  const adoptForTab = useCallback(
    (host: NewTabHost) => {
      dropCloudAgentPickForAdoption();
      clearCloudModePick();
      refreshLastPickForAdoption();
      refreshCloudLastPickForAdoption();
      refreshNewChatModesForAdoption();
      adoptNewTab(host);
    },
    [adoptNewTab],
  );
  const newTabGeneration = useNewTabAdoption(adoptForTab, currentNewTab);
  // `tabs.newTabApp` (newtab/NewTabAppSlot.tsx): a visit (adoption) whose extension slot failed to show
  // leaves it empty; the next Cmd-T retries, also on a spare keeping its screen.
  const [newTabAppGone, setNewTabAppGone] = useState<number>();
  // A start owns this visit's screen until accepted, even while a switch publishes queued rows. A new
  // adoption has a new generation and never inherits this pending/error view.
  const [newTabStartPage, setNewTabStartPage] = useState<number>();
  const newTabRetainsDraft = useRef(false);
  useNewTabPlaces(setNewTab);
  // The chat view is opt-in: only a page the host named a chat (`initialChat`) draws it before the
  // handshake. A page with no word draws no chat screen until a New Tab context, handshake or host error
  // says what it is (ask-acaf57cddd; Lucas 2026-10-24: Cmd-T spam flashed it). A restored chat's tail
  // (watchRestoredTail) also names it a chat.
  const [optsIntoChat, setOptsIntoChat] = useState(() => initialChat !== undefined || inlineRestored !== undefined);
  // A context from `newTab.context` (not injected) carries the start too: drawn with it.
  const takeEarlyNewTab = useCallback((host: NewTabHost) => {
    pickedProject.current = undefined;
    localDraftBeforeCloud.current = undefined;
    setNewTab(host);
    const start = startFromContext(host.start);
    if (!start || handshakenRef.current) return;
    startedFromHint.current = start.projectDraft;
    setNewSession(start.newSession);
    setProjectDraft(start.projectDraft);
    setChooseFolder(start.chooseFolder);
  }, []);
  const earlyNewTab = useEarlyNewTabContext(callNative, takeEarlyNewTab);
  // A context that came with no shared part while this document keeps none: asked again (newtab/sharedPart.ts).
  const checkSharedPart = useLostSharedPart(callNative, setNewTab);
  // Agent chats live in the window's one sidebar (Projects and Recents); the pane opens the pick.
  const selectSession = useCallback((sessionId: string) => {
    newTabStartGeneration.current += 1;
    const token = ++sessionSelectionToken.current;
    setSessionSelection({ sessionId, state: "pending" });
    void callNative("chat.select", { sessionId }).then(
      (selected) => {
        if (sessionSelectionToken.current !== token) return;
        if (selected !== sessionId) {
          setSessionSelection({ sessionId, state: "failed" });
          return;
        }
        // Keep the New Tab mounted until the accepted selection has a matching attach summary, preserving its geometry during the hold and on stale or malformed opens.
        setSessionSelection(undefined);
        setNewTab(undefined);
        setNewSession(false);
      },
      () => {
        if (sessionSelectionToken.current === token) setSessionSelection({ sessionId, state: "failed" });
      },
    );
  }, []);
  // A chat acpmux settles while the pane is open gets a toast (settledToasts.ts): Undo if this pane holds it, else Open.
  useSettledToasts({
    sessions: snapshot.sessions,
    toasts: paneToasts,
    holds: holdsChat,
    unsettle: unsettleChat,
    open: selectSession,
    t,
  });
  /// What the DEBUG automation verbs (automation.ts) read and run: this render's chat, selection and changes-view paths.
  const automationView = useRef<{
    snapshot: AcpmuxSnapshot;
    selectSession: (sessionId: string) => void;
    openDiff: OpenDiff;
  }>(undefined);
  automationView.current = {
    snapshot,
    selectSession,
    openDiff,
  };
  // Show all chats opens the command palette's chats page (agentPane.searchChats, decision K1: one palette). The host pushes live bindings via applyShortcuts, so labels follow rebinds.
  const showAllChats = () =>
    void callNative("action.run", { id: "agentPane.searchChats" }).catch(sayActionRefusal(notices.transient));
  // The + menu's Search chats and Search pages (Leo: "the chatgpt desktop app, let's do their +
  // symbol's capabiliities for our composer"): palette chats page and History search page, both
  // app actions the pane may run (AgentPaneModel.paletteActions). A refusal shows a toast.
  const plusSearchExtensions = useMemo(() => composerPlusSearchExtensions(t), [t]);
  const runPlusSearch = (id: string) => {
    const name = id === PLUS_SEARCH_ACTIONS.pages ? t("composer.plusSearchPages") : t("sidebar.search");
    void callNative("action.run", { id }).catch(
      sayActionRefusal(notices.transient, () => translate("composer.offloadNotRun", { action: name })),
    );
  };
  // New Tab shows no transcript, so the page says a refusal itself (NewTabScreen plusRefused).
  const runNewTabPlusSearch = (id: string) => callNative("action.run", { id });
  const [shortcuts, setShortcuts] = useState<ShortcutLabels>({});
  // SSH… opens Connect to Machine; New Cloud Machine opens the host's create flow (Lawrence 2026-10-06).
  const connectMachine = (kind: ConnectKind) =>
    void callNative("action.run", { id: CONNECT_ACTIONS[kind] }).catch(sayActionRefusal(notices.transient));
  // Move to Cloud and Bring Back Local report their own progress and failures as the app's toasts;
  // the pane's toast says why the app did not start the move (its reason: "Send a first message, then
  // move this chat."), or that it did not when it gave none (turned off).
  /// Cloud v2's moves, asked of the bridge for the chat on screen (cloudV2Moves.ts). A move's state goes to
  /// Session Info's machine row (cloudV2Place.ts), never a toast or a card (cmux#74299).
  const cloudV2MovePort = (): CloudV2MovePort => ({
    on: () => cloudV2On(catalogRef.current),
    chat: () => {
      const summary = snapshotRef.current?.summary;
      return {
        sessionId: directClient.current?.selectedSession,
        harness: summary?.harness,
        cwd: summary?.cwd,
      };
    },
    grant: (folder) => cloudV2MoveGrant(callNative, folder),
    open: (folder) => harnessSwitch.switchTo(CLOUD_V2_HARNESS, folder),
    ticket: (configId, value) =>
      postNative<{ ticket?: string }>("transport.gesture", {
        intent: { method: "session/set_config_option", params: { configId, value } },
      }).then(
        (reply) => reply?.ticket,
        () => undefined,
      ),
    set: async (configId, value, to) => cloudV2Meta(await directClient.current?.setCloudV2Option(configId, value, to)),
    status: async () => directClient.current?.cloudV2MoveRecall(),
    show: (sessionId) => void directClient.current?.select(sessionId),
    notice: notices.transient,
    report: setCloudV2Move,
    wait: (ms) => new Promise((resolve) => setTimeout(resolve, ms)),
  });
  const cloudV2MovePortLatest = useSyncedRef(cloudV2MovePort);
  // Session Info's machine row moves the chat through the same port (cloudV2Place.ts): only the chat on screen,
  // as the bridge is asked through it.
  useEffect(() => {
    const shownIs = (session: string) => directClient.current?.selectedSession === session;
    setCloudV2Mover({
      on: () => cloudV2On(catalogRef.current),
      move: (kind, session) =>
        shownIs(session) ? cloudV2Offload(kind, cloudV2MovePortLatest.current()) : Promise.resolve(false),
      policy: async (session, policy) => {
        if (!shownIs(session)) return undefined;
        const meta = await cloudV2SetPolicy(policy, cloudV2MovePortLatest.current());
        if (meta?.moved) setCloudV2Chat(session, { onBridge: true, moved: meta.moved });
        return meta;
      },
    });
    return () => setCloudV2Mover(undefined);
  }, [cloudV2MovePortLatest]);
  // What the row reads of the chat on screen: whether it is the bridge's, and the bridge's word of a moved chat.
  // The snapshot's own id first: a summary need not carry one, and the row asks by the snapshot's.
  const cloudV2PlaceSession = snapshot.sessionId ?? snapshot.summary?.sessionId;
  const cloudV2PlaceOnBridge = snapshot.summary?.harness === CLOUD_V2_HARNESS;
  const cloudV2PlaceMoved = snapshot.summary?.cloudV2?.moved;
  useEffect(() => {
    if (cloudV2PlaceSession)
      setCloudV2Chat(cloudV2PlaceSession, {
        onBridge: cloudV2PlaceOnBridge,
        moved: cloudV2PlaceMoved,
      });
  }, [cloudV2PlaceSession, cloudV2PlaceOnBridge, cloudV2PlaceMoved]);
  /// `session`, when given (the title menu), binds the move to the chat whose menu offered it: the
  /// host runs it only while the tab still shows that chat (AgentPaneModel+Actions.swift).
  const offloadChat = (kind: OffloadKind, session?: string) => {
    const notRunText = () =>
      translate("composer.offloadNotRun", {
        action: translate(kind === "move" ? "composer.moveToCloud" : "composer.bringBackLocal"),
      });
    if (session !== undefined && directClient.current?.selectedSession !== session) {
      notices.transient(notRunText());
      return;
    }
    // Cloud v2 (cloudV2Moves.ts): the bridge moves the chat; a move that is not its own runs as before.
    // The fetched catalog: the client's own snapshot never carries one, so v2's move never ran.
    if (cloudV2On(catalogRef.current)) {
      void cloudV2Offload(kind, cloudV2MovePort()).then((took) => {
        if (took) return;
        void callNative("action.run", {
          id: CONNECT_ACTIONS[kind],
          ...(session !== undefined ? { session } : {}),
        }).catch(sayActionRefusal(notices.transient, notRunText));
      });
      return;
    }
    void callNative("action.run", {
      id: CONNECT_ACTIONS[kind],
      ...(session !== undefined ? { session } : {}),
    }).catch(sayActionRefusal(notices.transient, notRunText));
  };
  /// `session`: the chat whose title menu offered the move. The host moves the tab only while it still shows that chat (AgentTabs+Header.swift), so a switch never moves the newly selected chat.
  const moveChatToMachine = (machine: string, session: string | undefined) => {
    const notRunText = () =>
      translate("composer.offloadNotRun", {
        action: translate("composer.moveToMenu"),
      });
    if (!session || directClient.current?.selectedSession !== session) {
      notices.transient(notRunText());
      return;
    }
    void callNative("pane.moveToMachine", { machine, session }).catch(sayActionRefusal(notices.transient, notRunText));
  };
  const cloudPreviewTurnId = useMemo(() => {
    for (let index = snapshot.rows.length - 1; index >= 0; index -= 1) {
      const row = snapshot.rows[index];
      if (row?.turnId) return row.turnId;
      if (row?.kind === "user") return row.id;
    }
    return undefined;
  }, [snapshot.rows]);
  const cloudPreviewChat = snapshot.summary?.hostKind === "cloud" || cloudMachineID !== undefined;
  // A Cloud chat's agent by name: its first prompt's line names it while it starts (conversation/CloudAgentStartLine.tsx).
  const cloudAgentStart =
    cloudPreviewChat && !snapshot.rows.some((r) => r.kind === "assistant")
      ? (snapshot.switching?.name ?? asker)
      : undefined;
  const cloudPreviewPortList = useCloudPreviewPorts();
  // Only a Cloud pane with a card gets an after-latest footer: an empty one would still take composer room and shorten the transcript.
  const showOpenAppCard = !quick && cloudPreviewChat && cloudPreviewPortList.length > 0;
  useEffect(() => {
    const machineID = cloudMachineID ?? snapshot.summary?.machine;
    setCloudPreviewContext(
      {
        machineID,
        sessionId: shownSessionId,
        turnId: cloudPreviewTurnId,
        active: !quick && snapshot.isWorking && cloudPreviewChat,
      },
      paneView,
    );
  }, [
    paneView,
    cloudPreviewChat,
    cloudMachineID,
    cloudPreviewTurnId,
    quick,
    shownSessionId,
    snapshot.isWorking,
    snapshot.summary?.machine,
  ]);
  /// The page's chat runs on another machine (cloudRun.ts): Cloud is never this new chat's choice (cmux#47679).
  const onOtherMachinePage = pageOnOtherMachine({
    cloudMachineID,
    origin: snapshot.origin,
    summary: snapshot.summary,
  });
  /// Run as is a new chat's choice, in a tab pane (not the floating chat).
  /// Not once a chat is starting here (harness pick, deferred start): its session would replace the sandbox result; the host refuses `sandbox.run` then too (AcpmuxPaneReplacements). Not before the host reports what this tab already sent (`sandbox.checked`): a held run takes the chat view, so an earlier send would be refused with its prompt.
  /// Excludes the host check: the New Tab project pick goes to the host under this, so a pick before `sandbox.checked` still goes with a Cloud start (newTabProjectPick).
  /// cmux Cloud off by release flag: neither Cloud nor Sandboxed (a Cloud VM) is ever this chat's choice.
  const cloudRelease = useReleaseFlag("cloudRelease");
  const sandboxOfferable =
    cloudRelease &&
    freshChat &&
    !snapshot.sessionId &&
    !snapshot.summary?.sessionId &&
    snapshot.switching === undefined &&
    sessionSelection?.state !== "pending" &&
    surface !== "quick";
  const sandboxOffered = sandbox.checked && sandboxOfferable;
  /// A new chat whose local session already opened and is still empty: New Agent Chat or New Cloud Chat beside a chat starts its inherited agent at once (harness switch).
  /// Cloud is still its choice: the first Send starts on a Cloud machine and the host closes this tab with the empty chat (`replacesChat`, AgentPaneHandOff). Sandboxed is not: its result would be this chat's.
  /// A model pick of another agent (GPT-6.1 Sol on a Claude page) opens that session at once; the switch stays in flight, the chat stays empty and replaceable, so Cloud stays picked. Before, a Send then went to the new local session (cmux#45774).
  const emptyLocalChat =
    freshChat &&
    Boolean(snapshot.sessionId) &&
    (snapshot.summary?.sessionId === snapshot.sessionId || snapshot.switching !== undefined) &&
    snapshot.switching?.phase !== "failed" &&
    sessionSelection?.state !== "pending" &&
    surface !== "quick" &&
    !snapshot.summary?.peer &&
    snapshot.summary?.hostKind !== "cloud" &&
    snapshot.origin !== "remote" &&
    snapshot.origin !== "peer" &&
    cloudMachineID === undefined;
  /// A new chat whose only start is an agent or model pick (GPT-6.1 Sol on a Claude page): its switch is no chat starting, so Cloud stays offered and the pick goes with the Cloud start (cmux#45946).
  const pickOnlyChat = pickOnlyNewChat({
    fresh: freshChat,
    sessionId: snapshot.sessionId,
    summarySessionId: snapshot.summary?.sessionId,
    switching: snapshot.switching !== undefined,
    selectionPending: sessionSelection?.state === "pending",
    quick: surface === "quick",
  });
  /// Cloud as where this new chat runs: wherever Sandboxed is, in an empty local chat, or on a pick-only page.
  const cloudOfferable = cloudRelease && !onOtherMachinePage && (sandboxOfferable || emptyLocalChat || pickOnlyChat);
  const cloudOffered = sandbox.checked && cloudOfferable;
  /// The tab's Sandboxed result (sandboxRun.ts SandboxTab): its run (running, receipt, or an answer that may hide a live Run) or a refusal before any Run.
  const sandboxView = sandbox.view();
  /// The tab's run is its result while no chat started here: the chat view shows it with no composer, so nothing can start or send over it.
  const sandboxHoldsChat = !snapshot.sessionId && sandboxView !== undefined && !sandboxRetryable(sandboxView);
  const sandboxing = sandboxOffered && !sandbox.spent() && sandbox.mode === "sandboxed";
  /// Sandboxed is picked but can't run now (chat starting/opening, the tab's one send used): a send is refused, never sent as Persistent.
  const sandboxPickedNotOffered = sandbox.mode === "sandboxed" && !snapshot.sessionId && !sandboxing;
  const sandboxNotNow = sandbox.spent() ? "sandbox_spent" : "unavailable_now";
  /// The person picked where this new chat runs (Run as row, Cloud, or machine): the pick holds and the folder default (below) no longer changes it.
  const runModePicked = useRef(false);
  /// Cloud is this new chat's mode by default, not by pick: the folder may undo it.
  const cloudByDefault = useRef(false);
  /// A Cloud start is out (the host answers once the chat opens, minutes for a new machine): the folder default changes nothing meanwhile, so the held prompt never becomes a local send.
  const cloudStartPending = useRef(false);
  /// A Cloud send held because the account has no Cloud plan (`sendToCloud`): what it was, and the composer draft as held (the start removes it once it goes). Its turn keys the held card.
  const cloudPlanHeld = useRef<
    | {
        text: string;
        attachments: ComposerAttachment[];
        start: Omit<CloudStart, "task" | "attachments">;
        fromPage: boolean;
        shown?: { text: string; attachments: ComposerAttachment[] };
      }
    | undefined
  >(undefined);
  const cloudPlanHeldTurn = useRef(0);
  /// The pricing card's Subscribe (cloudPlanSubscribe.ts): back from the browser with the plan on, the held send or refused start goes again, once (`cloudPlanReady`, set after each commit).
  const cloudPlanReady = useRef<() => void>(() => undefined);
  const [cloudPlanStore] = useState(() => createCloudPlanSubscribe({ onReady: () => cloudPlanReady.current() }));
  /// The pricing card went (Not now, Run on This Mac, another chat or place): nothing waits on the plan.
  const dropCloudPlanWait = () => {
    cloudPlanHeld.current = undefined;
    cloudPlanStore.reset();
  };
  /// The cap card answered Run on This Mac (cloudRunsHere): the prompt sends here once the mode switched.
  const runHereSend = useRef(false);
  /// Counts ended Cloud starts, so the folder default looks again after one.
  const [cloudStartsEnded, setCloudStartsEnded] = useState(0);
  /// The one-time Cloud hint over a new chat's composer (cloudChatHintModel.ts): its record is the app's.
  /// Any pick of Cloud (hint, Where menu, New Cloud Chat) is its use. Each adoption rereads the record: a hint one tab showed is done before the next tab takes this page.
  const cloudHint = useCloudChatHint(paneTipHost, newTabAdoptions);
  const featureTipsOn = useFeatureTipsOn();
  /// New Cloud Chat (the handshake's `pickCloud`), counted: the New Tab page or this composer picks Cloud once offered.
  const [cloudPickRequest, setCloudPickRequest] = useState(0);
  const [cloudPicksDone, setCloudPicksDone] = useState(0);
  /// This new chat's Cloud environment (Environment chip, CLOUD_ENVIRONMENTS_ENABLED): Auto until picked, and Auto again once its Cloud send goes, a chat starts here or another new chat shows.
  const cloudEnvironment = useChatCloudEnvironment(`${snapshot.sessionId ?? ""}:${newTabGeneration}`);
  /// The project the New Tab page shows (its own pick, NewTabScreen `onProjectShown`), for this page only.
  const [newTabProject, setNewTabProject] = useState<{ page: number; project?: string }>();
  const onNewTabProject = useCallback(
    (project: string | undefined) => setNewTabProject({ page: newTabGeneration, ...(project ? { project } : {}) }),
    [newTabGeneration],
  );
  // Per project too: a new chat in a folder or repository starts with the Cloud options last picked for it (the New
  // Tab page's project while it shows, else the composer's).
  const cloudOptions = useChatCloudOptions(
    `${snapshot.sessionId ?? ""}:${newTabGeneration}`,
    snapshot.sessionId ? undefined : projectForCloudOptions(projectDraft, newTabProject, newTabGeneration),
  );
  const hostDefaultCloudSize = useDefaultCloudSize();
  /// Run mode set for this new chat by the person (`sandboxModeRows.onMode`) or an automation.
  const applyRunMode = (mode: RunMode) => {
    if (mode === "cloud") cloudHint.used();
    // Run mode is a new destination (even a brand-new Cloud machine); an account-machine picker target must not survive it and wake the old machine on the next edit.
    cloudDraftMachineID.current = null;
    cloudDraftPeer.current = undefined;
    setCloudDraftHasPeer(false);
    runModePicked.current = true;
    sandbox.setMode(mode);
  };
  // cmux Cloud off by release flag: a Cloud or Sandboxed mode kept from an earlier chat (or picked before the flag
  // turned off) is This Mac again, so no new chat starts on a Cloud machine.
  useEffect(() => {
    if (cloudRelease || snapshot.sessionId) return;
    if (sandbox.mode === "cloud" || sandbox.mode === "sandboxed") sandbox.setMode("persistent");
  }, [cloudRelease, sandbox, sandbox.mode, snapshot.sessionId]);
  /// Auto (autoWhereModel.ts), this new chat's no-place pick: Send asks this Mac's daemon where it runs (`_acpmux/place_chat`), then starts it there as the explicit pick would. Remembered like other Where picks (lastNewChatPlace.ts), reread per new chat.
  const [autoPick, setAutoPick] = useState<{ page: number; on: boolean }>();
  const autoRemembered = useMemo(
    () => lastNewChatPlace()?.kind === "auto",
    // eslint-disable-next-line react-hooks/exhaustive-deps -- read again per new chat (spare adoption included), not per render
    [newTabGeneration, newTabAdoptions],
  );
  const autoOn = autoPick?.page === newTabAdoptions ? autoPick.on : autoRemembered;
  // AutoCloud is a normal Cloud placement choice. The Cloud release flag and Cloud v2 rules below
  // still decide whether this page can offer it.
  const autoCloudLab = useAutoCloudLab();
  // Cloud v2 has no Auto start: its AutoCloud is a moved chat's own choice on its machine row (cloudV2Place.ts),
  // and the Where menu's Auto would start the first Cloud's hybrid chat. With Cloud v2 on it is not offered.
  const autoOffered = autoCloudLab && cloudOfferable && !onOtherMachinePage && !cloudV2On(catalog);
  const autoPicked = autoOn && autoOffered && (!snapshot.sessionId || emptyLocalChat);
  const pickAuto = (on: boolean) => {
    setAutoArrival(undefined);
    autoDecided.current = undefined;
    setAutoPick({ page: newTabAdoptions, on });
    // Off by another row's pick, which remembers its own place.
    rememberNewChatPlace(on ? { kind: "auto" } : { kind: "local" });
  };
  const pickAutoRef = useRef(pickAuto);
  pickAutoRef.current = pickAuto;
  const autoRow: AutoRow | undefined = autoOffered
    ? {
        picked: autoPicked,
        onPick: (on) => pickAutoRef.current(on),
        look: AUTO_LOOK,
      }
    : undefined;
  /// Where Auto put this page's chat, shown on the arrival line (AutoArrival): `deciding` until the daemon answers. Kept for its page.
  const [autoArrival, setAutoArrival] = useState<{
    page: number;
    session?: string;
    landing: AutoLanding | "deciding";
  }>();
  const [autoCloudStartKey, setAutoCloudStartKey] = useState<string>();
  /// The decided send waiting for its mode (cloud or this Mac), then sent once (effect below).
  const autoSend = useRef<{ page: number; went: AutoLanding["went"] } | undefined>(undefined);
  /// The page whose next Send Auto decided, for that one send: a send that doesn't go, or another Where pick, clears it, and the next Send asks the daemon again.
  const autoDecided = useRef<{ page: number; landing?: AutoLanding } | undefined>(undefined);
  const autoSignedIn = useCloudSignedIn();
  const sandboxModeRows = {
    mode: sandbox.mode,
    environment: cloudEnvironment.pick,
    cloudOptions: cloudOptions.pick,
    ...(autoRow ? { auto: autoRow } : {}),
    /// The person's pick: the next new chat, in this pane or a new workspace, starts there too (cmux#46019).
    onMode: (mode: RunMode, options?: { remember?: boolean }) => {
      // Another Where pick: an earlier Auto decision isn't this send's.
      setAutoArrival(undefined);
      autoDecided.current = undefined;
      const place = placeOfRunMode(mode);
      if (place && options?.remember !== false) rememberNewChatPlace(place);
      applyRunMode(mode);
    },
  };
  /// The composer's Run as rows: picking Cloud is also the pick of the chat's folder, so the host grants it (workspace.useFolder) and the Cloud start may copy it (as sendToCloud names). A folder Cloud never copies (home or above, agent-home) asks nothing.
  /// Cloud start waits for its folder's grant, at most CLOUD_FOLDER_GRANT_WAIT_MS, so a quick Return never races into path_outside_roots and a grant that never answers never holds the composer.
  const [checkedOutGitHub, setCheckedOutGitHub] = useState<{
    cwd: string;
    name: string;
  }>();
  const [cloudSourceWaiting, setCloudSourceWaiting] = useState(false);
  // A folder picked here (and granted by the host, `pickedProject`) goes to Cloud as itself, projected or copied, even a GitHub checkout: its own branch and changes, no GitHub access needed (cmux#55104; a clone ended "Connect GitHub so Cloud can clone"). An unpicked folder goes as its GitHub repository if a checkout, else none: a tab's start folder once went as a 23 GB copy (#53186).
  const cloudSourcePick = (cwd: string | undefined) =>
    // The person's own pick first, as itself: a folder of this Mac, never its GitHub origin.
    // A GitHub checkout picked as a folder goes as itself too (cmux#55104); one made for a picked repository (`checkedOutGitHub`) stays that repository, cloned on Cloud (cmux#53226).
    (cwd !== undefined && cwd === pickedProject.current && checkedOutGitHub?.cwd !== cwd ? cwd : undefined) ??
    // Cloud v2: the draft's folder of this Mac goes as itself however it came to be the draft's (a pick the page
    // no longer holds, the tab's own project): the bridge serves it as it is read, so nothing is copied up front.
    (checkedOutGitHub?.cwd !== cwd ? cloudV2ChipFolder(cloudV2On(catalogRef.current), cwd) : undefined) ??
    cloudRepositoryPick(
      cwd,
      checkedOutGitHub?.cwd === cwd
        ? checkedOutGitHub?.name
        : directProjects.find((item) => item.cwd === cwd)?.repo?.github,
    );
  const [cloudFolderGrant] = useState(() => cloudFolderGrants());
  /// A folder of this Mac picked here, grant not yet answered: a Cloud send waits for it, at most CLOUD_FOLDER_GRANT_WAIT_MS, so a quick Return never starts with no folder (cmux#53226) and a silent grant never holds the composer. Separate from the paused machine's wait (`cloudSourceWaiting`).
  const [folderGranting, setFolderGranting] = useState(0);
  const folderGrantSeq = useRef(0);
  useEffect(() => {
    if (!folderGranting) return;
    const timer = setTimeout(
      () => setFolderGranting((now) => (now === folderGranting ? 0 : now)),
      CLOUD_FOLDER_GRANT_WAIT_MS,
    );
    return () => clearTimeout(timer);
  }, [folderGranting]);
  /// The mode now, read by a grant answering after the person moved on.
  const composerModeNow = useRef<RunMode | undefined>(undefined);
  /// `requestFolder` (below), for the grant of Cloud's remembered folder.
  const requestFolderLatest = useRef<
    (cwd: string, use: (folder: string) => void, cancel?: (refusal?: unknown) => void) => Promise<void>
  >(() => Promise.resolve());
  const pickComposerMode = (mode: RunMode) => {
    if (mode !== sandboxModeRows.mode) {
      dropFolderRequest.current?.();
      folderPick.current += 1;
      setWorktreeCreating(false);
      setCloudSourceWaiting(false);
    }
    if (mode !== sandboxModeRows.mode) dropDeferredGitHub();
    if (mode === "cloud") cloudFolderDefault();
    else if (sandboxModeRows.mode === "cloud" && localDraftBeforeCloud.current) {
      // Back on This Mac the chip names This Mac's pre-Cloud folder.
      setProjectDraft(localDraftBeforeCloud.current.draft);
      localDraftBeforeCloud.current = undefined;
    } else if (isCloneFolder(projectDraft)) {
      setProjectDraft("");
    }
    composerModeNow.current = mode;
    sandboxModeRows.onMode(mode);
  };
  // The chip's folder as Cloud becomes the mode: picked in the menu, by the folder default (Start New Chats In, last place) or carried over. `late`: the app's Cloud pick answered after the mode was set, so only a folder picked here stays (cmux#53226).
  const cloudFolderDefault = (late = false) => {
    if (!late) cloudDefaultChoice.current = folderChoice.current;
    const shown = projectDraft ?? composerSnapshot.summary?.cwd;
    // The person's own pick stays; else Cloud starts where their last Cloud chat did (GitHub repository, or a This Mac folder the host grants again), never the tab folder's GitHub origin or No folder (cmux#53226).
    const own =
      shown !== undefined && shown !== "" && (shown === pickedProject.current || (!late && isCloneFolder(shown)));
    // A This Mac folder is granted as a pick is, which only an unstarted chat takes.
    const last = own
      ? undefined
      : cloudPickChoices(newTab?.cloudStartedProject).find((folder) => isCloneFolder(folder) || freshRef.current);
    const fallback = cloudSourcePick(shown) ?? "";
    if (sandboxModeRows.mode !== "cloud") localDraftBeforeCloud.current = { draft: projectDraft };
    // A late answer changes nothing it doesn't name, nor the folder already shown.
    if (late && (last === undefined || last === shown)) return;
    if (last === undefined) setProjectDraft(fallback);
    else if (isCloneFolder(last)) {
      // The person's earlier pick: a Cloud start here records it again.
      pickedProject.current = last;
      setProjectDraft(last);
    } else {
      setProjectDraft(last);
      // Granted as a pick, so the start copies it; a Cloud send waits (`folderGranting`) for the host. A refused folder (removed) falls back to the tab's own. The grant lands only while the chat is unstarted, on Cloud, with no folder chosen since: it never opens a chat or replaces a choice.
      const choice = folderChoice.current;
      void requestFolderLatest.current(
        last,
        (folder) => {
          setFolderGranting(0);
          if (!freshRef.current || composerModeNow.current !== "cloud" || folderChoice.current !== choice) return;
          pickedProject.current = folder;
          setProjectDraft(folder);
        },
        (refusal) => {
          setFolderGranting(0);
          if (refusal === undefined || composerModeNow.current !== "cloud" || folderChoice.current !== choice) return;
          setProjectDraft(fallback);
        },
      );
      setFolderGranting(++folderGrantSeq.current);
    }
  };
  // The composer takes these rows as one prop (`runMode`), so keep the same object until mode or environment changes: a new object per pane render redrew the composer. The pick runs the latest handler (stableHandlers.ts).
  const composerModePick = useRef(pickComposerMode);
  const cloudFolderDefaultLatest = useRef(cloudFolderDefault);
  useLayoutEffect(() => {
    composerModePick.current = pickComposerMode;
    cloudFolderDefaultLatest.current = cloudFolderDefault;
    composerModeNow.current = sandboxModeRows.mode;
  });
  const composerModeRows = useMemo(
    () => ({
      mode: sandboxModeRows.mode,
      environment: sandboxModeRows.environment,
      cloudOptions: sandboxModeRows.cloudOptions,
      // An empty local chat offers Cloud, not Sandboxed (`emptyLocalChat`).
      ...(sandboxOffered ? {} : { sandbox: false as const }),
      onMode: (mode: RunMode) => composerModePick.current(mode),
      ...(autoRow ? { auto: autoRow } : {}),
    }),
    // eslint-disable-next-line react-hooks/exhaustive-deps -- the row's pick reads the latest handler (pickAutoRef)
    [
      sandboxModeRows.mode,
      sandboxModeRows.environment,
      sandboxModeRows.cloudOptions,
      sandboxOffered,
      autoRow !== undefined,
      autoPicked,
    ],
  );
  /// A Sandboxed send: text only. A page-side refusal returns its code (prompt stays); false: nothing sent.
  const startSandbox = (text: string, attachmentCount: number, harness: string | undefined): string | boolean =>
    sandboxPageRefusal(attachmentCount, harness) ?? sandbox.send(text, sandboxAgent(harness));
  /// Cloud picked (cloudRun.ts): the first send goes to the host, which opens the chat on a Cloud machine and
  /// closes this tab. False keeps the prompt in the composer; a string is a refusal, also when Cloud is picked but
  /// not offered (`sandboxPickedNotOffered`). The host reports progress and failures (toasts, `cloudStartProgress`;
  /// CloudStartView shows them). Never on another machine's page (`onOtherMachinePage`): a carried-over pick starts
  /// the chat in this pane on that machine.
  const cloudPicked = sandbox.mode === "cloud" && !onOtherMachinePage && (!snapshot.sessionId || emptyLocalChat);
  const cloudAgentPicked = useCloudAgentPicked();
  // The agent the Cloud picker draws and sends (cloudAgentPick.ts), not This Mac's harness: when
  // This Mac is on another agent (or unstarted) and Cloud is on Claude, the permission mode chip
  // and bucket belong to Cloud's agent (newChatMode.ts).
  const cloudModeHarness =
    cloudPicked || autoPicked
      ? cloudPickShown(localPickForCloud(snapshot), undefined, cloudAgentPicked ?? null).harness
      : snapshot.summary?.harness;
  // The permission mode picked for that Cloud start, else Cloud's last pick (cloudModePick.ts).
  const cloudModePick = useCloudModePick(cloudModeHarness);
  // A new chat this Mac starts begins in its bucket's last mode pick (newChatMode.ts, cmux#57157): This Mac's, or
  // Cloud's for Auto (one bucket). An existing empty session is moved to it once per pick; a page with no session
  // holds it for its first send (direct.ts holdStartMode). A Cloud start carries its own mode; another machine's
  // chat keeps its daemon's.
  const startBucket = cloudPicked ? undefined : autoPicked ? ("cloud" as const) : ("local" as const);
  const startHarness = autoPicked ? cloudModeHarness : snapshot.summary?.harness;
  const cloudLast = useCloudLastPick();
  const modeFor = useNewChatModes();
  const modeForRef = useRef(modeFor);
  modeForRef.current = modeFor;
  const rememberedMode = modeFor(startBucket ?? "local", startHarness);
  const rememberedModeApplied = useRef<string | undefined>(undefined);
  const emptySessionModes = emptyLocalChat ? snapshot.summary?.modes : undefined;
  const emptySessionId = emptyLocalChat ? snapshot.summary?.sessionId : undefined;
  const emptySessionCwd = emptyLocalChat ? snapshot.summary?.cwd : undefined;
  const sessionlessStart =
    !snapshot.sessionId &&
    freshChat &&
    !onOtherMachinePage &&
    snapshot.origin !== "remote" &&
    snapshot.origin !== "peer";
  useEffect(() => {
    if (!startBucket) return;
    if (emptySessionId && emptySessionModes && rememberedMode) {
      const key = `${emptySessionId}\u0000${startBucket}`; // apply once per empty session+bucket, not per storage write
      if (rememberedModeApplied.current === key) return;
      rememberedModeApplied.current = key;
      if (emptySessionModes.currentModeId === rememberedMode) return;
      if (!emptySessionModes.availableModes.some((mode) => mode.id === rememberedMode)) return;
      // Only a chat still in acpmux's default start mode: one started with a requested mode (`--mode`, preset, profile) keeps it.
      if (cachedStartMode(startHarness, emptySessionCwd)?.modeId !== emptySessionModes.currentModeId) return;
      // A mode the agent refuses (managed off, gone from its list) is forgotten.
      void callNative("chat.mode", {
        modeId: rememberedMode,
        expectedSessionId: emptySessionId,
      }).catch(() => forgetNewChatMode(startBucket, startHarness, rememberedMode));
      return;
    }
    const client = directClient.current;
    if (!sessionlessStart || !client || client.startsOnSend) return;
    // The page names its agent only once it draws one; else the start's agent.
    const mode = startHarness ? rememberedMode : modeFor(startBucket, client.startHarness);
    if (mode) client.holdStartMode(mode);
  }, [
    startBucket,
    startHarness,
    rememberedMode,
    modeFor,
    emptySessionId,
    emptySessionCwd,
    emptySessionModes,
    sessionlessStart,
    newTabGeneration,
  ]);
  cloudV2DraftTarget.current =
    cloudPicked && cloudOfferable && !cloudV2MachinePick()
      ? (() => {
          const size = cloudOptions.forSend().size ?? hostDefaultCloudSize;
          const harness = cloudAgentPicked?.harness ?? heldPick(snapshot).harness ?? switchView.intent?.harness;
          const agent = cloudV2Agent(
            cloudV2Model(
              harness,
              harness ? catalog.find((entry) => entry.id === harness)?.family : undefined,
              undefined,
            ),
          );
          return { ...(size ? { size } : {}), ...(agent ? { agent } : {}) };
        })()
      : false;
  // Opening or switching to a visible Cloud v2 draft (or changing its size/agent) warms a standby immediately,
  // before the person starts typing (the server caps unused draft standbys so idle tabs never leak VMs).
  // Hidden prewarmed spare tabs stay quiet until they become visible.
  const cloudV2DraftKey =
    cloudV2On(catalog) && cloudV2DraftTarget.current ? cloudV2PrewarmValue(cloudV2DraftTarget.current) : "";
  useEffect(() => {
    if (!cloudV2DraftKey || isPageHidden(document)) return;
    cloudV2Prewarm.opened(cloudV2DraftTarget.current);
  }, [cloudV2DraftKey, cloudV2Prewarm, newTabGeneration, newTabAdoptions]);
  useEffect(() => {
    if (!cloudV2DraftKey) return;
    return subscribePageVisibilityWake(() => {
      if (!isPageHidden(document)) cloudV2Prewarm.opened(cloudV2DraftTarget.current);
    });
  }, [cloudV2DraftKey, cloudV2Prewarm]);
  const cloudPickedNotOffered = cloudPicked && !cloudOffered;
  /// New Tab Run as rows (sandboxRun.ts newTabRunModeRows): Cloud stays this chat's pick once an agent pick opened
  /// its empty session (cmux#45774).
  const newTabRunMode = newTabRunModeRows(sandboxModeRows, {
    sandbox: sandboxOffered,
    cloud: cloudOfferable,
    sandboxPicked: cloudRelease && sandboxPickedNotOffered,
    cloudPicked: cloudRelease && cloudPickedNotOffered,
  });
  /// Cloud v2 behind Add project's GitHub repository picker (cloudV2GitHub.ts): this Mac's gh login, read by the bridge.
  useEffect(() => {
    routeGitHubPicker(
      cloudV2GitHubCall(
        {
          on: () => cloudV2On(catalogRef.current),
          told: (heard) =>
            directClient.current?.cloudV2Told(CLOUD_V2_HARNESS, (meta) => {
              // The bridge may say included inference beside what it tells unasked (cloudV2Inference.ts).
              cloudInference.hear(meta);
              return heard(meta);
            }) ?? Promise.reject(new Error("")), // l10n-allow: never shown.
          ask: (value) =>
            directClient.current?.cloudV2Ask(CLOUD_V2_HARNESS, CLOUD_V2_OPTION.github, value) ??
            Promise.reject(new Error("")), // l10n-allow: never shown.
        },
        postNative,
      ),
    );
    return () => routeGitHubPicker(undefined);
  }, []);
  /// Cloud v2 behind the Cloud options' snapshot list (cloudV2Catalog.ts). Environments stay the app's own calls.
  useEffect(() => {
    routeCloudCatalog(
      cloudV2CatalogCall(
        {
          on: () => cloudV2On(catalogRef.current),
          told: (heard) =>
            directClient.current?.cloudV2Told(CLOUD_V2_HARNESS, (meta) => {
              // The bridge may say included inference beside what it tells unasked (cloudV2Inference.ts).
              cloudInference.hear(meta);
              return heard(meta);
            }) ?? Promise.reject(new Error("")), // l10n-allow: never shown.
        },
        postNative,
      ),
    );
    return () => routeCloudCatalog(undefined);
  }, []);
  /// Cloud v2 behind the machine list (cloudV2Machines.ts): the person's v2 machines, and Resume, Pause and Delete.
  useEffect(() => {
    routeCloudMachines(
      cloudV2MachinesCall(
        {
          on: () => cloudV2On(catalogRef.current),
          told: (heard) =>
            directClient.current?.cloudV2Told(CLOUD_V2_HARNESS, (meta) => {
              // The bridge may say included inference beside what it tells unasked (cloudV2Inference.ts).
              cloudInference.hear(meta);
              return heard(meta);
            }) ?? Promise.reject(new Error("")), // l10n-allow: never shown.
          ask: (value) =>
            directClient.current?.cloudV2Ask(CLOUD_V2_HARNESS, CLOUD_V2_OPTION.machines, value) ??
            Promise.reject(new Error("")), // l10n-allow: never shown.
          // The current Cloud's Delete asks in a sheet of the app's; this machine is not the app's to ask about.
          confirmDelete: (machine) =>
            window.confirm(
              translate("cloudV2.machine.deleteConfirm", {
                name: machine.name,
              }),
            ),
        },
        postNative,
      ),
    );
    return () => routeCloudMachines(undefined);
  }, []);
  /// Included inference (cloudV2Inference.ts): the bridge's `cloud_inference` option, asked on a session nobody
  /// sees. Its consent sheet, the picker's included row and the limit card's switches all go through this store.
  useEffect(() => {
    cloudInference.connect({
      ask: (value, pressed) =>
        directClient.current?.cloudV2Ask(CLOUD_V2_HARNESS, CLOUD_INFERENCE_OPTION, value, 0, pressed) ??
        Promise.reject(new Error("")), // l10n-allow: never shown.
      ticket: (value) =>
        postNative<{ ticket?: string }>("transport.gesture", {
          intent: { method: "session/set_config_option", params: { configId: CLOUD_INFERENCE_OPTION, value } },
        }).then(
          (reply) => reply?.ticket,
          () => undefined,
        ),
    });
    return () => cloudInference.connect(undefined);
  }, []);
  const cloudIncluded = useCloudInference();
  const cloudV2Picked = cloudPicked && cloudV2On(snapshot.catalog);
  const cloudIncludedOffer = useMemo(
    () => (cloudV2Picked ? includedOffer(cloudIncluded) : undefined),
    [cloudV2Picked, cloudIncluded],
  );
  useEffect(() => {
    if (!cloudV2Picked) return;
    // Cloud was just picked (a press): the status is asked while that press still stands. With none (a page that
    // opened on Cloud) the ask is refused and the picker's own open asks again.
    void cloudInference.refresh();
  }, [cloudV2Picked]);
  /// The included model is the new Cloud chat's model for everyone it is offered to, until they pick one for
  /// Cloud themselves (`includedIsDefault`): held as the page's Cloud pick, never remembered (it is the backend's
  /// default, not theirs). Before paint, so the chip never draws another agent first once the offer is known.
  const includedOfferId = cloudIncludedOffer?.id;
  useLayoutEffect(() => {
    if (!cloudIncludedOffer || !includedIsDefault(cloudIncludedOffer, cloudAgentPick() ?? rememberedCloudAgentPick()))
      return;
    includedPreselectedHere.current = true;
    holdCloudAgentPick({ harness: cloudIncludedOffer.agent, model: cloudIncludedOffer.model }, { remember: false });
  }, [cloudIncludedOffer]);
  /// The person picked the included model themselves and it runs in shared-data mode they have not agreed to: the
  /// consent sheet asks at the pick. (The backend's own default is not their pick: its start asks instead.)
  const includedPreselectedHere = useRef(false);
  /// The page showed the offer while something else was picked: only a pick made after that is the person's own
  /// here (a pick remembered from an earlier page asks at its start instead, never as the page opens).
  const includedSeenUnpicked = useRef(false);
  const includedPicked =
    cloudIncludedOffer !== undefined &&
    cloudAgentPicked?.harness === cloudIncludedOffer.agent &&
    cloudAgentPicked.model === cloudIncludedOffer.model;
  /// The zero data retention hint over the composer (includedZdrHintModel.ts): how many times more included usage
  /// shared-data mode gives, for a Cloud chat on the plan's included model; undefined when the hint does not show.
  const includedZdrHintClosed = useIncludedZdrHintClosed();
  const cloudIncludedKnown = useCloudInferenceKnown();
  const includedZdrTimes = includedZdrHintTimes({
    cloud: cloudV2Picked || isCloudV2Chat(snapshot.summary),
    // Only the backend's own answer says the mode is on: a guess kept from an earlier page may be of a mode since
    // changed.
    tiers: cloudIncludedKnown ? cloudIncluded : undefined,
    model: isCloudV2Chat(snapshot.summary)
      ? (snapshot.summary?.model ?? undefined)
      : cloudV2Picked && cloudAgentPicked?.model
        ? `${cloudAgentPicked.harness}/${cloudAgentPicked.model}`
        : undefined,
    dismissed: includedZdrHintClosed,
  });
  useEffect(() => {
    if (!includedPicked) {
      includedPreselectedHere.current = false;
      if (includedOfferId) includedSeenUnpicked.current = true;
      return;
    }
    if (includedPreselectedHere.current || !includedSeenUnpicked.current) return;
    if (includedNeedsConsent(cloudInference.get(), includedOffer(cloudInference.get())))
      void cloudInference.askConsent();
  }, [includedPicked, includedOfferId]);
  // A press in the chips row while Cloud's included models are not known yet: asked on that press (the host lets
  // the ask through only on one).
  // The same press asks again when the answer held is a guess or not fresh, in a new Cloud chat and a started one:
  // a mode changed in Settings or another window then shows at the next look at the picker (2026-12-06: a chat
  // kept saying zero data retention, and an old model name, after shared-data mode had been turned on).
  const cloudV2Asks = cloudV2Picked || isCloudV2Chat(snapshot.summary);
  useEffect(() => {
    if (!cloudV2Asks) return;
    const pressed = (event: MouseEvent) => {
      if (event.target instanceof Element && event.target.closest(".acpmux-chips"))
        void cloudInference.refreshIfOlder(15_000);
    };
    document.addEventListener("click", pressed, true);
    return () => document.removeEventListener("click", pressed, true);
  }, [cloudV2Asks]);
  useEffect(() => {
    if (!cloudV2Picked) return;
    void refreshCloudEnvironments(postNative, 10_000);
    const onVisible = () => {
      if (!isPageHidden(document)) void refreshCloudEnvironments(postNative, 0);
    };
    window.addEventListener("focus", onVisible);
    const stopVisibility = subscribePageVisibilityWake(onVisible);
    return () => {
      window.removeEventListener("focus", onVisible);
      stopVisibility();
    };
  }, [cloudV2Picked]);
  const directProjectsRef = useRef<Project[]>(NO_PROJECTS);
  /// A Cloud start (cloudV2.ts): it opens a chat on the bridge harness through the harness switch and sends the
  /// prompt there. A build whose acpmux lists no bridge has no Cloud, and the start says so.
  const [startCloud] = useState(() =>
    cloudV2Start({
      // The fetched catalog (`catalogRef`): the client's own snapshot never carries one, so read from it Cloud v2
      // was never on in the app.
      on: () => cloudV2On(catalogRef.current),
      family: (harness) => catalogRef.current.find((entry) => entry.id === harness)?.family,
      admitted: (sessionId) => directClient.current?.cloudV2Admitted(sessionId) ?? Promise.resolve(undefined),
      resolveEnvironment: (cwd, repo) => {
        const knownRepo = cwd ? directProjectsRef.current.find((project) => project.cwd === cwd)?.repo : undefined;
        return cachedCloudEnvironmentForStart(cwd, repo ?? knownRepo?.github ?? knownRepo?.name);
      },
      open: async (harness, folder, picks, prompt) => {
        // This start takes the draft's standby: the next draft asks for its own.
        cloudV2Prewarm.sent();
        // The bridge's own start options (environment, snapshot, variables, repository) go to the
        // opened chat as given: it lists none of them.
        const { held, direct } = splitCloudV2Options(picks.options);
        const opening = harnessSwitch.switchTo(harness, folder, {
          ...(picks.model ? { model: picks.model } : {}),
          options: held,
          direct: Object.fromEntries(direct),
          // No folder picked: the chat works in no project. A start with no folder is otherwise given the
          // workspace's folder, which the bridge would bring to the machine as the chat's own.
          noProject: folder === null,
          ...(picks.mode ? { mode: picks.mode } : {}),
        });
        // The switch holds the prompt and sends it to the chat it opens, after the picks: a send through the
        // client went to whichever chat the pane drew then, and the start's own chat never got it.
        const sent = harnessSwitch.send(prompt.text, prompt.attachments, undefined, undefined, true);
        sent?.catch(() => undefined);
        const sessionId = await opening;
        if (sessionId) {
          if (!sent) void directClient.current?.send(prompt.text, prompt.attachments).catch(() => undefined);
          return { sessionId };
        }
        // The switch's failed card would repeat the Cloud start's: its words go to that card, and it goes.
        const error = harnessSwitch.view().intent?.error;
        harnessSwitch.cancel();
        return error ? { error } : {};
      },
    }),
  );
  const [cloudStartKeys] = useState(() => makeCloudStartKeys());
  // The host sent `attachExternal` before a composer could take the files (composer/externalAttach.ts).
  const externalWaiting = useRef(false);
  const cloudSignInSend = useRef<() => Promise<CloudStartAnswer> | undefined>(() => undefined);
  /// The card retries its preserved request once; native keeps the click across browser auth.
  const [cloudSignInRetry] = useState(() => makeCloudSignInRetry(() => cloudSignInSend.current()));
  /// The sign-in a start waits on (cloudSignIn.ts): leaving Cloud (mode, chat or tab) withdraws it.
  const cloudSignInWait = useRef<CloudSignInWait | undefined>(undefined);
  /// Set up Cloud's button (cloudSetup.ts): the next sign-in resend waits on that way in, then the start goes
  /// again on the host's kept click.
  const cloudSetUpPick = useRef<{ action: CloudSetupAction; need: CloudSetupNeed } | undefined>(undefined);
  const cancelCloudSignIn = () => {
    const wait = cloudSignInWait.current;
    cloudSignInWait.current = undefined;
    wait?.withdraw();
  };
  /// The last accepted first send, kept so choosing This Mac after a refusal can finish its Cloud key, as the
  /// native cap-card answer does.
  const lastCloudAttempt = useRef<{ key: string; request: CloudStart } | undefined>(undefined);
  /// A Cloud start is out. The composer stays open (Leo, 2026-11-09: "I can't click into the
  /// composer at all to, like potentially type other stuff while it's doing that initial load
  /// situation") but sends nothing until the start ends. On success the host closes this tab and opens the chat
  /// with the sent prompt (#28686); the composer holds only text typed after Send (`cloudStartHeld` took the
  /// prompt), sent at once to the host as the tab's unsent text (Composer `onUnsentDraft`), which seeds the new
  /// chat's composer draft (CloudStartChat `openUploaded`). On failure the prompt returns in front of it. A start
  /// silent for minutes (cloudStartProgress.ts `CLOUD_START_STALL_MS`) is stalled: the card says so, the start
  /// stays out.
  /// The chat view shows the start (CloudStartView) in place of the new chat: no session, or an empty local chat
  /// it replaces (`emptyLocalChat`). An opened start (cloudStartOpened.ts) shows until the Cloud chat's first page
  /// draws, so the pane never blanks.
  const cloudStartShown =
    cloudStart !== undefined &&
    (!snapshot.sessionId ||
      emptyLocalChat ||
      cloudStartWaitsForFirstPage(cloudStart, snapshot) ||
      // A Cloud v2 start refused by a rule: its chat is open already, and the card draws in its place.
      cloudV2RefusalCarded(cloudStart, snapshot.summary));
  /// The folder the shown start copies (none if folderless): the composer's folder chip names it (cmux#46023).
  const cloudStartFolderShown = cloudStartShown ? cloudStart?.cwd : undefined;
  const cloudStartPickShown = shownCloudStartPick(cloudStartShown, cloudStart, {
    harness: snapshot.summary?.harness,
    model: snapshot.summary?.model,
  });
  /// For `chat.model`, which the page's actions call after this render.
  const shownCloudStartPickNow = useEffectEvent(() => cloudStartPickShown);
  const cloudStarting = cloudStart?.state === "starting";
  /// Nothing that starts a chat goes from this tab while a Cloud start is out, stalled or not: if it still opens
  /// its chat, the host closes this tab.
  const cloudSendHeld = cloudStarting;
  useEffect(
    () => watchCloudStartStall(cloudStart, (key) => setCloudStart((current) => cloudStartStalled(current, key))),
    [cloudStart],
  );
  // An opened start whose Cloud chat hasn't drawn in a minute: the card names it, with Retry (ask-17e4ae3662).
  useEffect(
    () => watchCloudChatShow(cloudStart, (key) => setCloudStart((current) => cloudChatNotShown(current, key))),
    [cloudStart],
  );
  /// The same, for dictation's recording (below), whose callbacks are made once.
  const cloudStartingNow = useRef(false);
  cloudStartingNow.current = cloudStarting;
  /// The prompt a Cloud start took from the composer (shown as the message, start under it), by start key: a
  /// failed start puts it back. Set only where the prompt was taken (Send, a sign-in's resend); nothing reads it
  /// off the composer's text.
  const cloudStartHeld = useRef<{ key: string; prompt: CloudStartDraft } | undefined>(undefined);
  /// Text typed during a failed start, now after its prompt in the composer: Retry and Run on This Mac send the
  /// prompt alone and leave this (`sendStartPrompt`).
  const cloudTypedDuringStart = useRef<CloudStartDraft | undefined>(undefined);
  /// What Return sent during the start it keys ("just go", Leo 2026-11-25: "playable vs fully
  /// installed/downloaded. do we want loading indicators? or just go"): the host joins it to the started chat's
  /// first prompt (`chat.cloudStartQueue`); a failed start puts it back in the composer (useCloudSend). A ref, so
  /// two Returns before a render keep both texts.
  const cloudStartQueued = useRef<{ key: string; texts: string[] } | undefined>(undefined);
  const queueCloudStartSend = (text: string): boolean => {
    const start = cloudStart;
    // An opened start took its queue with the chat: later typing stays in the composer for the chat.
    if (!start || start.state !== "starting" || start.signingIn || start.opened || !cloudStartGoes()) return false;
    const before = cloudStartQueued.current?.key === start.key ? cloudStartQueued.current.texts : [];
    const texts = [...before, text];
    cloudStartQueued.current = { key: start.key, texts };
    setCloudStart((current) => (current?.key === start.key ? { ...current, queued: texts } : current));
    void callNative("chat.cloudStartQueue", { text: texts.join("\n\n") }).catch(() => undefined);
    return true;
  };
  /// Sends the failed start's prompt (Retry, Run on This Mac) as Return would. Text typed during the start stays
  /// after it and isn't sent while the composer still holds that prompt and text (`promptBeforeTyped`); if the
  /// person changed it, what shows goes.
  const sendStartPrompt = () => {
    const handle = composerHandle.current;
    const typed = cloudTypedDuringStart.current;
    cloudTypedDuringStart.current = undefined;
    const split = handle && typed ? promptBeforeTyped(handle.draft(), typed) : undefined;
    if (!handle || !split) return void handle?.send();
    handle.take();
    handle.restore(split.prompt.text, split.prompt.attachments);
    // The composer sends what it rendered: send once the prompt alone has (effect below).
    startPromptSend.current = { typed: split.typed, sent: false };
    setStartPromptSends((count) => count + 1);
  };
  /// `sendStartPrompt`'s two steps, each after a composer render: the prompt alone goes, then the typed text
  /// returns after what the send left.
  const startPromptSend = useRef<{ typed: CloudStartDraft; sent: boolean } | undefined>(undefined);
  const [startPromptSends, setStartPromptSends] = useState(0);
  useEffect(() => {
    const step = startPromptSend.current;
    const handle = composerHandle.current;
    if (!step || !handle) return;
    if (!step.sent) {
      step.sent = true;
      handle.send();
      setStartPromptSends((count) => count + 1);
      return;
    }
    startPromptSend.current = undefined;
    handle.restore(step.typed.text, step.typed.attachments, true);
  }, [startPromptSends]);
  /// A Cloud send from New Tab opens the chat at once, as a local send does (Leo, 2026-11-04:
  /// "i should never be seeing this it should just insta send me to a new chat just like local"): the page goes
  /// for this visit (its generation), and the chat shows the sent message with the start under it (CloudStartView)
  /// until the host opens the chat.
  const [cloudLeftPage, setCloudLeftPage] = useState<number>();
  /// The page's draft as it went (leaveNewTabDraft): the chat composer gets it back if the start fails or the cap
  /// card runs it on this Mac, so the prompt is never lost.
  const newTabCloudSent = useRef(false);
  const cloudPageDraft = useRef<{ text: string; attachments: ComposerAttachment[] } | undefined>(undefined);
  /// Same as the native cap card's Run on This Mac: keep the failed Cloud prompt in the composer, change its
  /// destination, send once.
  const runCloudHere = (expectedKey?: string) => {
    // A refused Cloud v2 chat is over, and no send of it is held: the prompt opens a chat on this Mac instead, in
    // the same folder, as the start opened its own.
    if (expectedKey === undefined && cloudV2RefusedCard(cloudStart)) {
      const { summary } = snapshot;
      const harness = cloudV2LocalHarness(summary, catalogRef.current);
      if (!harness) return;
      const { task } = cloudStart;
      dismissCloudFailure();
      void harnessSwitch.switchTo(harness, summary?.cwd || null, {}).catch(() => undefined);
      harnessSwitch.send(task, [], undefined, undefined, true)?.catch(() => undefined);
      return;
    }
    if (expectedKey === undefined && cloudStart?.state === "failed") {
      const previous = lastCloudAttempt.current;
      if (previous?.key === cloudStart.key)
        cloudStartKeys.ended(previous.request, {
          ok: false,
          code: "run_on_this_mac",
        });
      lastCloudAttempt.current = undefined;
    }
    cloudSignInRetry.reset();
    if (expectedKey === undefined) dropCloudPlanWait();
    setCloudStart((current) => (expectedKey && current?.key !== expectedKey ? current : undefined));
    runModePicked.current = true;
    runHereSend.current = true;
    // Run on This Mac answers Auto for this send: it goes here, no daemon ask.
    autoDecided.current = { page: newTabGeneration };
    sandbox.setMode("persistent");
  };
  /// The folder the latest Cloud send named ("Start without a folder", or its project): Retry repeats it, even if
  /// a New Tab pick moved from project A to B.
  const cloudRetryFolder = useRef<ReturnType<typeof cloudStartFolder> | undefined>(undefined);
  const dismissCloudFailure = () => {
    cloudRetryFolder.current = undefined;
    dropCloudPlanWait();
    setCloudStart(undefined);
  };
  /// Set up Cloud's button: its way in runs on this Mac, and the prompt resends once a connection serves the model
  /// (`cloudSignInSend`), no retyping.
  const setUpCloud = (action: CloudSetupAction) => {
    const need = cloudStart?.state === "failed" ? cloudStart.cloudSetup : undefined;
    if (!need) return;
    // A Cloud v2 chat refused once its machine was up holds no start to resend: Settings > Cloud opens here, and
    // the kept prompt goes to the chat again when a connection serves the model.
    if (cloudV2RefusedCard(cloudStart)) {
      const { key } = cloudStart;
      // No start key sent: the host keeps a keyed click only for a pane with no chat yet (AgentPaneCloudStart.swift
      // `setUpCloud`); the keyless ask waits for the connection just the same.
      void callNative("cloud.setUp", { action, family: need.family }).then(
        // Connected, long after the click: opening a tab now is not the person's act, so the card turns to Retry.
        () => setCloudStart((current) => (current?.key === key ? cloudV2RefusedConnected(current) : current)),
        () => undefined,
      );
      return;
    }
    // The resend takes the pick at once (`beginCloudSend`); a retry that sent nothing (already out or resumed,
    // edited prompt, reset) leaves none, so a later Sign in signs in.
    void retryWithSetUpPick(cloudSetUpPick, { action, need }, cloudSignInRetry);
  };
  /// The model picker's Connect row (claudeConnect.ts `setupConnect`) while this chat's Cloud start waits for a
  /// connection: shown only for the family the host's Set up Cloud need names, never for local or served chats.
  /// Connect opens the inline connect card and runs the family's one click; Cancel withdraws the wait.
  const setUpCloudNow = useRef(setUpCloud);
  const cancelCloudSignInNow = useRef(cancelCloudSignIn);
  useEffect(() => {
    setUpCloudNow.current = setUpCloud;
    cancelCloudSignInNow.current = cancelCloudSignIn;
  });
  // The card over a refused Cloud v2 chat watches the daemon's connections itself (cloudV2SetupWatch.ts): one
  // added in Settings or with the CLI turns it into Retry, whether or not its Connect was clicked.
  const cloudV2SetupFamily = cloudV2SetupAwaited(cloudStart, snapshot.summary);
  const cloudV2SetupKey = cloudV2SetupFamily ? cloudStart?.key : undefined;
  useEffect(() => {
    if (!cloudV2SetupFamily || !cloudV2SetupKey) return;
    return watchCloudV2Setup(cloudV2SetupFamily, {
      read: () => callNative<unknown>("cloud.setup.state", {}),
      connected: () =>
        setCloudStart((current) =>
          current?.key === cloudV2SetupKey ? cloudV2SetupConnected(current, snapshotRef.current?.sessionId) : current,
        ),
    });
  }, [cloudV2SetupFamily, cloudV2SetupKey]);
  const cloudSetupNeed = heldCloudSetup(cloudStart);
  const cloudSetupWaiting = cloudStart?.signingIn === true;
  const accountMachines = useCloudMachines();
  const modelConnect = useMemo(
    () =>
      setupConnect(
        cloudSetupNeed,
        cloudSetupWaiting,
        (action) => setUpCloudNow.current(action),
        () => cancelCloudSignInNow.current(),
      ),
    [cloudSetupNeed, cloudSetupWaiting],
  );
  /// Set up Cloud's Not now: a pending wait is withdrawn (the start ends), else the card goes.
  const dismissCloudSetUp = () => (cloudStart?.signingIn ? cancelCloudSignIn() : dismissCloudFailure());
  /// The plan card's Switch to <team>: the next Cloud send carries the team, and the host switches to it before
  /// starting, under the same click.
  const [cloudSwitchTeam] = useState(() => cloudStartTeam());
  /// The Cloud send awaiting the tab's check (cloudRun.ts cloudSendAfterCheck).
  const [cloudAfterCheck] = useState(() => cloudSendAfterCheck());
  /// The held send's page state: waiting on the check, or its refusal (and prompt, for New Cloud chat).
  const [cloudHeld, setCloudHeld] = useState<"checking" | { refusal: string; prompt: string; cwd?: string }>();
  const cloudWaitsForCheck = cloudHeld === "checking";
  /// The held send came from New Tab: the page locks while it waits, as during a start. A failed check (Check
  /// again) drops a page's held send and unlocks the page, prompt kept.
  const cloudHeldOnPage = useRef(false);
  const cloudPageHeld = cloudWaitsForCheck && cloudHeldOnPage.current && !sandbox.unread;
  const sendToCloudLatest = useRef<typeof sendToCloud>(() => false);
  /// The send held for the plan goes now (the fresh plan admits it), once: the prompt taken from the composer
  /// unless the person changed it meanwhile.
  const sendHeldForPlan = (held: CloudPlanHeld) => sendHeldForPlanWith(cloudSendDeps(), held);
  /// The Cloud send (pane/useCloudSend.ts `sendToCloudWith`), over this render's values.
  const sendToCloud: SendToCloud = (...args) => sendToCloudWith(cloudSendDeps(), ...args);
  // The held send runs the latest render's `sendToCloud`, set after commit, not during render.
  useLayoutEffect(() => {
    sendToCloudLatest.current = sendToCloud;
    cloudPlanReady.current = () => {
      // The page's own hold (no plan at Send): that send goes now, prompt taken from the composer unless the person
      // changed it.
      const held = cloudPlanHeld.current;
      if (held) {
        sendHeldForPlan(held);
        return;
      }
      // The platform's refusal (no plan, or machine larger than the plan): the same start again, once.
      if (
        cloudStart?.state === "failed" &&
        (cloudStart.code === "cloud_plan_required" || cloudStart.code === "cloud_size_locked")
      )
        retryCloudStart();
    };
  });
  // The held send goes once Cloud is offered here; leaving Cloud, a chat opening here or another New Tab drops
  // it. If the check says a chat is starting in this tab, the notice becomes that refusal, with New Cloud chat.
  useEffect(() => {
    if (!cloudWaitsForCheck) return;
    if (sandbox.mode !== "cloud" || (snapshot.sessionId && !emptyLocalChat)) {
      cloudAfterCheck.drop();
      setCloudHeld(undefined);
    } else if (cloudOffered) {
      cloudAfterCheck.offered();
    } else if (sandbox.unread && cloudHeldOnPage.current) {
      cloudAfterCheck.drop();
      setCloudHeld(undefined);
    } else if (sandbox.checked && !cloudOfferable) {
      const held = cloudAfterCheck.take();
      setCloudHeld({
        refusal: translate("cloudStart.chatStartingHere"),
        prompt: held?.prompt ?? "",
        ...(held?.cwd ? { cwd: held.cwd } : {}),
      });
    }
  }, [
    cloudAfterCheck,
    cloudWaitsForCheck,
    cloudOffered,
    cloudOfferable,
    emptyLocalChat,
    sandbox.checked,
    sandbox.unread,
    sandbox.mode,
    snapshot.sessionId,
  ]);
  // Another New Tab, or leaving Cloud, ends what the held send said.
  useEffect(() => {
    cloudAfterCheck.drop();
    setCloudHeld(undefined);
  }, [cloudAfterCheck, newTabGeneration]);
  useEffect(() => {
    if (sandbox.mode !== "cloud") setCloudHeld((held) => (held === "checking" ? held : undefined));
  }, [sandbox.mode]);
  /// A Cloud start, after a sign-in when `signingIn` (pane/useCloudSend.ts `beginCloudSendWith`).
  const beginCloudSend: BeginCloudSend = (...args) => beginCloudSendWith(cloudSendDeps(), ...args);
  /// What the Cloud send (pane/useCloudSend.ts) reads of this render, built per call.
  const cloudSendDeps = (): CloudSendDeps => ({
    cloudPlanHeld,
    composerHandle,
    cloudStart,
    setCloudStart,
    sendToCloudLatest,
    cloudOfferable,
    sandbox,
    cloudAfterCheck,
    setCloudHeld,
    cloudHeldOnPage,
    cloudStartPending,
    cloudPlanHeldTurn,
    sendHeldForPlan,
    cloudEnvironment,
    cloudOptions,
    cloudDraftMachineID,
    cloudSwitchTeam,
    emptyLocalChat,
    snapshot,
    cloudStartKeys,
    beginCloudSend,
    startCloud,
    cancelCloudSignIn,
    cloudSetUpPick,
    cloudSignInWait,
    dropCloudPlanWait,
    cloudSignInSend,
    cloudTypedDuringStart,
    cloudStartQueued,
    lastCloudAttempt,
    cloudStartHeld,
    newTabCloudSent,
    cloudPageDraft,
    setCloudLeftPage,
    newTabGeneration,
    setCloudStartsEnded,
    heldBack,
    runCloudHere,
    cloudRetryFolder,
    // A page's Cloud send that ended here: its folder is the chip's again, so the next send names it as the card did
    // (cmux#63348). Not over a folder chosen since, nor once the chat left Cloud (This Mac's chip is its own).
    restoreCloudPageFolder: (folder, mark) => {
      if (folderChoice.current !== mark || (composerModeNow.current ?? "cloud") !== "cloud") return;
      folderChoice.current += 1;
      pickedProject.current = folder || undefined;
      setProjectDraft(folder);
    },
    cloudFolderMark: () => folderChoice.current,
    harnessSwitch,
    notices,
  });
  /// A chat shows here while the tab's run is out or ended: a notice offers it, and Show opens it in
  /// place of the chat until Back: a paid run's receipt stays reachable.
  const sandboxElsewhere =
    snapshot.sessionId && sandboxView && !sandboxRetryable(sandboxView) ? sandboxView : undefined;
  const [sandboxViewing, setSandboxViewing] = useState(false);
  /// What only the composer held (shell mode, line, attachments) while the receipt replaced it: Back restores it.
  /// It belongs to that chat; another or new chat drops it.
  const sandboxWake = useRef<ComposerWake | undefined>(undefined);
  /// New Tab handed a prompt to a Sandboxed send: its draft isn't moved again as it goes.
  const newTabSandboxSent = useRef(false);
  const cloudShownView = useRef<CloudIdentityView>({
    ...(snapshot.sessionId ? { session: snapshot.sessionId } : {}),
    generation: newTabGeneration,
  });
  useEffect(() => {
    // The empty chat's own first session (a model pick of another agent opened it, `emptyLocalChat`) is still this
    // new chat: a Cloud start sent from it keeps its card, held prompt and reservation. Dropping them hid the start,
    // its failure and the prompt (cmux#45774). Applies with either place picked: a model pick never resets where the
    // chat runs (cmux#47677).
    const shown = cloudShownView.current;
    const next = {
      ...(snapshot.sessionId ? { session: snapshot.sessionId } : {}),
      generation: newTabGeneration,
    };
    if (sameNewChat(shown, next, emptyLocalChat, snapshot.switching !== undefined)) {
      cloudShownView.current = next;
      return;
    }
    setSandboxDraftMoved(false);
    setSandboxViewing(false);
    sandboxWake.current = undefined;
    runModePicked.current = false;
    cloudSwitchTeam.reset();
    cloudPlanHeld.current = undefined;
    cloudPlanStore.reset();
    // Another chat shows here: a Cloud start's card belongs to the new chat it was sent from.
    cancelCloudSignIn();
    cloudSignInRetry.reset();
    setCloudStart(undefined);
    cloudSignInSend.current = () => undefined;
    cloudPageDraft.current = undefined;
    cloudStartHeld.current = undefined;
    cloudTypedDuringStart.current = undefined;
    cloudStartQueued.current = undefined;
    newTabCloudSent.current = false;
    cloudDraftMachineID.current = undefined;
    cloudDraftPeer.current = undefined;
    setCloudDraftHasPeer(false);
    const view = {
      ...(snapshot.sessionId ? { session: snapshot.sessionId } : {}),
      generation: newTabGeneration,
    };
    if (!cloudIdentityKept(cloudShownView.current, view)) cloudIdentityBound.current = false;
    cloudShownView.current = view;
    // eslint-disable-next-line react-hooks/exhaustive-deps -- the retry is made once (useState); the cancel reads only refs
  }, [snapshot.sessionId, newTabGeneration]);
  const readShownSummary = useEffectEvent(() => snapshot.summary);
  /// Another place picked after a Cloud start failed: its card goes.
  useEffect(() => {
    if (sandbox.mode !== "cloud") {
      cloudSwitchTeam.reset();
      cloudPlanHeld.current = undefined;
      cloudPlanStore.reset();
      cancelCloudSignIn();
      cloudSignInRetry.reset();
      // A Cloud v2 start refused by a rule keeps its card: the chat that start opened shows here, and a chat that
      // has a session is no longer "on Cloud" for this picker, so the card went the moment it failed.
      setCloudStart((current) =>
        current?.state === "failed" && !cloudV2RefusalCarded(current, readShownSummary()) ? undefined : current,
      );
      cloudSignInSend.current = () => undefined;
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps -- the retry is made once (useState); the cancel reads only refs
  }, [sandbox.mode]);
  /// Auto decided: the kept prompt sends once the mode matches the daemon's.
  useEffect(() => {
    const waiting = autoSend.current;
    if (!waiting || waiting.page !== newTabGeneration) return;
    if (sandbox.mode !== (waiting.went === "cloud" ? "cloud" : "persistent")) return;
    autoSend.current = undefined;
    sendStartPrompt();
    // eslint-disable-next-line react-hooks/exhaustive-deps -- sends once per decision
  }, [sandbox.mode, autoArrival, newTabGeneration]);
  /// Asks the daemon where an Auto chat runs, says it, and sends there. Never an error: no daemon,
  /// no Cloud or a failure runs the chat here, and the line says why.
  /// Here, it starts on the pick the chips drew (cloudAgentPick.ts `cloudStartPick`), as a picker pick
  /// would (a deferred `chat.new`). Only an agent this Mac runs; else this Mac's agent.
  const startAutoHereOnPick = () => {
    const current = snapshotRef.current;
    const summary = current?.summary;
    const family = current?.catalog.find((entry) => entry.id === summary?.harness)?.family;
    const pick = cloudStartPick(
      {
        ...(summary?.harness ? { harness: summary.harness } : {}),
        ...(summary?.model ? { model: summary.model } : {}),
        ...(family ? { family } : {}),
      },
      cloudLast ?? null,
    );
    const runs = current?.catalog.some((entry) => entry.id === pick.harness && !entry.folder && !entry.unavailable);
    if (!runs || summary?.sessionId) return;
    const cwd = projectDraft ?? summary?.cwd;
    void callNative("chat.new", {
      harness: pick.harness,
      ...(pick.model ? { model: pick.model } : {}),
      ...(pick.effort ? { options: { [HELD_EFFORT_ID]: pick.effort } } : {}),
      ...(cwd ? { cwd } : {}),
      deferred: true,
    }).catch(() => undefined);
  };
  const decideAutoSend = () => {
    const page = newTabGeneration;
    const decision = { page };
    autoDecided.current = decision;
    setAutoArrival({ page, landing: "deciding" });
    void decideAuto(
      directClient.current?.placeChat,
      autoTargets({
        cloudOffered,
        ...(autoSignedIn !== undefined ? { signedIn: autoSignedIn } : {}),
      }),
    ).then((landing) => {
      // The person picked another Where while the daemon answered: this decision is stale.
      if (autoDecided.current !== decision) return;
      autoDecided.current = { page, landing };
      setAutoArrival({ page, landing });
      autoSend.current = { page, went: landing.went };
      if (landing.went === "cloud") {
        // Auto's choice: Cloud is not remembered as the person's pick.
        if (sandbox.mode !== "cloud") applyRunMode("cloud");
        else setAutoArrival({ page, landing });
      } else {
        // Start on the chips' pick (Cloud's), never this Mac's own agent and model (model-picker-local-cloud-state).
        startAutoHereOnPick();
        if (sandbox.mode !== "persistent") {
          runModePicked.current = true;
          sandbox.setMode("persistent");
        }
      }
    });
  };
  /// The composer's Send: the decision Auto made is kept only if the send goes (whenSendRefused).
  /// Auto picked, not yet decided: the daemon says where first; the prompt stays.
  const autoSendGate = {
    /// Auto picked: a send may stop at `holds`, so it never goes ahead of its files.
    picked: autoPicked,
    /// true: the send stops here (prompt stays); Auto sends once decided.
    holds: (): boolean => {
      if (autoPicked && autoDecided.current?.page !== newTabGeneration) {
        decideAutoSend();
        return true;
      }
      if (autoPicked && autoSend.current !== undefined) return true;
      // The send goes now. Only Auto's start here may wait for a machine being added (acpmux
      // `autoPlace`); an explicit pick never does.
      directClient.current?.holdAutoPlace(
        autoPicked && autoDecided.current?.page === newTabGeneration && autoDecided.current?.landing?.went === "here",
      );
      return false;
    },
    cloudStart: () => {
      const decision = autoDecided.current;
      return autoPicked && decision?.page === newTabGeneration && decision.landing?.went === "cloud"
        ? { autoLanding: decision.landing }
        : {};
    },
    once:
      <A extends unknown[], R>(send: (...args: A) => R) =>
      (...args: A): R => {
        const page = newTabGeneration;
        const decision = autoDecided.current;
        const decided = autoPicked && decision?.page === page && autoSend.current === undefined;
        const sent = send(...args);
        if (decided)
          whenSendRefused(sent as unknown as boolean | Promise<unknown>, () => {
            if (autoDecided.current === decision) autoDecided.current = undefined;
          });
        return sent;
      },
  };
  /// A failed Cloud start did not go: the next Send asks the daemon again.
  useEffect(() => {
    if (cloudStart?.state === "failed") autoDecided.current = undefined;
  }, [cloudStart?.state]);
  /// Run on This Mac from the cap card (runHereSend): the kept prompt sends once the mode is this Mac's.
  useEffect(() => {
    if (!runHereSend.current || sandbox.mode !== "persistent") return;
    runHereSend.current = false;
    sendStartPrompt();
  }, [sandbox.mode]);
  const viewedSandbox = sandboxViewing && snapshot.sessionId ? sandboxView : undefined;
  /// The chat view shows the tab's run as a card (SandboxRunView) with its own Check again.
  const sandboxCard =
    viewedSandbox !== undefined ||
    (sandboxView !== undefined && !snapshot.sessionId && (sandboxHoldsChat || sandbox.mode === "sandboxed"));
  /// A read with no answer and no card: the tab is re-read on the shared backoff (autoRetry.ts), no
  /// Check again (Leo, 2026-11-22: "vacuous decisions like
  /// that should be just done"); only after it lasts does a notice (chat's or New Tab's) say "Still checking…", no button.
  const [sandboxReading, setSandboxReading] = useState(false);
  const { stillTrying: sandboxStillChecking } = useAutoRetry(
    sandbox.unread && !sandboxCard,
    () => {
      setSandboxReading(true);
      void sandbox.read().finally(() => setSandboxReading(false));
    },
    { busy: sandboxReading },
  );
  const sandboxUncheckedNotice = sandbox.unread && !sandboxCard && sandboxStillChecking;
  const sandboxUnchecked = (
    <output className="acpmux-switch-notice acpmux-folder-choice" data-still-trying="">
      <span>{t("sandbox.stillChecking")}</span>
    </output>
  );
  /// The header's tools in the pane's tab row, while the App offers one (header/tabRow.ts).
  const tabRow = useTabRow();
  const inTabRow = tabRow.height > 0 && !quick;
  useTabRowRoot(shell, inTabRow);
  const hasLivePresence = useHasLivePresence({
    sessionId: snapshot.sessionId ?? snapshot.summary?.sessionId,
    fallback: snapshot.presence,
  });
  const [nativeHeaderFallback, setNativeHeaderFallback] = useState(false);
  /// A one-tab pane's row has no band: the transcript runs up under it (header/tabRow.ts `soloTab`, header.css).
  const soloTab = inTabRow && tabRow.soloTab === true;
  /// Lines in flow under the header (header/underHeader.ts): each renders when its flag is set; the
  /// transcript runs up under the row only when none is.
  /// Chat not listed yet but last-read rows drawn (direct.ts `drawMissingTail`): the reason is a line under the header.
  const missingRows = !!snapshot.unavailable && snapshot.missingSession !== undefined && snapshot.rows.length > 0;
  // An Auto chat's line and kept-changes notice (autoSession/AutoSessionBanner.tsx): where it runs when
  // not this Mac. A chat nobody runs says Resuming only once the person sent.
  const autoSession = snapshot.summary?.autoSession;
  const autoSending = snapshot.isWorking === true || snapshot.queue.length > 0;
  const autoChat = snapshot.sessionId;
  const autoBanner =
    autoSession && autoChat && autoUnderHeader(autoSession, autoSending) ? (
      <AutoSessionBanner
        key={autoChat}
        auto={autoSession}
        sending={autoSending}
        onSetUpCloud={() => connectMachine("cloud")}
        onLeftover={(action) =>
          directClient.current?.autoLeftover(autoChat, action) ?? Promise.reject(new Error(t("error.notOpen")))
        }
        onFailed={notices.failed}
      />
    ) : null;
  const underHeader: UnderHeaderLines = {
    checkpointReview: checkpoints.review != null,
    unavailable: missingRows && snapshot.unavailable?.reason !== "connecting",
    liveChat: !!snapshot.liveChat,
    peerCopy: !!snapshot.peerCopy?.offline,
    autoSession: autoBanner !== null,
    watching: !!snapshot.summary?.watching,
    handoffError: !reviewing && !!snapshot.handoff?.error,
  };
  const soloUnder = runsUnderTabRow(soloTab, underHeader);
  const shellCardHeight = useShellCardHeaderHeight();
  // The in-card header (Shell / Connected Tab Sheet) only while the page draws its own tools: with the native row's
  // tools every window style takes Flat's path, the chat below the strip and no header band in the card (Leo
  // 2026-12-09: "make sure the window style shell logic is unified too").
  const shellCardUnder = runsUnderTabRow(
    !inTabRow && !quick && shellCardHeight > 0 && tabRow.nativeRowTools !== true,
    underHeader,
  );
  // Ctrl-B backgrounds a Claude Code chat's running command or subagent; the command's row says so
  // (conversation/runInBackground.ts).
  const canBackground = backgroundsWork(snapshot.summary);
  // Only Claude Code's agents and workflows stop on their own (acpmux `_acpmux/subagent_stop`), whatever the harness is named.
  const stopsSubagents = canBackground;
  const stopSubagent = useMemo(
    () =>
      stopsSubagents
        ? (id: string) => directClient.current?.stopSubagent(id) ?? Promise.reject(new Error())
        : undefined,
    [stopsSubagents],
  );
  // When nothing moves (nothing foreground, a refusal, no answer), a line above the composer says so
  // (conversation/backgroundNotice.ts).
  const background = useBackgroundNotice(shownSessionId);
  const trackBackground = background.track;
  // Foreground calls now, read when a move is checked (backgroundNotice.ts "kept").
  const foregroundNow = useRef<readonly string[]>([]);
  const runInBackground = useCallback(
    (toolCallId?: string) => {
      const asked = toolCallId ? [toolCallId] : foregroundNow.current;
      trackBackground(directClient.current?.backgroundWork(toolCallId), () =>
        asked.some((id) => foregroundNow.current.includes(id)),
      );
    },
    [trackBackground],
  );
  const foreground = useRowsValue(
    rowsRef,
    useCallback(
      (rows: readonly AcpmuxRow[]) => (canBackground && snapshot.isWorking ? foregroundCalls(rows) : NO_CALLS),
      [canBackground, snapshot.isWorking],
    ),
    sameList,
    snapshot.rows,
    clientSnapshot.rows,
    "foreground",
  );
  foregroundNow.current = foreground;
  const [autoOpenSubagents, setAutoOpenSubagents] = useAutoOpenSubagents();
  /// Shows subagent `id`: a person's open goes to a focused pane right of the chat; a new subagent's
  /// own open (`focus` false) only while the summary card's switch is on (subagents/subagentPanes.ts).
  const showSubagent = useCallback(
    (id: string, focus = true) =>
      void showSubagentIn(callNative, id, focus, {
        panes: autoOpenSubagents,
        inSubagentPane: subagentPane.current,
        here: setSubagentView,
        title: subagentTitleRef.current.title(id),
        tone: workflowPaneRequest(id) ? undefined : agentTone(id),
        // Seed a new pane from this chat's kept tail before its attach answers, carried on the pane's
        // request so the host has it before deciding how to open (#36650).
        beforeOpen: () => directClient.current?.tailHandOver(),
        mark: workflowPaneRequest(id) ? undefined : subagentTitleRef.current.mark(id),
      }),
    [autoOpenSubagents],
  );
  /// Shows subagent `id`'s view in place, or the chat's (`undefined`). In a pane opened on a subagent,
  /// going to the chat returns to the opening chat's tab and closes this one, so the chat never shows
  /// twice (subagentPanes.ts backToOpeningChat); a pane no chat opened shows it in place.
  const navigateSubagent = useCallback((id: string | undefined) => {
    if (id !== undefined || !subagentPane.current) return setSubagentView(id);
    void backToOpeningChat(callNative).then((back) => {
      if (!back) setSubagentView(undefined);
    });
  }, []);
  // Escape closes a subagent's view to the chat's, like its corner's × (subagents/subagentEscape.ts).
  useEscapeClosesSubagent(!quick && !!subagentView, () => navigateSubagent(undefined));
  // A subagent pane's tab name follows what it shows (review of #28497 at 995299ff). Not before the
  // opened subagent has shown (the app's name would flash away), nor while this page has no rows for it
  // (they load after open), which would name it "Subagent".
  // A subagent the rows no longer hold is known from its own records (subagentOwnLog.ts).
  const shownAgent = subagentView
    ? (freshAgents.find((agent) => agent.id === subagentView) ?? ownLogged?.agent)
    : undefined;
  const shownSubagentTitle =
    ownSubagentPane && subagentView && shownAgent ? subagentTabTitle(shownAgent, t("tray.kind.subagent")) : undefined;
  // A subagent pane heads with the subagent in the chat's one line (paneHeading), from the handshake
  // frame (`requestedSubagent`), so the header height never changes when rows arrive. With Subagent Of
  // in Header on (agentPane.display.subagentOf, off by default) the line also says whose it is.
  const subagentOfOn = useSubagentOf();
  const ofName = shownAgent?.parent
    ? (freshAgents.find((agent) => agent.id === shownAgent.parent)?.name ?? chatName)
    : chatName;
  const heading = paneHeading(
    ownSubagentPane && (subagentView ?? requestedSubagent) !== undefined
      ? {
          title: shownSubagentTitle ?? t("tray.kind.subagent"),
          of: subagentOfOn ? `${t("subagents.of")} ${ofName}` : undefined,
        }
      : undefined,
    { title: chatName },
  );
  const shownFacts = useMemo(
    () => (shownAgent ? shownSubagentFacts(shownAgent, snapshot.clockOffsetMs ?? 0) : undefined),
    [shownAgent, snapshot.clockOffsetMs],
  );
  // Its tab's hover card and spinner show the subagent's state, not its chat's.
  useShownSubagent(
    callNative,
    ownSubagentPane,
    // The subagent the pane waits to show again counts as shown: a chat that left and came back at
    // load never tells the app this tab shows the chat (AgentPaneModel shownSubagent), so a page
    // built again later still opens on the subagent.
    subagentView ?? (ownSubagentPane ? requestedSubagent : undefined),
    shownSubagentTitle,
    shownFacts,
    subagentRowMark(shownAgent, chatMark, senderBadge),
  );
  const showWorkflowAgent = useCallback(
    (agent: WorkflowAgent) => {
      const workflow = workflows.find((entry) => entry.agents.some((candidate) => candidate.id === agent.id));
      const request = workflow && workflowDetailRequest(workflow, agent);
      if (request) showSubagent(workflowPaneId(request));
    },
    [workflows, showSubagent],
  );
  useOpenNewSubagents(
    quick || subagentPane.current ? undefined : shownSessionId,
    snapshot.rows,
    snapshot.subagentViews,
    autoOpenSubagents,
    (id) => showSubagent(id, false),
    snapshot.clockOffsetMs ?? 0,
  );
  // Each subagent's color (agentTones.ts), shared with the transcript's rows. A streamed chunk makes a
  // new list of the same agents: the last one stays while nothing shown changed, so streaming text redraws no row or tone.
  const producerProgress = agentProgressSource(snapshot.rows);
  // Direct snapshots carry only changed progress values; the bridge store applies those ids without
  // rebuilding rows or joining every agent on usage updates.
  const bridgeProgress = useMemo(
    () => ({ sessionId: shownSessionId, store: new AgentProgressStore() }),
    [shownSessionId],
  ).store;
  // Each session gets a fresh store. Track initialization by store identity, so a ref set for the prior
  // session cannot leave the new store empty.
  const bridgeInitialized = useRef<AgentProgressStore | undefined>(undefined);
  useLayoutEffect(() => {
    if (producerProgress) return;
    if (bridgeInitialized.current !== bridgeProgress) {
      bridgeInitialized.current = bridgeProgress;
      bridgeProgress.update(freshAgents);
      return;
    }
    for (const [id, progress] of Object.entries(snapshot.subagentProgress ?? {}))
      bridgeProgress.updateProgress(id, progress);
  }, [producerProgress, bridgeProgress, freshAgents, snapshot.subagentProgress]);
  // Older bridge/gallery snapshots lack a structure version or keyed progress delta: keep the row's own
  // snapshot value as fallback, not a stale one-time bridge value.
  const compatibilitySnapshot = snapshot.subagentStructureVersion === undefined;
  const progressStore =
    producerProgress ??
    (!compatibilitySnapshot || snapshot.subagentProgress !== undefined ? bridgeProgress : undefined);
  const producerGeneration = useRef<{
    source?: AgentProgressStore;
    value: number;
  }>({ value: 0 });
  if (producerGeneration.current.source !== producerProgress) {
    producerGeneration.current = {
      source: producerProgress,
      value: producerGeneration.current.value + 1,
    };
  }
  const structureVersion = producerProgress
    ? `${producerGeneration.current.value}:${snapshot.subagentStructureVersion ?? 0}`
    : (snapshot.subagentStructureVersion ?? shownSessionId);
  // Compatibility snapshots have no structure version: their fresh row list reflects structural changes.
  // Direct snapshots stay keyed by the producer's structure version.
  const structuralAgents = useRef({
    structureVersion,
    sessionId: shownSessionId,
    agents: freshAgents,
  });
  if (
    compatibilitySnapshot ||
    structuralAgents.current.structureVersion !== structureVersion ||
    structuralAgents.current.sessionId !== shownSessionId
  ) {
    structuralAgents.current = {
      structureVersion,
      sessionId: shownSessionId,
      agents: freshAgents,
    };
  }
  const chatAgents = structuralAgents.current.agents;
  // A subagent draws no tool row (subagents/subagentFold.ts swallows its starting call), so a running
  // foreground subagent holds Ctrl-B by itself.
  const foregroundAgent =
    canBackground && snapshot.isWorking && freshAgents.some((agent) => running(agent) && !agent.background);
  // Ctrl-B and the line's hint offer the same thing together: the hint button shows only while Ctrl-B
  // moves something (Leo, 2026-11-03: "this run
  // in background sometimes i can't actually do anything to put it in the background").
  const backgroundable = !quick && (foreground.length > 0 || foregroundAgent);
  useBackgroundKey(backgroundable, runInBackground);
  const backgroundHint = backgroundable ? runInBackground : undefined;
  // The chat's subagents and the chats it started take tones together, so up to five never share one
  // (agentTones.ts; Leo, 2026-11-04: "Each subagent gets its own colour").
  const chatTones = useMemo(
    () =>
      chatAgents.length > 0 || childSessions.length > 0
        ? agentTones([
            ...chatAgents,
            ...childSessions.map((child) => ({
              id: child.sessionId,
              startedAt: child.createdAt,
            })),
          ])
        : undefined,
    [chatAgents, childSessions],
  );
  // A message to a subagent names it by description, never agentId (MessageCard.tsx).
  const chatAgentNames = useMemo(() => agentNames(chatAgents), [chatAgents]);
  // A "Sent to <subagent>" chip opens that subagent's view (MessageCard.tsx).
  const chatAgentOpen = useMemo(
    () => ({
      views: agentViews(chatAgents),
      open: (id: string) => showSubagent(id),
    }),
    [chatAgents, showSubagent],
  );
  // Child helpers/subagents and child subsessions this chat can link inline (full UUID, short
  // prefix, or `conversation://<id>`), taking priority over bare GitHub commit SHA auto-linking.
  const helperChildSessions = useMemo(
    () => descendantSessions(snapshot.sessions, shownSessionId),
    [snapshot.sessions, shownSessionId],
  );
  const chatHelpersKey = helperLinksKey(chatAgents, helperChildSessions, chatMark);
  const chatHelperLinks = useMemo<HelperLinkIndex>(
    () =>
      buildHelperLinks({
        agents: chatAgents,
        childSessions: helperChildSessions,
        openSubagent: showSubagent,
        openSession: openOfferChat,
        fallbackHarness: chatMark,
        resolveListedSession: (id) => findSessionByConversationId(subsessions.store.senderEntries().values(), id),
      }),
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- keyed on helper identity/labels, not progress ticks
    [chatHelpersKey, showSubagent, subsessions],
  );
  const freshWaiting = useMemo(
    () => (chatAgents.some(running) ? waitingSubagents(askedToolCalls, snapshot.subagentViews) : new Set<string>()),
    [chatAgents, askedToolCalls, snapshot.subagentViews],
  );
  const waitingKey = [...freshWaiting].sort().join(" ");
  // eslint-disable-next-line react-hooks/exhaustive-deps -- a new set only when its agents change
  const waitingAgents = useMemo(() => freshWaiting, [waitingKey]);
  /// Resume for surfaces outside the transcript's TurnActionsContext (tray, summary card, Session Info):
  /// the same `resumeAgent` as the end line (subagents/ResumeControl.tsx).
  const resumeActions = useMemo(
    () => ({
      resumeAgent: turnActions.resumeAgent,
      retryCapabilities: turnActions.retryCapabilities,
    }),
    [turnActions.resumeAgent, turnActions.retryCapabilities],
  );
  /// The summary card's subagents: the shown one; a row's click shows its view.
  const cardSubagents = useMemo(
    () => ({
      views: snapshot.subagentViews,
      current: childRows ? subagentView : undefined,
      asks: askedToolCalls,
      onOpen: showSubagent,
      autoOpen: quick ? undefined : { on: autoOpenSubagents, set: setAutoOpenSubagents },
      // Resume on a stopped subagent's row in the card and Session Info (subagents/ResumeControl.tsx).
      ...(turnActions.resumeAgent && { resume: resumeActions }),
    }),
    [
      snapshot.subagentViews,
      childRows,
      subagentView,
      askedToolCalls,
      showSubagent,
      turnActions.resumeAgent,
      resumeActions,
      quick,
      autoOpenSubagents,
      setAutoOpenSubagents,
    ],
  );
  // While the pane shows a subagent's view, the Inspector is that subagent's: its rows, worktree,
  // subagents, and a back button to its spawner (session-info/subagentScope.ts). New scope only when
  // what it shows, or its rows, change.
  const scopedAgent = shownSubagent === undefined ? undefined : freshAgents.find((agent) => agent.id === shownSubagent);
  const scopedKey = scopedAgent
    ? [
        scopedAgent.id,
        scopedAgent.name,
        scopedAgent.task ?? "",
        scopedAgent.parent ?? "",
        scopedAgent.state,
        scopedAgent.tokens ?? "",
        scopedAgent.toolUses ?? "",
        scopedAgent.cwd ?? "",
        scopedAgent.isolated ? 1 : 0,
        scopedAgent.worktree?.path ?? "",
        scopedAgent.worktree?.branch ?? "",
        scopedAgent.agents ? `${scopedAgent.agents.done}/${scopedAgent.agents.started}` : "",
      ].join("\u0000")
    : "";
  // Session Info lists the subagent's rows as they stood when scrolling began, until it settles, like
  // the chat's `cardRows` (summary/heldWhileScrolling.ts, cmux#29639). Another subagent or chat takes
  // its rows at once.
  const cardScopedRows = useHeldWhileScrolling(scopedRows, `${shownSessionId ?? ""}\u0000${shownSubagent ?? ""}`);
  const sessionInfoSubagent = useMemo((): SubagentScope | undefined => {
    if (!scopedAgent) return undefined;
    const parent = scopedAgent.parent;
    return {
      agent: scopedAgent,
      rows: cardScopedRows ?? [],
      parent: parent === null ? chatName : (chatAgents.find((agent) => agent.id === parent)?.name ?? chatName),
      agents: descendants(chatAgents, scopedAgent.id),
      // Back to its parent subagent's view, else the chat's.
      onBack: () => navigateSubagent(parent ?? undefined),
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps -- a new scope only when what it shows changes
  }, [scopedKey, cardScopedRows, chatName, chatAgents]);
  // Row count for Session Info's Background tasks, read as it reads them (sessionInfoLists drops a
  // transcript shell the registry no longer lists). A subagent view: its own rows (none yet: empty) and
  // processes, shell endings from the chat's rows (session-info/subagentScope.ts). The chat view: its
  // own with workflows, plus what the registry's window left out (`omitted`: each ended, no transcript
  // task's). A subagent's calls are all read (`registryCalls`), so none is left out.
  const registryProcesses = processRegistry.processes;
  const registryListed = processRegistry.listed;
  const registryOmitted = processRegistry.omitted ?? 0;
  const scopedOwn = useMemo(
    () => (scopedKey ? transcriptBackground(scopedRows ?? []) : undefined),
    [scopedKey, scopedRows],
  );
  const chatRows = snapshot.rows;
  const scopedTasks = useMemo(() => scopedOwn && withChatEnds(scopedOwn.tasks, chatRows), [scopedOwn, chatRows]);
  const backgroundRows = useMemo(() => {
    if (scopedOwn && scopedTasks)
      return (
        backgroundRowCount(subagentProcesses(registryProcesses, scopedRows ?? []), scopedTasks, registryListed) +
        scopedOwn.scheduled
      );
    return (
      backgroundRowCount(registryProcesses, transcriptWork.tasks, registryListed, registryOmitted) +
      transcriptWork.scheduled +
      workflows.length
    );
  }, [
    scopedOwn,
    scopedTasks,
    scopedRows,
    registryProcesses,
    registryListed,
    registryOmitted,
    transcriptWork,
    workflows.length,
  ]);
  // The Inspector (Debug Settings `agent.sessionInfo`): its toggle is the first top-right header icon;
  // the panel sits beside or over the chat, taking the summary card's place.
  const sessionInfoSummary = sessionInfoSnapshot.summary;
  // On this Mac by the Session Info row's source (chatMachine.ts): never a chat over a remote route.
  const sessionInfoLocal = chatOnThisMac(
    sessionInfoSummary,
    sessionInfoSnapshot.peerKinds,
    chatPlace(sessionInfoSnapshot),
  );
  // A subagent's edited files are in its own rows, which the chat's diff (openOutput) never reads: they
  // open Changes beside the chat on its folder, or worktree (local chats only). The folder is found on
  // click, since finding it reads the rows.
  const openSubagentOutput =
    sessionInfoSubagent && sessionInfoLocal
      ? () => {
          const cwd = subagentChangesFolder(sessionInfoSummary, sessionInfoSubagent);
          if (cwd)
            ignoreFailure(
              callNative("pane.action", {
                id: HEADER_ACTIONS.changes,
                cwd,
                mode: "open",
              }),
            );
        }
      : undefined;
  // In a narrow pane the side panel covers the whole pane, header too (ArtifactPanel.tsx).
  const narrowPane = useArtifactCoversPane();
  const artifactCovers = narrowPane && artifact !== undefined;
  // The event Inspector and a narrow artifact cover the chat header: drop the environment chip
  // entirely so it can't stay in the tab order or show through.
  const environmentCovered = inspectorOpen || artifactCovers;
  const uncoverChat = useCallback(() => {
    closeInspector();
    if (artifactCovers) setArtifact(undefined);
  }, [closeInspector, artifactCovers]);
  const openWorkflowSideTab = useCallback(
    (id: string, opener?: HTMLElement) => {
      workflowSideTabOpener.current =
        opener ?? (document.activeElement instanceof HTMLElement ? document.activeElement : undefined);
      closeInspector();
      setArtifact(undefined);
      setImageView(undefined);
      setHarnessesOpen(false);
      setContextOpen(false);
      setReplaying(undefined);
      setNewTab(undefined);
      // The side tab is a full-height right overlay: Background tasks gives it the side.
      setBackgroundPanel(undefined);
      setWorkflowSideTabId(id);
    },
    [closeInspector, setContextOpen, setHarnessesOpen, setImageView],
  );
  // Labs: the chat's workflows head Session Info's Background tasks (session-info/WorkflowTasks.tsx).
  const sessionInfoWorkflows = useMemo(
    () =>
      workflows.length > 0
        ? {
            list: workflows,
            onStop: stopSubagent,
            onOpenAgent: showWorkflowAgent,
          }
        : undefined,
    [workflows, stopSubagent, showWorkflowAgent],
  );
  // What the chat was granted (header/grantsMenu.ts): revoked from the chat menu's Revoke Granted
  // Access and Session Info's Environment; never the composer's mode menu, which lists modes alone
  // (Leo, 2026-10-29). The trusted grant names where it lives (repository, worktree root, folder), from the
  // answer just given or the last read.
  const trustScope =
    trustAsk.ask?.state === "decided" && trustAsk.ask.level === "trusted" ? trustAsk.ask : trustAsk.scope;
  const trustLabel = trustScope
    ? isAgentHome(trustScope.cwd)
      ? t("trust.trustedPrivate")
      : trustedLabel(t, trustScope)
    : undefined;
  const accessGrants = chatAccessGrants(
    {
      trusted: trustAsk.trusted,
      trustLabel,
      untrust: trustAsk.undo,
      chatAllowance: Boolean(snapshot.permissionGroups?.chatAllowance),
      // A grant shown from the last read until its refresh lands: removable once read.
      allowanceUnread: snapshot.permissionGroups?.ready === false,
      revokeAllowance: () => void callNative("chat.permission_chat.revoke", {}),
    },
    t,
  );
  // Session Info's cloud controls (RFD 0075): where the chat may run, via chatPlace.set; where the app
  // reports a place they sit in Remote Control's row.
  const sessionInfoCloud = useSessionInfoCloud(snapshot.sessionId, notices.transient, {
    onBridge: isCloudV2Chat(snapshot.summary),
    remote:
      !isCloudV2Chat(snapshot.summary) &&
      chatMachineOf(snapshot.summary, undefined, snapshot.peerKinds, chatPlace(snapshot)).kind !== "local",
    moved: snapshot.summary?.cloudV2?.moved,
  });
  // Sources remove a folder only for a live local chat; the daemon persists the list and restarts the
  // conversation via `_acpmux/set_directories`.
  const removeSessionFolder = useCallback(
    (folder: string) => {
      const client = directClient.current;
      const sessionId = snapshot.sessionId;
      const folders = sessionInfoSnapshot.summary?.additionalDirectories;
      if (!client || !sessionId || !folders) return Promise.reject(new Error(translate("error.notOpen")));
      return client.setDirectories(
        folders.filter((path) => path !== folder),
        sessionId,
        folders,
      );
    },
    [sessionInfoSnapshot.summary?.additionalDirectories, snapshot.sessionId],
  );
  // Compact from Session Info's Context sends the agent's own /compact, with the reach of a
  // context-full failure's Compact: only where the agent lists it, never to a View Only chat or
  // read-only pane, nor the next chat during a switch's hold (#17537 had it on the ring; #20454 dropped
  // its wiring).
  // View Prompt opens Context in place of the chat; the inspector steps aside, as for a side tab.
  const openContext = useCallback(() => {
    closeInspector();
    setContextOpen(true);
  }, [closeInspector]);
  const contextSessionId = snapshot.sessionId;
  const loadContext = useCallback(() => {
    const client = directClient.current;
    return client && contextSessionId
      ? client.contextInventory(contextSessionId)
      : Promise.reject(new Error(translate("error.notOpen")));
  }, [contextSessionId]);
  const compactOffered = offersCompact(snapshot.commands);
  const compactChat = useMemo(
    () =>
      restartChat && compactOffered
        ? () => {
            if (restartReaches(restartChat, sessionIdRef.current, directClient.current?.selectedSession))
              void compactThrough(callNative)();
          }
        : undefined,
    [restartChat, compactOffered],
  );
  const sessionInfo = useSessionInfo({
    snapshot: sessionInfoSnapshot,
    split: sessionInfoSplit,
    machineName,
    repository: githubRepository,
    cloudRepositoryAvailable,
    shell,
    grants: accessGrants,
    onOpenOutput: quick ? undefined : sessionInfoSubagent ? openSubagentOutput : openOutput,
    onOpenSourceFile: quick || !sessionInfoLocal ? undefined : (path) => openSourceFile(path, callNative),
    onRemoveFolder:
      quick || !sessionInfoLocal || readOnlySubagent || sessionInfoSubagent ? undefined : removeSessionFolder,
    onOpenUrl: quick
      ? undefined
      : (url) =>
          ignoreFailure(
            openSessionInfoUrl(url, (page) =>
              callNative("pane.action", {
                id: HEADER_ACTIONS.preview,
                url: page,
                mode: "open",
              }),
            ),
          ),
    onOpenImage: quick ? undefined : openImage,
    readPromptImage: quick ? undefined : readQueuedImage,
    processes: processRegistry,
    onStopProcess: stopProcess,
    subagents: cardSubagents,
    sessions: cardSessions,
    // acpmux takes the limit only from this Mac's app (a person-proven connection), never a Web one.
    onSetRunningLimit: snapshot.origin === "local" ? setRunningLimit : undefined,
    workflows: sessionInfoWorkflows,
    // The project opens in the Files tree as a tab right of the chat (AgentBesidePlacement); remote or
    // cloud folders aren't on this Mac.
    onOpenFolder:
      quick || !sessionInfoLocal
        ? undefined
        : (path) =>
            ignoreFailure(
              callNative("pane.action", {
                id: HEADER_ACTIONS.files,
                cwd: path,
                mode: "open",
              }),
            ),
    // Environment's Changes: the header's counts and what it opens (chat folder's diff beside the chat),
    // only where the header offers it.
    readChanges: quick ? undefined : readChanges,
    onOpenChanges: quick ? undefined : () => openChangesTab.current(),
    // Active chat panes don't support environment.save (native accepts it only from New Tab). Keep the
    // optional callback for gallery/host integrations, but expose no always-rejected button.
    onSaveEnvironment: undefined,
    // A failed MCP server's Reconnect in Connectors, where acpmux offers it (Claude Code chats).
    onReconnectMcp: snapshot.reconnectsMcp ? reconnectMcp : undefined,
    // No Remote Control row: it only repeated Settings > Mobile's iPhone switch for the whole Mac, and the
    // phone already drives every chat. Leo, 2026-12-01: "so we can just remove it... if we're not doing
    // that yet we can maybe omit/hide it for now" (its AutoCloud slider is #71141).
    cloud: quick ? undefined : sessionInfoCloud,
    // A Usage row opens that chat, this Mac's or a peer's, beside this one or in the tab showing it.
    onOpenChat: openSenderChat,
    onCompact: compactChat,
    // Only if the chat's daemon admits this connection to its context (context/contextAccess.ts).
    onViewPrompt: quick || !contextAccess(snapshot) ? undefined : openContext,
    onShowUsage: refreshUsage,
    // Quick Chat's panel has no room for the side panel.
    onOpenDocument: quick ? undefined : openArtifact,
    onShowCall: quick ? undefined : showCall,
    onShowTurn: quick ? undefined : (turnId) => showTimelineTurn.current(turnId),
    subagent: sessionInfoSubagent,
    // A turn's diff, the event Inspector and, in a narrow pane, the side panel replace the chat, header
    // and toggle included: the panel steps aside while they show, and opening it closes them.
    covered: environmentCovered || workflowSideTab !== undefined,
    onUncover: uncoverChat,
    onBeforeOpen: clearWorkflowSideTab,
    // The Background tasks column takes the side panel's room too (backgroundTasks.css).
    beside: `${artifact?.opened ?? ""}:${backgroundOpen}`,
    // A handoff review's form is wider than the transcript column: the chat's shift is measured against it.
    wide: reviewing,
  });
  // A record changing only a command's or thought's row may skip this render once readers follow the
  // rows store (pane/rowsStore.ts `readersFollow`): the pane draws the client's rows as is, and Session
  // Info, which reads every call, is closed.
  const readersFollow = snapshot.rows === clientSnapshot.rows && !sessionInfo.shown;
  useLayoutEffect(() => {
    rowsRef.readersFollow = readersFollow;
  }, [rowsRef, readersFollow]);
  // The summary card is the fallback while Session Info is disabled in the header state. Its
  // open-in-pane row enables that panel before revealing the requested list.
  const revealSessionInfo = sessionInfo.reveal;
  const openSummarySection = useCallback(
    (section: SessionInfoSectionId) => {
      if (revealSessionInfo) {
        revealSessionInfo(section);
        return;
      }
      setHeaderState({ inspector: true }, paneView);
      setSessionInfoSection(section, true);
      setSessionInfoPanelOpen(true);
    },
    [revealSessionInfo, paneView],
  );
  // Labs: a workflow's card opens Session Info's Background tasks, listing its phases and agents.
  const toggleSessionInfo = useRef(sessionInfo.toggle);
  useLayoutEffect(() => {
    toggleSessionInfo.current = sessionInfo.toggle;
  }, [sessionInfo.toggle]);
  // The native palette's currently applicable page commands (paletteCommands below), by name.
  const paletteCommands = useRef<{
    sessionId: string;
    commands: Record<string, () => void>;
  }>({
    sessionId: "",
    commands: {},
  });
  useEffect(() => {
    const openCard = revealSessionInfo
      ? () => {
          clearWorkflowSideTab();
          revealSessionInfo("tasks");
        }
      : workflowLabsEnabled
        ? openWorkflowSideTab
        : undefined;
    configureWorkflowCardOpen(openCard);
    return () => configureWorkflowCardOpen(undefined);
  }, [clearWorkflowSideTab, openWorkflowSideTab, revealSessionInfo, workflowLabsEnabled]);
  useEffect(() => {
    configureWorkflowCardSideTab(workflowLabsEnabled ? openWorkflowSideTab : undefined);
    return () => configureWorkflowCardSideTab(undefined);
  }, [openWorkflowSideTab, workflowLabsEnabled]);
  // A row the transcript scrolls into view and holds open briefly. `child`: a row of the subagent
  // view, revealed only there.
  const [revealRow, setRevealRow] = useState<{
    rowId: string;
    key: number;
    toolId: string;
    child?: true;
    land?: true;
  }>();
  // The tray's lines (subagents/runningTray.ts): subagents, background commands (session-info/processes.ts
  // `backgroundCommands`, registry's merged with transcript's) and running started chats. A new list only
  // when what it shows changes, so streamed text never redraws the tray.
  const commandsKey = runningCommandList
    .map((task) =>
      [
        task.id,
        task.command,
        task.description ?? "",
        task.startedAt ?? "",
        task.processId ?? "",
        task.toolCallId ?? "",
      ].join("\u0000"),
    )
    .join("\u0001");
  // Labs: a workflow has its transcript card and panel, never a tray row.
  const trayAgents = useMemo(
    () => (workflowLabsEnabled ? chatAgents.filter((agent) => agent.kind !== "workflow") : chatAgents),
    [workflowLabsEnabled, chatAgents],
  );
  const trayList = useMemo(
    () => trayItems(trayAgents, runningCommandList, childSessions, hatWorking),
    // eslint-disable-next-line react-hooks/exhaustive-deps -- runningCommandList is new on every snapshot; its key is not
    [trayAgents, commandsKey, childSessions, hatWorking],
  );
  // What ended lingers in the hat as done, failed or stopped, then goes (subagents/trayLinger.ts;
  // Leo, 2026-11-07: "it's probably better to let them expire after a while. But the key point: after
  // a while. Okay, they, like, disappear instantly"): ended subagents, started chats and background
  // commands (registry's with exit and end, and transcript's). Not in the header's running count. A new
  // list only when what ended changes, never per token.
  const endedCommandList = useMemo(
    () =>
      backgroundCommands(processRegistry.processes, transcriptTasks, processRegistry.listed).filter(
        (command) => command.state !== "running",
      ),
    [processRegistry, transcriptTasks],
  );
  // Built when the list changes, not per render: a chat can have thousands of ended commands.
  const endedCommandsKey = useMemo(
    () =>
      endedCommandList
        .map((task) =>
          [
            task.id,
            task.state,
            task.command,
            task.description ?? "",
            task.startedAt ?? "",
            task.endedAt ?? "",
            task.toolCallId ?? "",
            task.subagent ?? "",
          ].join("\u0000"),
        )
        .join("\u0001"),
    [endedCommandList],
  );
  const endedCommandItems = useMemo((): TrayItem[] => {
    const byId = new Map(trayAgents.map((agent) => [agent.id, agent]));
    return endedCommandList.map((command) => {
      const owner = command.subagent === undefined ? undefined : byId.get(command.subagent);
      return {
        kind: "command",
        id: command.id,
        command,
        ...(owner ? { owner } : {}),
      };
    });
    // eslint-disable-next-line react-hooks/exhaustive-deps -- endedCommandList is new on every snapshot; its key is not
  }, [endedCommandsKey, trayAgents]);
  // Silent turns (conversation/silentTurns.ts) are finished lines too, newest first.
  const silentItems = useMemo(
    (): TrayItem[] => [...silentSplit.silent].reverse().map((turn) => ({ kind: "turn", id: turn.id, turn })),
    [silentSplit.silent],
  );
  const endedTray = useMemo(
    () =>
      [...silentItems, ...endedCommandItems, ...finishedTrayItems(trayAgents, childSessions)].filter(
        (item) => !endedInFailure(item),
      ),
    [silentItems, endedCommandItems, trayAgents, childSessions],
  );
  const lingerLive = useMemo(() => trayList.map(trayItemKey), [trayList]);
  const lingerEnded = useMemo(
    () =>
      endedTray.map((item) => ({
        key: trayItemKey(item),
        endedAt: trayItemEnd(item),
      })),
    [endedTray],
  );
  // The hat is open or hovered: nothing expires until it lets go (SubagentTray.tsx `onHold`).
  const [hatHeld, setHatHeld] = useState(false);
  // The hat could be seen (SubagentTray.tsx `onSeen`): the grace counts only then, so what ended while
  // the person was away or the hat tucked away waits for them.
  const [hatSeen, setHatSeen] = useState(false);
  // On the session's clock, as ends are stamped (a peer's may run ahead or behind).
  const lingerClock = useMemo(
    () => ({ offsetMs: snapshot.clockOffsetMs ?? 0, seen: hatSeen }),
    [snapshot.clockOffsetMs, hatSeen],
  );
  const lingering = useTrayLinger(shownSessionId, lingerLive, lingerEnded, hatHeld, lingerClock);
  const trayFinished = useMemo(
    () => lingeringTrayItems(endedTray, lingering.kept, lingering.ends),
    [endedTray, lingering],
  );
  // The turn's generated output tokens so far, said after its time (direct.ts `turnTokens`).
  const turnTokens = snapshot.isWorking ? snapshot.turnTokens : undefined;
  // Its output apart from input, when every call carried the split; keyed by its numbers, since each
  // snapshot's split is a new object.
  const split = snapshot.isWorking ? snapshot.turnTokenSplit : undefined;
  const splitKey = split ? `${split.output}/${split.input}/${split.cacheRead}/${split.cacheWrite}` : "";
  const counted = useRef({
    summary: snapshot.summary,
    sourceRows,
    childRows,
    transcriptRows,
    summaryCard,
    sessionInfo,
    backgroundCommandList: runningCommandList,
  });
  counted.current = {
    summary: snapshot.summary,
    backgroundCommandList: runningCommandList,
    sourceRows,
    childRows,
    transcriptRows,
    summaryCard,
    sessionInfo,
  };
  const sendAgainConfig = useRef({
    owner: restartChat,
    rows: snapshot.rows,
    models: retryModels,
    harness: retryHarnessName,
    top: retryTop,
  });
  useLayoutEffect(() => {
    sendAgainConfig.current = {
      owner: restartChat,
      rows: snapshot.rows,
      models: retryModels,
      harness: retryHarnessName,
      top: retryTop,
    };
  }, [restartChat, snapshot.rows, retryModels, retryHarnessName, retryTop]);
  // A `?message=<id>` link's row (links.ts `revealMessageWhenShown`): the transcript scrolls to it by
  // its place in the chat, so a far-above message works though its element isn't drawn. A message can
  // span rows (a tool call splits it): `messageRevealTarget` takes a drawn one, and opens the turn's
  // "Worked for" when the fold hides them all. The reveal lets go after a moment: it stands in for
  // Find's target while set, and a lingering target would scroll back whenever its id is drawn again.
  const showRows = (pick: (rows: readonly AcpmuxRow[]) => readonly string[]) => {
    const { sourceRows: rows, transcriptRows: shown } = counted.current;
    const picked = pick(rows);
    for (const id of picked) showHeldRuns(id);
    const target = messageRevealTarget(rows, shown, picked);
    if (target === undefined) return undefined;
    if (target.fold !== undefined) openFold(target.fold);
    if (target.run !== undefined) openFold(target.run);
    for (const fold of target.also ?? []) openFold(fold);
    const key = Date.now();
    setRevealRow({ rowId: target.rowId, key, toolId: "" });
    setTimeout(() => setRevealRow((current) => (current?.key === key ? undefined : current)), REVEAL_HOLD_MS);
    return target.rowId;
  };
  showMessage.current = (messageId) => showRows(() => directClient.current?.rowsOfMessage(messageId) ?? []);
  showSaid.current = (said) => showRows((rows) => saidRows(rows, said));
  // Jump to new (conversation/SinceDivider.tsx): "New since you looked" is a row, so the transcript
  // scrolls to it by its place in the chat even when far above the view.
  const sinceKey = snapshot.sinceKey;
  const jumpToSince = useCallback(() => {
    const key = Date.now();
    setRevealRow({ rowId: SINCE_DIVIDER, key, toolId: "" });
    setTimeout(() => setRevealRow((current) => (current?.key === key ? undefined : current)), REVEAL_HOLD_MS);
  }, []);
  // Rows in the strict viewport advance the daemon's persisted seen cursor. The callback stays cheap:
  // it reduces rows to one highest event sequence and only sends forward.
  const seenRows = useCallback(
    (rows: readonly AcpmuxRow[]) => {
      if (shownSessionId) directClient.current?.markSeenRows(shownSessionId, rows);
      // What a turn's end kept goes once it scrolled off screen (conversation/turnEndKeep.ts).
      turnEndOffScreen.current?.();
    },
    [shownSessionId],
  );
  // A return (a chat picked, its tab or window shown again; Leo, 2026-11-15, of the terminal's
  // "157 new messages" rule: "we needto properly do somthing like this in the gui somehow") with
  // something new to read lands at the line, not the latest: the view opens where the new part
  // starts. Only once the transcript has said the line has news under it (unreadState.ts `quiet`
  // false, from sinceNews.ts): a quiet line draws nothing, so there is nothing to land at. A line
  // the reader's own scroll-up placed, or a return by hand to a chat left on screen (`inPlace`),
  // leaves `sinceLands` unset and never moves the view, and a reader scrolled up keeps their place
  // (VirtualTranscript's `land` reveal moves only a view at the latest). A person who turned the
  // unread banner on chose to open at the latest with the banner to jump from: their view stays.
  const landedSince = useRef<string | undefined>(undefined);
  const bannerMode = useUnreadBannerMode();
  const sinceHasNews = useSyncExternalStore(
    subscribeUnread,
    () => {
      const view = readUnread();
      return sinceKey !== undefined && view?.mark === sinceKey && view.quiet === false;
    },
    () => false,
  );
  const sinceLands = snapshot.sinceLands === true && bannerMode === "off" && sinceHasNews;
  useEffect(() => {
    if (sinceKey === undefined || !sinceLands || landedSince.current === sinceKey) return;
    landedSince.current = sinceKey;
    const key = Date.now();
    const done = (current: typeof revealRow) => (current?.key === key ? undefined : current);
    setRevealRow({ rowId: SINCE_DIVIDER, key, toolId: "", land: true });
    const timer = setTimeout(() => setRevealRow(done), REVEAL_HOLD_MS);
    return () => {
      clearTimeout(timer);
      setRevealRow(done);
    };
  }, [sinceKey, sinceLands]);
  // A link waiting on replay retries against committed rows, without a polling timer.
  useLayoutEffect(() => notifyRevealRowsChanged(), [sourceRows, transcriptRows]);
  // A shell's Bash row, opening its turn's "Worked for" if closed and the run holds the call. The
  // reveal lets go after a moment, so the run closes again. False when no loaded row holds the call
  // (a command only the registry knows).
  const showToolRow = useCallback(
    (toolId: string | undefined, startedAt?: number) => {
      // A subagent's view finds its own calls (its footer's Timeline, subagentRows.ts `subagentFooter`).
      const { sourceRows, childRows: child, transcriptRows: shown } = counted.current;
      const rows = child ?? sourceRows;
      // A harness can reuse a call id in a later prompt: the call starting at `startedAt` (a waterfall
      // bar's, TurnWaterfall.tsx) wins, else the first call with the id.
      const holds = (row: AcpmuxRow, timed: boolean) =>
        Boolean(row.items?.some((item) => item.tool?.id === toolId && (!timed || item.tool?.startedAt === startedAt)));
      const timed = toolId && startedAt !== undefined ? rows.findIndex((row) => holds(row, true)) : -1;
      const index = timed >= 0 ? timed : toolId ? rows.findIndex((row) => holds(row, false)) : -1;
      const row = rows[index];
      if (!row || !toolId) return false;
      showHeldRuns(row.id);
      if (!shown.some((drawn) => isFindRow(drawn, row.id))) {
        for (const fold of hiddenRowFolds(rows, shown, index)) openFold(fold);
      }
      const key = Date.now();
      setRevealRow({
        rowId: row.id,
        key,
        toolId,
        ...(child && { child: true }),
      });
      setTimeout(() => setRevealRow((current) => (current?.key === key ? undefined : current)), REVEAL_HOLD_MS);
      return true;
    },
    [openFold, showHeldRuns],
  );
  showCallRef.current = showToolRow;
  // Workflow transcript links use the adapter's stable row id. Reveal with the same bounded hold as
  // running-line links; open the turn's fold first if folded.
  const openWorkflowTranscript = useCallback(
    (rowId: string) => {
      const { sourceRows: rows, transcriptRows: shown } = counted.current;
      const index = rows.findIndex((row) => row.id === rowId);
      const row = rows[index];
      if (!row) return;
      showHeldRuns(row.id);
      if (!shown.some((drawn) => isFindRow(drawn, row.id))) {
        for (const fold of hiddenRowFolds(rows, shown, index)) openFold(fold);
      }
      const key = Date.now();
      setRevealRow({ rowId: row.id, key, toolId: "" });
      setTimeout(() => setRevealRow((current) => (current?.key === key ? undefined : current)), REVEAL_HOLD_MS);
    },
    [openFold, showHeldRuns],
  );
  // Load the clicked turn before the virtual transcript draws it. The history loader stops on a
  // changed chat or a page with no progress.
  showTimelineTurn.current = (turnId) => {
    const client = directClient.current;
    const chat = client?.selectedSession;
    const span = counted.current.summary?.timeBreakdown?.spans.find((item) => item?.turnId === turnId);
    if (!client || !span) return;
    void client
      .loadThrough(span.turnSeq)
      .then((held) => {
        if (!held || client !== directClient.current || chat !== client.selectedSession) return;
        void revealMessageWhenShown(
          turnId,
          () => {
            if (chat !== client.selectedSession) return undefined;
            const row = counted.current.sourceRows.find((item) => item.turnId === turnId);
            if (!row) return undefined;
            openWorkflowTranscript(row.id);
            return row.id;
          },
          document,
          { chat: () => directClient.current?.selectedSession },
        );
      })
      .catch(() => undefined);
  };
  const workflowActionsFor = useCallback(
    (workflow: WorkflowSummary) => ({
      onOpenTranscript: openWorkflowTranscript,
      onOpenAgent: showWorkflowAgent,
      onPullAgent: readWorkflowAgent,
      // Keep Claude's stop_task route and the workflow node identity intact.
      onStop: stopSubagent
        ? () => {
            void stopSubagent(workflow.id).catch(() => undefined);
          }
        : undefined,
      onDraftWorkflow: (resume: boolean) => {
        const client = directClient.current;
        if (!client || client.selectedSession !== workflow.sessionId) return false;
        // The fold has no scriptPath/args launch contract: refuse Resume visibly until a provider supplies
        // it; Run again stays an explicit composer message.
        if (resume) return false;
        composerHandle.current?.prefill(t("workflow.runAgainPrompt", { name: workflow.title }));
        return composerHandle.current !== null;
      },
    }),
    [openWorkflowTranscript, stopSubagent, t, showWorkflowAgent, readWorkflowAgent],
  );
  // A refused open needs another press. Never retry a command on the person's behalf or show the host's
  // error (which can include the command or the machine's address) in the chat.
  const openCloudTool = useCallback(
    (summary: AcpmuxSnapshot["summary"], tool: "terminal" | "browser", text?: string) => {
      const tab =
        tool === "terminal"
          ? cloudV2TerminalOpen(summary, cloudV2Label, text)
          : cloudV2BrowserOpen(summary, cloudV2Label, text);
      if (!tab || tab === "starting") {
        notices.transient(
          t(summary?.cloudV2?.status === "starting" ? "composer.cloudStartingStatus" : "runElsewhere.disconnected"),
        );
        return false;
      }
      const sessionId = summary?.sessionId;
      void callNative("tab.open", tab).catch(() => {
        if (snapshotRef.current?.sessionId === sessionId)
          notices.failed(
            t(tab.kind === "terminal" ? "newTabPage.openFailed.terminal" : "newTabPage.openFailed.browser"),
          );
      });
      return true;
    },
    [cloudV2Label, notices, t],
  );
  // Pages served by the chat's running background commands (conversation/PreviewChip.tsx). A Cloud
  // chat's page opens via the Cloud's preview (its localhost isn't this Mac's); others open beside the
  // chat, like Session Info's Servers row. Quick Chat has no side. Keyed by pages alone: another
  // process's update leaves row context unchanged.
  const previews = useMemo(() => previewsOf(processRegistry.processes), [processRegistry.processes]);
  const previewsKey = [...previews.byTool].map(([tool, preview]) => `${tool}=${preview.url}`).join("\n");
  const latestPreview = previews.latest?.url;
  const previewChips = useMemo<PreviewChips | undefined>(
    () => {
      if (quick || (previews.byTool.size === 0 && !previews.latest)) return undefined;
      return {
        ...previews,
        open: (preview) => {
          // A Cloud v2 chat's page is on its machine: the Cloud browser (a tab here whose localhost is the
          // machine's, cloudV2.ts `cloudV2BrowserOpen`) opens it. The current Cloud's preview knows no v2 machine.
          const summary = snapshotRef.current?.summary;
          if (isCloudV2Chat(summary)) {
            openCloudTool(summary, "browser", `http://localhost:${preview.port}`);
            return;
          }
          void (
            cloudPreviewChat
              ? postNative("cloud.preview.open", { port: preview.port })
              : callNative("pane.action", {
                  id: HEADER_ACTIONS.preview,
                  url: preview.url,
                  mode: "open",
                })
          ).catch(() => undefined);
        },
      };
    },
    // eslint-disable-next-line react-hooks/exhaustive-deps -- `previews` is new on every process update; its key is not
    [quick, previewsKey, latestPreview, cloudPreviewChat, openCloudTool],
  );
  // "Run on a bigger machine" on this chat's slow commands (conversation/RunElsewhere.tsx): only for a
  // chat on this machine (a Cloud chat's commands already run on its machine; Quick Chat has no rows).
  // One store per chat, so other chats' runs never show here.
  // Off by default (theme `runElsewhere`): Leo, 2026-11-30, "Stop showing this line it's not useful".
  const runChat = snapshot.sessionId;
  const runElsewhereOn = useRunElsewhereOn();
  const runElsewhere = useMemo<RunElsewhere | undefined>(() => {
    if (!runElsewhereOn || quick || cloudPreviewChat || !runChat) return undefined;
    const call = <T,>(use: (c: NonNullable<typeof directClient.current>) => Promise<unknown>) => {
      const c = directClient.current;
      // retry-prompt-ok: "Try again in a moment": running elsewhere starts a machine and runs it there.
      return (c ? use(c) : Promise.reject(new Error(translate("runElsewhere.disconnected")))) as Promise<T>;
    };
    return {
      store: new RunElsewhereStore(),
      client: {
        plan: (command) => call<RunPlan>((c) => c.planRunElsewhere(runChat, command)),
        offerNow: (command) =>
          call<{ offerNow?: boolean }>((c) => c.peekRunElsewhere(runChat, command)).then((r) => r.offerNow === true),
        start: (command, machine, digest, send) =>
          call<{ task: { id: string } }>((c) => c.startRunElsewhere(runChat, command, machine, digest, send)).then(
            (r) => r.task,
          ),
        output: (taskId, fromByte) => call<RunOutput>((c) => c.bgOutput(runChat, taskId, fromByte)),
        stop: (taskId) => call((c) => c.bgStop(runChat, taskId)),
      },
    };
    // The client is read at each call, so a reconnect keeps the chat's runs and their rows.
  }, [runElsewhereOn, quick, cloudPreviewChat, runChat]);
  // The running line's dot signature asks acpmux for the pane's chat (`session/signature`), only while
  // appearance.agentSignature is on (conversation/agentSignatureModel.ts); the client is read at the
  // call, so a reconnect keeps it.
  const signatureSessionId = snapshot.sessionId;
  useEffect(() => {
    if (!signatureSessionId) return;
    return setAgentSignatureSource({
      sessionId: signatureSessionId,
      // l10n-allow: a bug message for a caller, never shown
      fetch: (ids) => directClient.current?.signatures(ids) ?? Promise.reject(new Error("no client")),
    });
  }, [signatureSessionId]);
  // What the live line says after its time (conversation/Thinking.tsx): the turn's output tokens and
  // the page the newest background command serves. The tray counts running work, never the line.
  const workingCounts = useMemo<WorkingCounts>(
    () => ({
      tokens: turnTokens,
      split,
      ...(previewChips?.latest
        ? {
            preview: {
              url: previewChips.latest.url,
              open: () => previewChips.open(previewChips.latest!),
            },
          }
        : {}),
    }),
    // eslint-disable-next-line react-hooks/exhaustive-deps -- the split is new on every snapshot; its key is not
    [turnTokens, splitKey, previewChips],
  );
  // Explicit "Open in terminal" action inside Background tasks: opens a process terminal tab or
  // falls back to the starting tool call / section.
  const openTrayCommand = useCallback(
    (command: BackgroundCommand) => {
      const local = opensProcessTerminal(counted.current.summary);
      void openCommand(command.toolCallId, {
        local,
        showCall: showToolRow,
      }).then((opened) => {
        if (opened !== "none") return;
        const { summaryCard: card, sessionInfo: panel } = counted.current;
        // The section that lists it (processes.ts `backgroundSection`).
        if (panel.reveal) panel.reveal(backgroundSection([command]));
        else card.show();
      });
    },
    [showToolRow],
  );
  // Clicking a background shell command in the composer hat brings the user directly to the single
  // deduped Background tasks view focused on that command's live output (never spawning duplicate
  // blank terminal tabs). Quick Chat (no right-hand Background tasks pane) falls back to the call.
  const openTrayCommandInTasks = useCallback(
    (command: BackgroundCommand) => {
      if (!quick && panelSession) {
        openBackgroundTask({ toolCallId: command.toolCallId, processId: command.processId, id: command.id });
        return;
      }
      if (command.toolCallId && showToolRow(command.toolCallId)) return;
      const { summaryCard: card, sessionInfo: panel } = counted.current;
      if (panel.reveal) panel.reveal(backgroundSection([command]));
      else card.show();
    },
    [quick, panelSession, openBackgroundTask, showToolRow],
  );
  // Add new harness (+) opens Settings > Models directly instead of switching the tab to HarnessesScreen.
  // The Quick Composer registers no opener, so its + stays hidden.
  useEffect(
    () =>
      quick
        ? undefined
        : registerHarnessesPage(() => {
            openAppLink(settingsLink("models"));
          }),
    [quick],
  );
  // `/btw` opens a read-only side session beside the chat; the Quick Composer has none.
  const opensSideSessions = !quick;
  const opensSideSessionsRef = useRef(opensSideSessions);
  opensSideSessionsRef.current = opensSideSessions;
  // A side session (New side chat's, or one `/btw` opened): its composer answers in it.
  const isSideSession = snapshot.sessions.some(
    (session) => session.sessionId === snapshot.sessionId && session.side === true,
  );
  // Start Agent's floating chat (cx-b9qi): the App says when its panel holds this chat.
  const floatingHold = useFloatingState();
  const surfaceRef = useRef(surface);
  surfaceRef.current = surface;
  // Escape that no menu, picker or palette took hides the Quick Composer, keeping its draft.
  // Start Agent (cx-hkat): Return in the Quick Composer starts its chat in the background (host puts it
  // in the sidebar); ⌘Return also opens it in a window. Each waits until the prompt is on its way
  // (closing sooner drops it) and the chat has a session; a failed send, or Escape, cancels the hand-off.
  const handOff = useRef<{
    pending: boolean;
    landed: boolean;
    /// Return's hand-off also waits until acpmux took the prompt: one it refuses (folder trust, the
    /// remote guard) stays in this panel with its question.
    background?: { name?: string; accepted: boolean };
  }>({ pending: false, landed: false });
  const quickCwd = useRef<string | undefined>(undefined);
  const flushOpenInWindow = () => {
    const sessionId = sessionIdRef.current;
    if (!handOff.current.pending || !handOff.current.landed || !sessionId) return;
    const background = handOff.current.background;
    if (background && !background.accepted) return;
    handOff.current.pending = false;
    if (background) postStartInBackground(sessionId, quickCwd.current, background.name);
    else postOpenInWindow(sessionId);
  };
  /// Return's send in the Quick Composer: hand the chat to the sidebar once it lands.
  const startInBackground = (text: string, taken: Promise<unknown>) => {
    const next = {
      pending: true,
      landed: false,
      background: { name: quickChatName(text), accepted: false },
    };
    handOff.current = next;
    void taken.then(
      () => {
        if (handOff.current !== next) return;
        next.background.accepted = true;
        flushOpenInWindow();
      },
      () => undefined,
    );
  };
  const promptLanded = useRef(() => {});
  promptLanded.current = () => {
    handOff.current.landed = true;
    flushOpenInWindow();
  };
  const cancelOpenInWindow = () => {
    handOff.current.pending = false;
  };
  const openInWindow = (sent: boolean) => {
    if (sent) handOff.current = { pending: true, landed: false };
    else if (snapshot.sessionId) postOpenInWindow(snapshot.sessionId);
  };
  // The started chat's folder: the session's, else the one picked before the first send. A peer's
  // (SSH, Cloud) folder is a path on that machine: the host's workspace gets none.
  const remoteChat = Boolean(snapshot.summary?.peer) || snapshot.summary?.hostKind === "cloud";
  // A guest from another harness runs on this machine's daemon, reached only for a local chat (a
  // remote chat's wire refuses `_acpmux/btw`) whose daemon serves guests. Else @harness is plain text.
  const guestsHere =
    !remoteChat &&
    snapshot.origin !== "remote" &&
    snapshot.origin !== "peer" &&
    supportsBtwGuest(directClient.current?.capabilities);
  const remoteRef = useRef(remoteChat);
  remoteRef.current = remoteChat;
  // The repo tour's Start (repoTour/) only for a chat on this Mac: not a peer's or Cloud
  // chat, nor one whose page talks to another machine's acpmux (chatMachine.ts `elsewhere`).
  const tourHere = !remoteChat && snapshot.origin !== "remote" && snapshot.origin !== "peer";
  // The one-time share nudge (share/shareNudgeModel.ts): the first chat on this Mac, its first reply.
  const shareNudgeTipsOn = useFeatureTipsOn();
  const shareNudge = useShareNudge(
    snapshot,
    {
      nativeHost: hasNativeHost(),
      quick,
      subagentPane: readOnlySubagent,
      tipsOn: shareNudgeTipsOn,
    },
    paneTipHost,
  );
  quickCwd.current = remoteChat ? undefined : (snapshot.summary?.cwd ?? projectDraft);
  useEffect(flushOpenInWindow, [snapshot.sessionId]);
  useEscapeToDismiss(quick, () => {
    cancelOpenInWindow();
    void callNative(QUICK_MESSAGES.dismiss).catch(() => undefined);
  });
  /// The direct client's snapshot the pane last drew; a newer one that only grows the streaming
  /// reply's text goes to that row instead (streamingRow.ts).
  const drawnSnapshot = useRef<AcpmuxSnapshot | undefined>(undefined);
  /// The direct client's newest snapshot, drawn or not: tells a running command's output update from
  /// the one before (liveToolOutput.ts `toolOutputOnly`).
  const receivedSnapshot = useRef<AcpmuxSnapshot | undefined>(undefined);
  /// The draw (liveToolOutput.ts `redraw`) of the snapshot the pane set last.
  const toolOutputEpoch = useRef(0);
  // The pane drew a new snapshot: its rows hold every call's output as of that draw again.
  useLayoutEffect(() => liveToolOutput.settle(toolOutputEpoch.current), [clientSnapshot]);
  /// The draw (liveThought.ts `redraw`) of the last snapshot the pane set; once committed, its rows
  /// hold each thought as of then.
  const thoughtEpoch = useRef(0);
  useLayoutEffect(() => liveThought.settle(thoughtEpoch.current), [clientSnapshot]);
  /// The pane's transition draw of a snapshot not yet committed (paneSnapshotLane.ts).
  const [pendingPaneDraw] = useState(() => new PendingPaneDraw());
  useLayoutEffect(() => pendingPaneDraw.committed(clientSnapshot), [pendingPaneDraw, clientSnapshot]);
  if (acpmuxPerf.enabled) {
    // Debug (replay bench RENDERS=1): which of the root's reads moved on a render that kept the snapshot.
    const watched: Record<string, unknown> = {
      paneView,
      allShellRuns,
      switchView,
      offlineVersion,
      pages,
      callRelease,
      btwSnapshot,
      subsessionNames,
      answered,
      rowsHaveSummary,
      transcriptWork,
      previewUrl,
      foreground,
      sinceHasNews,
      initialChat,
      sessionShown: sessionInfo.shown,
      snapshotOverlay: snapshot.rows === clientSnapshot.rows,
    };
    const before = lastWatched;
    lastWatched = watched;
    if (before && before.clientSnapshot === clientSnapshot) {
      const moved = Object.keys(watched).filter((key) => !Object.is(before[key], watched[key]));
      acpmuxPerf.render(`pane:same-why:${moved.join("+") || "-"}`);
    }
    watched.clientSnapshot = clientSnapshot;
  }
  useLayoutEffect(() => {
    if (acpmuxPerf.enabled) acpmuxPerf.render("pane:commit");
  });
  const readSendAgain = useCallback((): SendPromptAgainState => {
    const current = snapshotRef.current;
    const config = sendAgainConfig.current;
    return {
      sessionId: current?.sessionId,
      selectedSessionId: directClient.current?.selectedSession,
      drawnSessionId: sessionIdRef.current,
      canSend: Boolean(
        current &&
        config.owner === current.sessionId &&
        config.rows === current.rows &&
        linkUp(current.connection) &&
        !current.summary?.watching &&
        remoteComposer(current).canSend &&
        harnessSwitch.view().intent === undefined &&
        !counted.current.childRows,
      ),
      rows: counted.current.transcriptRows,
      models: config.models,
      currentModel: current ? applySwitch(current, harnessSwitch.view(), catalogRef.current).summary?.model : undefined,
      harness: config.harness,
      top: config.top,
    };
  }, [harnessSwitch]);
  const readInterruptedResume = useCallback((): InterruptedResumeState => {
    const state = readSendAgain();
    const current = snapshotRef.current;
    const goal = current?.summary?.goal;
    return {
      ...state,
      family: current?.summary?.family ?? current?.summary?.harness,
      canResume: Boolean(
        state.canSend &&
        current &&
        current.summary?.status !== "closed" &&
        !current.isWorking &&
        !current.queue.some((entry) => !entry.heldByStop && !entry.held && !entry.awaitingOwner) &&
        goal?.status !== "active" &&
        goal?.status !== "running",
      ),
    };
  }, [readSendAgain]);
  const interruptedResumeOwner = interruptedResumeTarget({
    sessionId: snapshot.sessionId,
    selectedSessionId: directClient.current?.selectedSession ?? (previewHost ? snapshot.sessionId : undefined),
    drawnSessionId: shownSessionId,
    canResume: Boolean(
      restartChat &&
      snapshot.summary?.status !== "closed" &&
      !snapshot.isWorking &&
      !queueRunsNext &&
      snapshot.summary?.goal?.status !== "active" &&
      snapshot.summary?.goal?.status !== "running",
    ),
    family: snapshot.summary?.family ?? snapshot.summary?.harness,
    rows: turnRowsShown,
  });
  /// The chat menu shows New side chat: the right-click menu then opens one from any turn that forks.
  const opensSideChat = useRef(false);
  const archiveChatRef = useRef<(() => void) | undefined>(undefined);
  const recheckCloudChat = useCallback(async () => {
    // A machine woken while the pane's link was down: reconnect now, not at the backoff's turn.
    if (!directClient.current) retryHost.current?.();
    await directClient.current?.recheckMissing();
  }, []);
  // An open that failed on a still-open socket (direct.ts emits "failed") read no chat: its machine
  // may be paused, so recovery treats it like a lost link.
  const cloudLinkUp = connected && snapshot.connection !== "failed";
  const cloudRecoveryShows = cloudChatRecoveryActive(
    !!snapshot.unavailable,
    snapshot.sessionId,
    snapshot.rows.length,
    cloudLinkUp,
    freshView,
  );
  /// Prompts sent in this Cloud chat wait for its machine to wake (cloudWake.ts): meanwhile recovery
  /// reads the machine and reconnects, even over a transcript the pane still shows.
  const [cloudWaking, setCloudWaking] = useState(false);
  /// Typing woke this chat's paused Cloud machine before any send (cloudWake.ts `cloudTypingWakes`):
  /// recovery reads the machine and reconnects meanwhile.
  const [cloudTypeWaking, setCloudTypeWaking] = useState(false);
  /// The chat whose machine typing woke in this sleep: one wake per sleep, not per key.
  const cloudTypeWoke = useRef<string | undefined>(undefined);
  /// The app's link word for this pane's machine (machineLink.ts): `paused` for a paused Cloud machine.
  const paneMachineLink = useMachineLink();
  const cloudRecovery = useCloudChatRecovery({
    cloud: cloudChatIdentity,
    wakeMachine: cloudSleepingMachine(paneMachineLink),
    session: snapshot.missingSession ?? snapshot.sessionId,
    active: cloudRecoveryShows || cloudWaking || cloudTypeWaking,
    recheck: recheckCloudChat,
  });
  /// The chat's Cloud machine is paused (cloudSleep.ts, cmux#57136): the handshake loop rests and the
  /// pane says nothing about its link, keeping the chat shown; a send or keystroke wakes the machine
  /// (cloudWake.ts), and once it stops reading asleep the pane asks again.
  const cloudAsleep = cloudChatAsleep({
    link: paneMachineLink,
    recovery: cloudRecovery.state,
  });
  const cloudAsleepRef = useRef(cloudAsleep);
  cloudAsleepRef.current = cloudAsleep;
  const cloudAsleepBefore = useRef(cloudAsleep);
  useEffect(() => {
    const wasAsleep = cloudAsleepBefore.current;
    cloudAsleepBefore.current = cloudAsleep;
    if (
      cloudWakeAsksAgain({
        wasAsleep,
        asleep: cloudAsleep,
        connected: directClient.current !== undefined,
      })
    )
      retryHost.current?.();
  }, [cloudAsleep]);
  const cloudRecoveryState = cloudRecovery.state ?? (cloudAsleep ? "paused" : undefined);
  const cloudUnavailable =
    cloudRecoveryShows &&
    (cloudRecoveryState === "paused" ||
      cloudRecoveryState === "deleted" ||
      (cloudRecovery.resuming && cloudRecoveryState === "live"))
      ? cloudChatUnavailable(
          snapshot.unavailable ?? { reason: "offline" },
          cloudRecoveryState,
          machineName,
          cloudRecovery.resuming,
        )
      : snapshot.unavailable;
  /// The chat a send now wakes its Cloud machine for (cloudWake.ts), or undefined.
  const cloudWakeState: CloudWakeState = {
    // A chat opened while its machine slept has no handshake identity: the app's paused link names the
    // machine a send wakes (cloudSleep.ts `cloudSleepingMachine`).
    cloud: cloudChatIdentity !== undefined || cloudSleepingMachine(paneMachineLink) !== undefined,
    chat: snapshot.sessionId ?? snapshot.missingSession,
    // `connected`, not `cloudLinkUp`: a prompt's own failure on an open socket also reads "failed", and
    // that chat's machine is live.
    linkUp: connected && Boolean(window.cmuxAcpmuxActions?.["chat.send"]),
    // The recovery reads the machine once a second, so its last read can still say paused after the
    // machine woke. A link the app reads connected wins over it, so the held prompt goes now (cmux#66354).
    paused: cloudWakeStillPaused(cloudRecoveryState, paneMachineLink, connected),
    unavailable: !!snapshot.unavailable,
  };
  const cloudWakeChat = cloudSendWakes(cloudWakeState);
  // A typing wake lasts while its chat waits for the machine; the chat back (or another shown)
  // ends it, and the next sleep may be woken by typing again.
  useEffect(() => {
    if (cloudWakeChat === cloudTypeWoke.current) return;
    cloudTypeWoke.current = undefined;
    setCloudTypeWaking(false);
  }, [cloudWakeChat]);
  const hasTray = chatHatShows({
    quick,
    freshView,
    subagent: shownSubagentId,
    running: trayList.length,
    finished: trayFinished.length,
  });
  // Tray motion (subagents/trayMotion.tsx): the chat on screen this render (the tray plays its exit only
  // while its own chat shows), and the chat that last rendered without a tray (a tray appearing there eases in;
  // one a chat opens with is just there). A chat shown again starts over.
  const trayChat = useRef(shownSessionId);
  const trayAbsentIn = useRef<string | undefined>(undefined);
  if (trayChat.current !== shownSessionId) trayAbsentIn.current = undefined;
  trayChat.current = shownSessionId;
  const trayEnters = shownSessionId !== undefined && trayAbsentIn.current === shownSessionId;
  // Absence counts only once the chat's own rows are read: a partial snapshot during a slow switch
  // would make an existing tray look new. A tucked hat (dock placement only) is also absent from the dock,
  // so untucking eases in. A subagent shown in place hides the hat without its work ending: not an absence.
  if (
    (!hasTray || (trayTucked && trayPlacement === "tray")) &&
    snapshot.chatRead === true &&
    shownSubagentId === undefined
  )
    trayAbsentIn.current = shownSessionId;
  // A chat switch, a subagent shown in place or back, or a placement change is not the tray
  // leaving: its kept copy goes before the frame paints.
  useLayoutEffect(() => settleTrayExit(), [shownSessionId, shownSubagentId, trayPlacement]);
  // Tucked, the hat's band over the composer stays whether or not anything runs (Leo, 2026-11-30: "the
  // composer hat is causing layout shifts when it's tucked in the small only number variation"): the band
  // came with the first running line and went with the last, so the composer's top and the transcript's
  // foot moved by it each time. Kept, the count pill coming and going moves nothing (PaneComposer.tsx).
  const hatBandKept = trayPlacement === "tray" && trayTucked && !quick && !freshView && shownSubagentId === undefined;
  const trayNode = hasTray ? (
    <BackgroundTaskOutputContext.Provider value={backgroundTaskOutput}>
      <SubagentClockContext.Provider value={snapshot.clockOffsetMs ?? 0}>
        {/* A subagent naming no harness draws the chat's mark, as in the transcript. */}
        <SubagentHarnessContext.Provider value={knownMark(snapshot.summary?.harness, snapshot.summary?.family)}>
          <SubagentTray
            key={shownSessionId}
            chat={shownSessionId}
            items={trayList}
            finished={trayFinished}
            working={hatWorking}
            waiting={waitingAgents}
            onOpen={showSubagent}
            onOpenCommand={openTrayCommandInTasks}
            canOpenTerminal={opensProcessTerminal(snapshot.summary)}
            canReadTail={
              chatProcessesHere(snapshot.summary) &&
              clientEpoch > 0 &&
              directClient.current !== undefined &&
              backgroundTaskOutput !== undefined
            }
            onOpenSession={openOfferChat}
            onOpenPanel={quick ? undefined : openBackgroundPanel}
            stop={stopSubagent}
            stopProcess={stopProcess}
            resume={resumeActions}
            placement={trayPlacement}
            shown={trayChat}
            enters={trayEnters}
            onTuck={trayPlacement === "tray" ? tuckTray : undefined}
            // The open hat's tuck stays where the person put the handle (middle by default), not where the
            // tucked pill steps aside for Jump to latest: it is the hat's own control, clear of the header's
            // split icon and chevron (Leo, 2026-11-24).
            tuckSide={trayHandle}
            onHold={setHatHeld}
            onSeen={setHatSeen}
          />
        </SubagentHarnessContext.Provider>
      </SubagentClockContext.Provider>
    </BackgroundTaskOutputContext.Provider>
  ) : null;
  /// The composer's prompt, which dictation writes into.
  const prompt = useRef<MarkdownFieldHandle>(null);
  /// The composer itself, which takes back prompts a harness switch held; prompts handed back
  /// while it is unmounted (a handoff review) go in when it mounts.
  /// Retry on a failed Cloud start: the composer still holds its prompt, and resending keys the same
  /// start (cloudRun.ts `cloudStartKeys`), so the host reaches the same machine.
  /// Retry keeps the start's own folder: a start the too-big card sent without one retries without one
  /// (Codex review F2 on #40957).
  const retryCloudStart = () => {
    // A Cloud v2 chat refused once its machine was up ended with that machine (Cloud deletes it): the prompt and
    // folder go to a new Cloud chat, whose Send is a new start. The card closes; the refused chat keeps its words.
    if (cloudV2RefusedCard(cloudStart)) {
      // The refused chat's folder, unless it is cmux's own for a chat with none (`agent-home/<id>`).
      const own = snapshotRef.current?.summary?.cwd;
      const cwd = isAgentHome(own) ? undefined : own;
      // The card goes once the new chat opened: a refused open (no press left to open a tab) said nothing and
      // took the card, and with it the only way to send the prompt again.
      void openCloudChatWith({ prompt: cloudStart.task, ...(cwd ? { cwd } : {}) }).then(
        dismissCloudFailure,
        sayActionRefusal(notices.transient),
      );
      return;
    }
    if (cloudRetryFolder.current) cloudFolderOnce.current = cloudRetryFolder.current;
    sendStartPrompt();
  };
  /// The folder the next Cloud send names instead of the composer's (a too-big folder's card: a repo
  /// inside it, another folder, or none), taken once.
  const cloudFolderOnce = useRef<{ cwd: string } | { home: true } | undefined>(undefined);
  /// The too-big card's way on: the same prompt sent again in `folder` (a new start: another folder is another key).
  const sendCloudIn = (folder: { cwd: string } | { home: true }) => {
    cloudFolderOnce.current = folder;
    sendStartPrompt();
  };
  /// A repo inside the folder, or a browsed folder: picked as the chat's folder, then sent from the
  /// pick's acceptance, so a pick the host refuses, only asks to confirm, or a newer pick replaced
  /// sends nothing (Codex review F3 on #40957).
  const sendCloudInPicked = (cwd: string) => {
    void chooseProject(cwd, undefined, undefined, (folder) => sendCloudIn({ cwd: folder }));
  };
  const cloudTooBigActions = {
    onPickRepo: sendCloudInPicked,
    onPickFolder: () => {
      void callNative<{ cwd?: string }>("project.browse").then(
        (result) => result?.cwd && sendCloudInPicked(result.cwd),
        () => undefined,
      );
    },
    onStartWithoutFolder: () => sendCloudIn({ home: true }),
  };
  /// "This team has no Cloud plan": switch to the person's own team and resend the same prompt.
  const switchTeamAndRetry = (team: { id: string }) => {
    // The next Cloud send takes it (a send the composer holds for files goes a moment later);
    // leaving Cloud or this chat drops it.
    cloudSwitchTeam.pick(team.id);
    retryCloudStart();
  };
  /// What the new chat shown leaves when its tab opens another chat (set below, cmux#32276).
  const newChatLeftover = useRef<() => { leave: () => void; cancel: () => void } | undefined>(() => undefined);
  const heldBack = useRef<{ text: string; attachments: ComposerAttachment[] }[] | undefined>(undefined);
  const [queueReturns] = useState(() => new QueueReturns());
  /// A start an earlier page of this pane sent that failed (cloudStartResume.ts): its prompt returns to the
  /// composer once, as the sending page's failure puts it back, so Retry loses nothing.
  const resumedPromptBack = useRef<string | undefined>(undefined);
  useEffect(() => {
    if (!cloudStart?.resumed || cloudStart.state !== "failed" || resumedPromptBack.current === cloudStart.key) return;
    resumedPromptBack.current = cloudStart.key;
    if (cloudStart.task) restoreComposerDraft(composerHandle, heldBack, cloudStart.task, []);
  }, [cloudStart]);
  /// Quote in Reply picks made while no composer is mounted (a Sandboxed receipt or handoff review):
  /// they go in after the draft, in order, on mount (composerRestore.ts).
  const heldQuotes = useRef<string[] | undefined>(undefined);
  // The subagent pane's composer (Composer.tsx `relay`) while shown: Quote in Reply goes there,
  // never held for the chat's composer.
  const subagentComposer = useRef<ComposerHandle | null>(null);
  const quoteReply = useCallback((markdown: string) => {
    if (subagentComposer.current) subagentComposer.current.quoteReply(markdown);
    else quoteIntoComposer(composerHandle, heldQuotes, markdown);
  }, []);
  const [startingSends] = useState(
    () =>
      new StartingSends(
        setStartingRows,
        (text, attachments, error) => {
          // A prompt kept as its own failed row or in the transcript stays there; one a harness switch
          // handed back is already in the composer.
          if (keptInChat(error) || (error as { handedBack?: unknown } | null)?.handedBack === true) return;
          noteStartRefused(error);
          if (composerHandle.current) composerHandle.current.restore(text, attachments);
          else heldBack.current = [...(heldBack.current ?? []), { text, attachments }];
        },
        () => ({
          chat: sessionIdRef.current || undefined,
          visit: directClient.current?.selectionToken ?? 0,
        }),
      ),
  );
  // Leo 2026-10-21 (P0): a pending folder trust question never blocks sending or steering. A prompt
  // sent while trust holds prompts (question open, or Not now) waits in the pane and goes, in order,
  // after Trust (trustHeld.ts). acpmux lets a chat whose agent already runs take prompts while the
  // question is open (only Not now refuses: `trust_gate.rs` pending_passes, #23792), so those go now.
  // The pane reads that from the chat's turns; a misjudged chat (an adopted conversation's replayed
  // turns) is refused, and that refusal joins the hold (`holdRefused`).
  const trustPasses =
    Boolean(snapshot.sessionId) &&
    (snapshot.isWorking || (snapshot.summary?.turnCount ?? 0) > 0) &&
    trustAsk.blocked?.reason !== "trust.notTrustedNoPrompts";
  // A remote chat's question is answered on its own machine, which this pane never hears about, and
  // the floating chat's Start Agent hands a prompt off as it lands (`startInBackground`): both keep
  // Send off under the question instead of holding prompts.
  const trustSendOff = !trustPasses && (trustAsk.blocked?.reason === "trust.remote" || quick);
  // A read still in flight (`{}`) holds nothing (#28088): a prompt sent then goes, and a refusal
  // joins the hold.
  const trustHolds = Boolean(trustAsk.blocked?.reason) && !trustPasses && !trustSendOff;
  // Held prompts go only once the folder is known trusted: not while trust is re-read (chat shown
  // again), nor while a folder choice or sign-in holds Send (`blockSend`).
  const trustHeldWaits = (Boolean(trustAsk.blocked) && !trustPasses && !trustSendOff) || blockSend;
  /// Sends a prompt the folder's trust held, once trusted (set where the composer sends).
  const sendTrustHeld = useRef<(entry: TrustHeldPrompt) => Promise<string | undefined>>(() =>
    Promise.resolve(undefined),
  );
  const trustHeldCwd = snapshot.summary?.cwd ?? (snapshot.sessionId ? undefined : projectDraft);
  // A worktree this pane made for the chat's folder, whose recipe's setup the line follows. Before
  // the first send the folder is the draft New Worktree set, as the folder chip shows: the summary
  // can still name the original checkout.
  const worktreeSetupFolder = freshChat && !snapshot.sessionId ? (projectDraft ?? trustHeldCwd) : trustHeldCwd;
  const worktreeSetupHere = useWorktreeSetupStart(worktreeSetupFolder) !== undefined;
  /// Puts held prompts back where they were typed (set below).
  const giveBackTrustHeld = useRef(
    async (
      _entries: readonly TrustHeldPrompt[],
      _behind?: boolean,
      _closing?: boolean,
      _until?: number,
    ): Promise<ComposerAttachment[]> => [],
  );
  const trustHeld = useTrustHeldPrompts({
    chat: snapshot.sessionId,
    cwd: trustHeldCwd,
    // A waking Cloud machine holds the chat's prompts too, until the chat is back (cloudWake.ts).
    holds: trustHeldWaits || (cloudWaking && cloudWakeChat !== undefined),
    send: (entry) => sendTrustHeld.current(entry),
    reserve: reserveHeldPrompt,
    putBack: (entries, behind) => void giveBackTrustHeld.current(entries, behind),
    refusedForTrust: isTrustRefusal,
    keptElsewhere: keptInChat,
    // A held prompt a dropped connection lost waits for the host's resend on the next connection,
    // under its own id, before anything gives it back (`trustHeldLostOn`: the client it went on).
    resent: async (error) => {
      const lost = lostPrompt(error);
      if (!lost || !error || typeof error !== "object") return undefined;
      return (await resentAfterLoss(error, connectedClients, trustHeldLostOn.get(error))) ? lost.sessionId : undefined;
    },
  });
  const trustHeldNow = useRef(trustHeld);
  trustHeldNow.current = trustHeld;
  // The wake ends once no prompt waits for it; one that failed (or found the machine deleted)
  // gives its prompts back to the composer, as a failed send does.
  const wakingHeld = trustHeld.wakingAny();
  const heldAll = trustHeld.all;
  const heldWakingSends = useMemo(
    () => wakingStartingSends(heldAll, snapshot.sessionId ?? snapshot.missingSession, trustHeldCwd),
    [heldAll, snapshot.sessionId, snapshot.missingSession, trustHeldCwd],
  );
  // Keep the same list while it holds the same prompts: a new empty one rebuilt the snapshot and
  // redrew the whole pane on every chat change.
  useEffect(
    () => setWakingSends((held) => (sameValue(held, heldWakingSends) ? held : heldWakingSends)),
    [heldWakingSends],
  );
  useEffect(() => {
    if (!wakingHeld) setCloudWaking(false);
  }, [wakingHeld]);
  // The wake belongs to the chat its prompts were sent in: another chat shown ends it (recovery
  // stops) and prompts return to their chat's draft (trustHeld.ts `whereHeldGoes`).
  const wakeShownChat = snapshot.sessionId ?? snapshot.missingSession;
  useEffect(() => {
    const hold = trustHeldNow.current;
    if (!wakeShownChat || !hold.wakingAny() || hold.rowsIn(wakeShownChat).some((row) => row.waking)) return;
    void giveBackTrustHeld.current(hold.takeWaking());
  }, [wakeShownChat]);
  const cloudWakeFailed = cloudRecovery.error !== undefined || cloudRecovery.state === "deleted";
  // A failed typing wake stops; the next key does not retry, but a send still wakes.
  useEffect(() => {
    if (cloudWakeFailed) setCloudTypeWaking(false);
  }, [cloudWakeFailed]);
  useEffect(() => {
    if (!cloudWakeFailed || !trustHeldNow.current.wakingAny()) return;
    void giveBackTrustHeld.current(trustHeldNow.current.takeWaking());
  }, [cloudWakeFailed]);
  // A new chat's held prompts go to the host with its typed text as soon as they are held, so the
  // tab keeps them when it moves to another chat (the host keeps no new-chat text past that).
  const newChatHeldText = snapshot.sessionId ? undefined : trustHeld.newChatTexts.join("\u0000");
  useEffect(() => {
    if (newChatHeldText === undefined) return;
    const held = newChatHeldText ? newChatHeldText.split("\u0000") : [];
    if (held.join("\u0000") === newChatDraft.held.join("\u0000")) return;
    newChatDraft.held = held;
    void postNewChatDraft();
  }, [newChatHeldText]);
  /// What the new chat shown leaves when its tab opens another chat (cmux#32276), read before the
  /// switch: kept, held and typed text, in that order. `leave` hands it to the host for the next
  /// New Tab page and removes the held prompts from the hold, so none is sent after.
  newChatLeftover.current = () => {
    if (snapshotRef.current?.sessionId) return undefined;
    const typed = leftoverInField.current ?? composerHandle.current?.draftText() ?? newChatDraft.typed;
    const kept = newChatDraft.kept;
    // No held prompt goes while the pick waits for its chat: the page still shows the new chat, so
    // one could land in the picked chat (cmux#32298 review at 94f283e).
    const resume = trustHeldNow.current.pauseNewChat();
    return {
      /// The pick landed: held prompts leave the hold (with one whose start it cancelled).
      leave: () => {
        const held = trustHeldNow.current.takeNewChat().map((entry) => entry.text);
        resume();
        const text = [...kept, ...held, typed].filter((part) => part.trim()).join("\n\n");
        newChatDraft.kept = [];
        newChatDraft.held = [];
        newChatDraft.typed = "";
        leftoverInField.current = undefined;
        if (text) void callNative("chat.leftover", { text }).catch(() => undefined);
      },
      /// The pick failed or a later one took over: the new chat's prompts go as before.
      cancel: resume,
    };
  };
  // Held prompts given back while no composer of the new chat showed go into the next one's.
  useEffect(() => {
    const composer = composerHandle.current;
    if (snapshot.sessionId || !composer || !newChatDraft.kept.length) return;
    const kept = newChatDraft.kept;
    newChatDraft.kept = [];
    for (const text of kept) composer.restore(text, [], true);
  }, [snapshot.sessionId]);
  // The link is back (client action map installed): the shown chat's prompts sent while it was down
  // go one at a time, in order, each under its own prompt id so acpmux runs each once (a resend it
  // has answers `duplicate`). A reload reads the ones still on disk first.
  const draftActionsVersion = useDraftActionsVersion();
  const offlineShownChat = snapshot.sessionId;
  useEffect(() => {
    if (!offlineShownChat) return;
    let current = true;
    void nativeUnsentPrompts(callNative)
      .read(offlineShownChat)
      .then((records) => {
        if (current) offlineSends.adopt(offlineShownChat, records);
      });
    return () => {
      current = false;
    };
  }, [offlineSends, offlineShownChat]);
  // A new link (or its loss) ends a send's back-off: the next flush goes at once.
  useEffect(() => offlineSends.linkChanged(), [offlineSends, draftActionsVersion]);
  useEffect(() => {
    if (!offlineShownChat || !offlineSends.in(offlineShownChat).length || !window.cmuxAcpmuxActions?.["chat.send"])
      return;
    void offlineSends.flush(
      offlineShownChat,
      () => Boolean(window.cmuxAcpmuxActions?.["chat.send"]) && sessionIdRef.current === offlineShownChat,
      (item: OfflineSend) =>
        new Promise<void>((resolve, reject) => {
          // No `accepted`: a refusal stays in the chat as its own Not sent row with Retry. `taken` settles
          // it once acpmux has it; the turn's end is the transcript's.
          callNative("chat.send", {
            text: item.text,
            attachments: item.attachments,
            expectedSessionId: item.chat,
            gesture: { promptId: item.id, ticket: Promise.resolve(undefined) },
            taken: () => resolve(),
          }).then(() => resolve(), reject);
        }),
      (item, error) => {
        // The link went again, or the new client has not selected the chat yet: wait.
        if (
          lostToLink(error) ||
          isStartCancelled(error) ||
          (error as { message?: unknown } | null)?.message === translate("error.notOpen")
        )
          return "wait";
        // A failed row with Retry, or the folder's trust hold, has it now.
        if (keptInChat(error) || heldRefusal(error)) return "dropped";
        // The send put it back into the composer itself.
        if ((error as { message?: unknown } | null)?.message === "agent_session.changed_during_send") {
          offlineSends.remove(item.id);
          return "dropped";
        }
        // Any other refusal before it reached the chat: back into the composer.
        offlineSends.remove(item.id);
        restoreComposerDraft(composerHandle, heldBack, item.text, item.attachments);
        return "dropped";
      },
    );
  }, [offlineSends, offlineShownChat, offlineVersion, draftActionsVersion]);
  holdRefused.current = (text, attachments, error, sentFrom) => {
    trustHeld.hold(text, attachments, sentFrom);
    if (error && typeof error === "object") heldRefusals.add(error);
  };
  shownFrom.current = () => ({ chat: snapshot.sessionId, cwd: trustHeldCwd });
  /// Puts held prompts back where they were typed (trustHeld.ts `whereHeldGoes`): a refused one, or
  /// every one when the page quits. A new chat's with no composer showing go into the host's draft of
  /// that tab (`chat.unsentDraft`), and their chips are answered (for the wake state). `behind`: after
  /// what the composer or draft holds. `closing`: the page goes (tab closed), its composer with it.
  giveBackTrustHeld.current = async (
    entries,
    behind = false,
    closing = false,
    until = Date.now() + DRAFT_SETTLE_MS,
  ) => {
    // One acpmux already recorded (while its sender gave it up) goes nowhere: in a composer or draft
    // the next Send would carry it again (Leo, 2026-11-25).
    entries = entries.filter((entry) => !wasRecorded(entry.id));
    if (!entries.length) return [];
    const composer = closing ? undefined : composerHandle.current;
    // The chips the shown chat's composer keeps, which its kept chips are now (keptAttachments.ts).
    const shownChips = closing ? (composerHandle.current?.wakeState().attachments ?? []) : undefined;
    const where = whereHeldGoes(entries, snapshot.sessionId, Boolean(composer));
    const writes: Promise<unknown>[] = [];
    // `restore` puts what comes back first: the last goes in first so they read in order;
    // behind what is there, the first goes first.
    for (const entry of behind ? where.composer : [...where.composer].reverse()) {
      composer?.restore(entry.text, entry.attachments, behind);
      // acpmux may still record it (a send that timed out, or one the host's journal resends): then its
      // copy leaves the composer again, words and chips (handedBack.ts).
      if (composer)
        noteHandedBack(entry.id, {
          text: entry.text,
          attachments: entry.attachments,
        });
    }
    // The next composer gets them only while the new chat shows, joining its typed text the host keeps.
    // With another chat shown they stay in the host's draft of the new chat's tab (`newChatDraft`).
    const shownHere = snapshot.sessionId === undefined ? where.later : [];
    if (shownHere.length) {
      heldBack.current = [
        ...(heldBack.current ?? []),
        ...shownHere.map((entry) => ({
          text: entry.text,
          attachments: entry.attachments,
        })),
      ];
      const text = shownHere.map((entry) => entry.text).filter((part) => part.trim());
      newChatDraft.typed = [...text, newChatDraft.typed].filter((part) => part.trim()).join("\n\n");
      newChatDraft.held = newChatDraft.held.filter((part) => !shownHere.some((entry) => entry.text === part));
    }
    const elsewhere = where.later.filter((entry) => !shownHere.includes(entry));
    newChatDraft.kept = [...newChatDraft.kept, ...elsewhere.map((entry) => entry.text).filter((part) => part.trim())];
    // Their images stay with the tab beside those words, which the host keeps as text alone.
    const tab = stashTab();
    if (tab && elsewhere.length)
      writes.push(
        keepLeftoverChips(
          keptAttachments,
          tab,
          elsewhere.flatMap((entry) => entry.attachments),
        ),
      );
    if (shownHere.length || elsewhere.length) writes.push(postNewChatDraft());
    await Promise.all(
      [...where.drafts].map(async ([chat, list]) => {
        const text = list.map((entry) => entry.text).filter((part) => part.trim());
        // The chat's draft as acpmux keeps it, so one saved from another client or the CLI is kept beside
        // the held prompts; this page's remount cache only while its own write is newer (hasPendingDraftWrite)
        // or acpmux does not answer. The read gets half the deadline so writes still land.
        const local = readPersistedDraft(chat);
        const read = hasPendingDraftWrite(chat)
          ? undefined
          : await settledBy(
              readDurableDraftState(chat).catch(() => undefined),
              Math.min(until, Date.now() + DRAFT_SETTLE_MS / 2),
            );
        const draft = (read ? read.draft : local) ?? "";
        const chips = keptChips(list.flatMap((entry) => entry.attachments));
        // The images first, then the words that name them: a prompt's text and its attachments are
        // two stores here, and the text must never be in the draft while its images are not kept
        // (the chat would send the words alone, and its images later on their own; Leo, 2026-11-25:
        // "wait that message got split up and queued").
        if (chips.length) {
          // A closing page writes the shown chat's at once: it may be gone before a read answers.
          const kept = shownChips && chat === snapshot.sessionId ? shownChips : await keptAttachments.read(chat);
          await keptAttachments
            .write(chat, [...chips, ...kept.filter((chip) => !chips.some((back) => back.id === chip.id))])
            .catch(() => undefined);
        }
        writePersistedDraft(chat, (behind ? [draft, ...text] : [...text, draft]).filter(Boolean).join("\n\n"));
      }),
    );
    // The text must reach acpmux and the host before this answers: a closing page's bridge goes once it
    // does (AgentPageRetirer), losing a queued write. Bounded like a quit's draft settle (`until`, DRAFT_SETTLE_MS).
    await settledBy(Promise.all([settlePendingDraftWrites(), ...writes]), until);
    // Only the shown new chat's: the wake state is the shown chat's, and another chat's composer
    // never takes a new chat's chips.
    return keptChips(shownHere.flatMap((entry) => entry.attachments));
  };
  // A page that goes (tab closed, chat archived) puts its held prompts into their chats' drafts
  // first, as quitting does: they live only here. Its composer goes too, so the shown chat's go into
  // its draft as well. The web page hides before React unmounts anything.
  useEffect(() => {
    const away = () => {
      const all = trustHeldNow.current.release();
      if (all.length) void giveBackTrustHeld.current(all, false, true);
    };
    window.addEventListener("pagehide", away);
    return () => window.removeEventListener("pagehide", away);
  }, []);
  const queueSideChatRef = useRef<((promptId: string, prompt: string) => Promise<boolean>) | undefined>(undefined);
  // The queue as acpmux has it now, in which a waiting message's Move up/down places it.
  const queueRef = useRef(snapshot.queue);
  queueRef.current = snapshot.queue;
  // Another agent's waiting message, from its card's ⋯ menu (conversation/QueuedMessageCard.tsx):
  // Steer, Edit message (into the composer, images too), Open in side chat, Delete, Move up/down.
  // Offered while disconnected too: a call then fails and the card stays. The menu reads them on open.
  const sideChatOffered = Boolean(opensSideSessions && !isSideSession && snapshot.sessionId);
  // A guest's held prompt offers Approve and Decline only where acpmux serves them.
  const queueApproval = snapshot.queueApproval === true;
  const queuedMessageActions = useMemo<QueuedMessageActionsValue>(
    () => ({
      steer: (promptId) => editQueued(promptId, { op: "send_now" }),
      remove: removeQueued,
      edit: async (promptId, text, images) => {
        const chat = sessionIdRef.current;
        if (!chat) return false;
        const attachments = await queuedAttachments(images, readQueuedImage);
        // An unreadable image would be lost with the prompt: it stays queued.
        if (lacksImageBytes(attachments) || sessionIdRef.current !== chat) return false;
        const removed = await removeQueued(promptId);
        if (removed) queueReturns.put(chat, [{ text, attachments }]);
        return removed;
      },
      // The queue row's Move up/down: acpmux's `move` to a place in the whole queue.
      position: (promptId) => {
        const queue = queueRef.current;
        const index = queue.findIndex((entry) => entry.id === promptId);
        return index < 0 ? undefined : { index, count: queue.length };
      },
      move: (promptId, index) => editQueued(promptId, { op: "move", index }),
      ...(queueApproval && { answerHeld }),
      ...(sideChatOffered && {
        sideChat: (promptId: string, text: string) =>
          queueSideChatRef.current?.(promptId, text) ?? Promise.resolve(false),
      }),
    }),
    [sideChatOffered, readQueuedImage, queueApproval, queueReturns],
  );
  // Read by the cards as they draw (TurnActions `queuedMessages`): set before the rows draw.
  queuedMessageActionsRef.current = queuedMessageActions;
  /// Prompts passing through this page before the client holds them (a chat starting, a harness
  /// switch's row), and chats starting for a prompt (`chat.new`).
  const untakenSends = useRef(0);
  // WEB-SWAP: a web update's reload waits while a prompt that left the composer lives only in this
  // page: on its way to acpmux, waiting for a new chat, or failed with Retry
  // (direct.ts `swapHold`, pages/shared/webSwap.ts).
  useEffect(
    () =>
      holdWebSwap(
        () =>
          directClient.current?.swapHold() ||
          (untakenSends.current > 0 ||
          startingSends.busy ||
          trustHeldNow.current.holdsAny() ||
          queueReturns.pending ||
          heldBack.current?.length ||
          heldQuotes.current?.length
            ? "composer.send-untaken"
            : null) ||
          // A Sandboxed send runs: the reload waits for it (sandboxRun.ts SandboxTab.busy, bounded).
          (sandbox.busy() ? "sandbox.running" : null),
      ),
    [startingSends, sandbox, queueReturns],
  );
  /// What a released page's composer held (the handshake's `wake`), for the composer on mount.
  const pendingWake = useRef<ComposerWake | undefined>(undefined);
  /// Where the shown transcript rests now (VirtualTranscript `anchorNow`).
  const transcriptAnchor = useRef<(() => ScrollAnchor | null | undefined) | undefined>(undefined);
  /// Viewport anchor for Find in Chat: `null` at latest (most recent match), else the visible rows.
  const readFindAnchor = useCallback(() => {
    const anchor = transcriptAnchor.current?.();
    if (anchor === null) return null;
    return {
      rowId: anchor?.rowId ?? null,
      visibleRowIds: transcriptOnScreen.current?.() ?? transcriptInView.current?.() ?? null,
    };
  }, []);
  /// Transcript's Toggle Terminal and Chat placement (VirtualTranscript `placeNow`).
  const placeTranscript = useRef<((rowId: string | null) => boolean) | null>(null);
  /// Prompts sent from this pane (every `chat.send`): each puts the transcript at its latest message.
  const [sends, setSends] = useState(0);
  /// VirtualTranscript sets this synchronously on reader scrolls, so a disabled send-to-bottom
  /// preference keeps the visible row while the new prompt lands below.
  const followingTranscript = useRef(true);
  /// The composer reads it on send (conversation/sendTuck.ts); one function for the pane's life,
  /// so composer props stay stable while the transcript scrolls.
  const transcriptFollowing = useCallback(() => followingTranscript.current, []);
  const onTranscriptFollowingChange = useCallback((following: boolean) => {
    followingTranscript.current = following;
    // `stream-append` excuses a move only while following the end: away from it growth lands
    // below the view and nothing on screen may move (schemas/layout-motion/contract.json).
    noteTranscriptFollowing(following);
    // Only a chat followed at its latest row sheds its oldest records (direct.ts `shedOlderHeld`).
    directClient.current?.setFollowing(following);
    // Back at the latest row: held-out commands rejoin their runs, and an ended turn's held-open
    // Worked for closes.
    if (
      following &&
      (heldCalls.current.keys.size > 0 || heldRuns.current.keys.size > 0 || heldWorked.current.keys.size > 0)
    )
      releaseCalls();
  }, []);
  // A turn's end kept what it would have taken off screen (conversation/turnEndKeep.ts): it goes once
  // the reader is at the latest row and none of it is on screen, where nothing in view moves.
  const letGoOffScreen = useCallback(() => {
    const keep = turnEndKeep.current;
    if (!keep?.holding || !followingTranscript.current) return;
    if (!keep.release(transcriptOnScreen.current?.())) return;
    letGoTurnEnd();
    releaseCalls();
  }, []);
  turnEndOffScreen.current = letGoOffScreen;
  useEffect(letGoOffScreen);
  /// Oldest row the followed transcript draws; the client sheds no held record above it (direct.ts `setKeepFrom`).
  const onTranscriptKeepFrom = useCallback(
    (rowId: string | null, at?: number) => directClient.current?.setKeepFrom(rowId, at),
    [],
  );
  const composerRef = useCallback((handle: ComposerHandle | null) => {
    composerHandle.current = handle;
    if (handle && focusChatComposerAfterBoot.current) {
      focusChatComposerAfterBoot.current = false;
      handle.focus();
    }
    if (handle && pendingWake.current) {
      handle.wake(pendingWake.current);
      pendingWake.current = undefined;
    }
    replayHeldForComposer(handle, heldBack, heldQuotes);
    // A new chat's composer takes the images a hand-back left for its tab, with their words.
    const leftTab = stashTab();
    if (handle && leftTab && !sessionIdRef.current)
      void takeLeftoverChips(keptAttachments, leftTab).then((chips) => {
        if (chips.length) composerHandle.current?.restore("", chips);
      });
    // Files another app sent before this composer existed (composer/externalAttach.ts).
    if (handle && externalWaiting.current)
      externalWaiting.current = !takeExternalInto(() => composerHandle.current, callNative);
  }, []);
  const composerUnplacedQuotes = useCallback(
    (quotes: string[]) => handBackQuotes(composerHandle, heldQuotes, quotes),
    [],
  );
  // The selection's Reply chip and a row's Reply quote via the same Quote in Reply as the
  // right-click menu (`chat.quoteReply`, conversation/SelectionReply.tsx).
  useEffect(() => setQuoteReplySink(quoteReply), [quoteReply]);
  useComposerKeyboard(() => {
    // A composer parked under an inert New Tab page takes no keyboard; the page's field does.
    if (!prompt.current || document.querySelector(".acpmux-dock[inert]")) return false;
    prompt.current.focus();
    return true;
  }, pageHostClient());
  /// The New Tab page's field while shown: dictation writes there (no composer).
  const newTabDictationField = useRef<DictationField | null>(null);
  const dictationTarget = useRef<{ readonly current: DictationField | null }>({
    get current() {
      return newTabDictationField.current ?? prompt.current;
    },
  }).current;
  /// The chat's agent runs on this Mac (`localCwd`, set each render), so it can open a long
  /// recording's file.
  const chatIsLocal = useRef(false);
  const dictation = useDictation(dictationTarget, callNative, {
    accepts: snapshot.summary?.promptCapabilities?.audio === true,
    attach: (audio) => {
      // A Cloud start is out: the words still land as text for the started chat; the recording chip,
      // which the host would not carry, is left out.
      if (cloudStartingNow.current) return;
      const name = translate("dictation.recording");
      const recording = recordingAttachment(audio, name, chatIsLocal.current);
      if (recording) composerHandle.current?.attach(recording);
      else if (!audio.path) notices.transient(translate(recordingLeftOutNotice("tooLarge")));
      // A chat on another computer: the host sends its file there. Until it answers, the recording
      // is a pending chip that a send (Return, Send, the auto-send) waits for, as for a dropped
      // file still uploading; one that fails says so on its chip, with Retry. A chip made after the
      // pane moved to another chat is that chat's (it names a file on that chat's machine).
      else
        composerHandle.current?.attachLater(
          `${name}.wav`,
          () => remoteRecordingAttachment(audio, name, callNative),
          translate(recordingLeftOutNotice("elsewhere")),
          // Its ×: the host stops sending and drops what it staged.
          () =>
            void callNative("dictation.recording.cancel", {
              path: audio.path,
            }).catch(() => {}),
        );
    },
    omitted: (reason) => notices.transient(translate(recordingLeftOutNotice(reason))),
    chat: () => sessionIdRef.current,
    elsewhere: () => notices.transient(translate("dictation.recordingOtherChat")),
  });
  // The composer's mic: the same element as long as the dictation state is (dictation.ts).
  const composerMic = useMemo(() => <DictationMic dictation={dictation} strip={false} />, [dictation]);
  /// Why the host could not hand this pane acpmux (not installed, daemon won't start), in the
  /// host's words; cleared on a successful handshake.
  const [hostError, setHostError] = useState<string | undefined>();
  // Host failed before its handshake: the chat view (error card and composer) replaces the New Tab
  // page until a retry answers, then gives it back (`showNewTab`). The typed draft goes along each
  // way (`onLeaveDraft`, `takeDraft`).
  // `composerStoodIn`: the chat view stands in for a New Tab page. Set from that state each render,
  // cleared once the handshake is done: the page returning then takes the draft, no later page does.
  const composerStoodIn = useRef(false);
  /// The failure behind `hostError`, worded plainly by hostLine.ts (unreachable machine, acpmux's
  /// codes and commands behind Details).
  const [hostFailure, setHostFailure] = useState<unknown>();
  /// Whether `hostError` is said (one line above the composer, hostRetry.ts `hostErrorShows`): a
  /// refusal at once, a recovery (daemon starting, restarting, update handoff) only past its
  /// deadline. A connect clears it.
  const [hostErrorShown, setHostErrorShown] = useState(false);
  // An opened Cloud start's card goes once the Cloud chat's first page draws, or says why it did
  // not open (host error, start notice), prompt kept: never a blank or forever-loading chat.
  const cloudStartOpenedNow = cloudStart?.opened === true;
  const readCloudStart = useEffectEvent(() => cloudStart);
  // A Cloud v2 chat's first page (its prompt row) draws before its machine is up: the card stays, its steps fed by
  // the thread's start stages (cloudV2.ts), until the agent runs or the turn ends.
  const cloudV2Thread = baseSnapshot.summary?.cloudV2;
  const cloudV2Starting = cloudV2StartHeld(baseSnapshot.summary, baseSnapshot.isWorking);
  /// The refusal a card was last made for (chat, prompt, code): a dismissed card is not made again by the chat's
  /// next state push.
  const cloudV2RefusalSeen = useRef<string | undefined>(undefined);
  const readV2FirstPrompt = useEffectEvent(() => {
    const first = promptCount === 1 ? marks.rows[marks.prompts[0] ?? -1] : undefined;
    const text = (first as { text?: unknown } | undefined)?.text;
    return {
      sessionId: baseSnapshot.sessionId,
      task: typeof text === "string" ? text : undefined,
      cwd: baseSnapshot.summary?.cwd,
    };
  });
  useEffect(() => {
    if (!cloudV2Thread) return;
    // A refusal whose card already went (the chat's first rows drew first): a card for the first prompt.
    const first = cloudV2Thread.refusal ? readV2FirstPrompt() : undefined;
    const mark = first?.task ? `${first.sessionId}:${cloudV2Thread.refusal?.code}` : undefined;
    const begin = mark !== undefined && cloudV2RefusalSeen.current !== mark;
    if (mark !== undefined) cloudV2RefusalSeen.current = mark;
    setCloudStart((current) => {
      // Refused once its machine was up (no model login reaches it): the card ends as a refusal at the gates does.
      if (cloudV2Thread.refusal)
        return cloudV2StartRefused(
          current,
          cloudV2Thread,
          begin && first?.task
            ? () => cloudStartBegun(cloudV2RefusedKey(first.sessionId), first.task!, first.cwd || undefined)
            : undefined,
        );
      const push = current ? cloudV2StartPush(current.key, cloudV2Thread) : undefined;
      return push ? cloudStartPushed(current, push) : current;
    });
  }, [cloudV2Thread, promptCount]);
  useEffect(() => {
    if (!cloudStartOpenedNow || cloudV2Starting) return;
    const view = {
      sessionId: baseSnapshot.sessionId,
      rows: baseSnapshot.rows,
      hostError: hostErrorShown ? hostError : undefined,
      isWorking: baseSnapshot.isWorking,
    };
    // The card goes for the chat's first page: its clock goes on in the chat's "Working for".
    const clock = cloudStartClockFor(readCloudStart(), view);
    if (clock) setCloudStartClock(clock);
    setCloudStart((current) => cloudStartOpenedSettled(current, view));
  }, [
    cloudStartOpenedNow,
    cloudV2Starting,
    baseSnapshot.sessionId,
    baseSnapshot.rows,
    baseSnapshot.isWorking,
    hostError,
    hostErrorShown,
  ]);
  /// A user Retry waiting on the attempt in flight.
  const [retryQueued, setRetryQueued] = useState(false);
  /// Asks the host again now, after the user fixed what `hostError` says.
  const retryHost = useRef<(() => void) | undefined>(undefined);
  /// Cancels the waiting automatic retry (Restart acpmux asks again itself when it ends).
  const cancelRetry = useRef<(() => void) | undefined>(undefined);
  /// The host refused a daemon another binary runs on this app's socket: the card offers Restart acpmux.
  const [acpmuxRestartOffered, setAcpmuxRestartOffered] = useState(false);
  /// A Restart acpmux in flight (card state; the gate stops the retry loop asking the old daemon
  /// while it stops, hostRetry.ts).
  const [restartingAcpmux, setRestartingAcpmux] = useState(false);
  const [restartGate] = useState(() => new AcpmuxRestartGate());
  /// The transport says the link to acpmux is really down: a connect failed with a refusal that is
  /// not a planned restart (hostRetry.ts `hostPlannedRestart`), or the host refused while acpmux
  /// restores. Cleared by the next connect. The quiet chip (HostRecoveringLine) follows it, never a
  /// clock (Leo, 2026-11-22: "surely we can think of better fixes than random
  /// timing which can shift"). A dropped socket or a handshake waiting on acpmux sets nothing.
  const [linkDown, setLinkDown] = useState(false);
  /// When the pane's trouble began (paneSnapshot.ts `troubleSince`): bounds the bare "Reconnecting…".
  const [hostTroubleSince, setHostTroubleSince] = useState<number | undefined>();
  /// The host says acpmux is restoring chats after a start (`acpmux-host-status` event, or a
  /// refused handshake's `details.restoring`): the line says "Restoring sessions… m:ss".
  const [hostRestoring, setHostRestoring] = useState<HostRestoring | undefined>();
  useEffect(() => {
    const heard = (event: Event) => setHostRestoring(readHostRestoring((event as CustomEvent).detail, Date.now()));
    window.addEventListener("acpmux-host-status", heard);
    return () => window.removeEventListener("acpmux-host-status", heard);
  }, []);
  // The host covers the pane with its loading state until this document first draws what it is:
  // the handshake's answer, or the host error if none (a failed start must show). Earlier frames
  // (no hero, "Connecting") stay hidden.
  // Report one animation frame after that render, then a task: the task runs once the frame drew.
  // Not two frames: WebKit stops animation frames when the window is occluded (cx-zjtn.6;
  // PagePaintProbe in CmuxNextPages waits the same way).
  const newTabChunkDrawn = useNewTabChunkDrawn();
  const paintReported = useRef(false);
  /// The chat whose settled frame the paint report named (`pane.painted` with `settled: true`).
  const settledReported = useRef<string | undefined>(undefined);
  /// The chat whose live draw the paint report named (`pane.painted` with `live: true`).
  const liveReported = useRef<string | undefined>(undefined);
  // The chat whose saved draft the composer read (Composer `onDraftSettled`), and the chat whose
  // wait ran out: until one names the chat, its draft is not in the prompt.
  const [draftSettled, setDraftSettled] = useState<string>();
  // A chat read from a kept tail before its connect answers has no draft yet: the copy, which
  // shows the draft, waits for the read, at most DRAFT_SETTLE_HOLD_MS (draftSettleHold.ts).
  const rowsReadFor = clientSnapshot.chatRead === true ? clientSnapshot.sessionId : undefined;
  // Not while the prompt already shows the copy's (draftSettleHold.ts): the transcript goes live then.
  const draftWaitOver = useDraftWaitOver(
    rowsReadFor,
    draftSettled,
    promptMatchesChatSnapshot,
    composerPromptRoot,
    noteDraftWaitEnd,
  );
  // A tab opening an existing chat adopted this prewarmed New Tab page (useSessionAdoption): the
  // chat it switches to, until drawn. Until then the page has not drawn what it is.
  const [adoptingSession, setAdoptingSession] = useState<string>();
  const [restoredTailSession, setRestoredTailSession] = useState<string | undefined>(() => inlineRestored?.session);
  // The restored tail's rows of a chat kept while running (`watchRestoredTail`), while they are what the pane holds:
  // they cannot draw it working. Over the last launch's copy, which draws it working (its live line at the bottom),
  // they are not the chat read: the copy handed over to them at the handshake dropped the live line until the open
  // drew the chat a frame or two later (first-load-after-restart MODE=native-ready RUNNING=1, "bottom row
  // thinking-live replaced by activity-483"). The copy stays for the open's own frame instead.
  const [restoredRunning, setRestoredRunning] = useState<AcpmuxSnapshot | undefined>(() =>
    inlineRestored?.keptRunning ? inlineRestored.snapshot : undefined,
  );
  // A New Tab page is what it is from its first render: its frame draws before the handshake
  // (cx-0rpl.10) and the host shows no loading mark. A chat the handshake named is what it is once
  // acpmux attached it; before, an empty transcript with stand-in chips faded in, then rows, title
  // and modes popped in (Leo 2026-10-20).
  // Not merely past "connecting": the open's hold (direct.ts OPEN_HOLD_MS) draws the empty
  // transcript when acpmux is slow. A failed open draws what it is too.
  const openFailed =
    clientSnapshot.connection.startsWith("connecting:") ||
    clientSnapshot.connection === "disconnected" ||
    clientSnapshot.connection === "failed";
  const adoptionDrawn =
    adoptingSession === undefined ||
    openFailed ||
    (clientSnapshot.sessionId === adoptingSession && clientSnapshot.chatRead === true);
  const chatDrawn = (!awaitsChat || clientSnapshot.chatRead === true || openFailed) && adoptionDrawn;
  // A paused Cloud machine's chat says nothing of its link (cloudSleep.ts): it rests, not lost.
  const hostErrorSaid =
    hostError !== undefined && ((hostErrorShown && !(cloudAsleep && !connected)) || restartingAcpmux);
  const showsWhatItIs =
    (!handshaken &&
      restoredTailSession !== undefined &&
      clientSnapshot.sessionId === restoredTailSession &&
      clientSnapshot.rows.length > 0 &&
      !showsChatSnapshot()) ||
    pageShowsWhatItIs({
      handshaken,
      chatDrawn,
      hostError: hostError !== undefined,
      hostErrorSaid,
      newTab: newTab !== undefined,
      // The last launch's copy stays until the chat itself is drawn (firstPaint.ts).
      keepsLastFrame: showsChatSnapshot(),
      // A copy showing a running turn waits for acpmux's attach (or the turn's own state): a kept tail
      // keeps rows, not the turn, and taking over early dropped the copy's live line for a frame
      // (settled-page restart.stream, 2 shifts).
      chatRead:
        clientSnapshot.chatRead === true &&
        clientSnapshot !== restoredRunning &&
        clientSnapshot.sessionId !== undefined &&
        (clientSnapshot.chatAttached === true || clientSnapshot.isWorking || !copyShowsRunningTurn()) &&
        adoptionDrawn &&
        (draftSettled === clientSnapshot.sessionId || draftWaitOver === clientSnapshot.sessionId),
      openRefused: clientSnapshot.connection === "failed",
      chatUnavailable: clientSnapshot.unavailable !== undefined && clientSnapshot.unavailable.reason !== "connecting",
    });
  // A tab's chat rebuilt before acpmux answered its handshake (stalled or restarting daemon,
  // hostRetry.ts `hostSelfRetrying`), with no rows drawn: the chat view would be an empty chat with
  // only a composer, shown once the host's loading state gives up (AgentPaneView+Loading.swift),
  // which read as the chat gone (https://github.com/manaflow-ai/cmux/issues/63350). Show the loading
  // mark until acpmux answers, rows come from a kept tail, or a failure is said. Never a step back:
  // once this page showed the named chat's view, it keeps it.
  const [namedChatViewShown, setNamedChatViewShown] = useState(false);
  const namedChat = restoredChatSession();
  const waitsForNamedChat =
    !namedChatViewShown &&
    !handshaken &&
    newTab === undefined &&
    !hostErrorSaid &&
    clientSnapshot.rows.length === 0 &&
    !showsChatSnapshot() &&
    namedChat !== undefined;
  // No chat screen before the page is told it is one (`optsIntoChat`, the handshake): an answered
  // or refused `newTab.context` without a New Tab says nothing (ask-acaf57cddd).
  const knowsWhatItIs =
    (optsIntoChat || newTab !== undefined || handshaken || hostError !== undefined) && !waitsForNamedChat;
  useEffect(() => {
    if (knowsWhatItIs && namedChat !== undefined && !namedChatViewShown) setNamedChatViewShown(true);
  }, [knowsWhatItIs, namedChat, namedChatViewShown]);
  useEffect(() => {
    if (!handshaken || chatDrawn) return;
    // Slow attach: the client draws what it has after the open's hold (direct.ts OPEN_HOLD_MS).
    const timer = window.setTimeout(() => {
      setAwaitsChat(false);
      setAdoptingSession(undefined);
    }, CHAT_DRAW_HOLD_MS);
    return () => window.clearTimeout(timer);
  }, [handshaken, chatDrawn]);
  useEffect(() => {
    if (adoptingSession !== undefined && adoptionDrawn) setAdoptingSession(undefined);
  }, [adoptingSession, adoptionDrawn]);
  // The host's spare page, adopted by a tab opening an existing chat (AgentPaneView+SessionAdopt.swift):
  // already connected, so it switches in place like a sidebar pick (`chat.select`, drawing the kept
  // tail if any). The New Tab screen goes in the event's render, and the chat's first drawn frame
  // is reported as this page's first paint again: the host hides the page until then.
  // An adoption arriving before this client connects runs once the client's actions are in.
  const pendingAdoption = useRef<SessionAdoption | undefined>(undefined);
  // The newest adoption: an older one still reading its anchor never opens over it.
  const adoptionTicket = useRef(0);
  const runAdoption = useCallback(async (adoption: SessionAdoption) => {
    const { sessionId, revealTurn } = adoption;
    const ticket = ++adoptionTicket.current;
    const before = directClient.current?.selectedSession;
    // A subagent's pane shows the subagent from its first frame and has no reading place to wait
    // for (newtab/adoption.ts `adoptionPlan`): with the tail from its adopt event, the switch below
    // draws it in this turn.
    const plan = adoptionPlan(adoption);
    if (plan.revealsFirst && revealTurn) revealRef.current(revealTurn, sessionId);
    const revealAfter = plan.revealsFirst ? undefined : revealTurn;
    // Where the reader left this chat, before rows draw, as a tab opened on it reads it: from the
    // adopt event when the host supplied it (no round trip on the click path), else asked.
    const anchor = plan.readsAnchor
      ? await fetchScrollAnchor(sessionId)
      : plan.revealsFirst
        ? undefined
        : carriedAnchor(adoption);
    if (ticket !== adoptionTicket.current) return;
    const now = directClient.current?.selectedSession;
    if (now !== before) {
      // A connect or reconnect opened this chat meanwhile (host bound the tab): the adoption still
      // carries its place and turn (a subagent's pane).
      if (now === sessionId) {
        setScrollAnchor(anchor);
        if (revealAfter) revealRef.current(revealAfter, sessionId);
      }
      // Another chat was picked while the anchor was read (a page action, automation): it stands.
      else setAdoptingSession((current) => (current === sessionId ? undefined : current));
      return;
    }
    const adopt = window.cmuxAcpmuxActions?.["chat.adopt"];
    if (!adopt) {
      pendingAdoption.current = adoption;
      return;
    }
    setScrollAnchor(anchor);
    await adopt({ sessionId }).then(
      (selected) => {
        if (selected && revealAfter) revealRef.current(revealAfter, sessionId);
        // A chat the daemon does not list draws why; that is this page's first paint too.
        if (!selected) setAdoptingSession((current) => (current === sessionId ? undefined : current));
      },
      // An unreadable chat says so in the chat view (missing chat, failed open).
      () => setAdoptingSession((current) => (current === sessionId ? undefined : current)),
    );
  }, []);
  // A new chat's seed that came before this client's actions were in (seedAdoption.ts): its start
  // (folder, harness, model, the prompt that goes by itself) runs on the client once connected.
  const pendingSeed = useRef<SeedAdoption | undefined>(undefined);
  const runPendingAdoption = useRef(() => {});
  runPendingAdoption.current = () => {
    const seed = pendingSeed.current;
    pendingSeed.current = undefined;
    if (seed) void window.cmuxAcpmuxActions?.["chat.seed"]?.(seed).catch(() => undefined);
    const pending = pendingAdoption.current;
    pendingAdoption.current = undefined;
    if (!pending) return;
    if (directClient.current?.selectedSession !== pending.sessionId) {
      void runAdoption(pending);
      return;
    }
    // A reconnect already opened the chat (host bound the tab): the adoption still carries its
    // place and turn (a subagent's pane).
    void (
      pending.scrollAnchor === undefined
        ? fetchScrollAnchor(pending.sessionId)
        : Promise.resolve(carriedAnchor(pending))
    ).then((anchor) => {
      if (directClient.current?.selectedSession === pending.sessionId) setScrollAnchor(anchor);
    });
    if (pending.revealTurn) revealRef.current(pending.revealTurn, pending.sessionId);
  };
  const adoptSession = useCallback(
    (adoption: SessionAdoption) => {
      markDocumentBecameChat();
      dismissNewTabBoot();
      // Drop any inert snapshot from a previous chat before switching this page to `adoption`.
      removeChatSnapshot();
      // The tail the host sent with the event: the switch draws it with no round trip.
      keepAdoptedTail(adoption);
      directClient.current?.bindToSession(adoption.sessionId);
      paintReported.current = false;
      settledReported.current = undefined;
      liveReported.current = undefined;
      setStartingPrompt(false);
      setAdoptingSession(adoption.sessionId);
      setAwaitsChat(true);
      setNewTab(undefined);
      setNewSession(false);
      setPastTurns(undefined);
      setProjectDraft(undefined);
      pickedProject.current = undefined;
      dropCloudAgentPickForAdoption();
      clearCloudModePick();
      // Pin the parent chat's subagent tone before rendering so the subagent pane matches the parent's color.
      if (adoption.revealTurn && adoption.subagentTone !== undefined) {
        const agent = revealedSubagent(adoption.revealTurn);
        if (agent !== undefined) pinAgentTone(agent, adoption.subagentTone);
      }
      void runAdoption(adoption);
    },
    [runAdoption],
  );
  useSessionAdoption(adoptSession);
  // A new chat that has a seed adopted this prewarmed New Tab page (AgentPaneSeedAdopter.swift): the
  // page leaves New Tab and is that chat from this render on, with what its own handshake would have
  // set (paneSnapshot.ts `connectHost`): no session yet, the seed's folder (none: no folder yet),
  // Choose Folder, the folder's repository and the composer's first text. The client's part (the
  // folder, harness and model its `session/new` takes, the prompt that goes by itself) is `chat.seed`.
  // What it draws next is reported as this page's first paint: the host hides the page until then.
  const adoptSeed = useCallback((seed: SeedAdoption) => {
    markDocumentBecameChat();
    dismissNewTabBoot();
    removeChatSnapshot();
    paintReported.current = false;
    settledReported.current = undefined;
    liveReported.current = undefined;
    // An existing chat's adoption still reading its place never opens over this one.
    adoptionTicket.current += 1;
    pendingAdoption.current = undefined;
    setStartingPrompt(false);
    setAdoptingSession(undefined);
    setAwaitsChat(false);
    setNewTab(undefined);
    setNewSession(true);
    setPastTurns(undefined);
    pickedProject.current = undefined;
    startedFromHint.current = undefined;
    setProjectDraft(seed.cwd);
    setChooseFolder(seed.chooseFolder);
    setGithubRepository(seed.githubRepository);
    dropCloudAgentPickForAdoption();
    clearCloudModePick();
    if (seed.draft) setDraft(seed.draft);
    const start = window.cmuxAcpmuxActions?.["chat.seed"];
    if (start) void start(seed).catch(() => undefined);
    else pendingSeed.current = seed;
  }, []);
  useSeedAdoption(adoptSeed);
  // The selected tab's retained rows need no daemon or native handshake. Keep the saved HTML frame
  // if present; a tail fills its miss with the same fold as a cache-first attach.
  useEffect(() => {
    if (inlineRestored) {
      acpmuxPerf.markLaunch("restoredTailDrawn");
      return;
    }
    const selection = sessionSelectionToken.current;
    const adoption = adoptionTicket.current;
    return watchRestoredTail((next, keptRunning) => {
      if (
        handshakenRef.current ||
        selection !== sessionSelectionToken.current ||
        adoption !== adoptionTicket.current ||
        newTabNow.current !== undefined ||
        snapshotRef.current?.sessionId !== undefined
      )
        return;
      rowsRef.current = next.rows;
      snapshotRef.current = next;
      acpmuxPerf.markLaunch("restoredTailDrawn");
      setSnapshot(next);
      setRestoredTailSession(next.sessionId);
      setRestoredRunning(keptRunning ? next : undefined);
      setOptsIntoChat(true);
    });
  }, [inlineRestored, rowsRef]);
  // What this frame drew: a chat from a kept tail is on screen in the frame the open landed on, so
  // the host shows the page instead of fading it in (tailCache.ts, AgentPaneView+Loading.swift).
  // The kept tail is drawn before the frame showing what the pane is, so it is known by this report.
  const drewKeptTail = clientSnapshot.drewKeptTail === true;
  // The chat on screen is acpmux's settled view (direct.ts `settled`, cmuxterm-hq#9655): the host
  // is told via the paint report `settled: true` once drawn. An earlier report (kept tail, draw
  // hold expiry) said nothing of it, so the frame's own report follows, once per chat opened.
  const settledSession =
    clientSnapshot.settled !== undefined && clientSnapshot.chatRead === true ? clientSnapshot.sessionId : undefined;
  // The chat on screen is live, settled view or not: its attach answered on this selection
  // (direct.ts `chatAttached`). A first open has no settled view (acpmux writes it for the next
  // open, settled_attach.rs), so this tells the host a fresh chat drew live, `live: true`, once per
  // chat: a remote chat's `agent.chat.live_paint` (RemoteChatEvents.swift).
  const liveSession =
    clientSnapshot.chatAttached === true && clientSnapshot.chatRead === true ? clientSnapshot.sessionId : undefined;
  // The first report waits for late-drawing row parts (math, diagrams, host-read images) to
  // settle, at most OPEN_SETTLE_MAX_MS: the host shows the page at its final layout, not one that
  // moves under the reader (https://github.com/manaflow-ai/cmux/issues/48498).
  const heightsSettled = useHeightsSettledFor(showsWhatItIs, adoptingSession ?? shownSessionId);
  // The chat under the copy is drawn from acpmux's answer (or the open failed, or the chat is gone): the
  // copy's takeover, which waits for it when the page drew only what it kept, may end (live.ts
  // `swapChatSnapshot`).
  const chatAnswered =
    clientSnapshot.chatAttached === true ||
    clientSnapshot.connection === "failed" ||
    (clientSnapshot.unavailable !== undefined && clientSnapshot.unavailable.reason !== "connecting");
  const chatAnsweredRef = useRef(chatAnswered);
  useLayoutEffect(() => {
    chatAnsweredRef.current = chatAnswered;
  });
  useEffect(() => {
    if (chatAnswered) chatSnapshotAnswered();
  }, [chatAnswered]);
  const paintCancels = useRef<Set<() => void>>(new Set());
  useEffect(() => {
    const cancels = paintCancels.current;
    return () => {
      for (const cancel of cancels) cancel();
      cancels.clear();
    };
  }, []);
  useEffect(() => {
    if (!showsWhatItIs || (!paintReported.current && !heightsSettled())) return;
    const settledNow = settledSession !== undefined && settledReported.current !== settledSession;
    const liveNow = liveSession !== undefined && liveReported.current !== liveSession;
    if (paintReported.current && !settledNow && !liveNow) return;
    const first = !paintReported.current;
    // A null lazy screen is a paint observation, not the screen's completed first report.
    // Native keeps its cover until the loaded screen's observation follows.
    paintReported.current = newTabPaintReady(newTab !== undefined, newTabChunkDrawn, hostErrorSaid);
    if (settledNow) settledReported.current = settledSession;
    if (liveNow) liveReported.current = liveSession;
    // The page drew what it is under the chat's snapshot (chatSnapshot/boot.ts): it takes over at
    // the next frame in one step.
    if (first) swapChatSnapshot(document, () => chatAnsweredRef.current);
    // A chat's first paint, unless its saved copy drew first: what moves from here is the launch's
    // settle, reported once (launchSettle.ts). Not a New Tab page's.
    if (first && newTab === undefined) watchLaunchSettle(callNative);
    // The person's first key into the composer from the same paint (launchInputEcho.ts).
    if (first && newTab === undefined) watchLaunchInputEcho(callNative);
    const cancelPaint = afterNextPaint(() => {
      paintCancels.current.delete(cancelPaint);
      if (typeof window === "undefined" || typeof document === "undefined") return;
      if (settledNow) document.documentElement.dataset.acpmuxSettledDrawn = "true";
      if (first && newTabNow.current === undefined) acpmuxPerf.markLaunch("rowsDrawn");
      if (settledNow) acpmuxPerf.markLaunch("settledDrawn");
      // Told beside the report: the flicker log's first-load record counts what moved after it apart
      // (firstLoadWatch.ts `seen`); what moved before was under the host's cover.
      if (first) performance.mark?.(PANE_PAINTED_MARK);
      // Ends the perf watch's page-load span, once per page (perfReporter.ts).
      if (first) acpmuxPerf.markLaunch("painted");
      // After a web swap's hand-off the document stays invisible until it is the chat it was
      // (swapHandoff.ts): the host's reload cover goes on this report, so the report waits for that.
      afterSwapRestored(() => {
        void callNative("pane.painted", {
          drewKeptTail,
          ...(newTab !== undefined ? { newTabDrawn: newTabChunkDrawn || hostErrorSaid } : {}),
          ...(settledNow ? { settled: true } : {}),
          ...(liveNow ? { live: true } : {}),
        }).catch(() => undefined);
      });
      if (!first) return;
      void loadHighlightedCode();
      void loadEditDiffHunks();
      // New Tab's screens are their own chunk (newtab/lazyNewTab.tsx): ready before the next Cmd-T.
      preloadNewTabWhenIdle();
    });
    paintCancels.current.add(cancelPaint);
  }, [
    showsWhatItIs,
    heightsSettled,
    drewKeptTail,
    settledSession,
    liveSession,
    newTab,
    newTabChunkDrawn,
    hostErrorSaid,
  ]);
  // While the chat shows, the page keeps its drawn copy for the next launch (chatSnapshot/live.ts),
  // written when it goes quiet and on hide. Only the shared page host keeps copies
  // (`chat.snapshot.put`); the legacy WebKit host lacks the op and would count each write as a touch.
  // Not while it shows a subagent or background tasks: the copy is the chat's, keyed by its session,
  // and the chat's next page would draw the subagent's view.
  const snapshotSession =
    showsWhatItIs &&
    newTab === undefined &&
    hostError === undefined &&
    shownSubagentId === undefined &&
    !ownBackgroundPane
      ? shownSessionId
      : undefined;
  useEffect(() => {
    if (!snapshotSession || !pageHostClient()) return;
    return watchChatSnapshot(snapshotSession, (params) => {
      // The chat's records go with its copy: a quit can end the page without `pagehide`, and the host's
      // tail was then the one kept when the chat was last left, which the relaunch's attach no longer
      // meets (Leo, 2026-11-08: "what you saw when you clicked the
      // restart button ... here's literally what you just had").
      directClient.current?.handOverCurrentTail();
      // The prompt as text, so the next launch's composer holds it from its first frame
      // (chatSnapshot/restoredDraft.ts) and copy and live composer are one size. A miss carries it too;
      // a forget carries nothing.
      const draft =
        "html" in params || "miss" in params ? snapshotDraft(composerHandle.current?.draft().text) : undefined;
      // A copy records whether the host had the chat on the row store, so the next first open starts
      // there (rows/chatSource.ts `rememberedOn`), not after its handshake.
      const rows = "html" in params && chatRowsState() === "on" ? { rows: "on" } : undefined;
      return callNative("chat.snapshot.put", {
        ...params,
        ...rows,
        ...(draft ? { draft } : {}),
      });
    });
  }, [snapshotSession]);
  const summary = snapshot.summary;
  const localCwd =
    summary && !summary.peer && !(summary.host && summary.hostKind !== "local") ? summary.cwd : undefined;
  /// The chat's folder on its own machine: the diff tab reads its repository there, so Changes
  /// opens for a Cloud or remote chat too.
  const chatCwd = summary?.cwd || undefined;
  // New Project's chat (newtab/newProject.ts) opens the first local page it serves beside it, once,
  // as Preview would; other chats wait for a click. Only a page the agent gave counts (a prompt's
  // is not served yet), read at the turn's end since a streaming one may be cut short
  // (`http://localhost:5` before `5173/`). Latest turn only, while the chat's folder still waits.
  const servedUrl = useMemo(() => {
    if (quick || snapshot.isWorking || !awaitsProjectPreview(localCwd)) return undefined;
    const rows = snapshot.rows;
    let user = rows.length - 1;
    while (user >= 0 && rows[user].kind !== "user") user -= 1;
    return turnServedUrl(rows.slice(user + 1));
  }, [snapshot.rows, snapshot.isWorking, localCwd, quick]);
  useEffect(() => {
    if (!servedUrl || !takeProjectPreview(localCwd)) return;
    void callNative("pane.action", {
      id: HEADER_ACTIONS.preview,
      url: servedUrl,
      mode: "open",
    }).catch(() => undefined);
  }, [servedUrl, localCwd]);
  // New side chat and `/side`: forked on this Mac or the chat's own machine (Cloud or SSH), in the
  // chat's folder there (sideChatRow.ts).
  const sidePlace = sideChatPlace({
    quick,
    localCwd,
    onMachine: snapshot.sideChatOnMachine,
  });
  // Stop reaches acpmux even while the pane reconnects (stopThroughReconnect.ts).
  const stopThroughReconnect = useStopThroughReconnect(snapshot, cancelTurn);
  const keptStopping = stopThroughReconnect.stopping;
  // A chat not listed yet (its machine wakes) shows prompts held under its recorded id. Not a waking
  // Cloud machine's: the transcript draws those (`withWakingPrompts`), so nothing stacks on the
  // composer (cmux#57136).
  const heldRowsAll =
    !snapshot.sessionId && snapshot.missingSession ? trustHeld.rowsIn(snapshot.missingSession) : trustHeld.rows;
  const heldRows = useMemo(() => heldRowsAll.filter((row) => !row.waking), [heldRowsAll]);
  /// Sends a trust-held prompt with its own ticket in the chat it was sent in: settles with the
  /// session acpmux took it in (a new chat's, once started) or rejects with its refusal, which is
  /// the hold's to handle (trustHeld.ts).
  const sendTrustHeldNow = useRef<(entry: TrustHeldPrompt, ticket: string | undefined) => Promise<string | undefined>>(
    () => Promise.resolve(undefined),
  );
  sendTrustHeld.current = async (entry) => {
    const ticket = await entry.ticket;
    // While reconnecting, the held prompt waits for the link; never handed back for it (offlineSends.ts).
    await untilLinked();
    // This render's send as the shown chat has it: the ticket may have come after another chat showed.
    return sendTrustHeldNow.current(entry, ticket);
  };
  sendTrustHeldNow.current = async (entry, ticket) => {
    // A prompt goes only in its own chat; with another shown it waits again.
    if (!sentInHeld(entry, snapshot.sessionId, trustHeldCwd)) throw movedOn();
    // Not connected: the prompt returns to the composer (the hold restores failures).
    // l10n-allow: never shown; the hold reads only that it failed.
    if (!window.cmuxAcpmuxActions?.["chat.send"]) throw new Error("not connected");
    const fromTrust: HeldSend = {
      promptId: entry.id,
      ...(ticket ? { ticket } : {}),
    };
    // A new chat's first held prompt starts it in the picked folder (as the composer's first send
    // does); later prompts follow into that session.
    let made = entry.chat;
    const startsChat = entry.chat === undefined;
    if (startsChat) {
      claimShellRuns.current = true;
      const pick = heldPick(snapshot);
      if (projectDraft && pick.harness) {
        // A held pick's deferred start waits for a prompt: it queues in the same turn, and the switch
        // owns the start's failure and trust (pane/firstSend.ts).
        void callNative<unknown>("chat.new", {
          cwd: projectDraft,
          peer: directClient.current?.newChatPeer(),
          ...pick,
        }).catch(() => undefined);
      } else if (projectDraft) {
        const started = await callNative<unknown>("chat.new", {
          cwd: projectDraft,
          peer: directClient.current?.newChatPeer(),
          ...pick,
        }).catch((error: unknown) => {
          if (isTrustRefusal(error)) trustAsk.refused(error, heldGoesAfterTrust);
          throw error;
        });
        // A cancelled start (another chat picked meanwhile) sends nothing; it waits again.
        if (typeof started !== "string" || !started) throw movedOn();
        made = started;
      }
    }
    // The session acpmux took it in, as the send reports it, never the chat shown by then (a new
    // chat's start without a folder makes its session inside the send). Unknown, it binds nothing:
    // the hold gives the rest back.
    let tookIn: string | undefined;
    let accept: (session: string | undefined) => void = () => undefined;
    const taken = new Promise<string | undefined>((resolve) => (accept = resolve));
    // The connection it goes on: if lost, the hold waits for its resend on a later one.
    const sentOn = directClient.current;
    const turn = callNative("chat.send", {
      text: entry.text,
      attachments: entry.attachments,
      accepted: (session?: string) => {
        tookIn = session ?? made;
        accept(tookIn);
      },
      fromTrust,
      // Goes only to its own chat: another selected meanwhile ends the send unsent.
      ...(made ? { expectedSessionId: made } : {}),
    });
    try {
      return await Promise.race([taken, turn.then(() => tookIn ?? made)]);
    } catch (error) {
      // Another chat showed first: unsent, ticket unspent, it waits again; a new chat's start that made
      // its session binds its backlog there.
      if (
        isStartCancelled(error) ||
        (error as { message?: unknown } | null)?.message === "agent_session.changed_during_send"
      )
        throw movedOn(startsChat ? made : undefined);
      if (lostPrompt(error) && error && typeof error === "object") trustHeldLostOn.set(error, sentOn);
      throw error;
    }
  };
  // Extension slash commands (`cmux.composer.command/1`), as the daemon lists them.
  const extensionCommands = useExtensionCommands();
  // Keeps the chat list across a reconnect: the new client's snapshots hold none until it reads one
  // (`listedSessions` unset), so the list went empty and back twice in a slow reattach, each redrawing
  // the composer (Leo, 2026-11-22: "idk if the
  // waiting for agent service nonsense has anything to do with it"). The same chat keeps its list.
  const heldList = useRef<{ sessionId: string; sessions: AcpmuxSnapshot["sessions"] } | undefined>(undefined);
  const listUnread =
    snapshot.sessions.length === 0 &&
    !snapshot.listedSessions &&
    snapshot.sessionId !== undefined &&
    heldList.current?.sessionId === snapshot.sessionId;
  const listShown = listUnread ? heldList.current!.sessions : snapshot.sessions;
  if (!listUnread)
    heldList.current = snapshot.sessionId ? { sessionId: snapshot.sessionId, sessions: snapshot.sessions } : undefined;
  // Computer use and browser use in the `/` and `$` menus (toolMentions.ts), beside skills.
  const toolCommands = useMemo(() => toolSlashCommands(t), [t]);
  // Commands merge once per change to what they read, so a record moving only rows keeps them
  // (every snapshot used to re-merge: mergedCommands 96 ms per replay window under load, goal
  // renderer-main-busy).
  const hasSummary = snapshot.summary !== undefined && snapshot.summary !== null;
  const composerCommands = useMemo(() => {
    const enabledCmuxActions = new Set<CmuxCommand["action"]>([
      "import",
      "model",
      "fast",
      "context",
      "plan",
      "resume",
      "login",
      "customize",
      "help",
    ]);
    if (hasSummary) {
      enabledCmuxActions.add("status");
      enabledCmuxActions.add("mcp");
    }
    // /rename is the header's Rename on a chat's own tab; Quick Chat's panel has no tab.
    if (snapshot.sessionId && !quick) enabledCmuxActions.add("rename");
    if (!quick) enabledCmuxActions.add("cd");
    // /side and /fork (one action, cmux#65863) list in every started chat: one that cannot fork now
    // says why when sent (cmuxCommandRefusal), not "No matching commands". A working chat forks as it
    // is (#38042).
    if (snapshot.sessionId) enabledCmuxActions.add("side");
    if (continueAvailable) enabledCmuxActions.add("continue");
    // Reserve /btw even with the kill switch off: it must never become a steer or queued prompt.
    if (snapshot.sessionId && !isSideSession && !quick) enabledCmuxActions.add("btw");
    return withToolCommands(
      withExtensionCommands(mergedCommands(snapshot.commands, enabledCmuxActions), extensionCommands),
      toolCommands,
    );
  }, [
    snapshot.commands,
    hasSummary,
    snapshot.sessionId,
    quick,
    continueAvailable,
    isSideSession,
    extensionCommands,
    toolCommands,
  ]);
  const composerSnapshot = useMemo(() => {
    const withCommands = {
      ...snapshot,
      ...(listShown !== snapshot.sessions && { sessions: listShown }),
      commands: composerCommands,
      ...(keptStopping && { stopping: true as const }),
      // Quick Composer's send never forks (no review to show), so its model menu holds no other
      // harness's pick (review of #37196: it drew the hold, then sent to this chat). Such a pick starts
      // a chat on it (ComposerPickers `switchHarness`, cmux#55750).
      ...(quick && { canHandoff: false }),
      // Cloud picked: the first send starts on a Cloud machine, which decides its mode.
      ...(cloudPicked && { startsOnCloud: true as const }),
      // Auto picked: Cloud's picker too (one pick for Cloud and Auto, apart from This Mac's), whichever
      // place Auto decides (model-picker-local-cloud-state).
      ...(!cloudPicked && autoPicked && { cloudPicker: true as const }),
      // Its permission mode pick, for the harness the chat starts on (cloudModePick.ts).
      ...(cloudPicked && cloudModePick !== undefined && { cloudStartMode: cloudModePick }),
    };
    // Prompts awaiting a new chat follow acpmux's queue, then the folder-trust holds (trustHeld.ts).
    // The first is the transcript's row (`withStartingPrompt`).
    const startingQueued = queuedStartingSends(shownStarting, snapshot.rows);
    if (startingQueued.length || heldRows.length)
      withCommands.queue = [...shownQueue, ...startingQueued.map(startingQueueEntry), ...heldRows];
    else if (shownQueue !== snapshot.queue) withCommands.queue = [...shownQueue];
    // While a Cloud start shows in place of the chat, the chip names the folder it copies (cmux#46023),
    // unless a folder was picked here since: the next send copies that pick.
    const withPick = withCloudStartPick(withCommands, cloudStartPickShown);
    return projectDraft !== undefined
      ? withDraftFolder(withPick, projectDraft)
      : withCloudStartFolder(withPick, cloudStartFolderShown);
  }, [
    snapshot,
    projectDraft,
    cloudStartFolderShown,
    cloudStartPickShown,
    composerCommands,
    shownStarting,
    shownQueue,
    heldRows,
    quick,
    keptStopping,
    cloudPicked,
    autoPicked,
    cloudModePick,
    listShown,
  ]);
  // What the composer draws from: the same object until something it shows changes
  // (composer/composerView.ts), so a tool call or row doesn't redraw it. While another machine is
  // picked, the model picker greys agents it lacks.
  const machineNote = machinePeer ? t("composer.peerHarnessMissingShort", { machine: machinePeer }) : "";
  const machineCatalog = useMemo(
    () => withMachineHarnesses(composerSnapshot.catalog, machineAgents, machineNote),
    [composerSnapshot.catalog, machineAgents, machineNote],
  );
  const composerOnMachine = useMemo(
    () =>
      machineCatalog === composerSnapshot.catalog ? composerSnapshot : { ...composerSnapshot, catalog: machineCatalog },
    [composerSnapshot, machineCatalog],
  );
  // acpmux's queue for the queued cards: the same list while the prompts are the same, so a
  // reattach re-reading the queue leaves the composer be.
  const composerTurnQueue = useSameValue(snapshot.queue);
  // The link's state reaches the composer only while it offers Resume, the one thing it draws.
  const composerDrawn = useComposerView(composerOnMachine, interruptedResumeOwner !== undefined);
  useEffect(() => {
    if (!snapshot.sessionId) return;
    setProjectDraft(undefined);
    setExtraFolderDraft(undefined);
  }, [snapshot.sessionId]);
  /// Where a new chat runs by default (runLocationDefault.ts): Cloud when the folder's newest chat
  /// went to Cloud, else this Mac. Only while Cloud is offered and until the person picks in this
  /// pane. Sandboxed or a picked Cloud never changes; a Cloud default reverts to this Mac when
  /// history no longer says Cloud or Cloud isn't offered. Settings' Start New Chats In
  /// (`agentPane.newChatsIn`) = Cloud forces Cloud (newChatRunLocation); This Mac in the picker
  /// still wins. Never in a tab on another machine (SSH, Cloud): the host refuses `cloud.startChat`
  /// there. A fresh connection has its origin before any summary.
  const onOtherMachine = remoteChat || snapshot.origin === "remote" || snapshot.origin === "peer";
  /// The person's last pick of where a new chat starts (lastNewChatPlace.ts), re-read per new chat:
  /// a pick on another workspace's page counts, including when a prewarmed spare is adopted without remounting.
  const lastPlace = useMemo(
    () => lastNewChatPlace(),
    // eslint-disable-next-line react-hooks/exhaustive-deps -- read again per new chat (spare adoption included), not per render
    [snapshot.sessionId, newTabGeneration, newTabAdoptions],
  );
  /// The folder the default reads: the chat's first, so a later pick never moves it between This Mac
  /// and Cloud (cmux#47677).
  const [defaultFolder, setDefaultFolder] = useState<{ chat: string; folder: string } | undefined>(undefined);
  const defaultFolderNow = defaultFolderFor(
    defaultFolder,
    `${snapshot.sessionId ?? ""}:${newTabGeneration}:${newTabAdoptions}`,
    composerSnapshot.summary?.cwd ?? newTab?.cwd,
  );
  if (defaultFolderNow !== defaultFolder) setDefaultFolder(defaultFolderNow);
  const folderHistory = useMemo(
    () =>
      !onOtherMachine ? folderRunLocation(defaultFolderNow?.folder, snapshot.sessions, snapshot.peerKinds) : undefined,
    [onOtherMachine, defaultFolderNow?.folder, snapshot.sessions, snapshot.peerKinds],
  );
  const folderRunDefault = useMemo(
    () =>
      sandboxOffered && !onOtherMachine
        ? newChatRunLocation(newChatsIn, folderHistory, pickedRunLocation(lastPlace))
        : undefined,
    [lastPlace, sandboxOffered, onOtherMachine, newChatsIn, folderHistory],
  );
  /// New Tab's machine by the last pick (cmux#46019) or folder peer history, while acpmux lists it.
  /// Settings' Start New Chats In = Cloud is read on its own: the folder default waits for the host's
  /// check. Never on another machine's page.
  const newTabStartMachine = onOtherMachine
    ? undefined
    : pickedStartMachine(
        lastPlace,
        newChatsIn === "cloud"
          ? "cloud"
          : (folderRunDefault ?? (runLocationPeer(folderHistory) ? folderHistory : undefined)),
        snapshot.peers,
        snapshot.peerConnected,
        snapshot.defaultMachine,
      );
  const newTabStartMachineFolder =
    !onOtherMachine && !lastPlace && newTabStartMachine && runLocationPeer(folderHistory) === newTabStartMachine
      ? defaultFolderNow?.folder
      : undefined;
  /// The chat the folder default last saw (its session, or the New Tab adoption).
  const defaultedChat = useRef<string | undefined>(undefined);
  useEffect(() => {
    const chat = `${snapshot.sessionId ?? ""}:${newTabGeneration}:${newTabAdoptions}`;
    if (defaultedChat.current !== chat) {
      defaultedChat.current = chat;
      // A new chat: Cloud carried over from the previous chat is only a default, which this folder's
      // history may undo.
      if (sandbox.mode === "cloud") {
        cloudByDefault.current = true;
        // Cloud carried over: the chip names Cloud's last pick, as a Cloud pick does (cmux#53226).
        if (!runModePicked.current && !snapshot.sessionId && !snapshot.summary?.sessionId)
          cloudFolderDefaultLatest.current();
      }
    }
    // A chat starting here (session not shown yet) keeps the mode it starts with.
    if (runModePicked.current || snapshot.sessionId || snapshot.summary?.sessionId || cloudStartPending.current) return;
    if (folderRunDefault === "cloud" && sandbox.mode === "persistent") {
      cloudByDefault.current = true;
      // The default names Cloud's last pick, as a Cloud pick does (cmux#53226).
      cloudFolderDefaultLatest.current();
      composerModeNow.current = "cloud";
      sandbox.setMode("cloud");
    } else if (folderRunDefault !== "cloud" && sandbox.mode === "cloud" && cloudByDefault.current) {
      cloudByDefault.current = false;
      if (localDraftBeforeCloud.current) {
        setProjectDraft(localDraftBeforeCloud.current.draft);
        localDraftBeforeCloud.current = undefined;
      }
      composerModeNow.current = "persistent";
      sandbox.setMode("persistent");
    }
  }, [
    folderRunDefault,
    snapshot.sessionId,
    snapshot.summary?.sessionId,
    newTabGeneration,
    newTabAdoptions,
    sandbox,
    sandbox.mode,
    cloudStartsEnded,
  ]);
  /// A fresh chat's first prompt went: the commands it ran join its session.
  const claimShellRuns = useRef(false);
  useEffect(() => {
    if (!snapshot.sessionId || !claimShellRuns.current) return;
    claimShellRuns.current = false;
    shellRuns.claim(snapshot.sessionId);
  }, [snapshot.sessionId, shellRuns]);
  const shellActions = useMemo<ShellActions>(
    () => ({
      stop: (id) => shellRuns.stop(id),
      // Typed, never run: the user presses Return in the terminal.
      openInTerminal: (run) =>
        void callNative("tab.open", {
          kind: "terminal",
          text: run.command,
          run: false,
          ...(run.cwd ? { cwd: run.cwd } : {}),
        }).catch(() => undefined),
    }),
    [shellRuns],
  );
  // New Worktree while the host makes it (a git worktree add can take seconds): a line says so;
  // a newer folder pick ends it.
  /// A worktree being made, for the chat (visit) it was asked in: another fresh chat shows nothing of it.
  /// `repo`: a GitHub repository's checkout (or clone) comes first, and the line names it.
  const [worktreeCreating, setWorktreeCreating] = useState<
    false | { sessionId?: string; visit?: string; repo?: string }
  >(false);
  const worktreeCreatingHere = Boolean(
    inThisVisit(worktreeCreating, snapshot.sessionId, visitNow) && freshChat && !snapshot.sessionId,
  );
  const cloningGitHub = worktreeCreatingHere && worktreeCreating ? worktreeCreating.repo : undefined;
  /// A folder picked on this Mac: the host takes it or asks first (startFolder.tsx); `use` runs only
  /// with a folder the host took. Only the latest pick's answer counts (quick picks can answer out of order).
  const folderPick = useRef(0);
  const shownSession = useRef(snapshot.sessionId);
  shownSession.current = snapshot.sessionId;
  /// Ends the pending folder request (host reply, question, or Use Home Folder answer) as
  /// cancelled. A newer request or worktree replaces it: its folder is never used and its sender
  /// settles rather than waiting forever (a New Tab send would stay "asking" and ignore Return).
  const dropFolderRequest = useRef<(() => void) | undefined>(undefined);

  const requestFolder = useCallback(
    (cwd: string, use: (folder: string) => void, cancel?: (refusal?: unknown) => void): Promise<void> => {
      dropFolderRequest.current?.();
      const pick = ++folderPick.current;
      // A request ends once: with the host's folder, or cancelled. Only its own end settles its sender.
      let ended = false;
      const end = () => {
        if (ended) return false;
        ended = true;
        if (dropFolderRequest.current === dropped) dropFolderRequest.current = undefined;
        return true;
      };
      // `refusal`: the host refused the path itself, which its sender reports; else cancelled.
      const dropped = (refusal?: unknown) => {
        if (end()) cancel?.(refusal);
      };
      const took = (folder: string) => {
        if (end()) use(folder);
      };
      dropFolderRequest.current = dropped;
      folderConfirmGeneration.current += 1;
      folderConfirmInFlight.current = false;
      setFolderConfirming(false);
      const sessionId = shownSession.current;
      const visit = trustVisit();
      setFolderAsk(undefined);
      setWorktreeCreating(false);
      // The pick lands only in the chat it was made in.
      const asked = { sessionId, ...visitOf(visit) };
      const stillHere = () => inThisVisit(asked, shownSession.current, trustVisit());
      return pickFolder(
        callNative,
        cwd,
        (folder) => {
          // A stale reply (newer pick, another chat) uses nothing and still ends this request.
          if (pick === folderPick.current && stillHere()) took(folder);
          else dropped();
        },
        (refusal) => (pick === folderPick.current && stillHere() ? dropped(refusal) : dropped()),
      ).then((ask) => {
        if (!ask) return;
        if (pick === folderPick.current && stillHere())
          setFolderAsk({
            ask,
            use: took,
            cancel: () => dropped(),
            sessionId,
            ...visitOf(visit),
          });
        else dropped();
      });
    },
    [trustVisit],
  );

  const freshRef = useRef(false);
  freshRef.current = freshChat && !snapshot.sessionId;
  /// No prompt sent yet, with or without a session opened (`freshChat`).
  const unstartedRef = useRef(false);
  unstartedRef.current = freshChat;
  /// The tab's own folder (a New Tab's, `~` in a fresh workspace): a terminal's folder, never a new
  /// chat's alone (newChatFolder). Synced after render, not written during it (React Doctor).
  const inheritedFolderRef = useSyncedRef(newTab?.cwd);
  /// Settles once the host answered; `refused` hears a path the host says is no folder, `accepted`
  /// the folder once it is this pane's pick (not a shown confirmation or a replaced reply).
  const chooseProject = useCallback(
    (cwd: string, peer?: string, refused?: () => void, accepted?: (folder: string) => void): Promise<void> => {
      folderChoice.current += 1;
      placePicked();
      folderContinuation.invalidate();
      continuationProjectGeneration.current += 1;
      pickedProject.current = undefined;
      dropDeferredGitHub();
      // A GitHub repository from a new Cloud chat's folder menu (githubRepos.ts, `github:owner/name`) is
      // no folder on this Mac: nothing for the host to check, and the Cloud start sends it as `cwd`. It
      // replaces a pending folder request, as a newer pick does.
      if (!peer && isCloneFolder(cwd)) {
        dropFolderRequest.current?.();
        folderPick.current += 1;
        // The ended request's question and any checkout under way go with it, as a deferred repository's do.
        folderConfirmGeneration.current += 1;
        folderConfirmInFlight.current = false;
        setFolderConfirming(false);
        setFolderAsk(undefined);
        setWorktreeCreating(false);
        // The person's pick: a Cloud start in it is Cloud's next default (newtab/startedProject.ts).
        pickedProject.current = cwd;
        // Also a chat whose local session already opened and is still empty (`emptyLocalChat`): on Cloud its
        // first Send starts in this repository, so the chip and the start take it. Before, the pick was dropped.
        if (cloneFolderPickKept(freshRef.current, unstartedRef.current, composerModeNow.current === "cloud"))
          setProjectDraft(cwd);
        accepted?.(cwd);
        return Promise.resolve();
      }
      // Another computer's folder is that computer's to check.
      if (peer) {
        rememberNewChatPlace({ kind: "machine", peer });
        // Its refusal (a folder that is no checkout there) is shown and holds Send (`startOnMachine`).
        startOnMachine(peer, cwd);
        return Promise.resolve();
      }
      // Fresh or started is read when the folder is used (an answer can come later). Until the host
      // answers, a Cloud send waits (`folderGranting`).
      const asked = requestFolder(
        cwd,
        (folder) => {
          setFolderGranting(0);
          pickedProject.current = folder;
          if (freshRef.current) setProjectDraft(folder);
          else void callNative("chat.new", { cwd: folder }).catch(() => undefined);
          accepted?.(folder);
        },
        // Only the host's refusal of the path is `refused`, not a request a newer one replaced.
        (refusal) => {
          setFolderGranting(0);
          if (refusal !== undefined) refused?.();
        },
      );
      // Set after requestFolder ended the pick it replaces; each pick has its own wait.
      setFolderGranting(++folderGrantSeq.current);
      return asked;
    },
    [folderContinuation, requestFolder, dropDeferredGitHub, placePicked, startOnMachine],
  );
  useLayoutEffect(() => {
    requestFolderLatest.current = requestFolder;
  });
  /// The folder another chat's `/cd --on cloud` handed this New Cloud Chat (commandPlace.ts): once
  /// ready, it opens in it like a folder pick, which checks and grants it.
  const [handedFolder, setHandedFolder] = useState<string>();
  useEffect(() => {
    if (!handedFolder || !handshaken) return;
    setHandedFolder(undefined);
    let refused = false;
    void chooseProject(handedFolder, undefined, () => {
      refused = true;
    }).then(() => {
      if (refused) notices.transient(translate("composer.cmuxCdNotFolder", { folder: handedFolder }));
    });
  }, [handedFolder, handshaken, chooseProject, notices]);
  /// New Worktree (cx-lyqio.2): the new chat starts in a worktree of its folder, or says why not.

  /// `cwd`: the folder the worktree was asked for (Retry asks again).
  /// `github`: the repo picked for this chat on this Mac (githubRepos.ts), asked again by Retry.
  /// `message`: the host's reason the clone failed.
  const [worktreeError, setWorktreeError] = useState<{
    cwd: string;
    sessionId?: string;
    visit?: string;
    github?: { repo: string; candidates: string[] };
    message?: string;
  }>();
  /// New Worktree, or a GitHub repo picked for a new chat on this Mac (`github`): clones this Mac's
  /// checkout if none, then makes the chat's worktree of it. Returns the checkout's `folderPick`.
  const startInWorktree = useCallback(
    (cwd: string, github?: { repo: string; candidates: string[] }): number => {
      // A newer folder pick wins over this worktree; the request it replaces ends as cancelled.
      folderChoice.current += 1;
      dropFolderRequest.current?.();
      const pick = ++folderPick.current;
      folderConfirmGeneration.current += 1;
      folderConfirmInFlight.current = false;
      setFolderConfirming(false);
      const sessionId = shownSession.current;
      const visit = trustVisit();
      // The machine the worktree is made on, as the click saw it.
      const remote = remoteRef.current;
      setFolderAsk(undefined);
      // The worktree lands only in the chat it was made for: a chat switched to meanwhile gets nothing.
      const asked = { sessionId, ...visitOf(visit) };
      const stillHere = () => inThisVisit(asked, shownSession.current, trustVisit());
      setWorktreeError(undefined);
      setWorktreeCreating(github ? { ...asked, repo: github.repo } : asked);
      const use = (folder: string) => {
        // The person's pick: a send there makes it the New Tab default (newtab/startedProject.ts).
        pickedProject.current = folder;
        // The repo Return checked out: its held prompt goes once this folder is the chat's.
        if (heldGitHubSend.current === pick) {
          setDeferredGitHub(undefined);
          setWorktreeCreating(false);
          setHeldGitHubFolder(folder);
        }
        // A chat that started meanwhile keeps its folder; the worktree gets its own new chat.
        if (freshRef.current) {
          setCheckedOutGitHub(github ? { cwd: folder, name: github.repo } : undefined);
          setProjectDraft(folder);
        } else void newChatInWorktree(callNative, folder, remote).catch(() => undefined);
      };
      void newWorktree(
        callNative,
        cwd,
        (folder) => {
          if (pick === folderPick.current && stillHere()) use(folder);
        },
        github,
      )
        .then(({ ask }) => {
          // The host asks about the worktree's folder first, shown like a picked folder's question.
          if (ask && pick === folderPick.current) setFolderAsk({ ask, use, sessionId, ...visitOf(visit) });
        })
        .catch((error: unknown) => {
          // The notice says it plainly with Retry; the host's words go to the log.
          console.warn("agent pane: New Worktree failed", error);
          // A clone failure says why (no access, offline, no free folder) in the host's words; other
          // refusals read as New Worktree's.
          const code = (error as { code?: unknown } | null)?.code;
          const cloneFailure = code === "github.clone_failed" || code === "github.clone_no_folder";
          const message = github && cloneFailure ? errorMessage(error).trim() || undefined : undefined;
          if (heldGitHubSend.current === pick) {
            heldGitHubSend.current = undefined;
            giveBackGitHubDraft();
          }
          if (pick === folderPick.current)
            setWorktreeError({
              cwd,
              ...asked,
              ...(github ? { github } : {}),
              ...(message ? { message } : {}),
            });
        })
        .finally(() => {
          if (pick === folderPick.current) setWorktreeCreating(false);
        });
      return pick;
    },
    [trustVisit, giveBackGitHubDraft],
  );
  // Return checked a GitHub repo out first (checkOutGitHubOnSend): the prompt goes once its folder is
  // the chat's, whether the draft's chat or the new chat the checkout started.
  useSendAfterCheckout(
    heldGitHubFolder !== undefined &&
      !cloningGitHub &&
      freshChat &&
      (snapshot.sessionId ? snapshot.summary?.cwd : projectDraft) === heldGitHubFolder,
    () => {
      heldGitHubSend.current = undefined;
      setHeldGitHubFolder(undefined);
      const held = heldGitHubDraftRef.current;
      const handle = composerHandle.current;
      if (!held || !handle) return void handle?.send();
      // The prompt already left the composer: it goes alone, and what was typed during the clone comes back after it.
      holdGitHubDraft(undefined);
      const typed = handle.take();
      handle.restore(held.text, held.attachments);
      startPromptSend.current = { typed, sent: false };
      setStartPromptSends((count) => count + 1);
    },
  );
  const automationPick = useRef<(cwd: string) => void>(undefined);
  automationPick.current = (cwd) => chooseProject(cwd);
  /// The composer for automation (automation.ts composeSend, runMode): its own Return and run row.
  const automationCompose = useRef<AutomationCompose>(undefined);
  automationCompose.current = {
    async send(text) {
      const handle = composerHandle.current;
      if (!handle) return undefined;
      handle.restore(text, []);
      // A field whose editor is still starting takes the text as state: let it render first.
      await new Promise((resolve) => setTimeout(resolve, 50));
      return composerHandle.current?.send();
    },
    runMode: () => sandbox.mode,
    setRunMode(mode) {
      // An empty local chat offers Cloud and This Mac, never Sandboxed (`emptyLocalChat`).
      const offered = sandboxOffered || (cloudOffered && mode !== "sandboxed");
      if (!offered && !sandboxPickedNotOffered && !cloudPickedNotOffered) return false;
      // An automation's mode applies to this chat only, not the next new chat's pick.
      applyRunMode(mode);
      return true;
    },
    cloudStart: () => cloudStart ?? null,
    // What holds Send now (a kept `compose_send` reports it): the sign-in notice's words, else a code.
    blocked: () =>
      authBlock ??
      (pendingFolder || confirmingHere
        ? "folder_question"
        : cloudSendHeld
          ? "cloud_start_out"
          : sandboxHoldsChat && !sandboxDraftMoved
            ? "sandbox_holds_chat"
            : undefined),
    runPlace: () => ({
      runMode: sandbox.mode ?? null,
      checked: sandbox.checked,
      freshChat,
      sessionId: snapshot.sessionId ?? null,
      summarySessionId: snapshot.summary?.sessionId ?? null,
      switchingPhase: snapshot.switching?.phase ?? null,
      selection: sessionSelection?.state ?? null,
      surface,
      offered: sandboxOffered,
      cloudPickedNotOffered,
      // The start card (state, code, key) and whether it draws: a Cloud v2 refusal's card is read here by tests.
      cloudStartCard: cloudStart ? `${cloudStart.state}:${cloudStart.code ?? ""}:${cloudStart.key}` : null,
      cloudStartShown,
    }),
  };
  const focusComposer = () => composerHandle.current?.focus();
  useEffect(() => {
    return paneSnapshotEffect({
      paneView,
      holdsForComputerUseSetupRef,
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
      cloudAsleep: cloudAsleepRef,
      runPendingAdoption,
      freshRef,
      inheritedFolderRef,
      modeForRef,
      setHandedFolder,
      automationPick,
      automationCompose,
      focusComposer,
    });
    // These are stable for the pane's life (state, provider client, a memoized bridge callback, and
    // the early New Tab flag and the pending pane draw, objects from useState initializers).
  }, [
    paneView,
    connectedClients,
    folderContinuation,
    harnessSwitch,
    readSendAgain,
    readInterruptedResume,
    newChatPrewarm,
    queryClient,
    toggleInspector,
    earlyNewTab,
    checkSharedPart,
    restartGate,
    sandbox,
    notices,
    quoteReply,
    inheritedFolderRef,
    pendingPaneDraw,
    chrome,
    setContinuing,
    setHarnessesOpen,
  ]);
  const registryChips = (window.cmuxAcpmuxRegistry as unknown as Record<string, unknown> | undefined)?.composerChips as
    | React.ComponentType<{ snapshot: AcpmuxSnapshot }>
    | undefined;
  const ComposerChips = registryChips ?? DefaultComposerChips;
  // The catalog comes through the query cache, which composerSnapshot carries.
  // A socket the pane is already retrying, or a failure it clears by itself (a rebooting machine),
  // is quiet in the header; the line above the composer says Reconnecting… (HostError.tsx).
  const header = paneHeader(composerSnapshot, t, {
    hostRecovering: !hostErrorShown || hostSelfRetrying(hostFailure, acpmuxRestartOffered),
  });
  // The pane header never says where the chat runs (Leo 2026-10-26); Session Info's Environment does.
  const handoffTargets = continueTargets(composerSnapshot.catalog, snapshot.summary?.harness, snapshot.summary?.family);
  const canContinue = continueAvailable;
  const ignoreFailure = (result: Promise<unknown>) => void result.catch(() => undefined);
  /// What a cmux-owned command's refusal rule reads (cmuxCommandRefusal), for the chat or New Tab.
  const commandState = (fresh: boolean) => ({
    summary: !fresh && !!snapshot.summary,
    sideFork: sideChatRefusal(snapshot, sidePlace, forkSeq),
    sideAvailable: !fresh && sidePlace !== undefined,
    tabForkable: !fresh && tabForkable,
    canContinue: !fresh && canContinue,
    sideSessions: opensSideSessions,
    session: !fresh && !!snapshot.sessionId,
    isSideSession,
    targets: fresh ? [] : handoffTargets,
    cwd: snapshot.summary?.cwd,
    newTab: fresh,
    inCloud: snapshot.summary?.hostKind === "cloud",
    cloudStart: !quick,
    // Before a chat starts there is no `hostKind`: the picked run mode says where it runs.
    // A started chat on another machine (its `peer`) would customize that machine's cmux.
    startsElsewhere: newChatRunsElsewhere({
      started: !fresh && !!snapshot.sessionId,
      peer: !!snapshot.summary?.peer,
      mode: sandbox.mode,
    }),
  });
  /// A started chat's `/side --on cloud` and `/cd --on cloud`: opens New Cloud Chat on the person's
  /// gesture, handing `start` to the new tab under a one-time token (commandPlace.ts); its first
  /// Send is its own Cloud start. A tab that did not open drops the hand-off.
  const openCloudChatWith = (start: { prompt?: string; cwd?: string }): Promise<unknown> => {
    // A Cloud chat has no Computer Use tools (#48541): `/side --on cloud @computer-use …` opens nothing;
    // the composer keeps the command with the reason (CMUX-682).
    if (start.prompt && holdsForComputerUseSetup(start.prompt, false, "cloud"))
      return Promise.reject(new CmuxCommandRefused(translate(computerUseHoldText("cloud").title)));
    const store = handoffStore();
    const handoff = handCloudStart(store, start, Date.now());
    return callNative("action.run", {
      id: "palette.newCloudChat",
      ...(handoff ? { handoff } : {}),
    }).catch((error: unknown) => {
      dropHandedCloudStart(store, handoff);
      throw error;
    });
  };
  /// A start the backend refused until the person agrees to shared-data mode (`cloud_inference_consent_needed`):
  /// the consent sheet asks in place of the Set up Cloud card. Agree records it (the sheet, on that press) and the
  /// kept prompt goes to a new Cloud chat (the refused chat's machine is gone); "Not now", or a mode this account is
  /// not offered, leaves the plain Set up Cloud card. Asked once per card; the card's Review button asks again.
  const consentCardKey = cloudV2ConsentCard(cloudStart) ? cloudStart.key : undefined;
  const consentAskedFor = useRef<string | undefined>(undefined);
  const consentAnswered = useEffectEvent((agreed: boolean) => {
    const start = readCloudStart();
    if (!cloudV2ConsentCard(start)) return;
    const summary = snapshotRef.current?.summary;
    const sessionId = snapshotRef.current?.sessionId;
    if (!agreed) {
      setCloudStart((current) => cloudV2ConsentDeclined(current, sessionId, summary?.family ?? "claude"));
      return;
    }
    setCloudStart((current) => cloudV2ConsentAgreed(current, sessionId));
    const cwd = isAgentHome(summary?.cwd) ? undefined : summary?.cwd;
    // The card (now Retry) stays when the new chat did not open: the Agree press may be spent by then.
    void openCloudChatWith({ prompt: start.task, ...(cwd ? { cwd } : {}) }).then(dismissCloudFailure, () => undefined);
  });
  useEffect(() => {
    if (!consentCardKey) return;
    cloudInference.setStartHandlers({
      onAgreed: () => consentAnswered(true),
      onClosed: () => consentAnswered(false),
      onUnavailable: () => consentAnswered(false),
    });
    if (consentAskedFor.current !== consentCardKey) {
      consentAskedFor.current = consentCardKey;
      void cloudInference.reviewForStart();
    }
    return () => cloudInference.setStartHandlers(undefined);
  }, [consentCardKey]);
  /// A start refused because a chat is already starting in this tab (`unavailable_now`): its prompt and
  /// folder go to a new Cloud chat, as the held send's refusal offers; the card closes, the composer keeps the prompt.
  const openNewCloudChatForStart = () => {
    const start = cloudStart;
    if (!start) return;
    const attempt = lastCloudAttempt.current;
    const cwd = attempt?.key === start.key ? attempt.request.cwd : undefined;
    dismissCloudFailure();
    void openCloudChatWith({
      prompt: start.task,
      ...(cwd ? { cwd } : {}),
    }).catch(() => undefined);
  };
  /// A harness's local command typed alone (localCommands.ts): its GUI answer, now, even mid-turn.
  /// False where the chat has nothing to show it in (Session Info off): it goes to the harness.
  const handleLocalCommand = (command: LocalCommand): boolean => {
    const { action } = command;
    if (action.kind === "changes") {
      if (quick) return false;
      openChangesTab.current();
      return true;
    }
    if (action.kind !== "section" || !sessionInfo.reveal) return false;
    sessionInfo.reveal(action.section);
    return true;
  };
  /// Shared by the chat composer and New Tab: cmux-owned slash commands never fall through to a
  /// harness prompt. A string is an inline refusal; the draft stays intact.
  const handleCmuxCommand = (
    command: CmuxCommand,
    typedArgs?: string,
    fresh?: boolean,
    attachments?: ComposerAttachment[],
    gesture?: SendGesture,
  ): CmuxCommandResult =>
    runCmuxCommand(
      {
        btwNotes,
        chooseProject,
        commandState,
        composerModePick,
        composerSnapshot,
        directClient,
        forkSeq,
        handoffTargets,
        healthHarness,
        healthLocal,
        ignoreFailure,
        openCloudChatWith,
        // /rename opens the tab's name editor like ⌘R and the header's Rename; Quick Chat has no tab.
        openRename: quick ? undefined : () => runHeaderAction(HEADER_ACTIONS.rename),
        openSummarySection,
        sessionAuth,
        sessionInfo,
        setContinuing,
        setStatusCardOpen,
        showAllChats,
        signIn,
        snapshot,
        t,
        turnRowsShown,
      },
      command,
      typedArgs,
      fresh,
      attachments,
      gesture,
    );
  // The header's tools and "..." menu run app actions on this chat's tab.
  // A quick action names its mode; the App toggles the split it opened (header/quickActions.ts).
  const runHeaderAction = (id: string, cwd?: string, mode?: QuickActionMode) => {
    // Changes offers the chat's latest turn as the diff tab's Last turn (local chat: `cwd`).
    const pair = id === HEADER_ACTIONS.changes && cwd ? latestTurnCheckpointPair(snapshot.rows) : undefined;
    const turn = pair ? { turn: { ...pair, show: false } } : {};
    ignoreFailure(
      callNative("pane.action", {
        id,
        ...(cwd ? { cwd } : {}),
        ...(mode ? { mode } : {}),
        ...turn,
      }),
    );
  };
  const runHeaderActionRef = useRef(runHeaderAction);
  runHeaderActionRef.current = runHeaderAction;
  // Continue After Error (palette, CLI, MCP) runs the failed last turn's own way on, like its card's
  // lead button and Return (conversation/errorRecovery.ts); else says why.
  const continueAfterErrorRef = useRef<() => void>(() => undefined);
  continueAfterErrorRef.current = () => {
    const failed = lastFailedTurn(transcriptRows);
    const recovery =
      failed &&
      errorRecovery(
        failed,
        failureRouteForTurn(turnActions.route, failed.harness, turnActions.harnessName),
        turnActions,
      );
    // A refusal (busy, nothing failed any more) says why, like the card's note.
    const notice = (text: string) => notices.transient(text);
    if (!recovery) notice(t("turn.nothingToContinue"));
    else
      void recovery.run().then(
        (note) => note && notice(t(note)),
        () => notice(t("retry.failed")),
      );
  };
  // The account's machine a Cloud chat runs on, for the menu's Pause and Resume; the account's
  // list is read when such a chat shows (and after each pick), never on a timer.
  // A Cloud v2 chat's machine is the one the bridge names (its id), never one guessed by name.
  const v2MachineId = isCloudV2Chat(summary) ? (summary?.cloudV2?.machineId ?? undefined) : undefined;
  const chatMachine = v2MachineId
    ? accountMachines.find((machine) => machine.id === v2MachineId)
    : chatCloudMachine(summary, accountMachines);
  // Leo, 2026-11-04: "as the user's selected cloud/is typing in it… that's when we can do an
  // optimistic resume". A keystroke in a Cloud chat whose machine reads paused wakes it with that
  // key's gesture (its scope credit; the sending Enter keeps its own), once per sleep.
  const wakeOnTyping = (text: string) => {
    // Every key in a Cloud draft, also in an empty chat whose local session already opened: `onNewChatDraft`
    // hears only a chat with no session, so such a draft never asked for its standby (CloudV2Prewarm throttles).
    cloudV2Prewarm.drafted(text, cloudV2DraftTarget.current);
    const chat = cloudTypingWakes({
      ...cloudWakeState,
      asleep: cloudAsleep || cloudRecovery.state === "paused" || chatMachine?.stage === "paused",
      woke: cloudTypeWoke.current,
    });
    if (!chat || cloudRecovery.state === "deleted" || snapshot.summary?.watching) return;
    cloudTypeWoke.current = chat;
    setCloudTypeWaking(true);
    cloudRecovery.resume();
  };
  const cloudChat = summary?.hostKind === "cloud";
  useEffect(() => {
    if (cloudChat) void refreshCloudMachines();
  }, [cloudChat, snapshot.sessionId]);
  // Cloud picked for a new chat: read the plan now (`cloudMachine.list` `plan`), so a Send without one
  // shows the pricing card at once instead of a start the platform refuses.
  useEffect(() => {
    if (cloudPicked) void refreshCloudMachines();
  }, [cloudPicked]);
  // Stop and Pause waits for the chat's turn to end before pausing (cloudMachineMenu.ts): its own
  // turn state, which a forced stop's cleared working indicator does not end.
  const stopWaiter = useMemo(createStopWaiter, []);
  useEffect(() => stopWaiter.changed(), [snapshot, stopWaiter]);
  // Edit CLAUDE.md refused by the app (a link out of the folder, not a file): the notice above the composer says why, with Retry; opening it clears the notice. Another chat or folder clears it on render 1.
  const [instructionsFailure, setInstructionsFailure] = useSessionScopedState<
    { cwd: string; failure: InstructionsFailure } | undefined
  >(`${snapshot.sessionId ?? ""}\0${localCwd ?? ""}`, undefined);
  // The shown chat's folder: an answer for a folder the pane has left changes nothing.
  const instructionsFolder = useRef<string | undefined>(undefined);
  instructionsFolder.current = localCwd;
  const openInstructions = useCallback(
    (cwd: string, name: string) => {
      void callNative("project.instructions", { cwd, name }).then(
        () => {
          if (instructionsFolder.current === cwd) setInstructionsFailure(undefined);
        },
        (error: unknown) => {
          if (instructionsFolder.current !== cwd) return;
          setInstructionsFailure({
            cwd,
            failure: {
              file: name,
              code: error instanceof NativeError ? error.code : undefined,
            },
          });
        },
      );
    },
    [setInstructionsFailure],
  );
  // A remote or cloud chat's folder is not on this Mac; its terminal opens in the pane's folder.
  chatIsLocal.current = localCwd !== undefined;
  // The header's state from the chat's tab (header/headerState.ts): read when a chat opens, then pushed
  // by the App on every change. Whether the side panes show ([+] New tab reads Hide tabs) also
  // follows the App's answer to the click.
  const {
    sideTabs,
    pullRequest: headerPullRequest,
    moves,
    moveReasons,
    moveTargets,
    lit: litSplits,
  } = useHeaderState();
  // The moves the chat's right-click menu offers now; the composer's picker offers the same.
  // cmux Cloud off by release flag: no Move to Cloud; Bring Back Local stays, so a chat already on Cloud can come home.
  const offloads = useMemo(
    () =>
      (["move", "bringBack"] as const).filter(
        (kind) => moves.includes(CONNECT_ACTIONS[kind]) && (cloudRelease || kind !== "move"),
      ),
    [moves, cloudRelease],
  );
  // Auto's arrival line, for the page it was decided on; its move only while the chat offers it.
  const autoArrivalShown =
    autoArrival?.page === newTabGeneration && (!autoArrival.session || autoArrival.session === snapshot.sessionId)
      ? autoArrival.landing
      : undefined;
  const autoArrivalMove =
    autoArrivalShown !== undefined &&
    autoArrivalShown !== "deciding" &&
    offloads.includes(landingMove(autoArrivalShown));
  const autoAddingMachine =
    snapshot.startupAdmission &&
    (snapshot.startupAdmission.sessionId === snapshot.sessionId || (newSession && !snapshot.sessionId))
      ? autoAddingMachineLine(snapshot.startupAdmission)
      : undefined;
  useEffect(() => {
    if (cloudRouteHostKind !== "cloud" || !snapshot.sessionId) return;
    const landing = takeCloudLanding(autoCloudStartKey);
    if (landing)
      setAutoArrival({
        page: newTabGeneration,
        session: snapshot.sessionId,
        landing,
      });
  }, [autoCloudStartKey, cloudRouteHostKind, newTabGeneration, snapshot.sessionId]);
  // Why each offered move would refuse now: the picker greys its row and says it.
  const offloadReasons = useMemo(() => offloadReasonsOf(offloads, moveReasons), [offloads, moveReasons]);
  const toggleSideTabs = () =>
    ignoreFailure(
      callNative<{ shown?: boolean }>("pane.action", { id: "sideTabs" }).then((result) =>
        setHeaderState({ sideTabs: result?.shown === true }, paneView),
      ),
    );
  const archived = snapshot.sessions.some((session) => session.sessionId === snapshot.sessionId && session.archived);
  // Archive and Mark as Unread are acpmux requests on the pane's own connection (cx-jlzsf); only
  // closing an archived chat's tab is the host's (a tab is the window's).
  const openClient = async () => {
    const client = directClient.current;
    if (!client) throw new Error(translate("error.notOpen"));
    return client;
  };
  const archiveChat = async (archived: boolean) => {
    const client = await openClient();
    // The chat archived is the client's own (direct.ts `archive`), not a rendered id: completion binds
    // to that chat even if a snapshot hold still showed it after a switch.
    const sessionId = await client.archive(archived);
    // Quick Chat's panel has no tab to close.
    if (!archived || quick || directClient.current !== client) return;
    // Archiving hides the chat, so the client may already have left it for its fallback: that is this
    // archive's own completion. A chat selected while the archive was out keeps the tab
    // (header/archiveClose.ts).
    if (archiveClosesTab(client, sessionId)) await callNative("pane.action", { id: "closeTab" });
  };
  const deleteChat = async () => {
    const target = deleteConfirmSession;
    const client = directClient.current;
    if (!target || target !== snapshot.sessionId || !client || client.selectedSession !== target) return;
    deleteInFlight.current = {
      target,
      client,
      harness: snapshot.summary?.harness,
    };
    await client.purge(target);
    // The purge can resolve after the dialog closed or the pane selected another chat; never close the
    // new tab for the old chat's completion. A purge clears the client's selected session in its own
    // notification: that completion closes. A navigation selects another session and wins.
    if (
      deleteInFlight.current?.target !== target ||
      deleteInFlight.current.client !== client ||
      directClient.current !== client ||
      !deleteClosesTab(client, target)
    )
      return;
    deleteInFlight.current = undefined;
    setDeleteConfirmOpen(false);
    setDeleteConfirmSession(undefined);
    if (!quick) await callNative("pane.action", { id: "closeTab" });
  };
  const requestDelete = () => {
    if (!snapshot.sessionId) return;
    setDeleteConfirmSession(snapshot.sessionId);
    setDeleteConfirmOpen(true);
  };
  useEffect(() => {
    if (deleteConfirmSession && snapshot.sessionId && deleteConfirmSession !== snapshot.sessionId) {
      setDeleteConfirmSession(undefined);
      setDeleteConfirmOpen(false);
      deleteInFlight.current = undefined;
    }
    if (
      deleteInFlight.current?.harness &&
      snapshot.summary?.harness &&
      deleteInFlight.current.harness !== snapshot.summary.harness
    ) {
      deleteInFlight.current = undefined;
    }
    if (deleteInFlight.current && snapshot.sessionId === undefined && !directClient.current?.purgeInFlight) {
      deleteInFlight.current = undefined;
    }
  }, [deleteConfirmSession, snapshot.sessionId, snapshot.summary?.harness]);
  const archive = archiveRow(
    {
      sessionId: snapshot.sessionId,
      archived,
      local: localCwd !== undefined,
      settled: findSession(snapshot.sessions, snapshot.sessionId)?.settled !== undefined,
    },
    (archived) => ignoreFailure(archiveChat(archived)),
    t,
  );
  archiveChatRef.current = archive && !archived ? archive.onSelect : undefined;
  const markUnread = markUnreadRow(
    {
      sessionId: snapshot.sessionId,
      archived,
      local: localCwd !== undefined,
      unread: snapshot.sessions.some((session) => session.sessionId === snapshot.sessionId && session.unread === true),
    },
    () => ignoreFailure(openClient().then((client) => client.markUnread())),
    t,
  );
  // The session's own avatar (cards and sender chip draw it): Set Chat Avatar… draws it; the menu
  // offers Remove Chat Avatar with one.
  const avatarSrc = useAgentAvatar(snapshot.sessionId);
  const avatar = avatarRows(
    { sessionId: snapshot.sessionId, avatar: avatarSrc },
    {
      set: () => snapshot.sessionId && ignoreFailure(setAgentAvatar(snapshot.sessionId)),
      remove: () => snapshot.sessionId && ignoreFailure(removeAgentAvatar(snapshot.sessionId)),
    },
    t,
  );
  useEffect(() => {
    const run = (event: Event) => {
      const name = (event as CustomEvent<unknown>).detail;
      const parsed = parseMenuCommand(name);
      if (!parsed || !isCurrentMenuCommand(name, snapshotRef.current?.sessionId)) return;
      const { action, sessionId } = parsed;
      // A command queued for a previous chat must never act on the page now shown.
      if (!sessionId || snapshotRef.current?.sessionId !== sessionId) return;
      switch (action) {
        case "toggleDisplaySettings": {
          const anchor = Array.from(document.querySelectorAll<HTMLElement>(".acpmux-header-tools button")).find(
            (button) => button.getAttribute("aria-label") === t("chatMenu.open"),
          );
          setDisplayAnchor(anchor ?? document.querySelector<HTMLElement>(".acpmux-header-tools"));
          break;
        }
        case "replayConversation":
          // Replay is experiment-gated; a palette row cannot bypass that.
          if (experimentArm(sessionReplay) === "on") setReplaying(sessionId);
          break;
        case "editInstructions":
          instructionsRow(
            { cwd: localCwd, family: summary?.family || summary?.harness },
            openInstructions,
            t,
          )?.onSelect?.();
          break;
        case "addProjectFiles":
          projectFilesRow(
            { cwd: localCwd, family: summary?.family || summary?.harness },
            (cwd, name) => ignoreFailure(callNative("project.addFiles", { cwd, name })),
            t,
          )?.onSelect?.();
          break;
        case "floatingChat":
          runHeaderActionRef.current(HEADER_ACTIONS.floatingChat);
          break;
        case "toggleMinimap":
          setMinimapVisible((visible) => !visible);
          break;
        case "continueAfterError":
          continueAfterErrorRef.current();
          break;
      }
    };
    window.addEventListener("cmux-acpmux-menu-command", run);
    return () => window.removeEventListener("cmux-acpmux-menu-command", run);
  }, [localCwd, openInstructions, setMinimapVisible, summary?.family, summary?.harness, t]);
  // `pair`: also ask whether a terminal runs this chat ("..." offers Switch to terminal): the App walks
  // every machine's agents, so only chat load and menu opening ask, never a hover.
  const readTabState = (pair = false) =>
    callNative("pane.tabState", pair ? { terminalSwitch: true } : undefined).then(setHeaderState);
  const refreshTabState = () => void readTabState().catch(() => undefined);
  // A Cloud v2 chat shown without the bridge's word of its machine (opened from the list, a second pane, a page
  // reload: none heard the live updates) reads it from the chat's journal as it is shown, so Terminal and Browser
  // have their machine by the time they are clicked: a click that had to ask first opened nothing.
  const v2Shown = isCloudV2Chat(snapshot.summary) ? snapshot.sessionId : undefined;
  const v2Known = Boolean(snapshot.summary?.cloudV2?.terminal && snapshot.summary?.cloudV2?.browser);
  const v2Working = snapshot.isWorking;
  useEffect(() => {
    if (!v2Shown || v2Known) return;
    let live = true;
    const ask = () => void directClient.current?.cloudV2Recall().catch(() => undefined);
    ask();
    // The route of a machine still starting comes a little later.
    let left = 8;
    const stop = startVisibleInterval(
      () => {
        if (!live || left-- <= 0) return false;
        ask();
      },
      4000,
      { runOnResume: false },
    );
    return () => {
      live = false;
      stop();
    };
  }, [v2Shown, v2Known, v2Working]);
  // Terminal and Browser change what is beside the chat: [+] follows once the split lands.
  const runSplitAction = (
    id: string,
    cwd: string | undefined,
    mode: QuickActionMode,
    recalled?: CloudV2Meta,
    url?: string,
  ) => {
    // A Cloud v2 chat's terminal is its machine's shell (cloudV2.ts): the bridge names the command that opens it,
    // and it runs in a terminal tab here. A split in this Mac's folder would be a shell on the wrong computer.
    // A v2 chat this page heard nothing of yet (opened from the list, or in a second pane) asks the chat's journal
    // for the bridge's last word first (direct.ts cloudV2Recall), then runs the action again with it.
    const v2Lacks =
      isCloudV2Chat(snapshot.summary) &&
      ((id === HEADER_ACTIONS.terminal && !cloudV2Terminal(snapshot.summary)) ||
        (id === HEADER_ACTIONS.browser && typeof cloudV2BrowserOpen(snapshot.summary, cloudV2Label) !== "object"));
    if (v2Lacks && !recalled && directClient.current) {
      const client = directClient.current;
      const sessionId = snapshot.sessionId;
      if (!sessionId || client.selectedSession !== sessionId) return;
      void client
        .cloudV2Recall()
        .catch(() => undefined)
        .then((meta) => {
          // The chat may have changed while its journal was read. As at the original press, both
          // the client and the rendered commands must still name this chat, even for a missing route.
          if (
            directClient.current !== client ||
            client.selectedSession !== sessionId ||
            paletteCommands.current.sessionId !== sessionId
          )
            return;
          runSplitAction(id, cwd, mode, meta ?? {}, url);
        });
      return;
    }
    const v2Summary =
      recalled && snapshot.summary
        ? {
            ...snapshot.summary,
            cloudV2: { ...snapshot.summary.cloudV2, ...recalled },
          }
        : snapshot.summary;
    // For a terminal, `url` is the command it runs first (the App's `cloudTool:terminal|<session>|<command>`).
    if (isCloudV2Chat(v2Summary) && (id === HEADER_ACTIONS.terminal || id === HEADER_ACTIONS.browser)) {
      const tool = id === HEADER_ACTIONS.terminal ? "terminal" : "browser";
      if (!openCloudTool(v2Summary, tool, url)) return;
    } else {
      runHeaderAction(id, cwd, mode);
    }
    window.setTimeout(refreshTabState, 400);
  };
  // Changes opens the folder's diff tab beside the chat. Outside a repository that tab has no diff, and
  // the app's fallback was the palette's folder picker (Leo, 2026-10-28: "All it does
  // is open up the command palette, and it doesn't open up the diff viewer on the right side"), so it
  // opens the last turn's changes in that tab, like the edited-files card; only where no tab can
  // open does it toggle the page's changes view.
  const toggleChanges = (mode: QuickActionMode) => {
    void headerChangesInPlace(chatCwd, litSplits.includes(HEADER_ACTIONS.changes), readFolderStatus).then((inPlace) => {
      if (!inPlace) return runSplitAction(HEADER_ACTIONS.changes, chatCwd, mode);
      const turn = cardEdit.turn;
      if (turn) void diffBeside.current(turn.rowId, undefined, mode).catch(() => false);
    });
  };
  openChangesTab.current = () => toggleChanges("open");
  const togglePreview = (url: string | undefined) => {
    ignoreFailure(
      callNative("pane.action", {
        id: HEADER_ACTIONS.preview,
        ...(url ? { url } : {}),
        mode: "toggle",
      }),
    );
    window.setTimeout(refreshTabState, 400);
  };
  // The header toggles the native palette runs (AgentPaneView+Commands.swift), each only where the
  // header offers it: Quick Chat has no side tabs, a peer chat's folder is on no machine here, Preview
  // needs the chat's page or its opened preview. The App greys out the rest.
  const commands: Record<string, () => void> = {};
  if (!quick) commands.toggleSideTabs = toggleSideTabs;
  const filesAt = filesFolder(snapshot.summary); // a Cloud chat's Files reads its machine's tree (cmux#55413)
  if (!quick && filesAt) commands.toggleFiles = () => runSplitAction(HEADER_ACTIONS.files, filesAt, "toggle");
  if (!quick && (previewUrl || litSplits.includes(HEADER_ACTIONS.preview)))
    commands.togglePreview = () => togglePreview(previewUrl);
  // Ctrl-B's move, while something can move; queueing's toggle, like a queued row's right-click menu.
  // The bridge runs these only while the client and this render still show the palette's chat
  // (`header:` above), so chat A's row never moves B's work or opens B's Session Info.
  if (!quick && (foreground.length > 0 || foregroundAgent)) commands.runInBackground = runInBackground;
  commands.toggleQueueing = () => setQueueing(!queueingOn());
  // A v2 chat's Terminal and Browser are its machine's: the App sends its own opens from this chat here
  // (cloudV2.ts CLOUD_V2_TOOL_COMMANDS), and they open as the header's buttons do.
  if (!quick && isCloudV2Chat(snapshot.summary)) {
    // `run`: the command a New Tab page's Run in Terminal typed, for the machine's shell.
    commands[CLOUD_V2_TOOL_COMMANDS.terminal] = (run?: string) =>
      runSplitAction(HEADER_ACTIONS.terminal, undefined, "open", undefined, run);
    commands[CLOUD_V2_TOOL_COMMANDS.browser] = (url?: string) =>
      runSplitAction(HEADER_ACTIONS.browser, undefined, "open", undefined, url);
  }
  // Session Info opened at a section lists the rows for the view on screen: a subagent's view lists
  // its own subagents, processes and transcript work (session-info/subagentScope.ts); the chat's view
  // its own plus the chat's workflows and started chats.
  const revealSection = sessionInfo.reveal;
  const listedAgents = sessionInfoSubagent
    ? sessionInfoSubagent.agents.length
    : trayAgents.length + childSessions.length;
  if (revealSection && listedAgents > 0) commands.showSubagents = () => revealSection("subagents");
  if (revealSection && backgroundRows > 0) commands.showBackgroundTasks = () => revealSection("tasks");
  // Command-J G (agentPane.openLastTurnChanges): the last file-editing turn's diff beside the chat,
  // as that turn's edited-files card's View changes opens it, wherever the card has scrolled.
  const lastEditedTurn = cardEdit.turn;
  if (!quick && lastEditedTurn)
    commands.openLastTurnChanges = () =>
      void diffBeside.current(lastEditedTurn.rowId, undefined, "open").catch(() => false);
  paletteCommands.current = { sessionId: snapshot.sessionId ?? "", commands };
  const commandNames = Object.keys(commands).sort().join(" ");
  // Again for every client: the host's handshake (a reconnect's too) forgets the list, and a new
  // client follows its handshake (connectHost).
  useEffect(() => {
    const available = commandNames ? commandNames.split(" ") : [];
    void callNative("pane.commandAvailability", { commands: available }).catch(() => undefined);
  }, [commandNames, snapshot.sessionId, clientEpoch]);
  diffBeside.current = async (rowId, path, mode = "open") => {
    // Quick Chat's panel has no pane beside it: the chat moves to a main-window tab (Open in Window),
    // where View changes opens its diff on the right. A remote or Cloud chat's folder is read on its
    // machine: the session host answers git.status and the diff tab reads that machine (#25696).
    if (quick) {
      if (snapshot.sessionId) postOpenInWindow(snapshot.sessionId);
      return Boolean(snapshot.sessionId);
    }
    if (!chatCwd) return false;
    const rows = turnRowsRef.current;
    // The folder's diff is its repository's: a folder outside one, or a file the turn wrote outside it,
    // opens the tab on the turn's own patch (turnChanges/viewChanges.ts). A remote or Cloud chat's turn
    // always opens as its own patch, from the same checkpoint-or-edits choice the page's view made
    // (a missing, partial or pruned checkpoint falls back to the tool calls' edits), so the tab never
    // shows less than the page.
    const root = localCwd ? await repositoryRoot(chatCwd, readFolderStatus) : undefined;
    let target: Record<string, unknown>;
    if (root && viewChangesBeside(rows, rowId, root)) {
      // The tab opens on the turn (its Last turn) at the row's file; a turn with no checkpoint pair
      // opens the folder's diff.
      const turn = viewChangesTurn(rows, rowId, path, root, chatCwd);
      target = turn ? { turn } : {};
    } else {
      // The turn's checkpoint diff plus its edits outside the repository, as the page's view shows a
      // mixed turn, so a repository change no tool call made still shows.
      const files = await viewChangesFiles(rows, rowId, checkpointDiff);
      const patch = viewChangesPatch(rows, rowId, path, chatCwd, files);
      if (!patch) return false;
      target = { patch };
    }
    const reply = await callNative<{ ran?: boolean } | null>("pane.action", {
      id: HEADER_ACTIONS.changes,
      cwd: chatCwd,
      mode,
      ...target,
    });
    window.setTimeout(refreshTabState, 400);
    return reply?.ran === true;
  };
  // The label starts from the chat's layout; Quick Chat has no tab to read.
  useEffect(() => {
    if (!quick) void readTabState(true).catch(() => undefined);
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- reread per chat, not per render
  }, [quick, snapshot.sessionId]);
  // A turn's end asks the App for the chat's pull request again (cx-ncc.77.1): the agent may have
  // created or pushed to it. Which ends count: `turnEndedBetween`.
  const wasWorking = useRef({
    session: snapshot.sessionId,
    working: snapshot.isWorking,
    turnsEnded: snapshot.turnsEnded,
  });
  useEffect(() => {
    const next = {
      session: snapshot.sessionId,
      working: snapshot.isWorking,
      turnsEnded: snapshot.turnsEnded,
    };
    const ended = turnEndedBetween(wasWorking.current, next);
    wasWorking.current = next;
    if (ended && !quick)
      void callNative("pane.tabState", { refresh: true })
        .then(setHeaderState)
        .catch(() => undefined);
  }, [snapshot.sessionId, snapshot.isWorking, snapshot.turnsEnded, quick]);
  const finishTurnSummary = useMemo(() => newestTurnSummary(snapshot.rows), [snapshot.rows]);
  // A long turn's end, green checks and a merge: the short "done" state and sound (finish/).
  useFinishMoments({
    session: snapshot.sessionId,
    working: snapshot.isWorking,
    turnStartedAtMs: snapshot.turnStartedAtMs,
    clockOffsetMs: snapshot.clockOffsetMs,
    stopping: snapshot.stopping === true,
    pullRequest: headerPullRequest,
    turnSummary: finishTurnSummary,
  });
  // A floating chat panel that held this chat before page load (a tab moved there, a reload) says so
  // once; later changes are pushed, and a per-chat reread could land after a newer push.
  useEffect(() => {
    if (quick)
      void callNative("quick.floatingState")
        .then(setFloatingState)
        .catch(() => undefined);
  }, [quick]);
  // Needs you (needsYou/): the header's badge and list, and the transcript's Needs your input pill.
  const sideSession = async (sessionId: string, question: string) => {
    const client = directClient.current;
    if (!client) throw new Error(translate("needsYou.askFailed"));
    await postNative("chat.sideChat", {
      sessionId: await client.btw(question, sessionId),
    });
  };
  askAboutChat.current = sideSession;
  const needsYou = useNeedsYou({ snapshot, callNative, sideSession });
  // Steer queue (steerQueue/): ⌘⇧J or the chat menu opens it over the chat. Each step opens its chat
  // first, so it goes through the same send, Stop and fork as the chat's own composer and menu.
  // The agent status island (statusIsland/, experiment `agent-status-island`, off by default): a
  // floating pill that morphs into the card of the agent needing the person; its answers use Needs
  // you's actions and it replaces nothing.
  const statusIsland = useStatusIsland(!quick && experimentArm(statusIslandExperiment) === "on", snapshot);
  const steerQueueOn = !quick && experimentArm(steerQueueExperiment) === "on";
  useEffect(() => {
    if (!steerQueueOn) return;
    const onKey = (event: KeyboardEvent) => {
      if (!isSteerQueueToggleKey(event)) return;
      event.preventDefault();
      setSteering((open) => !open);
    };
    // ui-allow: the Steer queue's opening key, page-wide while its experiment is on.
    document.addEventListener("keydown", onKey, true);
    return () => document.removeEventListener("keydown", onKey, true);
  }, [steerQueueOn]);
  useEffect(() => {
    if (!steering) return;
    setSteerLog(readSteerLog());
    setSteerNow(Date.now());
    // Ages tick while the queue is open and visible, and only then.
    return startVisibleInterval(() => setSteerNow(Date.now()), 30_000);
  }, [steering]);
  // Kept as the list changes (sessionReaders.ts): a chat's change moves only that chat.
  const steerReader = useRef<SteerQueueReader | null>(null);
  const steerItems = useMemo(
    () =>
      steering
        ? (steerReader.current ??= new SteerQueueReader()).read({
            sessions: snapshot.sessions,
            now: steerNow || Date.now(),
            log: steerLog,
          })
        : [],
    [steering, snapshot.sessions, steerNow, steerLog],
  );
  // Other chats that only ran on (times, latest words) leave the pane undrawn (otherChatsLive.ts).
  // Hover and sub-session cards read the newest list from their stores. The pane draws it only when
  // it shows those fields (open Steer queue, picker's "last worked" order, empty chat, Quick Composer's Chief dock).
  const otherChatsLive = useRef<(sessions: readonly AcpmuxSessionEntry[]) => boolean>(() => true);
  otherChatsLive.current = (sessions) => {
    hoverStore.current!.set(sessions);
    subsessionStore.current!.set(sessions);
    return (
      steering ||
      !snapshot.sessionId ||
      snapshot.rows.length === 0 ||
      (quick && experimentArm(chiefDock) === "on") ||
      workedProfiles(sessions).join("\n") !== workedProfiles(snapshot.sessions).join("\n")
    );
  };
  useEffect(() => {
    const client = directClient.current;
    client?.onOtherChatsLive((sessions) => otherChatsLive.current(sessions));
    return () => client?.onOtherChatsLive(undefined);
  }, [clientEpoch]);
  const steerActions = useMemo<SteerActions>(() => {
    // Opens the chat and waits until it is drawn: Stop and Fork act on the drawn chat, which
    // during a switch's hold is still the previous one.
    const openChat = async (sessionId: string) => {
      if (directClient.current?.selectedSession !== sessionId) await callNative("chat.select", { sessionId });
      if (!(await directClient.current?.shownAndAttached(sessionId)))
        throw new Error(translate("steerQueue.state.failed"));
    };
    // Settles once acpmux took the prompt, as a composer send does (sendWhenTaken).
    const sendTo = (sessionId: string, text: string, steer: boolean) =>
      new Promise<void>((resolve, reject) => {
        callNative("chat.send", {
          text,
          attachments: [],
          steer,
          expectedSessionId: sessionId,
          accepted: () => resolve(),
        }).then(
          () => resolve(),
          // A prompt held by the folder's trust counts as taken: it goes once trusted.
          (error: unknown) => (heldRefusal(error) ? resolve() : reject(error)),
        );
      });
    return {
      steer: async (item, text) => {
        await openChat(item.sessionId);
        await sendTo(item.sessionId, text, item.running);
      },
      // Stop, then the line as the next prompt: acpmux runs it once the stopped turn ends.
      redirect: async (item, text) => {
        await openChat(item.sessionId);
        await callNative("chat.cancel");
        await sendTo(item.sessionId, text, false);
      },
      stop: async (item) => {
        await openChat(item.sessionId);
        await callNative("chat.cancel");
      },
      // A fork the chat refuses (nothing to fork yet) answers nothing; its own toast says why.
      fork: async (item) => {
        await openChat(item.sessionId);
        if ((await callNative("chat.forkTo", {})) === undefined) throw new Error(translate("steerQueue.state.failed"));
      },
      // The queue closes once the chat is drawn; a line typed for it goes into its composer ahead of
      // existing text. A refused switch keeps the queue and the line.
      open: async (item, draft) => {
        await openChat(item.sessionId);
        setSteering(false);
        if (draft) composerHandle.current?.prefill(`${draft} `);
      },
    };
  }, []);
  const lastForkSeq = latestForkSeq(snapshot.rows);
  const sideChat = sideChatRow(
    // Quick Chat's panel is not a tab: no split to open beside it (no `sidePlace`).
    {
      canFork:
        sidePlace === "machine" ? !snapshot.isWorking && sideChatRefusal(snapshot, sidePlace) === undefined : forkable,
      throughSeq: lastForkSeq,
      place: sidePlace,
    },
    (throughSeq) => ignoreFailure(callNative("chat.side", { throughSeq })),
    t,
  );
  opensSideChat.current = sideChat !== undefined;
  // Sources' +: the host's panel picks local files and folders; the composer holds them as
  // resource_link blocks for the next prompt (the agent reads them in place).
  const attachLinks = async () => {
    for (const item of linkItems(await callNative("chat.attach.choose")))
      composerHandle.current?.attach(linkAttachment(item.path, item.folder));
    composerHandle.current?.focus();
  };
  // New terminal/browser (chat menu, summary panel): a new one beside the chat on every click,
  // whatever the header's Terminal and Browser buttons do.
  const newTerminal = () => runSplitAction(HEADER_ACTIONS.terminal, localCwd, "open");
  const newBrowser = () => runSplitAction(HEADER_ACTIONS.browser, undefined, "open");
  const chatMenu = (): ChatMenuItem[] =>
    chatMenuItems({
      paneView,
      accessGrants,
      archive,
      avatar,
      canContinue,
      chatMachine,
      checkpointLabels,
      checkpoints,
      directClient,
      forkable,
      handoffLabels,
      handoffTargets,
      ignoreFailure,
      inspectorOpener,
      lastForkSeq,
      localCwd,
      markUnread,
      moveChatToMachine,
      moveTargets,
      moves,
      newBrowser,
      newTerminal,
      notices,
      offloadChat,
      onOtherMachine,
      openBackgroundPanel,
      openInstructions,
      quick,
      readSendAgain,
      requestDelete,
      runHeaderAction,
      saveDocumentNatively,
      setDisplayAnchor,
      setReplaying,
      setShareOpen,
      setSteering,
      sideChat,
      snapshot,
      stopWaiter,
      summary,
      t,
      toggleInspector,
      turnActions,
    });
  // Double-clicking the plain title renames, as ⌘R does; Quick Chat's panel is not a tab.
  const renameFromTitle = quick ? undefined : held("title.rename", () => runHeaderAction(HEADER_ACTIONS.rename));
  // Before the handshake the New Tab frame shows (cx-0rpl.10), unless the host failed: then the
  // chat view's error card with Retry shows.
  const showNewTab = shouldShowNewTab({
    hasNewTab: newTab !== undefined,
    // The tab's Sandboxed result shows in the chat view (SandboxRunView), as does a draft a Sandboxed
    // refusal moved from the New Tab page to the composer (going back would remount the page without it).
    // An unreadable host leaves the page and its draft alone: Sandboxed isn't offered until a read
    // answers, and the chat view offers Check again.
    hasSandboxView: sandboxView !== undefined,
    sandboxDraftMoved,
    cloudLeftPage,
    newTabGeneration,
    newTabStartPage,
    sessionSelectionState: sessionSelection?.state,
    sessionId: snapshot.sessionId,
    rowCount: snapshot.rows.length,
    deferredSwitch: switchView.intent?.shown === false,
    handshaken,
    hostError,
  });
  useNewTabViewShown(showNewTab);
  // If `#nt-boot` was shown at parse time but this page ended up rendering a chat, host error,
  // history view, or classic template instead of minimal `NewTabScreen`, dismiss `#nt-boot` so it
  // never covers `#root`.
  useLayoutEffect(() => {
    // A chat is known as soon as the page stops being the New Tab, even while its rows are loading.
    // Waiting for `showsWhatItIs` leaves the parse-time #nt-boot composer focused over the chat.
    const chatViewIsKnown =
      !showNewTab && !harnessesOpen && !contextOpen && !(replaying && replaying === snapshot.sessionId);
    const rendersMinimalNewTab =
      showNewTab &&
      !harnessesOpen &&
      !contextOpen &&
      newTab !== undefined &&
      !newTab.history &&
      !newTab.app &&
      !newTab.clock &&
      shownTemplate(newTab) !== "classic";
    if (!chatViewIsKnown) focusChatComposerAfterBoot.current = false;
    if (
      activeNewTabBoot() !== undefined &&
      newTabBootOutlivesPage({
        showsWhatItIs,
        rendersMinimalNewTab,
        loadsChat: chatViewIsKnown,
      })
    ) {
      focusChatComposerAfterBoot.current = chatViewIsKnown;
      dismissNewTabBoot();
      const handle = composerHandle.current;
      if (handle) {
        focusChatComposerAfterBoot.current = false;
        handle.focus();
      }
    }
  }, [showsWhatItIs, showNewTab, newTab, harnessesOpen, contextOpen, replaying, snapshot.sessionId]);
  // The extension picked to draw over the composer (`tabs.newTabApp`), until it could not show.
  const newTabApp = showNewTab ? pickedNewTabApp(newTab, newTabAppGone, newTabAdoptions) : undefined;
  /// The chat view (header, transcript, dock, composer) shows: no page or screen stands in.
  const showsChatView =
    !showNewTab && !harnessesOpen && !contextOpen && !(replaying && replaying === snapshot.sessionId);
  /// A New Tab page (including the prewarmed spare) keeps the chat view built and parked under it,
  /// so an adopted chat (`acpmux-session-adopt`, a start from the page) only shows it and draws rows:
  /// building the view in the adopt event was one ~70 ms React pass. The parked view holds the empty
  /// transcript, not a new chat's hero and lists.
  const premountsChatView = showNewTab && !harnessesOpen;
  /// A chat view that went under a New Tab page (Cmd-T here, a host answering after its error) is
  /// rebuilt as a fresh mount, so no draft or picker state carries over.
  const chatViewMount = useRef({ shown: showsChatView, key: 0 });
  if (chatViewMount.current.shown && !showsChatView) chatViewMount.current.key += 1;
  chatViewMount.current.shown = showsChatView;
  /// The parked view is drawn but `visibility: hidden` and `inert`, not `<Activity mode="hidden">`:
  /// its effects run while parked, so the adopt task runs none (hidden Activity brought them all back
  /// there; 120 vs 127 ms p50, 142 vs 163 ms p95 at 10 turns, run 43931907760). Menus and keys stay
  /// off (pickerOpeners.ts `ChatViewParked`), as does its composer's keyboard claim (useComposerKeyboard).
  const parked = premountsChatView && !showsChatView;
  // A parked view's tools are unseen, so they take no room in the tab row (header/tabRow.ts `useTabRowTools`).
  const tabRowTools = useTabRowTools(inTabRow ? tabRow : undefined, reportTabRowTools, parked);
  const parkStyle = parked ? PARKED_STYLE : undefined;
  // Toasts lift above the chat's bottom stack only while the chat view is shown, never while parked
  // under a New Tab page (`visibility: hidden`, `inert`; toastAvoidance.ts).
  useEffect(() => (dock && showsChatView ? reportToastAvoidance(dock) : undefined), [dock, showsChatView]);
  if (newTab !== undefined && !handshaken && hostError !== undefined) composerStoodIn.current = true;
  /// The one-time Cloud hint shows on a new chat this Mac starts while Cloud is offered and not its
  /// mode (cloudChatHintModel.ts); never in a quick chat or on another machine. At most once per
  /// install: the page asks the app, and the app's yes spends the tips' one 14-day budget.
  const cloudHintFacts = {
    record: cloudHint.record,
    tipsOn: featureTipsOn,
    cloudOffered: sandboxOffered,
    cloudPicked: sandbox.mode === "cloud",
    started: Boolean(snapshot.sessionId),
  };
  /// Only where it draws: the chat composer or the New Tab screen (not the classic page, history, or
  /// an extension's page), so a claim never spends the budget on an unseen hint.
  const cloudHintDraws =
    !showNewTab || (newTab !== undefined && !newTab.history && shownTemplate(newTab) !== "classic");
  const cloudHintDue = !quick && !onOtherMachine && cloudHintDraws && cloudChatHintDue(cloudHintFacts);
  /// Only the page the person looks at asks: a pooled spare never does.
  useCloudChatHintClaim(cloudHintDue, cloudHint.claim);
  const cloudHintShown = !quick && !onOtherMachine && cloudChatHintShown(cloudHintFacts);
  /// New Cloud Chat, pending until taken: the New Tab page takes it (`cloudPick`) or this composer
  /// picks Cloud once offered; a chat that already started drops it.
  const cloudPickPending = cloudPickRequest > cloudPicksDone;
  const takeCloudPick = useCallback(() => setCloudPicksDone(cloudPickRequest), [cloudPickRequest]);
  const pickCloudInComposer = useEffectEvent(() => {
    if (sandbox.mode !== "cloud") composerModeRows.onMode("cloud");
  });
  /// The classic page has no Where menu: New Cloud Chat leaves it for the chat composer (as a Cloud
  /// send does, `cloudLeftPage`), which then picks Cloud.
  const newTabWithoutCloud =
    showNewTab && newTab !== undefined && !newTab.history && shownTemplate(newTab) === "classic";
  useEffect(() => {
    if (!cloudPickPending) return;
    if (newTabWithoutCloud && sandboxOffered && !onOtherMachine) return setCloudLeftPage(newTabGeneration);
    if (showNewTab) return;
    // A chat that started here drops it; an empty one whose local session opened first still takes it.
    if (
      snapshot.sessionId &&
      (snapshot.rows.length > 0 || (snapshot.summary?.sessionId === snapshot.sessionId && !freshChat))
    )
      return takeCloudPick();
    if (!cloudOffered || onOtherMachine) return;
    takeCloudPick();
    pickCloudInComposer();
  }, [
    cloudPickPending,
    newTabWithoutCloud,
    newTabGeneration,
    showNewTab,
    snapshot.sessionId,
    snapshot.summary?.sessionId,
    snapshot.rows.length,
    freshChat,
    cloudOffered,
    sandboxOffered,
    onOtherMachine,
    takeCloudPick,
  ]);
  // Handshake done: the returning page took the draft (`takeDraft` runs at mount, before this
  // effect); an existing chat's recovery has no page to give it to.
  useEffect(() => {
    if (handshaken) composerStoodIn.current = false;
  }, [handshaken]);
  /// The New Tab page (either template) goes with its draft unsent and the chat view takes its place:
  /// the tab's run found by a read, or the chat view standing in before the handshake (host failed
  /// early). The draft goes to the chat view's composer.
  const leaveNewTabDraft = (text: string, attachments: ComposerAttachment[]) => {
    // The chat view's composer holds what the field held from here.
    leftoverInField.current = undefined;
    // A Sandboxed send from the page already took its prompt (or held it back).
    const handed = newTabSandboxSent.current;
    newTabSandboxSent.current = false;
    if (handed) return;
    const draft = { text: text.trim() ? text : "", attachments };
    // A Cloud send took the page's prompt: the chat shows it sent; it waits here in case the start fails.
    if (newTabCloudSent.current) {
      newTabCloudSent.current = false;
      if (draft.text || draft.attachments.length) cloudPageDraft.current = draft;
      return;
    }
    const view = sandbox.view();
    if (view && !sandboxRetryable(view)) {
      heldBack.current = [...(heldBack.current ?? []), draft];
      setSandboxDraftMoved(true);
      return;
    }
    // After the handshake the page goes for a chat it started or one picked; a submit queued for the
    // handshake still sends its own prompt.
    if (handshakenRef.current || pendingSubmits.current.length > 0) return;
    restoreComposerDraft(composerHandle, heldBack, draft.text, draft.attachments);
  };
  /// The New Tab field's text changed: a leftover it shows follows the edit (`leftoverInField`).
  const newTabFieldEdited = useCallback((text: string) => {
    if (leftoverInField.current !== undefined) leftoverInField.current = text;
  }, []);
  /// What a new chat of this window left (cmux#32276), handed with the page's context: the field shows
  /// it once per context; the host's slot gives it up only once a page shows it.
  const takeNewChatLeftover = () => {
    const host = newTabNow.current;
    if (!host?.draft || leftoverShownFor.current === host) return undefined;
    leftoverShownFor.current = host;
    leftoverInField.current = host.draft;
    void callNative("chat.leftoverTaken", { text: host.draft }).catch(() => undefined);
    return { text: host.draft, attachments: [] };
  };
  const [emptyProjectPage, setEmptyProjectPage] = useState<NewTabHost>();
  const emptyProjectDraft = useRef<CloudStartDraft>(undefined);
  const openEmptyProject = () => {
    const page: NewTabHost = {
      hotkeys: newTab?.hotkeys ?? {},
      initialKind: "agent",
      layout: "b",
      template: "default",
    };
    emptyProjectDraft.current = composerHandle.current?.draft();
    setEmptyProjectPage(page);
    adoptNewTab(page);
    setNewTabStartPage(newTabGeneration);
    setCloudLeftPage(undefined);
  };
  /// A page returning after the chat view stood in: what that composer held, as its draft.
  const takeNewTabDraft = () => {
    if (emptyProjectPage === newTab && emptyProjectDraft.current) {
      const draft = emptyProjectDraft.current;
      emptyProjectDraft.current = undefined;
      return draft;
    }
    if (!composerStoodIn.current) return takeNewChatLeftover();
    const sent = returnedDraft.current;
    returnedDraft.current = undefined;
    const typed = composerHandle.current?.draft();
    // The Classic page's own prompt, if the switch has not handed it to the chat composer yet.
    if (sent && !typed?.text && !typed?.attachments.length) {
      // The failed switch may also have held it for a not-yet-mounted chat composer: the page has it
      // now, so no later composer takes it twice.
      const copy = heldBack.current?.findIndex((draft) => draft.text === sent.text) ?? -1;
      if (copy >= 0) heldBack.current!.splice(copy, 1);
      if (heldBack.current?.length === 0) heldBack.current = undefined;
      return sent;
    }
    const waiting = typed ?? heldBack.current?.pop();
    if (heldBack.current?.length === 0) heldBack.current = undefined;
    return waiting;
  };
  // A queued start from New Tab makes the page the chat at once (screenActions.ts: the switch's
  // first row says "Starting Claude Code…"). When that start fails before any chat opened, the
  // page comes back with the failure said in place (Retry, Details) and the prompt in its field.
  // Before, the chat view's empty-chat hero stayed ("What should we build?", No folder, Needs you)
  // under a "couldn't start" card: Leo, 2026-11-17, "this is an old bad deprecated view. this
  // should not have been shown." (test/new-tab-start-frames.test.ts).
  const failedSwitch = switchView.intent?.phase === "failed" ? switchView.intent : undefined;
  /// Every New Tab start leaves its page this way (the screen's `leave`, Classic's `chatFromNewTab`):
  /// the page is kept until the start opens a chat or fails.
  const focusChatAfterNewTabLeave = useRef(false);
  useLayoutEffect(() => {
    if (!showsChatView || !focusChatAfterNewTabLeave.current) return;
    focusChatAfterNewTabLeave.current = false;
    composerHandle.current?.focus();
  }, [showsChatView]);
  const leaveNewTabForStart = (sent?: { text: string; attachments: ComposerAttachment[] }) => {
    if (newTab) startLeftNewTab.current = newTab;
    startLeftDraft.current = sent;
    focusChatAfterNewTabLeave.current = true;
    if (sent && (sent.text.length > 0 || sent.attachments.length > 0)) setStartingPrompt(true);
    setNewTabStartFailure(undefined);
    setNewTab(undefined);
  };
  /// A New Tab start failed before any chat opened: its page returns, says the failure in place
  /// (Retry, Details) and takes the prompt the chat composer was handed (`takeDraft`). False when no
  /// page was left for a start (the chat view's own failure stays its own).
  const returnToNewTab = useCallback((failure: Omit<NewTabStartFailure, "retry">) => {
    const left = startLeftNewTab.current;
    if (!left) return false;
    startLeftNewTab.current = undefined;
    returnedDraft.current = startLeftDraft.current;
    startLeftDraft.current = undefined;
    focusChatAfterNewTabLeave.current = false;
    setStartingPrompt(false);
    setNewTabStartFailure(failure);
    composerStoodIn.current = true;
    restoredAfterFailedStart.current = true;
    setNewTab(left);
    return true;
  }, []);
  // Before paint: the failed chat view never draws a frame.
  useLayoutEffect(() => {
    const left = startLeftNewTab.current;
    if (!left) return;
    // A chat opened: the page is that chat now; a later failure is the chat's own.
    if (snapshot.sessionId) {
      startLeftNewTab.current = undefined;
      return;
    }
    if (!failedSwitch || newTab !== undefined) return;
    harnessSwitch.cancel();
    // The switch handed the prompt to the chat composer: the page takes it as it mounts.
    returnToNewTab({
      harness: failedSwitch.harness,
      error: failedSwitch.error || translate("switch.unknownError"),
      ...(failedSwitch.code ? { code: failedSwitch.code } : {}),
      // The actual failure, under Details, as the start-failed card had it.
      ...(failedSwitch.cause ? { cause: failedSwitch.cause } : {}),
      local: true,
    });
  }, [failedSwitch, snapshot.sessionId, newTab, harnessSwitch, returnToNewTab]);
  useEffect(() => {
    if (newTab === undefined || !restoredAfterFailedStart.current) return;
    // The returned page took the draft and failure at mount; no later page does.
    restoredAfterFailedStart.current = false;
    composerStoodIn.current = false;
    setNewTabStartFailure(undefined);
  }, [newTab]);
  // Activity disconnects the hidden page's draft/attachment/choice holds during setup. Keep the
  // reload hold in the parent until the page is visible and reconnects.
  useWebSwapHold(showNewTab && harnessesOpen ? "newtab.setup" : null);
  useEffect(() => {
    if (inspectorOpen || artifact || imageView || harnessesOpen || showNewTab || replaying) {
      clearWorkflowSideTab();
    }
  }, [artifact, harnessesOpen, imageView, inspectorOpen, replaying, showNewTab, clearWorkflowSideTab]);
  newTabRetainsDraft.current = showNewTab && newTabStartPage === newTabGeneration;
  const commandSession = showNewTab ? switchView.intent?.sessionId : undefined;
  const commandRevision = findSession(clientSnapshot.sessions, commandSession);
  const readSessionCommands = useCallback(
    (sessionId: string) => directClient.current?.sessionCommands(sessionId) ?? Promise.resolve([]),
    [],
  );
  // A new client (reconnect) gets the watch again: the old one's listeners went with it.
  const watchSessionCommands = useCallback(
    (sessionId: string, listener: () => void) =>
      directClient.current?.watchSessionCommands(sessionId, listener) ?? (() => undefined),
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [clientEpoch],
  );
  const pendingCommands = useSessionCommands(
    commandSession,
    commandRevision,
    readSessionCommands,
    watchSessionCommands,
  );
  const inspectorHiddenSurface = quick || showNewTab;
  inspectorHiddenSurfaceRef.current = inspectorHiddenSurface;
  useEffect(() => {
    if (!inspectorHiddenSurface) return;
    inspectorOpenRef.current = false;
    setInspectorOpen(false);
  }, [inspectorHiddenSurface]);
  const importFile = useCallback(
    async (file: File) => {
      setImportError(undefined);
      try {
        const session = parseImportedSession(await file.text(), file.name || "transcript.jsonl");
        if (!session.messages.length) {
          setImportError(t("composer.cmuxImportFailed"));
          return;
        }
        await callNative("chat.new", session.cwd ? { cwd: session.cwd } : {});
        await callNative("chat.send", {
          text: importedPrompt(session),
          attachments: [],
        });
      } catch (error) {
        // The chat the transcript would start in did not open: plain words, the host's in the log.
        console.warn("agent pane: importing a transcript failed", error);
        // retry-prompt-ok: "Couldn't start the imported chat. Try again.": starting it makes a new chat session.
        setImportError(knownRefusalText(error) ?? t("composer.cmuxImportNotStarted"));
      }
    },
    [t],
  );
  /// The classic page's chat: a terminal or browser tab opens via `newTabPageSubmit`.
  const chatFromNewTab = (text: string, cwd?: string, attachments: ComposerAttachment[] = [], chat?: NewTabChat) => {
    // A newer folder pick made while this chat starts stays the next New Tab's default.
    const sentAt = Date.now();
    // `@computer-use` starts nothing while Computer Use is not ready on this Mac or on another machine
    // (no such tools; `holdsForComputerUseSetup`, #48541): decided before a folder grant spends the
    // send's gesture, and the page keeps its text. After the handshake wait it holds and says why
    // (pageSubmit.ts).
    if (text && holdsForComputerUseSetup(text, true, directClient.current?.startsOnSend ? "machine" : "here", false))
      return;
    const generation = ++newTabStartGeneration.current;
    const isCurrent = () => newTabStartGeneration.current === generation;
    const inherited = newTab?.cwd;
    const start = (folder?: string) =>
      void (async () => {
        if (!isCurrent()) return;
        // Asked again after the folder is confirmed: Computer Use may have stopped meanwhile.
        if (
          text &&
          holdsForComputerUseSetup(text, true, directClient.current?.startsOnSend ? "machine" : "here", false)
        )
          return;
        // A chat on another machine starts only on a send (cx-k21v): with no text, the folder waits for it.
        if (folder && !text && directClient.current?.startsOnSend) {
          heldBack.current = holdNewTabAttachments(heldBack.current, attachments);
          // Keep the New Tab on screen until the folder is handed to the chat composer. Clearing it first
          // mounted the empty chat hero for a frame, replaced when the first prompt landed.
          setNewTab(undefined);
          return setProjectDraft(folder);
        }
        const asks = text.length > 0 || attachments.length > 0;
        const message = {
          text,
          ...(attachments.length ? { attachments } : {}),
        };
        // A chat started here with a prompt makes its project the default.
        const remembers = !!folder && !!text && !directClient.current?.startsOnSend;
        if (chat) {
          // The page's harness and model go with it: its picks sit on the deferred chat that harness opened,
          // and a bare `chat.new {cwd}` would start the default one. As on the New Tab screen
          // (screenActions.ts), the prompt goes in the switch's turn, which queues it: sent after `chat.new`
          // settled, a folder trust refusal left nothing queued.
          const started = startNewTabTransition(
            () =>
              callNative("chat.new", {
                ...chat,
                ...(folder ? { cwd: folder } : {}),
              }),
            // A blank Return already left the page (below); leaving again at settle would undo the page
            // the `failedSwitch` effect brought back.
            () => {
              if (asks) leaveNewTabForStart({ text, attachments });
            },
            isCurrent,
          ).then((session) => {
            if (isCurrent() && session && remembers) rememberStartedProject(folder, callNative, sentAt);
            return session;
          });
          // A refusal before any chat opened fails the switch: the page returns with the reason and the
          // handed-back prompt (the `failedSwitch` effect), never the old hero.
          if (!asks) {
            // A blank Agent Return has no prompt to make a deferred switch visible. Keep the old immediate
            // transition and catch the unresolved start to avoid an unhandled rejection.
            leaveNewTabForStart();
            void started.catch(() => undefined);
            return;
          }
          // Queue the prompt in the deferred switch's turn: waiting for chat.new deadlocks HarnessSwitch,
          // which waits for a visible prompt before resolving its start.
          await callNative("chat.send", message);
          await started.catch(() => undefined);
          return;
        }
        // No agent named (acpmux listed none yet): bare start in the folder, then the prompt to that chat.
        // Not the same turn: with no switch to queue on, a send during a refused start would start another
        // chat outside the folder. A refused start gives the prompt to the chat composer in that folder; a
        // trust refusal asks the folder's question and Trust sends it once (cx-nn3e P0b).
        let started: unknown;
        try {
          started = await startNewTabTransition(
            () => (folder ? callNative("chat.new", { cwd: folder }) : Promise.resolve(undefined)),
            leaveNewTabForStart,
            isCurrent,
          );
        } catch (error) {
          if (!isCurrent()) return;
          if (!asks) return;
          if (folder) setProjectDraft(folder);
          noteStartRefused(error);
          // Back in the chat composer ahead of anything typed meanwhile (Composer `restore`); a composer
          // not yet mounted gets it on mount.
          if (composerHandle.current) composerHandle.current.restore(text, attachments);
          else heldBack.current = [...(heldBack.current ?? []), { text, attachments }];
          // Any refusal but trust's: the page returns with the reason and takes the prompt, not the empty-chat hero.
          if (!isTrustRefusal(error) && !isStartCancelled(error) && returnToNewTab(newTabStartFailureOf(error))) return;
          if (isTrustRefusal(error)) {
            holdPrompt.current?.();
            trustRefused.current?.(error, () => {
              if (isCurrent()) composerHandle.current?.send();
            });
          }
          return;
        }
        if (!isCurrent()) return;
        if (started && remembers) rememberStartedProject(folder, callNative, sentAt);
        if (asks) await callNative("chat.send", message);
      })().catch(() => undefined);
    // The page's own folder is inherited (`~` in a fresh workspace): the chat starts in its start
    // folder. Another picked project goes through the host first; Use Private Folder (or Keep) there
    // returns the typed text to the composer.
    if (cwd && cwd !== inherited)
      void requestFolder(cwd, start, text ? () => isCurrent() && setDraft(text) : undefined);
    else start(startFolder);
  };
  const loadNewTabProjects = useCallback(
    () =>
      callNative<{ projects?: string[]; repos?: unknown; machine?: boolean }>("project.list").then(async (result) => {
        const projects = listedProjects(result);
        // Their repositories name themselves in replies (`hq #12`, githubReferences.ts).
        rememberRepositories(projects.map((project) => project.repo?.github));
        const machine = result?.machine === true;
        // The host lists only its newest folders (AgentPaneOmnibar.maximumEntries), and the page drops a
        // default the list omits (a removed worktree, cmux#51272). A page of this Mac with no folder asks
        // for its default by path when the list omits it; only a folder the host no longer lists gives way.
        // The first default the list or ask names ends it (newtab/startedProject.ts).
        const page = newTabNow.current;
        // A temporary folder (tab beside a scratch chat in /tmp) gives way to the default, as the page does.
        const ownFolder =
          page?.cwd !== undefined && page.cwd !== page.home && !isAgentHome(page.cwd) && !isTemporaryFolder(page.cwd);
        if (!machine && page?.home !== undefined && !page.startsRemote && !ownFolder) {
          const listed = new Set(projects.map((project) => project.cwd));
          for (const folder of startedProjectChoices(page.startedProject)) {
            if (listed.has(folder)) break;
            const found = await callNative<{
              projects?: string[];
              repos?: unknown;
            }>("project.list", {
              query: folder,
            }).catch(() => undefined);
            // The ask also matches subfolders: only the folder itself counts.
            const own = listedProjects(found).find((project) => project.cwd === folder);
            if (own) {
              projects.push(own);
              break;
            }
          }
        }
        return { projects, machine, answer: result };
      }),
    [],
  );
  /// The daemon's list, tagged with the New Tab page asked for (`newTabGeneration`): it is that
  /// page's machine's, so a later page never reads it, from its first render, while its own is
  /// pending or failed (Codex review of #24274). `projects` undefined: not answered yet.
  const [loadedProjects, setDirectProjects] = useState<{
    page: number;
    projects?: Project[];
    machine?: boolean;
  }>({
    page: 0,
  });
  const projectsAnswered = loadedProjects.page === newTabGeneration && loadedProjects.projects !== undefined;
  // A New Tab page of this Mac draws the last kept list (newtab/projectListStore.ts) until its own
  // answer arrives, so its folder menu names repositories from the first frame. Another machine's page never reads it.
  const sharesProjectList =
    newTab?.home !== undefined && !newTab.startsRemote && sharesChatList(newTab, composerSnapshot);
  const sharesProjectListNow = useRef(sharesProjectList);
  sharesProjectListNow.current = sharesProjectList;
  const keptProjects = useMemo(
    () => {
      const kept = sharesProjectList ? storedProjectList() : undefined;
      // Names and checkouts only: a kept GitHub origin may be stale and a Cloud pick uses it to choose
      // the chat's repository. The page's own answer brings the origin.
      return kept
        ? listedProjects(kept).map(({ repo, ...project }): Project =>
            repo
              ? {
                  ...project,
                  repo: (({ github: _github, ...rest }) => rest)(repo),
                }
              : project,
          )
        : undefined;
    },
    // Read again for each page the view becomes (a spare adopted for another screen).
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [sharesProjectList, newTabGeneration],
  );
  const directProjects = projectsAnswered ? loadedProjects.projects! : (keptProjects ?? NO_PROJECTS);
  directProjectsRef.current = directProjects;
  // A chat on another machine: the folders its host listed for it.
  const machineFolders = projectsAnswered && loadedProjects.machine ? directProjects : undefined;
  const onNewTab = Boolean(newTab);
  useEffect(() => {
    // Start Agent's folder picker and the New Tab page list the daemon's projects too (cx-hkat);
    // the user's renames and removals win (cx-m0p7).
    if (!freshChat && !onNewTab) return;
    let active = true;
    let asked = 0;
    const ask = () => {
      const request = ++asked;
      void loadNewTabProjects()
        .then(({ projects, machine, answer }) => {
          if (!active || request !== asked) return;
          setDirectProjects({ page: newTabGeneration, projects, machine });
          if (!machine && sharesProjectListNow.current) storeProjectList(answer);
        })
        .catch(() => undefined);
    };
    ask();
    // A prewarmed spare page asks before Cmd-T wires its model, and the host refuses. An adopt onto the
    // same screen does not remount (no new `newTabGeneration`), so the page asks again here.
    window.addEventListener(NEW_TAB_ADOPT_EVENT, ask);
    return () => {
      active = false;
      window.removeEventListener(NEW_TAB_ADOPT_EVENT, ask);
    };
  }, [freshChat, onNewTab, newTabGeneration, loadNewTabProjects]);
  // A started local chat moves folders in place; a Cloud chat's folder is a label.
  const canMove = Boolean(snapshot.sessionId) && composerSnapshot.summary?.hostKind !== "cloud";
  // Chats the page's context carried, until its own list arrives (newtab/warmSnapshot.ts): the first
  // frame lists what the last page listed, and the live list updates rows in place.
  const warmSessions = useWarmNewTabSessions();
  const carriedSessions = shownNewTabSessions(composerSnapshot, warmSessions);
  // The New Tab page lists the chats all pages share (newtab/chatStore.ts): the newest list any page
  // received, drawn on the first frame and updated in place. A page on another machine's daemon, or
  // with its daemon down, lists its own (`sharesChatList`).
  const newTabSessions = useSharedSessions(
    carriedSessions ?? composerSnapshot.sessions,
    sharesChatList(newTab, composerSnapshot),
  );
  // What Enter on this pane's new chat would start (newChatPrewarm.ts): the held pick or switch's
  // harness (none: acpmux's default) in the picked project, switch folder or pane's own.
  // `newChatCwd` is read at the keystroke: the client is a ref.
  const freshPick = useRef<{ harness?: string; cwd?: string }>({});
  freshPick.current = {
    harness: heldPick(snapshot).harness ?? switchView.intent?.harness,
    cwd: projectDraft ?? switchView.intent?.cwd,
  };
  // Stable, so the composer's draft throttle isn't rebuilt every render.
  const onNewChatDraft = useCallback(
    (text: string) => {
      newChatDraft.typed = text;
      const sent = postNewChatDraft();
      if (cloudV2DraftTarget.current) cloudV2Prewarm.typed(text, cloudV2DraftTarget.current);
      const { harness } = freshPick.current;
      const cwd = freshPick.current.cwd ?? directClient.current?.newChatCwd();
      const target: PrewarmTarget | undefined = cwd ? { ...(harness ? { harness } : {}), cwd } : undefined;
      newChatPrewarm.typed(text, target);
      return sent;
    },
    [newChatPrewarm, cloudV2Prewarm],
  );
  prewarmOnComposerFocus.current = () => {
    if (cloudV2DraftTarget.current) cloudV2Prewarm.focused(cloudV2DraftTarget.current);
  };
  const onNewTabPromptTyped = useCallback(
    (text: string, target?: { harness?: string; cwd?: string }) => {
      newTabFieldEdited(text);
      if (cloudV2DraftTarget.current) cloudV2Prewarm.typed(text, cloudV2DraftTarget.current);
      newChatPrewarm.typed(
        text,
        target?.cwd
          ? {
              ...(target.harness ? { harness: target.harness } : {}),
              cwd: target.cwd,
            }
          : undefined,
      );
    },
    [newChatPrewarm, newTabFieldEdited, cloudV2Prewarm],
  );
  /// The Cloud v2 chat on screen, once it has its thread (before that a start, not a wake, is what it waits for).
  const cloudV2TypingChat = useRef<string | undefined>(undefined);
  cloudV2TypingChat.current =
    isCloudV2Chat(snapshot.summary) && snapshot.summary?.cloudV2?.machineId ? snapshot.sessionId : undefined;
  const onCloudTyping = useCallback(
    (text: string, sessionId?: string) => {
      // Local chats share this callback for multiplayer typing; only a durable session has a typing
      // event.
      if (sessionId) postTyping(text, sessionId);
      // A Cloud v2 chat: its machine, if it sleeps, is asked to wake at the first key.
      if (cloudV2TypingChat.current && sessionId === cloudV2TypingChat.current) {
        cloudV2TypeWake.typed(text, sessionId);
      }
    },
    [cloudV2TypeWake],
  );
  const cloudHintUsed = cloudHint.used;
  const onCloudMachinePicked = useCallback(
    (machine: CloudMachine | undefined, peer?: string | null) => {
      cloudDraftMachineID.current = machine?.id ?? null;
      cloudDraftPeer.current = peer;
      setCloudDraftHasPeer(Boolean(peer));
      // Picking a Cloud machine picks Cloud: the hint is done.
      if (machine) cloudHintUsed();
    },
    [cloudHintUsed],
  );
  const newTabSnapshot = useMemo(
    () =>
      newTabSessions === composerSnapshot.sessions
        ? composerSnapshot
        : { ...composerSnapshot, sessions: newTabSessions },
    [composerSnapshot, newTabSessions],
  );
  // The daemon hasn't listed chats to this page yet and none are known (newtab/recentProject.ts).
  const newTabChatsPending =
    newTabSessions.length === 0 &&
    !composerSnapshot.listedSessions &&
    composerSnapshot.sessions.length === 0 &&
    composerSnapshot.connection !== "disconnected" &&
    composerSnapshot.connection !== "debug";
  // Host-listed projects (no chat folders); the most recent project is one of them. The daemon's list
  // (removals win) once answered, else the page's own. This Mac's store answering with no project is
  // `null`: no chat or started folder counts (Codex review of #24274). Another machine's empty answer
  // may be no answer (AgentPaneModel `onListRemoteProjects`), so it stays "not loaded".
  // Only this page's own answer, never the kept list (newtab/projectListStore.ts), decides where the
  // chat starts.
  const answeredProjects = projectsAnswered ? loadedProjects.projects! : NO_PROJECTS;
  const newTabKnownProjects = useMemo((): readonly string[] | null => {
    if (answeredProjects.length > 0) return answeredProjects.map((project) => project.cwd);
    const own = newTab?.projects ?? [];
    return projectsAnswered && own.length === 0 && newTab?.home ? null : own;
  }, [answeredProjects, projectsAnswered, newTab?.projects, newTab?.home]);
  // Folder lists read only each chat's folder and last activity (sessionList.ts `folderFields`), so
  // other status, unread, title or cost changes leave them alone. The New Tab list ignores order: a
  // working chat moves its folder up (`FolderRecency`) without renaming every folder.
  const folderLists = useRef<{
    newTab: SessionsBy;
    composer: SessionsBy;
    recency: FolderRecency;
  } | null>(null);
  folderLists.current ??= {
    newTab: new SessionsBy(placeFields),
    composer: new SessionsBy(folderFields),
    recency: new FolderRecency(pickedFolder),
  };
  // The folder menu orders GitHub repositories added as projects among folders by these times.
  setFolderUseTimes((folder) => folderLists.current?.recency.usedAt(folder));
  const newTabFolderSessions = folderLists.current.newTab.of(newTabSnapshot.sessions);
  const composerFolderSessions = folderLists.current.composer.of(composerSnapshot.sessions);
  const newTabRecentFolders = folderLists.current.recency.of(newTabSnapshot.sessions);
  const newTabFolders = useMemo(() => {
    const byPath = new Map<string, Project>();
    // A host-listed folder keeps its repository (projectRepos.ts) when a chat names it again.
    const listed = (cwd: string): Project => {
      const repo = byPath.get(cwd)?.repo;
      return { cwd, label: projectLabel(cwd), ...(repo ? { repo } : {}) };
    };
    for (const project of directProjects) byPath.set(project.cwd, project);
    for (const path of newTab?.projects ?? []) byPath.set(path, listed(path));
    // This Mac's person-picked chat folders, each once, in an order the list's own order never moves
    // (sessionList.ts `chatFolders`): the omnibar keeps the first MAX_KNOWN_FOLDERS of this list, and
    // a folder at that edge came and went as chats worked (Leo 2026-12-08: "errant suggestions
    // flicker in and out of suggestion").
    for (const cwd of chatFolders(newTabFolderSessions)) byPath.set(cwd, listed(cwd));
    if (newTab?.cwd) byPath.set(newTab.cwd, listed(newTab.cwd));
    // A No folder chat's private agent-home folder is no project: pickers fed from this list showed it
    // as a bare UUID (cmux#53226). Nor is a peer's scratch folder.
    return [...byPath.values()].filter((project) => !isInternalFolder(project.cwd));
  }, [newTabFolderSessions, newTab?.cwd, newTab?.projects, directProjects]);
  // Pickers order repositories by their newest folder: the newest chat's folder first.
  const newTabProjectList = useMemo(
    () => byRecentUse(newTabFolders, newTabRecentFolders),
    [newTabFolders, newTabRecentFolders],
  );
  // The same list while folders and order are unchanged (session-info/sameValue.ts): it is rebuilt on
  // every chat event, and the composer takes it as `projectChoices`, so a new copy redrew the composer
  // four times a second (test/agent-pane-scroll-tick-composer-hat-still.test.ts).
  const newTabProjects = useSameValue(newTabProjectList);
  // The hero picker (cx-9g0w): this Mac's projects, other machines' folders from their chats (with
  // machine name), Add project and Do not work in a project.
  const heroPicker = useMemo<EmptyStateProjects | undefined>(() => {
    if (!freshChat || quick) return undefined;
    const remote = new Map<string, Project>();
    for (const session of composerFolderSessions) {
      const peer = session.peer ?? (session.hostKind === "cloud" ? session.host : undefined);
      if (!peer || typeof session.cwd !== "string" || !session.cwd || isInternalFolder(session.cwd)) continue;
      const project = {
        cwd: session.cwd,
        label: projectLabel(session.cwd),
        peer,
        host: session.host ?? peer,
      };
      remote.set(`${peer}\u0000${session.cwd}`, project);
    }
    const summary = composerSnapshot.summary;
    const cwd = summary?.cwd;
    // The machine as rows key it (ComposerContext.computerId): a peer, else a Cloud host.
    const peer = summary?.peer || (summary?.hostKind === "cloud" ? summary.host : undefined);
    return {
      // Every folder: the chooser lists one row per repository and finds the rest by search.
      projects: [...newTabProjects, ...remote.values()],
      current: cwd && !isAgentHome(cwd) ? cwd.replace(/(.)\/+$/, "$1") : undefined,
      currentPeer: peer,
      // In no project only when its folder is agent-home or the host starts it there. A chat with no
      // folder yet may start in the workspace root, so nothing is checked then.
      noProject: cwd ? isAgentHome(cwd) : chooseFolder,
      onPick: chooseProject,
      onBrowse: (request?: BrowseRequest) =>
        callNative<{ cwd?: string }>("project.browse").then((result) => {
          if (result?.cwd && !request?.deferPick) void chooseProject(result.cwd);
          return result?.cwd;
        }),
      // Starts in its agent-home folder, never the workspace's (AcpmuxPathPolicy). A refused start keeps
      // the earlier folder.
      onNoProject: () => {
        folderChoice.current += 1;
        pickedProject.current = undefined;
        dropFolderRequest.current?.();
        folderPick.current += 1;
        dropDeferredGitHub();
        // A chat on another machine starts only with a send (cx-k21v); no agent-home folder here.
        if (directClient.current?.startsOnSend) return setProjectDraft(undefined);
        void callNative("chat.new", { noProject: true })
          .then(() => setProjectDraft(undefined))
          .catch(() => undefined);
      },
    };
  }, [
    freshChat,
    quick,
    composerFolderSessions,
    composerSnapshot.summary,
    newTabProjects,
    chooseProject,
    chooseFolder,
    dropDeferredGitHub,
  ]);
  // The hero's start as shown (project, Do not work in a project), first frame to final (perf.ts
  // noteStartState). Only a new chat with no session, not under a New Tab page.
  const heroShown =
    heroPicker && freshView && !snapshot.sessionId && !showNewTab
      ? `hero:${projectName(composerSnapshot.summary?.cwd) ?? ""}:${heroPicker.noProject ? 1 : 0}`
      : undefined;
  useEffect(() => {
    if (heroShown !== undefined) acpmuxPerf.noteStartState(heroShown);
  });
  // A tour task's Start (repoTour/TourCard.tsx): opens a worktree side chat with the task prompt.
  const startTourTask = useCallback(async (task: TourTask) => {
    const client = directClient.current;
    const summary = snapshotRef.current?.summary;
    const origin = snapshotRef.current?.origin;
    if (!client || !summary?.cwd || origin === "remote" || origin === "peer")
      throw new Error(translate("error.notOpen"));
    const { root } = await newWorktree(callNative, summary.cwd, () => undefined);
    return client.startTask(root, task.prompt, {
      harness: summary.harness,
      side: summary.sessionId,
      opened: (sessionId) => postNative("chat.sideChat", { sessionId }),
    });
  }, []);
  // Stable: memoized transcript rows compare it.
  const toggleActivity = useCallback((id: string, covers?: readonly string[]) => {
    const view = chatViewRef.current;
    // A held-open Worked (`heldWorked` / `turnEndKeep`) closes on the first click.
    const letGo = letGoHeldWorked(heldWorked.current, id);
    if (letGo) {
      heldWorked.current = letGo;
      releaseCalls();
      if (view === "normal") return;
    }
    if (isWorkedFold(id)) {
      const released = turnEndKeep.current?.releaseFold(id);
      if (released) {
        letGoTurnEnd();
        releaseCalls();
        if (released === "closed" && view === "normal") return;
      }
      const edits = new Set<string>();
      forgetInsideTurn(shownSessionRef.current, turnInsideIds(turnRowsRef.current, id, edits), edits);
    }
    // In Thinking and Verbose a turn's "Worked for" is open unless toggled (viewFolds.ts): the
    // reader's toggle overrides the view; Normal's own folds are unchanged.
    if (view !== "normal" && isWorkedFold(id)) {
      setViewToggles((current) =>
        new Map(current).set(view, toggleViewTurnFold(turnRowsRef.current, current.get(view) ?? NO_FOLD_TOGGLES, id)),
      );
      // Its runs of messages close with it in this view too.
      setExpanded((current) => {
        const next = new Set(current);
        closeTurnRuns(turnRowsRef.current, next, id);
        return next.size === current.size ? current : next;
      });
    } else setExpanded((current) => toggleTurnFold(turnRowsRef.current, current, id, covers));
  }, []);
  const loadReplay = useCallback(
    // l10n-allow: never shown; the replay says replay.failed.
    () => directClient.current?.recordedEvents(replaying ?? "") ?? Promise.reject(new Error("no connection")),
    [replaying],
  );
  const toolCards = useToolCards();
  const computerUsePreview = useComputerUsePreview();
  // The live preview card floats over the chat's top right in a pane wide enough; it never moves or
  // narrows the chat (the person, 2026-12-02: "i dont want it to shift my chat, it can be overlayed on
  // top of it"). With Session Info open it sits under Session Info's card (session-info/underSessionInfo.ts).
  const previewRoom = useComputerUsePreviewRoom();
  const previewShown = computerUsePreview !== null && previewRoom && !quick && !inspectorOpen;
  // The Environment card and changes pill (session-info/EnvironmentCard.tsx), off by default: a look
  // enables them. The card takes the chat's top right only when the gutter holds it, yielding to
  // Session Info and the computer use preview.
  const environmentCardOn = useEnvironmentCardOn();
  const changesPillOn = useChangesPillOn();
  const chatLook = useChatDisplay();
  const environmentCardRoom = environmentCardFits(usePaneWidth(), chatLook.width, chatLook.fullWidth);
  const environmentCardShown =
    environmentCardOn &&
    environmentCardRoom &&
    !quick &&
    !inspectorOpen &&
    !showNewTab &&
    !sessionInfo.shown &&
    !previewShown &&
    Boolean(snapshot.sessionId);
  const environmentKey = `${snapshot.sessionId ?? ""}\u0000${snapshot.isWorking ? "working" : "idle"}`;
  const environmentChanges = useChangeCounts(
    readChanges,
    (environmentCardShown || changesPillOn) && Boolean(snapshot.sessionId) && chatCwd !== undefined,
    environmentKey,
  );
  const environmentBranch = useCardBranch(localCwd ?? chatCwd, readFolderStatus, environmentCardShown, environmentKey);
  // Create pull request: the host's git.pullRequest for a chat on this Mac (pushes the branch, opens
  // the PR), as the changes view's Create PR does.
  const environmentPullRequestSource = useMemo(
    () =>
      localCwd
        ? {
            diff: () => Promise.reject(new Error("unused")),
            pullRequest: () => directClient.current?.gitPullRequest() ?? Promise.reject(new Error()),
          }
        : undefined,
    // A new chat or folder is a new source, so a reply for the old one is dropped.
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- directClient is a ref
    [localCwd, snapshot.sessionId],
  );
  const environmentPullRequest = usePullRequestAction(environmentPullRequestSource);
  // "1 file changed +2 -2" over the composer (pane/PaneComposer.tsx), off by default.
  const changesPillNode =
    changesPillOn && !quick ? <ChangesPill changes={environmentChanges} onOpen={() => toggleChanges("open")} /> : null;
  // The card at the chat's top right (pane/PaneBody.tsx), beside the computer use preview's place.
  const environmentCardNode = environmentCardShown ? (
    <EnvironmentCard
      branch={environmentBranch}
      changes={environmentChanges}
      onOpenChanges={() => toggleChanges("open")}
      onCommitOrPush={localCwd ? () => openChangesTab.current() : undefined}
      pullRequest={environmentPullRequest}
    />
  ) : null;
  // The Minimap's room at the column's right (chatMinimap/paint.ts minimapReserve): Session Info's push
  // pins the column. The transcript keeps it only in a wide enough chat.
  const sessionInfoPushes = useChatDisplay().sessionInfo === "push";
  const chatMinimapOn = useChatMinimap();
  const chatMinimapBeside = chatMinimapOn && !quick && !inspectorOpen && !(sessionInfo.shown && sessionInfoPushes);
  // What the chat waits on the person for: the running turn's line says it, never "Thinking".
  const waiting = chatWaitsOn({
    trust: trustAsk.ask,
    isWorking: snapshot.isWorking,
    individualPermission,
    permissionGroups: snapshot.permissionGroups?.supported ? snapshot.permissionGroups.groups : undefined,
    secret: Boolean(snapshot.secret),
    cards: toolCards,
  });
  // When the pane is not live-attached to a chat drawing a running turn (e.g. a kept mid-turn tail
  // awaiting attach or a dropped Cloud link), show "Reconnecting to <machine>… <why>" past
  // LINK_DOWN_SAID_MS (10 s) instead of a stale "Waiting on the model" timer; a chat on this Mac only
  // when its acpmux is really down.
  const { label: liveReconnecting, progress: liveLinkProgress } = useLiveReconnectingLabel(
    {
      cloudAsleep,
      // A send or a keystroke woke the paused machine, or the recovery resumes it: "<machine> is asleep. Waking it…".
      waking: cloudWaking || cloudTypeWaking || cloudRecovery.resuming,
      linkDown,
      connection: clientSnapshot.connection,
      sessionId: clientSnapshot.sessionId,
      chatAttached: clientSnapshot.chatAttached,
      isWorking: clientSnapshot.isWorking,
      tailMidTurn: clientSnapshot.tailMidTurn,
      daemonWaitingSince: clientSnapshot.daemonWaitingSince,
      machineLink: paneMachineLink,
      // A chat on this Mac reconnects only when its acpmux connect failed (reconnectingLine.ts).
      onThisMac: !onOtherMachine,
      machineName,
    },
    t,
  );
  // A suggested task's Options list this chat's machine and its agent's choices (offer/offerChoice.ts).
  const offerDefaultsValue = useMemo(
    () => offerDefaults(snapshot.summary, snapshot.catalog),
    [snapshot.summary, snapshot.catalog],
  );
  const renderActionContext = useMemo(() => {
    const canRun =
      !remoteChat && snapshot.origin !== "remote" && snapshot.origin !== "peer" && !readOnlySubagent && !quick;
    const sessionId = snapshot.sessionId;
    if (!canRun) return { sessionId };
    const onAction = async (payload: RenderActionPayload) => {
      if (payload.action === "run-command") {
        const reply = await callNative<{ executed?: boolean; id?: string; command?: string; cwd?: string }>(
          "renderAction.runCommand",
          {
            command: payload.command,
            ...(payload.cwd ? { cwd: payload.cwd } : {}),
            ...(sessionId ? { sessionId } : {}),
          },
        );
        if (reply?.executed && reply.id) {
          shellRuns.attachHostRun(reply.id, reply.command ?? payload.command, {
            cwd: reply.cwd ?? payload.cwd,
            sessionId,
          });
        }
        return;
      }
      await callNative("renderAction.openUrl", {
        url: payload.url,
        ...(sessionId ? { sessionId } : {}),
      });
    };
    return { sessionId, onAction };
  }, [remoteChat, snapshot.origin, snapshot.sessionId, readOnlySubagent, quick, shellRuns]);
  const queueInTranscript = !childRows && !readOnlySubagent;
  const hasQueuedPrompts = useMemo(() => ownQueue(composerDrawn.queue).length > 0, [composerDrawn.queue]);
  const hasQueueNote = composerDrawn.summary?.queuePaused === true && composerDrawn.queue.length > 0;
  const rowsWithQueue = useMemo(
    () =>
      queueInTranscript && (hasQueuedPrompts || hasQueueNote) && !snapshot.canLoadNewer
        ? withWaitingRows(transcriptRows, [QUEUED_PROMPTS_ROW])
        : transcriptRows,
    [queueInTranscript, hasQueuedPrompts, hasQueueNote, snapshot.canLoadNewer, transcriptRows],
  );
  const transcriptContent = (
    <TranscriptChief.Provider value={chatChief}>
      {/* Quick Chat's panel has no room beside it: its fences have no Open preview. */}
      <ArtifactContext.Provider value={quick ? undefined : openArtifact}>
        <RenderPages.Provider value={pages}>
          <ImageViewerContext.Provider value={openImage}>
            <ShellActionsContext.Provider value={shellActions}>
              <TurnActionsContext.Provider value={turnActions}>
                <SkillWordsContext.Provider value={skillWords}>
                  <NewestSteerContext.Provider value={snapshot.newestOwnSteer}>
                    <RunInBackgroundContext.Provider value={backgroundHint}>
                      <TurnCountsContext.Provider value={turnCountsFor}>
                        <SessionEditsFromRows
                          store={rowsRef}
                          shown={snapshot.rows}
                          client={clientSnapshot.rows}
                          shots={turnShots}
                          frames={turnFrames}
                        >
                          <SessionCwdContext.Provider value={snapshot.summary?.cwd}>
                            <OfferDefaultsContext.Provider value={offerDefaultsValue}>
                              <SubagentNavContext.Provider value={navigateSubagent}>
                                <SubagentViewsContext.Provider value={readSubagentView}>
                                  <SubagentReplyContext.Provider value={readSubagentReply}>
                                    <SubagentPaneContext.Provider value={showSubagent}>
                                      <WorkingCountsContext.Provider value={workingCounts}>
                                        <PreviewChipsContext.Provider value={previewChips}>
                                          <RunElsewhereContext.Provider value={runElsewhere}>
                                            <WaitingOnContext.Provider value={waiting}>
                                              <SubagentStopContext.Provider value={stopSubagent}>
                                                <SubagentClockContext.Provider value={snapshot.clockOffsetMs ?? 0}>
                                                  <SubagentHarnessContext.Provider
                                                    value={knownMark(
                                                      snapshot.summary?.harness,
                                                      snapshot.summary?.family,
                                                    )}
                                                  >
                                                    <SessionHoverContext.Provider value={sessionHover}>
                                                      <SubsessionNamesProvider
                                                        subsessions={subsessions}
                                                        started={subsessionNames}
                                                        helpers={chatHelperLinks}
                                                      >
                                                        <StartedMentionsContext.Provider value={startedMentions}>
                                                          <FailedSendsContext.Provider value={failedSends}>
                                                            <KeepThoughtsContext.Provider
                                                              value={childRows ? childThoughts : chatThoughts}
                                                            >
                                                              <ChatFindScope
                                                                rows={
                                                                  chatPresentation === "messages"
                                                                    ? transcriptRows
                                                                    : (childRows ?? findRows)
                                                                }
                                                                shown={childRows ? undefined : transcriptRows}
                                                                openFold={openFold}
                                                                showHeld={showHeldRuns}
                                                                readAnchor={childRows ? undefined : readFindAnchor}
                                                                findRef={findRef}
                                                              >
                                                                {(find) => (
                                                                  <VirtualTranscript
                                                                    key={chatPresentation}
                                                                    topInset={soloUnder ? tabRow.height : 0}
                                                                    extraTopInset={shellCardUnder ? shellCardHeight : 0}
                                                                    rows={rowsWithQueue}
                                                                    streams={!childRows}
                                                                    earlier={
                                                                      !childRows ? snapshot.earlierPrompts : undefined
                                                                    }
                                                                    promptCount={
                                                                      !childRows ? snapshot.promptCount : undefined
                                                                    }
                                                                    loadThrough={
                                                                      !childRows
                                                                        ? (seq) =>
                                                                            directClient.current?.loadThrough(seq) ??
                                                                            Promise.resolve(false)
                                                                        : undefined
                                                                    }
                                                                    openAround={
                                                                      !childRows
                                                                        ? (seq) =>
                                                                            directClient.current?.openAround(seq) ??
                                                                            Promise.resolve(false)
                                                                        : undefined
                                                                    }
                                                                    loadPromptIndex={
                                                                      !childRows
                                                                        ? () =>
                                                                            directClient.current?.loadPromptIndex() ??
                                                                            Promise.resolve(false)
                                                                        : undefined
                                                                    }
                                                                    loadTurnPreview={
                                                                      !childRows
                                                                        ? (seq) =>
                                                                            directClient.current?.loadTurnPreview(
                                                                              seq,
                                                                            ) ?? Promise.resolve(undefined)
                                                                        : undefined
                                                                    }
                                                                    sourceRows={childRows ? undefined : sourceRows}
                                                                    minimapBeside={chatMinimapBeside}
                                                                    working={snapshot.isWorking}
                                                                    // Its stage positions Jump to latest; the Quick Composer has no room for it.
                                                                    jumpButton={!quick}
                                                                    onJumpShownChange={
                                                                      quick ? undefined : setJumpLatestShown
                                                                    }
                                                                    needsYou={needsYou.pill}
                                                                    focusComposer={() =>
                                                                      composerHandle.current?.focus()
                                                                    }
                                                                    // Quick Chat stacks its composer below the transcript.
                                                                    dock={quick ? undefined : dock}
                                                                    dockPending={
                                                                      !quick && !childRows && !snapshot.listedSessions
                                                                    }
                                                                    stackOutside={
                                                                      !quick && composerPlaceArm === "outside"
                                                                    }
                                                                    queueWithdrawn={snapshot.queueWithdrawn}
                                                                    queuedTail={queuedRows}
                                                                    find={quick ? undefined : find}
                                                                    sessionId={
                                                                      childRows
                                                                        ? `${shownSessionId}:subagent:${subagentView}`
                                                                        : shownSessionId
                                                                    }
                                                                    canLoadOlder={
                                                                      pulledTranscript?.rows
                                                                        ? pulledTranscript.canLoadOlder
                                                                        : !childRows && snapshot.canLoadOlder
                                                                    }
                                                                    noOlderTurns={
                                                                      !pulledTranscript?.rows &&
                                                                      !childRows &&
                                                                      snapshot.noOlderTurns === true
                                                                    }
                                                                    turnWindowHistory={
                                                                      !pulledTranscript?.rows &&
                                                                      !childRows &&
                                                                      snapshot.turnWindowHistory === true
                                                                    }
                                                                    historyFrom={
                                                                      pulledTranscript?.rows
                                                                        ? pulledTranscript.historyFrom
                                                                        : childRows
                                                                          ? undefined
                                                                          : snapshot.historyFrom
                                                                    }
                                                                    onLoadOlder={
                                                                      pulledTranscript?.rows
                                                                        ? pulledTranscript.loadOlder
                                                                        : !childRows
                                                                          ? (
                                                                              fill: boolean,
                                                                              rising: boolean,
                                                                              near: boolean,
                                                                            ) =>
                                                                              directClient.current?.loadOlder(
                                                                                undefined,
                                                                                fill,
                                                                                rising,
                                                                                !near,
                                                                              ) ?? Promise.resolve()
                                                                          : undefined
                                                                    }
                                                                    onLoadFold={
                                                                      !childRows
                                                                        ? (fold: number) =>
                                                                            directClient.current?.loadFold(fold) ??
                                                                            Promise.resolve()
                                                                        : undefined
                                                                    }
                                                                    canLoadNewer={
                                                                      !pulledTranscript?.rows &&
                                                                      !childRows &&
                                                                      snapshot.canLoadNewer === true
                                                                    }
                                                                    historyThrough={
                                                                      childRows ? undefined : snapshot.historyThrough
                                                                    }
                                                                    later={
                                                                      childRows ? undefined : snapshot.laterPrompts
                                                                    }
                                                                    onLoadNewer={
                                                                      !childRows
                                                                        ? () =>
                                                                            directClient.current?.loadNewer() ??
                                                                            Promise.resolve()
                                                                        : undefined
                                                                    }
                                                                    onReturnToLatest={
                                                                      !childRows
                                                                        ? () =>
                                                                            directClient.current?.returnToLatest() ??
                                                                            Promise.resolve()
                                                                        : undefined
                                                                    }
                                                                    openAt={
                                                                      !childRows &&
                                                                      shownSessionId &&
                                                                      scrollAnchor?.sessionId === shownSessionId
                                                                        ? scrollAnchor
                                                                        : undefined
                                                                    }
                                                                    anchorNow={
                                                                      quick || childRows ? undefined : transcriptAnchor
                                                                    }
                                                                    placeNow={
                                                                      quick || childRows ? undefined : placeTranscript
                                                                    }
                                                                    inViewNow={
                                                                      quick || childRows ? undefined : transcriptInView
                                                                    }
                                                                    onScreenNow={
                                                                      quick || childRows
                                                                        ? undefined
                                                                        : transcriptOnScreen
                                                                    }
                                                                    heldWorkedClosing={
                                                                      quick || childRows ? undefined : heldWorkedClosing
                                                                    }
                                                                    rowsAreCopy={!childRows && drawsCopy(snapshot)}
                                                                    // A prompt goes to the chat, not the subagent shown in its place.
                                                                    sends={childRows ? undefined : sends}
                                                                    onFollowingChange={
                                                                      childRows
                                                                        ? undefined
                                                                        : onTranscriptFollowingChange
                                                                    }
                                                                    onKeepFrom={
                                                                      childRows ? undefined : onTranscriptKeepFrom
                                                                    }
                                                                    onAnchor={
                                                                      quick || childRows || !shownSessionId
                                                                        ? undefined
                                                                        : (anchor) =>
                                                                            postScrollAnchor(
                                                                              shownSessionId,
                                                                              withRecord(
                                                                                anchor,
                                                                                directClient.current,
                                                                                counted.current.transcriptRows,
                                                                              ),
                                                                            )
                                                                    }
                                                                    onFollowingAnchor={
                                                                      quick || childRows || !shownSessionId
                                                                        ? undefined
                                                                        : (anchor) =>
                                                                            postScrollAnchor(
                                                                              shownSessionId,
                                                                              withRecord(
                                                                                anchor,
                                                                                directClient.current,
                                                                                counted.current.transcriptRows,
                                                                              ),
                                                                            )
                                                                    }
                                                                    expanded={folds}
                                                                    showMinimap={minimapVisible}
                                                                    reveal={
                                                                      (revealRow?.child === true) === Boolean(childRows)
                                                                        ? revealRow
                                                                        : undefined
                                                                    }
                                                                    sinceKey={childRows ? undefined : sinceKey}
                                                                    promptAuthor={directClient.current?.presence.selfId}
                                                                    onJumpToSince={jumpToSince}
                                                                    onSeenRows={childRows ? undefined : seenRows}
                                                                    clockOffset={snapshot.clockOffsetMs ?? 0}
                                                                    coldOpen={
                                                                      !childRows && opened.cold
                                                                        ? opened.open
                                                                        : undefined
                                                                    }
                                                                    onColdOpenShown={coldOpenShown}
                                                                    // Still reading the chat: content after a blank first paint fades in (shared/loadFade.ts).
                                                                    loading={transcriptLoading(
                                                                      snapshot,
                                                                      transcriptRows.length,
                                                                      childRows
                                                                        ? {
                                                                            reading:
                                                                              awaitingAntigravityAgentId ||
                                                                              (pulledTranscript
                                                                                ? !workflowTranscript.rows &&
                                                                                  pulledTranscript.loading
                                                                                : ownLoading),
                                                                          }
                                                                        : undefined,
                                                                    )}
                                                                    afterLatest={
                                                                      childRows || snapshot.canLoadNewer
                                                                        ? undefined
                                                                        : afterLatestFooter(
                                                                            showOpenAppCard ? (
                                                                              <OpenAppCard
                                                                                ports={cloudPreviewPortList}
                                                                              />
                                                                            ) : null,
                                                                            trayPlacement === "after-latest-message"
                                                                              ? trayNode
                                                                              : null,
                                                                          )
                                                                    }
                                                                    registry={
                                                                      readOnlySubagent
                                                                        ? noDismissRegistry
                                                                        : chatRegistry
                                                                    }
                                                                    githubRepository={githubRepository}
                                                                    fallbackRepository={
                                                                      pullRequestRef(headerPullRequest?.url ?? "")?.repo
                                                                    }
                                                                    // The Quick Composer has no room for the changes view; file rows stay plain.
                                                                    onOpenDiff={quick ? undefined : openDiff}
                                                                    onToggleActivity={toggleActivity}
                                                                    // A subagent's view: no origin line; its close (in place only) and Resume go in the corner.
                                                                    corner={
                                                                      childRows ? (
                                                                        <SubagentViewCorner
                                                                          view={subagentView}
                                                                          agent={shownAgent}
                                                                          close={!ownSubagentPane}
                                                                        />
                                                                      ) : undefined
                                                                    }
                                                                  />
                                                                )}
                                                              </ChatFindScope>
                                                              {!childRows && (
                                                                <NativeTranscript
                                                                  link={nativeLink}
                                                                  sessionId={shownSessionId}
                                                                />
                                                              )}
                                                              <AnnotationLayer sessionId={shownSessionId} />
                                                            </KeepThoughtsContext.Provider>
                                                          </FailedSendsContext.Provider>
                                                        </StartedMentionsContext.Provider>
                                                      </SubsessionNamesProvider>
                                                    </SessionHoverContext.Provider>
                                                  </SubagentHarnessContext.Provider>
                                                </SubagentClockContext.Provider>
                                              </SubagentStopContext.Provider>
                                            </WaitingOnContext.Provider>
                                          </RunElsewhereContext.Provider>
                                        </PreviewChipsContext.Provider>
                                      </WorkingCountsContext.Provider>
                                    </SubagentPaneContext.Provider>
                                  </SubagentReplyContext.Provider>
                                </SubagentViewsContext.Provider>
                              </SubagentNavContext.Provider>
                            </OfferDefaultsContext.Provider>
                          </SessionCwdContext.Provider>
                        </SessionEditsFromRows>
                      </TurnCountsContext.Provider>
                    </RunInBackgroundContext.Provider>
                  </NewestSteerContext.Provider>
                </SkillWordsContext.Provider>
              </TurnActionsContext.Provider>
            </ShellActionsContext.Provider>
          </ImageViewerContext.Provider>
        </RenderPages.Provider>
      </ArtifactContext.Provider>
    </TranscriptChief.Provider>
  );
  const transcript = (
    <PresentationContext.Provider value={chatPresentation}>
      <ThinkingVerbsContext.Provider value={thinkingVerbs}>
        <SteerChatContext.Provider value={snapshot.sessionId ?? ""}>
          <CapacityWaitContext.Provider value={snapshot.capacityWait}>
            <CloudAgentStartContext.Provider value={cloudAgentStart}>
              <LiveReconnectingContext.Provider value={liveReconnecting}>
                <LiveLinkProgressContext.Provider value={liveLinkProgress}>
                  {transcriptContent}
                </LiveLinkProgressContext.Provider>
              </LiveReconnectingContext.Provider>
            </CloudAgentStartContext.Provider>
          </CapacityWaitContext.Provider>
        </SteerChatContext.Provider>
      </ThinkingVerbsContext.Provider>
    </PresentationContext.Provider>
  );
  // Folder trust's question heads the bottom stack; other asks stay under it (Leo 2026-10-21, P0: a
  // pending trust prompt never blocks answering a question). Permission, question or secret cards ask
  // for an already running turn, and acpmux takes the answer whatever the trust, so hiding them left
  // the turn waiting. A trusted receipt can sit above the next ask.
  // Prompts the folder's trust held go back into the composer first, so the start without a folder
  // carries them in its draft (folderContinuation.ts `copyText`) instead of holding them for a folder
  // the chat no longer has.
  const continueWithoutFolder = useCallback(() => {
    const taken = trustHeldNow.current.takeShown();
    if (taken.length) void giveBackTrustHeld.current(taken);
    return callNative<void>("chat.new", folderContinuationRequest);
  }, []);
  // The same recovery in the declined folder, read-only (folderContinuation.ts).
  const continueReadOnly = useCallback(() => {
    const taken = trustHeldNow.current.takeShown();
    if (taken.length) void giveBackTrustHeld.current(taken);
    return callNative<void>("chat.new", readOnlyContinuationRequest);
  }, []);
  const secret = snapshot.secret;
  // Grouped permissions' chat-wide work runs here, not in the panel, which draws only while a group
  // waits or a line shows: Revoke after Always, with nothing to draw, still revokes.
  const permissionActions = {
    onRetry: () => void callNative("chat.permission_group.retry", {}),
    onRevoke: () => void callNative("chat.permission_chat.revoke", {}),
    onRefresh: () => void callNative("chat.permission_groups.refresh", {}),
  };
  const permissionStill = usePermissionUpkeep(
    snapshot.permissionGroups,
    permissionActions,
    true,
    Boolean(snapshot.sessionId && snapshot.chatAttached && connected && snapshot.connection !== "failed"),
  );
  const hasPermissionGroups = groupsHoldStack(snapshot.permissionGroups, permissionStill);
  // The open question waits for a prompt sent under it (trustQuestionDrawn): a new or idle chat shows none.
  const trustOpen = trustQuestionDrawn(trustAsk.ask, {
    held: trustHeld.rows.some((row) => !row.waking),
    refused: trustAsk.askedOnSend,
    sendOff: trustSendOff,
  });
  // An answered trust question folds out on the fold's clock (conversation/fold.ts), so the stack's
  // top and the rows over it move together instead of dropping in one frame (gallery
  // `agent-pane.bottom-stack` trust-fold-*). While folding it draws the last question, inert, no keys.
  const trustLast = useRef(trustAsk.ask);
  useLayoutEffect(() => {
    if (trustOpen) trustLast.current = trustAsk.ask;
  });
  const trustShown = trustOpen ? trustAsk.ask : trustLast.current;
  const trustFold = useFold(trustOpen, () => !trustOpen, false);
  const liveBottomAsk = Boolean(
    trustOpen || hasPermissionGroups || individualPermission || childAsk || secret || toolCards.length > 0,
  );
  // Pinned questions join the stack but never take the composer's keys (waitingAskStore.ts). A pinned
  // ask that leaves (answered, dismissed, settled) folds out on the same clock (PendingAsks.tsx).
  const pinnedDrawn = useLeavingAsks(pinnedAsks, shownSessionId);
  const bottomStack = bottomAsks(liveBottomAsk, pinnedAsks.length, trustFold.present || pinnedDrawn.leaving.size > 0);
  const hasBottomAsk = bottomStack.holdsKeys;
  // A folder question the next launch's first frame won't draw (only this page's memory holds it, or
  // it is folding away): the relaunch copy omits it, and the whole stack if it is the only card, so the
  // copy's dock matches the live page's at the swap (it drew a 91 px ask the live page did not).
  const trustTransient = trustFold.present && (!trustOpen || !trustAsk.drawnAtLaunch);
  const trustOnlyTransient =
    trustTransient &&
    pinnedDrawn.asks.length === 0 &&
    !hasPermissionGroups &&
    !individualPermission &&
    !childAsk &&
    !secret &&
    toolCards.length === 0;
  // A folder confirmation can be pending while the New Tab stays mounted. Keep the ask there too: the
  // regular composer is hidden behind it, so the prompt would have no Use or Cancel.
  const confirmPendingFolder = useCallback(() => {
    if (!pendingFolder || folderConfirming !== false || folderConfirmInFlight.current) return;
    const pending = pendingFolder;
    const generation = ++folderConfirmGeneration.current;
    // The answer goes only to the chat it was asked in, not one switched to while it saves.
    const asked = { sessionId: pending.sessionId, ...visitOf(trustVisit()) };
    const use = (cwd: string) => {
      if (generation === folderConfirmGeneration.current && inThisVisit(asked, shownSession.current, trustVisit()))
        pending.use(cwd);
      // Stale (another chat, a newer pick): nothing is used, and its sender stops waiting.
      else pending.cancel?.();
    };
    folderConfirmInFlight.current = true;
    setFolderConfirming(asked);
    setFolderAsk(undefined);
    void confirmFolder(callNative, pending.ask, use).then(
      () => {
        if (generation !== folderConfirmGeneration.current) return;
        folderConfirmInFlight.current = false;
        setFolderConfirming(false);
      },
      (error: unknown) => {
        if (generation !== folderConfirmGeneration.current) return;
        folderConfirmInFlight.current = false;
        setFolderConfirming(false);
        // Use stays on the question as its Retry; the host's words go to the log.
        console.warn("agent pane: using the folder failed", error);
        setFolderAsk(
          // retry-prompt-ok: using the folder again starts the chat there (a new session, the person's pick).
          (current) =>
            current ?? {
              ...pending,
              error: knownRefusalText(error) ?? translate("startFolder.failed"),
            },
        );
      },
    );
  }, [folderConfirming, pendingFolder, trustVisit]);
  const cancelPendingFolder = useCallback(() => {
    folderConfirmGeneration.current += 1;
    folderConfirmInFlight.current = false;
    setFolderConfirming(false);
    cancelTrustResend();
    pendingFolder?.cancel?.();
    setFolderAsk(undefined);
  }, [pendingFolder, cancelTrustResend]);
  const folderAskView = pendingFolder ? (
    <NewTabFolderAsk
      ask={pendingFolder.ask}
      agent={
        snapshot.summary?.harness
          ? chatAgentName({ harness: snapshot.summary.harness, model: snapshot.summary.model })
          : t("trust.agent")
      }
      current={freshChat && !snapshot.sessionId ? projectDraft : snapshot.summary?.cwd}
      error={pendingFolder.error}
      confirming={confirmingHere}
      onUse={confirmPendingFolder}
      onCancel={cancelPendingFolder}
    />
  ) : null;
  const trustQuestion =
    trustAsk.ask && trustOpen ? (
      <TrustAsk
        ask={trustAsk.ask}
        agent={
          snapshot.summary?.harness
            ? chatAgentName({ harness: snapshot.summary.harness, model: snapshot.summary.model })
            : t("trust.agent")
        }
        onTrust={trustAsk.trust}
        onTrustRepo={trustAsk.trustRepo}
        onDistrust={trustAsk.distrust}
        onUndo={trustAsk.undo}
        answers={answersTrust}
      />
    ) : undefined;
  const asks = bottomStack.shows ? (
    <div
      className="acpmux-permission acpmux-asks-stack"
      data-leaving={bottomStack.leaving || undefined}
      /* Folder question only; the relaunch copy leaves the stack out, so the next launch won't draw it. */
      {...(trustOnlyTransient ? { [SNAPSHOT_TRANSIENT_ATTRIBUTE]: "" } : {})}
      /* Card tooltips open above it, over the transcript, not the question (#56534). */
      data-tooltip-escape=""
    >
      {pinnedDrawn.asks.length > 0 && (
        <PendingAsks
          asks={pinnedDrawn.asks}
          leaving={pinnedDrawn.leaving}
          onFolded={pinnedDrawn.folded}
          onAnswer={turnActions.answer}
          blocked={turnActions.answerBlock}
          registerKey={turnActions.nextStepKey}
          onDismiss={dismissPinnedAsk}
          asker={turnActions.asker}
        />
      )}
      {trustFold.present && trustShown && (
        <div
          ref={trustFold.ref}
          className="cv-fold acpmux-trust-fold"
          inert={!trustOpen || undefined}
          /* The next launch's first frame won't draw this (useFolderTrustAsk askDrawnAtLaunch): the relaunch copy omits it, as the live page does (chatSnapshot/shared.ts). */
          {...(trustTransient ? { [SNAPSHOT_TRANSIENT_ATTRIBUTE]: "" } : {})}
        >
          <TrustAsk
            ask={trustShown}
            agent={
              snapshot.summary?.harness
                ? chatAgentName({ harness: snapshot.summary.harness, model: snapshot.summary.model })
                : t("trust.agent")
            }
            onTrust={trustAsk.trust}
            onTrustRepo={trustAsk.trustRepo}
            onDistrust={trustAsk.distrust}
            onUndo={trustAsk.undo}
            onContinueWithoutFolder={
              healthLocal &&
              !remoteChat &&
              Boolean(snapshot.sessionId) &&
              !directClient.current?.startsOnSend &&
              trustAsk.ask?.state === "decided" &&
              trustAsk.ask.level === "untrusted" &&
              !isAgentHome(trustAsk.ask.cwd)
                ? continueWithoutFolder
                : undefined
            }
            onContinueReadOnly={
              healthLocal &&
              !remoteChat &&
              Boolean(snapshot.sessionId) &&
              !directClient.current?.startsOnSend &&
              readOnlyHarness(snapshot.summary?.family) &&
              trustAsk.ask?.state === "decided" &&
              trustAsk.ask.level === "untrusted" &&
              !isAgentHome(trustAsk.ask.cwd)
                ? continueReadOnly
                : undefined
            }
            answers={answersTrust}
          />
        </div>
      )}

      {hasPermissionGroups && snapshot.permissionGroups && (
        <PermissionPanel
          state={snapshot.permissionGroups}
          onRespond={(groupId, revision, decision) => {
            void callNative("chat.permission_group.respond", {
              groupId,
              revision,
              decision,
            });
          }}
          {...permissionActions}
          still={permissionStill}
        />
      )}
      {(individualPermission || childAsk || secret || toolCards.length > 0) && (
        <>
          <ToolCards
            cards={toolCards}
            onAnswer={(id, action, value) =>
              void callNative(
                "chat.toolCard.respond",
                value === undefined ? { id, action } : { id, action, value },
              ).catch(() => undefined)
            }
          />
          {individualPermission && (
            <PermissionAsk
              key={individualPermission.permissionId}
              permission={individualPermission}
              shortcuts={cardTakesShortcuts(snapshot.permissionGroups)}
              waiting={snapshot.permissionsWaiting}
              harness={snapshot.summary?.harness}
              fullAccessMode={fullAccessModeName(snapshot.summary)}
              focusComposer={() => composerHandle.current?.focus()}
              shownChat={shownChat}
              alwaysAtSource={chatOnPeer(snapshot)}
              onDraft={(open) => setDraftAsk(open ? individualPermission : undefined)}
            />
          )}
          {childAsk && (
            <ChildAsk
              key={childAsk.ask.permission.permissionId}
              child={childAsk}
              waiting={belowAsks.length - 1}
              shortcuts={cardTakesShortcuts(snapshot.permissionGroups)}
              focusComposer={() => composerHandle.current?.focus()}
              // That chat's tab, or right of this one, as Needs you opens it.
              onOpen={(sessionId) => void callNative("chat.asks.open", { sessionId }).catch(() => undefined)}
            />
          )}
          {secret?.elevation && (
            <ElevationCard
              key={secret.secretId}
              ask={secret}
              agent={
                snapshot.summary?.harness
                  ? chatAgentName({ harness: snapshot.summary.harness, model: snapshot.summary.model })
                  : t("trust.agent")
              }
              onAnswer={answerSecret(secret)}
            />
          )}
          {secret && !secret.elevation && (
            <SecretCard
              key={secret.secretId}
              ask={secret}
              agent={
                snapshot.summary?.harness
                  ? chatAgentName({ harness: snapshot.summary.harness, model: snapshot.summary.model })
                  : t("trust.agent")
              }
              onAnswer={answerSecret(secret)}
            />
          )}
        </>
      )}
    </div>
  ) : null;
  // A fresh chat on another machine has no summary yet: the connection's origin, or a host-marked machine folder list, says where it runs.
  const startsElsewhere =
    remoteChat || snapshot.origin === "remote" || snapshot.origin === "peer" || Boolean(machineFolders);
  // Login command of an agent whose start was refused for sign-in (SwitchNotice's Sign in).
  const switchLoginCommand =
    snapshot.switching?.phase === "failed" && snapshot.switching.code === SIGN_IN_REQUIRED
      ? chatLoginCommand(catalog, snapshot.switching.harness, harnessHealth)
      : undefined;
  // A start that never reached the agent because the acpmux line was down (startFailure.ts `startFailureClearsByItself`) restarts itself, with no card or Retry. Only a lasting one says "Still trying to start <agent>…" (SwitchNotice.tsx).
  const switchFailedByItself =
    snapshot.switching?.phase === "failed" && startFailureClearsByItself(snapshot.switching.code)
      ? snapshot.switching
      : undefined;
  const { stillTrying: switchStillTrying } = useAutoRetry(
    switchFailedByItself,
    () => void callNative("chat.harness.retry").catch(() => undefined),
    { busy: snapshot.switching?.phase === "starting" },
  );
  // A failed folder-harness start says what it waits for instead of the switch's Retry card: Enable (sent from the click, then the chat restarts) or the Trust answer.
  const block =
    blockedHarness &&
    (snapshot.switching?.phase === "failed"
      ? snapshot.switching.harness === blockedHarness.harness
      : !snapshot.sessionId)
      ? blockedHarness
      : undefined;
  const blockedName = block ? (catalog.find((entry) => entry.id === block.harness)?.name ?? block.harness) : undefined;
  const harnessCard = block && (
    <HostError
      message={t(block.reason === "needs-enable" ? "harness.needsEnable" : "harness.needsTrust", {
        agent: blockedName ?? block.harness,
        folder: block.folder,
      })}
      hint={null}
      {...(block.reason === "needs-enable"
        ? {
            action: t("harness.enable"),
            onRetry: () =>
              void callNative("chat.harness.enable", {
                folder: block.folder,
                id: block.harness,
              }).catch(() => undefined),
          }
        : {})}
    />
  );
  // A new chat in a workspace without a folder starts in its private folder (FolderChoice.tsx); the chip's menu says so, and Choose folder… opens the workspace's folder sheet, whose pick also sets the pane's next chats' folder.
  const folderChoiceOffered =
    !pendingFolder &&
    !showNewTab &&
    showsFolderChoice({
      offered: chooseFolder,
      freshChat,
      quick,
      projectDraft,
      sessionId: snapshot.sessionId,
      missingFolder: Boolean(folderNeeded && !snapshot.sessionId),
    });
  const chooseWorkspaceFolder = (request?: BrowseRequest) => {
    setFolderError(undefined);
    return callNative<{ cwd?: string }>("workspace.chooseFolder")
      .then((result) => {
        if (!result?.cwd) return;
        if (!request?.deferPick) {
          setChooseFolder(false);
          void chooseProject(result.cwd);
        }
        return result.cwd;
      })
      .catch((error: unknown) => {
        // A deferred ask's caller (the folder menu) shows the failure with its Retry; one notice, not two.
        if (request?.deferPick) throw error;
        console.warn("agent pane: Choose Folder failed", error);
        // retry-prompt-ok: choosing again opens the native folder chooser, a sheet the person must want.
        setFolderError(knownRefusalText(error) ?? translate("agentHome.chooseFailed"));
        return undefined;
      });
  };
  // A subagent's pane is a tab on the chat's session, so the chat's composer, queue and PR bars there were wrongly the chat's, and typed prompts went to the chat. It draws the subagent's composer instead; the chat passes the prompt on.
  // The draft key is the chat's session plus the pane's subagent id (a workflow agent's run and id). Never the relay target: its harness id, task name and connected chat change later and would remount the composer empty.
  const subagentDraftKey = `${subagentDraftChat}\u0000${shownSubagentId ?? ""}`;
  // A message that didn't reach the chat returns to the subagent's draft (subagentDrafts.ts) with a note over the box, keyed by that draft, until the next send.
  const [subagentFailed, setSubagentFailed] = useState<string>();
  useEffect(() => {
    if (!readOnlySubagent) return;
    return subscribeSubagentDraft(subagentDraftKey, () => setSubagentFailed(subagentDraftKey));
  }, [readOnlySubagent, subagentDraftKey]);
  // The subagent pane's composer is the chat's Composer relayed to the subagent (Composer.tsx `relay`): the draft is the subagent's, and sends go to the chat as a message its agent passes on (subagentMessage.ts). The placeholder names the subagent.
  // Chips (subagents/SubagentForkChips.tsx) replace the chat's: the subagent's real model and mode, read-only, plus Fork with <model>… / <mode>…, which forks its context into a chat in its own tab while both go on (Leo 2026-11-22: "are their permissions/model locked right then and there? does it make sense
  // to be able to reveal the fork or whatever switching model behaviour for it?"). Never a pick of the chat's model or mode.
  const relayedSubagent = readOnlySubagent ? freshAgents.find((entry) => entry.id === shownSubagentId) : undefined;
  const subagentForkId = relayedSubagent?.agentId ?? relayedSubagent?.id;
  const subagentFacts = useMemo(() => {
    if (!readOnlySubagent || workflowRequest) return undefined;
    const summary = snapshot.summary;
    const models = sessionModels(snapshot.catalog, summary);
    return subagentChipFacts(
      {
        family: summary?.family,
        harness: summary?.harness,
        chat: chatName,
        chatModel: summary?.model,
        ...(summary?.model
          ? {
              chatModelName: models.find((model) => model.id === summary.model)?.name,
            }
          : {}),
        modeId: summary?.modes?.currentModeId,
        modes: (summary?.modes?.availableModes ?? []).map((mode) => ({
          ...mode,
          name: mode.name ?? mode.id,
        })),
        models,
        subagentModel: relayedSubagent?.spawnModel ?? relayedSubagent?.model,
        canFork: snapshot.canForkSubagent === true && subagentForkId !== undefined,
      },
      t,
    );
  }, [
    readOnlySubagent,
    workflowRequest,
    snapshot.summary,
    snapshot.catalog,
    snapshot.canForkSubagent,
    chatName,
    relayedSubagent?.spawnModel,
    relayedSubagent?.model,
    subagentForkId,
    t,
  ]);
  const subagentForkIdRef = useRef(subagentForkId);
  useLayoutEffect(() => {
    subagentForkIdRef.current = subagentForkId;
  });
  const forkSubagent = useCallback(
    (target: SubagentForkTarget) => {
      const client = directClient.current;
      const subagentId = subagentForkIdRef.current;
      if (!client || !subagentId) return;
      client
        .forkSubagent({ subagentId, ...target })
        // Opened as every fork opens (openFork.ts): this chat's tail handed over first, so the tab
        // draws on its first frame.
        .then((forked) => openInOwnTab(client, callNative, forked, "tab"))
        .catch((error: unknown) => {
          const reason = knownRefusalText(error);
          if (!reason) console.warn("agent pane: subagent fork failed", error);
          notices.failed(reason ? translate("notice.forkFailedReason", { reason }) : translate("notice.forkFailed"));
        });
    },
    [notices],
  );
  // One component per set of facts; the composer draws it as chips (ComposerRelay `chips`).
  // Off by default (subagentForkChips.experiment.ts `off`): no chips.
  const subagentForkArm = useExperimentArm(subagentForkChipsLook);
  const subagentChips = useMemo(
    () =>
      subagentFacts && subagentForkArm !== "off"
        ? function SubagentChips() {
            return (
              <SubagentForkChips
                facts={subagentFacts}
                {...(subagentFacts.forkModels.length || subagentFacts.forkModes.length ? { onFork: forkSubagent } : {})}
              />
            );
          }
        : undefined,
    [subagentFacts, subagentForkArm, forkSubagent],
  );
  const subagentRelay: ComposerRelay | undefined = readOnlySubagent
    ? {
        ...(subagentChips && { chips: subagentChips }),
        placeholder: t("subagents.messagePlaceholder", {
          name: shownSubagentTarget?.name ?? t("tray.kind.subagent"),
        }),
        handle: subagentComposer,
        initial: subagentDraft(subagentDraftKey),
        onChange: (draft) => keepSubagentDraft(subagentDraftKey, draft),
        subscribe: (listener) => subscribeSubagentDraft(subagentDraftKey, listener),
        // A quote taken while the editor was still being made stays this subagent's, after its draft.
        onUnplacedQuotes: (quotes) => {
          const kept = subagentDraft(subagentDraftKey);
          keepSubagentDraft(subagentDraftKey, {
            ...kept,
            text: [kept.text, ...quotes].filter(Boolean).join("\n\n"),
          });
        },
        attachRefusal: t("subagents.messageTextOnly"),
        ...(sendToSubagent && {
          send: (text: string, attachments: ComposerAttachment[]) => {
            const message = subagentDraftMessage({ text, attachments });
            if (!message) return false;
            const key = subagentDraftKey;
            // Until the chat takes it, the message is kept as in flight so a closed page still hands it on; the prompt is left empty (subagentDrafts.ts).
            const settled = sendingSubagentDraft(key, message);
            keepSubagentDraft(key, { text: "", attachments: [] });
            setSubagentFailed(undefined);
            sendToSubagent(message).then(settled, () => {
              // The message comes back to the prompt whole (afterFailedSend), over the draft kept now.
              restoreSubagentDraft(
                key,
                afterFailedSend(subagentDraft(key), {
                  typed: text,
                  held: attachments,
                  message,
                }),
              );
              settled();
            });
            return true;
          },
        }),
      }
    : undefined;
  // Live-turn notices read one phase (turnPhase.ts), so a resumed attempt's line never sits under an ended turn. No "may be stuck" guess (#45162): a real failure has its card.
  const liveTurnPhase = turnPhase(snapshot);
  // The chat's goal, a composer-hat row (TaskGoalStrip.tsx; goalHat.experiment.ts puts it at the hat's top by default, or its foot). Actions are Codex's `/goal` subcommands; an edit sends `/goal <text>`, replacing the objective.
  const goalNode =
    !showNewTab && composerSnapshot.summary?.goal ? (
      <TaskGoalStrip
        // Own key: sibling HatQuestions is keyed by the chat's id.
        key={`goal:${composerSnapshot.summary.sessionId}`}
        goal={composerSnapshot.summary.goal}
        harness={composerSnapshot.summary.harness}
        command={(action, objective) =>
          callNative("chat.send", {
            text: `/goal ${action === "delete" ? "clear" : action === "edit" ? objective : action}`,
            attachments: [],
          })
        }
      />
    ) : null;
  const goalAtFoot = goalNode !== null && goalHatPlaceArm === "foot";
  // The approved plan stays visible during the build (ApprovedPlanBand.tsx), a hat row under the goal. Leo: "plan pane that stays during the build".
  const approvedPlanNode =
    !showNewTab && composerSnapshot.summary?.approvedPlan ? (
      <ApprovedPlanBand
        key={`approved-plan:${composerSnapshot.summary.sessionId}`}
        chat={composerSnapshot.summary.sessionId}
        plan={composerSnapshot.summary.approvedPlan}
        initiallyOpen={approvedPlanArm === "open"}
      />
    ) : null;
  // Leo, 2026-11-25: "the customization live... in the gui chat". Buttons run the CLI's customize verbs on this Mac (cmux.customize.run), not an agent turn.
  const customizeBarNode =
    !showNewTab && customizeBarArm !== "off" && customizeBarShows(customizeBar.state, customizeBar.outcome) ? (
      <CustomizeBar
        look={customizeBarArm}
        state={customizeBar.state}
        outcome={customizeBar.outcome}
        run={(verb, arg) => void customizeBar.run(verb, arg)}
      />
    ) : null;
  // The dock draws the composer (a draft restored after a refusal stays reachable even when the tab's run shows), with its quiet row: the dock's `data-foot` (bottomStack.css).
  const dockFoot = (!sandboxHoldsChat || sandboxDraftMoved) && !viewedSandbox && (readOnlySubagent || !reviewing);
  // Managed banner's Hide: the chat is the person's again; the composer takes focus.
  const hideManaged = (sessionId: string) => {
    takeOverManaged(sessionId);
    setTakenOverAt(Date.now());
    composerHandle.current?.focus();
  };
  const composer = drawPaneComposer({
    held,
    cloudLast,
    modeFor,
    markDockEdge,
    composerTurnQueue,
    readOnlySubagent,
    subagentRelay,
    subagentDraftKey,
    subagentFailed: subagentFailed === subagentDraftKey,
    t,
    reviewing,
    snapshot,
    dictation,
    cloudHintShown,
    includedZdrTimes: quick ? undefined : includedZdrTimes,
    showNewTab,
    composerModeRows,
    autoArrival: autoArrivalShown,
    autoAddingMachine,
    autoArrivalMove,
    onAutoArrivalDismiss: () => setAutoArrival(undefined),
    autoSendGate,
    cloudHint,
    machineCheck,
    machinePeer,
    catalog,
    machineSelected,
    importError,
    instructionsFailure,
    openInstructions,
    setInstructionsFailure,
    harnessCard,
    startsElsewhere,
    chatSignIns,
    switchLoginCommand,
    switchFailedByItself: switchFailedByItself !== undefined,
    switchStillTrying,
    composerHandle,
    healthStale,
    connectMachine,
    chooseWorkspaceFolder,
    machineName,
    targetSignInHealth,
    harnessHealth,
    healthHarness,
    recheckHealth,
    harnessUpdated,
    setUpdateOffer,
    setSignInNoticeVisible,
    rulesLocal,
    rules,
    folderNeeded,
    directClient,
    setFolderNeeded,
    folderAskView,
    folderChoiceOffered,
    folderError,
    background,
    liveTurnPhase,
    shareNudge,
    setShareOpen,
    notices,
    worktreeCreatingHere,
    heldGitHubDraft,
    worktreeSetupHere,
    worktreeSetupFolder,
    worktreeCreating,
    worktreeError,
    visitNow,
    freshChat,
    startInWorktree,
    setWorktreeError,
    btwFailure,
    cloudV2TurnNotice,
    dismissCloudV2TurnNotice,
    setBtwFailure,
    sandboxUncheckedNotice,
    sandboxUnchecked,
    sandboxElsewhere,
    sandboxHoldsChat,
    sandboxWake,
    setSandboxViewing,
    quick,
    manager,
    shownSessionId,
    hideManaged,
    goalAtFoot,
    goalNode,
    approvedPlanNode,
    approvedPlanAtFoot: approvedPlanArm === "foot",
    customizeBarNode,
    hatQuestionList,
    NO_HAT_QUESTIONS,
    hatQuestionActions,
    trayPlacement,
    trayTucked,
    hatBandKept,
    trayNode,
    trayList,
    waitingAgents,
    trayHandle,
    hatHandle,
    hatPillArm,
    statusCardOpen,
    setStatusCardOpen,
    changesPillNode,
    openImage,
    cloudStarting,
    onCloudStartQueue: queueCloudStartSend,
    composerDrawn,
    queueTranscriptTarget: queueInTranscript ? queueTranscriptTarget : undefined,
    guestsHere,
    composerSnapshot,
    isSideSession,
    switchView,
    handshaken,
    newSession,
    injectedNewSession: injectedStart?.newSession === true,
    ComposerChips,
    reconnectPeer,
    sessionInfo,
    compactChat,
    draft,
    setDraftSettled,
    onNewChatDraft,
    onCloudTyping,
    onCloudMachinePicked,
    wakeOnTyping,
    handleCmuxCommand,
    handleLocalCommand,
    commandState,
    harnessSwitch,
    projectDraft,
    cloudSourceWaiting: cloudSourceWaiting || folderGranting !== 0,
    setCloudSourceWaiting,
    cloudSourcePick,
    checkedOutGitHub,
    cloningGitHub,
    openEmptyProject:
      freshChat && !quick && !remoteChat && sandboxView === undefined && !sandboxDraftMoved
        ? openEmptyProject
        : undefined,
    clearProject: () => {
      folderChoice.current += 1;
      dropFolderRequest.current?.();
      folderContinuation.invalidate();
      continuationProjectGeneration.current += 1;
      folderPick.current += 1;
      setWorktreeCreating(false);
      setCloudSourceWaiting(false);
      setCheckedOutGitHub(undefined);
      dropDeferredGitHub();
      pickedProject.current = undefined;
      setChooseFolder(false);
      setProjectDraft("");
      // No folder picked after a machine refused the last one: the start is asked again there, with none.
      if (peerRefusal) startOnMachine(peerRefusal.peer);
    },
    // A newer pick wins over a still-pending folder request or checkout.
    deferGitHub: (repo: string, candidates: string[]) => {
      folderChoice.current += 1;
      dropFolderRequest.current?.();
      folderContinuation.invalidate();
      continuationProjectGeneration.current += 1;
      folderPick.current += 1;
      setWorktreeCreating(false);
      setFolderAsk(undefined);
      pickedProject.current = undefined;
      dropDeferredGitHub();
      setDeferredGitHub({ repo, candidates });
    },
    dropDeferredGitHub,
    pendingGitHub: deferredGitHub && !remoteChat && !cloudPicked ? deferredGitHub.repo : undefined,
    checkOutGitHubOnSend: (draft: { text: string; attachments: ComposerAttachment[] }) => {
      if (!deferredGitHub || remoteChat || cloudPicked || sandboxPickedNotOffered) return false;
      // A second Return during the checkout holds that prompt in the composer: one checkout per pick.
      if (heldGitHubSend.current !== undefined) return "waiting";
      heldGitHubSend.current = startInWorktree(githubFolder(deferredGitHub.repo), deferredGitHub);
      // The chat shows the prompt at once with the clone as its first step; the composer is free meanwhile.
      if (!draft.text.trim() && draft.attachments.length === 0) return "waiting";
      holdGitHubDraft({ ...draft, repo: deferredGitHub.repo });
      return "held";
    },
    startOnMachine,
    placePicked,
    pickSourceProject: (cwd: string, peer?: string) => {
      if (peer && sandbox.mode === "cloud") applyRunMode("persistent");
      return chooseProject(cwd, peer);
    },
    cloudPicked,
    cloudWakeChat,
    cloudRecovery,
    sandboxing,
    sandboxPickedNotOffered,
    sandboxDraftMoved,
    transcriptFollowing,
    authBlock,
    cloudFolderOnce,
    cloudRetryFolder,
    sendToCloud,
    shellRuns,
    sandbox,
    sandboxNotNow,
    startSandbox,
    setCloudWaking,
    trustHeld,
    trustHeldCwd,
    cardEdit,
    turnRowsShown,
    btwNotes,
    surfaceRef,
    trustHolds,
    claimShellRuns,
    pickedProject,
    remoteChat,
    startingSends,
    offlineSends,
    individualPermission,
    promptLanded,
    cancelOpenInWindow,
    connectedClients,
    trustAsk,
    holdPrompt,
    holdRefused,
    queueReturns,
    sessionIdRef,
    startInBackground,
    heldBack,
    interruptedResumeOwner,
    stopThroughReconnect,
    queueSideChatRef,
    opensSideSessions,
    readQueuedImage,
    chooseProject,
    cloudDraftMachineID,
    offloadChat,
    offloads,
    offloadReasons,
    moveTargets,
    refreshTabState,
    canMove,
    newTabProjects,
    machineFolders,
    extraFolderDraft,
    setExtraFolderDraft,
    localMachineName,
    cloudOfferable,
    onOtherMachine,
    cloudPickedNotOffered,
    ignoreFailure,
    fileRoot,
    searchFiles,
    plusSearchExtensions,
    runPlusSearch,
    captureScreen,
    localCwd,
    uploadFiles,
    localPaths,
    openInWindow,
    hasBottomAsk,
    nextStepFire,
    prompt,
    composerRef,
    composerUnplacedQuotes,
    trustSendOff,
    blockSend,
    cloudSendHeld,
    signInNoticeVisible,
    authPreflightPending,
    composerMic,
    importFile,
    computerUseAsk,
    computerUseAsked,
    setUpComputerUse,
    setComputerUseAsked,
    holdsForComputerUseSetup,
  });
  // While the host recovers nothing shows and the composer stays usable; a failure past its deadline, or a refusal, is one line (HostUnavailableLine). Plain words; acpmux codes and commands go behind Details (hostLine.ts).
  const hostWords = hostLineText(hostFailure, hostError ?? "", t, machineName);
  const hostErrorCard = (
    <Notice id="host-error" tier="error" when={hostErrorSaid}>
      <HostUnavailableLine
        message={hostWords.line}
        detail={hostWords.detail}
        retrying={retryQueued}
        // Retry only where asking now is the person's step: a chat too large to open (after updating cmux), or a machine they brought back. The pane retries its own agent service forever, so no Retry (cmux#60478, a brief forwarded as Leo's, unverified: "retry on its own ... just
        // remove it").
        onRetry={
          hostRefusedTooLarge(hostFailure) || peerLinkFailure(hostFailure) ? () => retryHost.current?.() : undefined
        }
        // The pane retries itself unless that can't change the answer: a chat too large to open, or another build's acpmux holding the socket (only Restart clears it).
        selfRetrying={hostSelfRetrying(
          hostFailure,
          acpmuxRestartOffered,
          hostTroubleSince === undefined ? 0 : Date.now() - hostTroubleSince,
        )}
        restarting={restartingAcpmux}
        onRestart={
          acpmuxRestartOffered
            ? () => {
                // On click the app stops the other binary's daemon (chats kept); the next handshake starts this app's acpmux. No handshake meanwhile: the old daemon persists until it stops.
                void restartGate.run(() => callNative("acpmux.restart"), {
                  cancelRetries: () => cancelRetry.current?.(),
                  changed: setRestartingAcpmux,
                  connected: () => !!directClient.current,
                  ask: () => retryHost.current?.(),
                });
              }
            : undefined
        }
      />
    </Notice>
  );
  // While the pane restores its chat itself, one quiet line says "Restoring sessions…" (host says acpmux restores) or "Reconnecting…" (link really down, `linkDown`). A Restart acpmux in flight keeps its own line.
  // Drawn out of flow in an always-present slot (HostLineSlot), so no state moves a row.
  const hostLine = (
    <HostLineSlot>
      {restartingAcpmux ? (
        hostErrorCard
      ) : (
        <HostRecoveringLine
          linkDown={linkDown && !cloudAsleep}
          restoring={hostRestoring}
          failureShown={hostErrorSaid}
          otherwise={hostErrorCard}
        />
      )}
    </HostLineSlot>
  );
  // Pending Fork Conversation and its Cancel, in the dock and Quick Chat alike: Quick Chat's menu forks too (review of #36979).
  // A model switch names the model it switches to: the held pick's, as the model menu labels it.
  const switchingModel = heldForkPick
    ? (snapshot.catalog
        .find((harness) => harness.id === heldForkPick.harness)
        ?.models.find((model) => model.id === heldForkPick.model)?.name ??
      heldForkPick.model ??
      heldForkPick.name)
    : undefined;
  // Drawn out of flow in an always-present slot (HostLineSlot), as hostLine is, so starting,
  // ticking or ending a fork never shifts the transcript or composer (Leo, 2026-12-18).
  const forkPendingLine = (
    <HostLineSlot>
      {snapshot.forkPending && (
        <ForkPendingLine
          since={snapshot.forkPending.since}
          {...(snapshot.forkPending.switching ? { switching: switchingModel ? { model: switchingModel } : {} } : {})}
          onCancel={() => directClient.current?.cancelFork()}
        />
      )}
    </HostLineSlot>
  );
  // The floating chat's compact bar shows working vs waiting on the user, and the reply's last line.
  let lastReply: (typeof snapshot.rows)[number] | undefined;
  for (let index = snapshot.rows.length - 1; index >= 0 && !lastReply; index--) {
    if (snapshot.rows[index]!.kind === "assistant") lastReply = snapshot.rows[index];
  }
  const floatingSession = findSession(composerSnapshot.sessions, snapshot.sessionId);
  const quickFloating: QuickFloating | undefined = quick
    ? {
        state: floatingHold,
        status: floatingStatus(
          Boolean(snapshot.permission?.pending) ||
            Boolean(
              snapshot.permissionGroups?.groups?.some(
                (group) => group.state === "pending" || group.state === "collecting",
              ),
            ) ||
            floatingSession?.status === "waiting",
          lastReply?.streaming === true || floatingSession?.status === "running",
        ),
        title: composerSnapshot.summary?.title || t("header.agentChat"),
        line: (lastReply?.text ?? "")
          .split("\n")
          .map((part) => part.trim())
          .filter(Boolean)
          .at(-1),
        setOnTop: (onTop) => void callNative(QUICK_MESSAGES.setOnTop, { onTop }).catch(() => undefined),
        setCollapsed: (collapsed) => void callNative(QUICK_MESSAGES.setCollapsed, { collapsed }).catch(() => undefined),
        moveToTab: () => {
          if (snapshot.sessionId) postOpenInWindow(snapshot.sessionId);
        },
        includeContext: () =>
          void callNative(QUICK_MESSAGES.context)
            .then((value) => {
              const chip = contextAttachment(value, t("floating.focusedTab"));
              if (chip) composerHandle.current?.attach(chip);
              composerHandle.current?.focus();
            })
            .catch(() => undefined),
      }
    : undefined;
  const chiefDockEnabled = quick && experimentArm(chiefDock) === "on";
  const quickChiefDock = chiefDockEnabled
    ? {
        sessions: composerSnapshot.sessions,
        currentId: snapshot.sessionId,
        // The person's own queued prompts, as the composer's queue counts them.
        queueCounts:
          snapshot.sessionId && ownQueue(shownQueue).length > 0
            ? new Map([[snapshot.sessionId, ownQueue(shownQueue).length]])
            : undefined,
        steeringIds:
          snapshot.summary?.steering && snapshot.sessionId && ownQueue(shownQueue).length > 0
            ? new Set([snapshot.sessionId])
            : undefined,
        onSelect: selectSession,
        onNewChat: () => void callNative("chat.new", {}).catch(() => undefined),
        onMoveToTab: (sessionId: string) => {
          // Warm for the new tab: this chat if on screen, else what this page already read, handed over by rememberTail when left.
          directClient.current?.handOverCurrentTail();
          void callNative("chat.openTab", {
            sessionId,
            placement: "tab",
          }).catch(() => undefined);
        },
      }
    : undefined;
  if (quick)
    return (
      <ShortcutsContext.Provider value={shortcuts}>
        <section className="acpmux-shell" data-surface="quick">
          <QuickSurface
            transcript={
              snapshot.rows.length > 0 || chatShellRuns.length > 0 || queuedRows.length > 0 || hasQueuedPrompts
                ? transcript
                : undefined
            }
            asks={
              <>
                {asks}
                {hostLine}
                {forkPendingLine}
              </>
            }
            composer={composer}
            floating={quickFloating}
            chiefDock={quickChiefDock}
          />
          {imageView && (
            <ImageViewer
              images={imageView.images}
              index={imageView.index}
              onIndex={(index) => setImageView((current) => current && { ...current, index })}
              onClose={() => setImageView(undefined)}
            />
          )}
        </section>
      </ShortcutsContext.Provider>
    );
  if (paneRenderStart > 0) acpmuxPerf.span("pane.body", performance.now() - paneRenderStart);
  // Sources' Use tools (cx-thur3): only where acpmux can change the chat's tools. Not over the web relay (`remote`): acpmux refuses (`tools.remote`). A subagent's pane is read-only.
  const chatTools =
    snapshot.summary?.toolsMutable && snapshot.summary.tools && snapshot.origin !== "remote" && !readOnlySubagent
      ? {
          rows: snapshot.summary.tools,
          set: (id: string, enabled: boolean) =>
            // l10n-allow: never shown; the row says summary.tools.failed.
            directClient.current?.setTool(id, enabled) ?? Promise.reject(new Error("no connection")),
        }
      : undefined;
  const summaryPanel = (
    // Its Subagents tab draws the transcript's subagent rows: avatars with the harness's mark, and a running one's stop button.
    <SubagentStopContext.Provider value={stopSubagent}>
      <SubagentClockContext.Provider value={snapshot.clockOffsetMs ?? 0}>
        <SubagentHarnessContext.Provider value={knownMark(snapshot.summary?.harness, snapshot.summary?.family)}>
          <SummaryCard
            key={snapshot.sessionId}
            card={summaryCard}
            environment={{
              summary: sessionInfoSubagent
                ? subagentSummary(sessionInfoSummary, sessionInfoSubagent.agent, sessionInfoSubagent.rows)
                : sessionInfoSummary,
              machineName,
              peerKinds: snapshot.peerKinds,
              place: chatPlace(snapshot),
              repository: githubRepository,
              cloudRepositoryAvailable,
              onOpenFolder:
                quick || !sessionInfoLocal
                  ? undefined
                  : (path) =>
                      ignoreFailure(
                        callNative("pane.action", {
                          id: HEADER_ACTIONS.files,
                          cwd: path,
                          mode: "open",
                        }),
                      ),
            }}
            rows={cardRows}
            cwd={snapshot.summary?.cwd}
            changes={quick ? undefined : cardEdit.changes}
            onOpenChanges={toggleLastChanges}
            onOpenOutput={quick ? undefined : openOutput}
            onOpenImage={quick ? undefined : openImage}
            subagents={cardSubagents}
            subsessions={chatSubsessions}
            background={cardBackground}
            sessions={cardSessions}
            // Picks are this computer's files: only for a chat whose folder is here (not a peer's or another host's) and not Quick Chat. A subagent's pane has no composer to attach to.
            onAttach={
              localCwd && !quick && !readOnlySubagent ? () => void attachLinks().catch(() => undefined) : undefined
            }
            tools={chatTools}
            workflows={workflows}
            workflowActionsFor={workflowActionsFor}
            onOpenSessionInfo={openSummarySection}
          />
        </SubagentHarnessContext.Provider>
      </SubagentClockContext.Provider>
    </SubagentStopContext.Provider>
  );
  const contextSaveFn = contextSave(snapshot, directClient.current, contextSessionId);
  const contextPage = (
    <ContextScreen
      load={loadContext}
      {...(contextSaveFn ? { save: contextSaveFn } : {})}
      onClose={() => setContextOpen(false)}
    />
  );
  const harnessesPage = (
    <HarnessesScreen
      catalog={pickerCatalog}
      acpmux={snapshot.catalog}
      {...(harnessFolder ? { cwd: harnessFolder } : {})}
      callNative={harnessesNative}
      checking={harnessesChecking}
      refreshCatalog={pickerState.refresh}
      onClose={() => {
        setupContinuation.current = undefined;
        setupStart.current = undefined;
        setHarnessesOpen(false);
      }}
      {...(setupContinuation.current
        ? {
            onStartChat: (harness: string) => {
              const resume = setupContinuation.current;
              setupContinuation.current = undefined;
              setupStart.current = resume ? { harness, resume } : undefined;
              setHarnessesOpen(false);
            },
          }
        : {})}
      onStart={() => {
        setupContinuation.current = undefined;
        setupStart.current = undefined;
        setHarnessesOpen(false);
        setNewTab(undefined);
      }}
    />
  );
  const postOnboardingAgentsNode =
    postOnboardingAgentsOpen && showNewTab && newTab !== undefined && !newTab.history && !newTab.startsRemote ? (
      <PostOnboardingAgents
        catalog={pickerCatalog}
        acpmux={snapshot.catalog}
        {...(harnessFolder ? { cwd: harnessFolder } : {})}
        callNative={harnessesNative}
        checking={harnessesChecking}
        initialHealthRows={healthRows}
        refreshCatalog={pickerState.refresh}
        onDismiss={() => setPostOnboardingAgentsOpen(false)}
      />
    ) : undefined;
  const framesDock = quick ? undefined : (
    <FramesDock
      pane={framesPaneKey(snapshot.sessionId)}
      latest={latestFrame}
      working={snapshot.isWorking === true}
      onOpen={openImage}
    />
  );
  const pane = drawPaneBody({
    held,
    cloudLast,
    modeFor,
    framesDock,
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
    freshView,
    heldGitHubDraft,
    emptyChatComposerPosition,
    reviewing,
    inspectorOpen,
    summaryCard,
    jumpPlaceArm,
    composerPlaceArm,
    trayHandle,
    hatPill: trayPlacement === "tray" && trayTucked && trayNode ? hatPillArm : undefined,
    chatMinimapBeside,
    hasBottomAsk,
    setPaneMain,
    setToastTop,
    harnessesOpen,
    postOnboardingAgentsNode,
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
    initialNewProject: emptyProjectPage !== undefined && emptyProjectPage === newTab,
    cloudPickPending,
    takeCloudPick,
    cloudHintShown,
    cloudHint,
    newTabRunMode,
    onNewTabProject,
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
    shellCardUnder,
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
    sandboxView,
    sandboxHoldsChat,
    chatTones,
    chatAgentNames,
    chatAgentOpen,
    backgroundTaskOutput,
    tourHere,
    startTourTask,
    transcript,
    displayAnchor,
    setDisplayAnchor,
    closeInspector,
    sendPerf,
    readInspectorHistory,
    setDock,
    dockFoot,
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
    backgroundListing: listedSubagents.loading,
    backgroundOmittedFinished: processRegistry.omitted ?? 0,
    backgroundHasMoreFinished: processRegistry.hasMoreFinished ?? false,
    backgroundLoadingMoreFinished: processRegistry.loadingMoreFinished ?? false,
    onLoadMoreBackgroundFinished: processRegistry.loadMoreFinished,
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
    toolCommands,
    holdsForComputerUseSetup,
    // Each pair as the render narrowed it (PaneBody.tsx `NewTabShown`, `CloudStartShown`).
    ...(showNewTab && newTab !== undefined
      ? { showNewTab: true as const, newTab }
      : { showNewTab: false as const, newTab }),
    ...(cloudStartShown ? { cloudStartShown, cloudStart } : { cloudStartShown, cloudStart }),
  });
  return (
    <SignInContext.Provider value={signIn}>
      <ChatAccountsContext.Provider value={chatAccounts}>
        <UpdateOfferContext.Provider value={updateOffer}>
          <HarnessUpdatesContext.Provider value={harnessUpdates}>
            <AgentProgressContext.Provider value={progressStore}>
              <OpenBackgroundTasks.Provider value={quick ? undefined : openBackgroundTask}>
                <ClaudeConnectContext.Provider value={modelConnect}>
                  <TranscriptRowsContext.Provider value={rowsRef}>
                    <ModelSwitchCatalog.Provider value={catalog}>
                      <RenderActionContext.Provider value={renderActionContext}>
                        <NoticeSlot>{pane}</NoticeSlot>
                      </RenderActionContext.Provider>
                    </ModelSwitchCatalog.Provider>
                    {/* The shared-data consent sheet, whoever asked for it (cloudV2Inference.ts). */}
                    <InferenceConsentHost />
                  </TranscriptRowsContext.Provider>
                </ClaudeConnectContext.Provider>
              </OpenBackgroundTasks.Provider>
            </AgentProgressContext.Provider>
          </HarnessUpdatesContext.Provider>
        </UpdateOfferContext.Provider>
      </ChatAccountsContext.Provider>
    </SignInContext.Provider>
  );
}
