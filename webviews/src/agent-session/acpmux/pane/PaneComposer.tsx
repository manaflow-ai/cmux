// AcpmuxPane's composer tree (RFD 0046 step 2.2): bottom-stack notices, hat and composer, or a subagent pane's
// composer. A plain render function called inline, so no component boundary; hooks stay in AcpmuxPane, no state here.
import {
  cloudInference,
  INCLUDED_MARK,
  includedOffer,
  useCloudInference,
} from "../cloudV2Inference";
import { IncludedZdrHint } from "../IncludedZdrHint";
import { includedZdrHint } from "../includedZdrHintModel";
import { CloudLimitActions } from "../CloudLimitActions";
import type React from "react";
import type { HarnessCatalog } from "../catalog";
import type { useTrustHeldPrompts } from "../trustHeld";
import type { useCloudChatRecovery } from "../useCloudChatRecovery";
import type { useSessionInfo } from "../session-info/useSessionInfo";
import type { useBackgroundNotice } from "../conversation/backgroundNotice";
import type { useStopThroughReconnect } from "../stopThroughReconnect";
import type { clientWaiter } from "../lostPrompt";
import type { DefaultComposerChips } from "./ComposerChips";
import { ShareNudge } from "../share/ShareNudge";
import { chatOnThisMac, chatPlace } from "../chatMachine";
import { thisMacName, type ConnectKind, type OffloadKind } from "../environments";
import { sayActionRefusal } from "../actionRefusal";
import { isTrustRefusal, type AcpmuxDirectClient } from "../direct";
import { postNative } from "../native";
import { knownRefusalText } from "../transportErrors";
import { INSTALL_COMMANDS } from "../harnesses/harnessRows";
import { heldPick } from "../newtab/draftFolder";
import { startThenSend } from "./firstSend";
import { cloudSendAgent } from "../cloudModePick";
import { rememberStartedProject, rememberCloudPick } from "../newtab/startedProject";
import { markDocumentBecameChat } from "../newtab/bootHandoff";
import { writePersistedDraft } from "../composerDraft";
import { Composer, type ComposerHandle, type ComposerRelay, type ComposerWake } from "../Composer";
import type { BrowseRequest } from "../browseProject";
import { restoreComposerDraft, restoreComposerPrompts } from "../composerRestore";
import { openPicker } from "../pickerOpeners";
import { startRefusalRoute } from "../startRefusal";
import { paneKnowsNewChat } from "../locationRow";
import { translate, type Translate } from "../i18n";
import { inThisVisit, type useFolderTrustAsk, composerTrustBlock } from "../useFolderTrustAsk";
import { bindsHeldSendNow } from "../heldSendBinding";
import { TrayPullTab } from "../subagents/TrayPullTab";
import { pullTabCounts } from "../subagents/trayPullTabModel";
import { isWaitingForWords, type Dictation } from "../dictation";
import { SIDE_COMMAND } from "../composer/sendMenuModel";
import { DictationNotice } from "../DictationNotice";
import { DATE, THINKING, WORKING } from "../conversation/turns";
import { switchForks } from "../conversation/messageMenu";
import { cloudAgentPick, cloudStartPick } from "../cloudAgentPick";
import type { CloudLastPick } from "../cloudLastPick";
import type { NewChatModeBucket } from "../newChatMode";
import { ImageViewerContext } from "../conversation/imageViewerContext";
import { HarnessStatusCard } from "../HarnessStatusCard";
import { cloudStartFolder, cloudPickExtras } from "../cloudRun";
import { cloneRepository } from "../startFolderModel";
import { settingsLink } from "../links";
import type { CloudV2TurnRefusal } from "../cloudV2StartRefused";
import { rememberNewChatPlace } from "../lastNewChatPlace";
import { HarnessHealthNotice } from "../HarnessHealthNotice";
import { Notice } from "../NoticeSlot";
import { Button } from "../../../ui/Button";
import { AutoResumeNotice } from "../AutoResumeNotice";
import { AutoSizeDock } from "../place/PlaceMounts";
import { liveAutoResume, type TurnPhase } from "../turnPhase";
import { RulesNotice } from "../RulesNotice";
import { composerShell, shellContextAttachments, type ShellRuns } from "../shell/shellRuns";
import { SwitchNotice } from "../SwitchNotice";
import { BACKGROUND_NOTICE_TEXT } from "../conversation/backgroundNotice";
import { InstructionsNotice, type InstructionsFailure } from "../header/InstructionsNotice";
import { FolderChoice } from "../FolderChoice";
import { WorktreeFailure } from "../startFolder";
import { WorktreeSetupNotice } from "../worktreeSetup";
import type { HeldCloneDraft } from "../localCloneStart";
import { MissingFolder } from "../missingFolder";
import { chooseChatFolder } from "../missingFolderModel";
import { ManagedBanner } from "../ManagedBanner";
import { PaneNotices } from "../PaneNotices";
import { PlanScopeDriftNotice } from "../PlanScopeDriftNotice";
import { ComputerUseSetupNotice } from "../computerUse/ComputerUseSetupNotice";
import type { ComputerUseHold, ComputerUsePlace } from "../computerUse/computerUseState";
import { bridgeGone } from "../watchBannerModel";
import { cmuxCommandRefusal, type CmuxCommand, type CmuxCommandResult } from "../cmuxCommands";
import { heldSendNotice } from "../sendFailure";
import { lostPrompt, resentAfterLoss, keepLostPrompt } from "../lostPrompt";
import { giveBackUnlessRecorded } from "../handedBack";
import { guestMention } from "../mentionItems";
import { clearHeldFork, sendHeldFork, heldFork } from "../forkHold";
import { CloudChatHint } from "../CloudChatHint";
import { AutoArrival, AutoAddingMachineLine } from "../AutoWhere";
import { AUTO_LOOK, type AutoLanding } from "../autoWhereModel";
import type { StringKey } from "../i18n";
import { callNative } from "../callNative";
import { editQueued, openSenderChat } from "../rows/rowActions";
import { HatQuestions, type HatQuestionActions } from "../question/HatQuestions";
import { hatShows, type HatQuestion } from "../question/hatModel";
import {
  keptInChat,
  removeQueued,
  sendWhenTaken,
  heldRefusal,
  heldGoesAfterTrust,
  type SentFrom,
} from "./sendHost";
import { untilAcpmuxTakesSends, paneSends } from "../sendWhenReady";
import { keptAttachments, postComposerFilled } from "./draftHost";
import { withdrawForTypedReply } from "./hatHost";
import type { AcpmuxSnapshot, AcpmuxRow, AcpmuxPermission } from "../model";
import type { RunMode, SandboxRun, SandboxTab, AutoRow } from "../sandboxRun";
import type { CloudEnvironmentPick } from "../cloudEnvironmentChoice";
import type { CloudChatHintState } from "../cloudChatHintModel";
import type { MachineHarnessCheck } from "../machineHarnesses";
import { type CloudSignIn, refusedStartSignIn } from "../cloudAgentLogin";
import type { HarnessHealth, UpdateOffer } from "../harnessHealthNoticeModel";
import type { ForumRule } from "../rulesNoticeModel";
import type { ShareNudgeState } from "../share/shareNudgeModel";
import type { PaneNotices as PaneToasts } from "../paneToasts";
import type { ManagedBy } from "../managedBy";
import type { SubagentTrayPlacement } from "../subagents/subagentTrayPlacement";
import type { TrayItem } from "../subagents/runningTray";
import type { TrayHandleSide } from "../chatDisplay";
import { hatPillInMiddle, hatPillQuiet, type HatPillPlace } from "../hatPillPlace.experiment";
import type { SwitchView, HarnessSwitch } from "../harnessSwitch";
import type { CloudMachine } from "../cloudMachines";
import type { ComposerAttachment, DroppedKind, KnownPaths } from "../attachments";
import type { SendGesture } from "../heldPrompt";
import type { LocalCommand } from "../localCommands";
import type { SendToCloud } from "./useCloudSend";
import type { TurnFile } from "../diffTypes";
import type { PathRef } from "../diff";
import type { BtwNotes } from "../aside/btwNotes";
import type { PaneSurface } from "../paneSurface";
import type { StartingSends } from "../startingSends";
import { untilLinked, type OfflineSends } from "../offlineSends";
import type { HeaderMoveTarget } from "../header/headerState";
import type { Project } from "../ProjectChooser";
import type { ExtraFolderDraft } from "../extraFolders";
import type { FileSearchSource } from "../fileSearchModel";
import type { ComposerPlusExtension, CaptureMode } from "../composerPlusRegistry";
import type { UploadProgressReport, UploadResult } from "../cloudUploads";
import type { MarkdownFieldHandle } from "../MarkdownField";
import { commandPlace } from "../commandPlace";
import type { Held } from "./paneHeld";

/// A failed worktree start and where (App.tsx `worktreeError`).
type WorktreeError = {
  cwd: string;
  sessionId?: string;
  visit?: string;
  github?: { repo: string; candidates: string[] };
  message?: string;
};

/// Values AcpmuxPane's render hands its composer tree.
export type PaneComposerDeps = {
  /// One stable caller per place for an inline callback (paneHeld.ts), so a token draws no chrome.
  held: Held;
  /// Dock focus edge (App.tsx `markDockEdge`): composer reports focus-visible in its card.
  markDockEdge: (lit: boolean) => void;
  readOnlySubagent: boolean;
  /// The Composer relayed to the subagent a subagent pane shows (Composer.tsx `relay`).
  subagentRelay: ComposerRelay | undefined;
  subagentDraftKey: string;
  /// A message to the subagent did not reach the chat: a note shows over the box.
  subagentFailed: boolean;
  /// acpmux's queue for the queued cards, same list while it holds the same prompts.
  composerTurnQueue: AcpmuxSnapshot["queue"];
  t: Translate;
  reviewing: boolean;
  snapshot: AcpmuxSnapshot;
  dictation: Dictation;
  cloudHintShown: boolean;
  /// The zero data retention hint (includedZdrHintModel.ts): its multiplier while it shows, else undefined.
  includedZdrTimes: number | undefined;
  showNewTab: boolean;
  composerModeRows: {
    onMode: (mode: RunMode) => void;
    sandbox?: false | undefined;
    mode: RunMode;
    environment: CloudEnvironmentPick;
    auto?: AutoRow;
  };
  /// Where Auto put this page's chat (AutoArrival), or `deciding` while the daemon answers.
  autoArrival: AutoLanding | "deciding" | undefined;
  autoAddingMachine: StringKey | undefined;
  /// The arrival line's move is offered now (the chat's move menu offers it).
  autoArrivalMove: boolean;
  onAutoArrivalDismiss: () => void;
  /// Auto picked: the daemon decides where Send goes first (App.tsx `autoSendGate`).
  autoSendGate: {
    picked: boolean;
    holds: () => boolean;
    cloudStart: () => { autoLanding?: AutoLanding };
    once: <A extends unknown[], R>(send: (...args: A) => R) => (...args: A) => R;
  };
  cloudHint: CloudChatHintState;
  machineCheck: MachineHarnessCheck;
  machinePeer: string | undefined;
  catalog: HarnessCatalog;
  machineSelected: string | undefined;
  importError: string | undefined;
  instructionsFailure: { cwd: string; failure: InstructionsFailure } | undefined;
  openInstructions: (cwd: string, name: string) => void;
  setInstructionsFailure: React.Dispatch<
    React.SetStateAction<{ cwd: string; failure: InstructionsFailure } | undefined>
  >;
  harnessCard: React.JSX.Element | undefined;
  startsElsewhere: boolean;
  chatSignIns: {
    cloudSignIn: CloudSignIn | undefined;
    apiKeySignIn: CloudSignIn | undefined;
    refusedSignIn: CloudSignIn | undefined;
    localRefusedSignIn: CloudSignIn | undefined;
    healthSignIn: CloudSignIn | undefined;
  };
  switchLoginCommand: string | undefined;
  /// A failed start that retries by itself (startFailure.ts): no card until it lasts.
  switchFailedByItself: boolean;
  /// The start kept failing past the hold (useAutoRetry): its card says it is still trying.
  switchStillTrying: boolean;
  composerHandle: React.RefObject<ComposerHandle | null>;
  healthStale: React.RefObject<boolean>;
  connectMachine: (kind: ConnectKind) => undefined;
  chooseWorkspaceFolder: (request?: BrowseRequest) => Promise<string | undefined>;
  machineName: string | undefined;
  targetSignInHealth: HarnessHealth | undefined;
  harnessHealth: HarnessHealth | undefined;
  healthHarness: string | undefined;
  recheckHealth: () => void;
  setUpdateOffer: React.Dispatch<React.SetStateAction<UpdateOffer | undefined>>;
  setSignInNoticeVisible: React.Dispatch<React.SetStateAction<boolean>>;
  rulesLocal: boolean;
  rules: ForumRule[];
  folderNeeded: { reason: string; error?: string | undefined } | undefined;
  directClient: React.RefObject<AcpmuxDirectClient | undefined>;
  setFolderNeeded: React.Dispatch<
    React.SetStateAction<{ reason: string; error?: string | undefined } | undefined>
  >;
  folderAskView: React.JSX.Element | null;
  folderChoiceOffered: boolean;
  folderError: string | undefined;
  background: ReturnType<typeof useBackgroundNotice>;
  liveTurnPhase: TurnPhase;
  shareNudge: ShareNudgeState;
  setShareOpen: React.Dispatch<React.SetStateAction<boolean>>;
  notices: PaneToasts;
  /// A started chat's Local, Cloud, Auto chips (undefined in the floating chat or before a session): one element per
  /// chat and toast sink, so unchanged pane renders pass the same one.
  placeControl: React.ReactNode | undefined;
  worktreeCreatingHere: boolean;
  /// The prompt the chat shows with its clone step (LocalCloneStart): the line above the composer would say it twice.
  heldGitHubDraft: HeldCloneDraft | undefined;
  worktreeSetupHere: boolean;
  worktreeSetupFolder: string | undefined;
  worktreeCreating:
    | false
    | { sessionId?: string | undefined; visit?: string | undefined; repo?: string | undefined };
  worktreeError: WorktreeError | undefined;
  visitNow: string | symbol | undefined;
  freshChat: boolean;
  startInWorktree: (cwd: string, github?: { repo: string; candidates: string[] }) => void;
  setWorktreeError: React.Dispatch<React.SetStateAction<WorktreeError | undefined>>;
  btwFailure: { sessionId: string; reason: string } | undefined;
  cloudV2TurnNotice: CloudV2TurnRefusal | undefined;
  dismissCloudV2TurnNotice: () => void;
  setBtwFailure: React.Dispatch<
    React.SetStateAction<{ sessionId: string; reason: string } | undefined>
  >;
  sandboxUncheckedNotice: boolean;
  sandboxUnchecked: React.JSX.Element;
  sandboxElsewhere: SandboxRun | undefined;
  sandboxHoldsChat: boolean;
  sandboxWake: React.RefObject<ComposerWake | undefined>;
  setSandboxViewing: React.Dispatch<React.SetStateAction<boolean>>;
  quick: boolean;
  manager: ManagedBy | undefined;
  shownSessionId: string | undefined;
  hideManaged: (sessionId: string) => void;
  goalAtFoot: boolean;
  goalNode: React.JSX.Element | null;
  /** The approved plan's band (ApprovedPlanBand.tsx) under the goal; null with none. */
  approvedPlanNode?: React.JSX.Element | null;
  /** The approved plan at the hat's foot, over the composer (approvedPlan.experiment.ts). */
  approvedPlanAtFoot?: boolean;
  /** A live customization's bar (customizeBar/CustomizeBar.tsx) over the composer; null with none. */
  customizeBarNode?: React.JSX.Element | null;
  hatQuestionList: readonly HatQuestion[];
  NO_HAT_QUESTIONS: readonly HatQuestion[];
  hatQuestionActions: HatQuestionActions;
  trayPlacement: SubagentTrayPlacement;
  trayTucked: boolean;
  /// Tucked in a chat that can have a hat: its band is kept with nothing running (App.tsx `hatBandKept`).
  hatBandKept: boolean;
  trayNode: React.JSX.Element | null;
  trayList: TrayItem[];
  waitingAgents: Set<string>;
  trayHandle: TrayHandleSide;
  /// Where the tucked hat's pill stands: trayHandle, or aside when the jump stack takes the center
  /// (hatSide, hatPillPlace.experiment.ts).
  hatHandle: TrayHandleSide;
  hatPillArm: HatPillPlace;
  statusCardOpen: boolean;
  /// Changes pill over the composer (session-info/EnvironmentCard.tsx ChangesPill), null when off.
  changesPillNode: React.JSX.Element | null;
  setStatusCardOpen: React.Dispatch<React.SetStateAction<boolean>>;
  openImage: (src: string, alt: string, path?: string) => void;
  cloudStarting: boolean;
  cloudLast: CloudLastPick | undefined;
  modeFor: (bucket: NewChatModeBucket, harness: string | undefined) => string | undefined;
  /// Return during a Cloud start queues the message for the started chat; false: it waits.
  onCloudStartQueue?: (text: string) => boolean;
  composerDrawn: AcpmuxSnapshot;
  guestsHere: boolean;
  composerSnapshot: AcpmuxSnapshot;
  isSideSession: boolean;
  switchView: SwitchView;
  handshaken: boolean;
  newSession: boolean;
  ComposerChips: React.ComponentType<{ snapshot: AcpmuxSnapshot }> | typeof DefaultComposerChips;
  reconnectPeer: (peer: string) => Promise<unknown>;
  sessionInfo: ReturnType<typeof useSessionInfo>;
  /// The agent's /compact for this chat (App.tsx `compactChat`), for the context card's Compact row.
  compactChat: (() => void) | undefined;
  draft: string | undefined;
  setDraftSettled: React.Dispatch<React.SetStateAction<string | undefined>>;
  onNewChatDraft: (text: string) => Promise<unknown>;
  onCloudTyping: (text: string, sessionId?: string) => void;
  onCloudMachinePicked: (machine: CloudMachine | undefined) => void;
  wakeOnTyping: (text: string) => void;
  handleCmuxCommand: (
    command: CmuxCommand,
    typedArgs?: string,
    fresh?: boolean,
    attachments?: ComposerAttachment[],
    gesture?: SendGesture,
  ) => CmuxCommandResult;
  handleLocalCommand: (command: LocalCommand) => boolean;
  commandState: (fresh: boolean) => Parameters<typeof cmuxCommandRefusal>[2];
  harnessSwitch: HarnessSwitch;
  projectDraft: string | undefined;
  cloudSourceWaiting: boolean;
  setCloudSourceWaiting(waiting: boolean): void;
  cloudSourcePick(cwd: string | undefined): string | undefined;
  checkedOutGitHub: { cwd: string; name: string } | undefined;
  cloningGitHub: string | undefined;
  clearProject(): void;
  /// A GitHub repo picked with This Mac picked: chip choice only, checked out when Return sends.
  deferGitHub(repo: string, candidates: string[]): void;
  /// Drops that pick (another machine picked).
  dropDeferredGitHub(): void;
  /// The repository the chip names while it waits for Return.
  pendingGitHub: string | undefined;
  /// Return on a GitHub repo chosen with This Mac picked: starts its checkout and holds the prompt until it is the
  /// folder. `held`: the prompt left the composer and the chat shows it with the clone as its first step
  /// (LocalCloneStart, cmux#76281); `waiting`: it stays in the composer. False when the chip names no such repo.
  checkOutGitHubOnSend(draft: {
    text: string;
    attachments: ComposerAttachment[];
  }): false | "held" | "waiting";
  openEmptyProject: (() => void) | undefined;
  pickSourceProject(cwd: string, peer?: string): Promise<void>;
  cloudPicked: boolean;
  cloudWakeChat: string | undefined;
  cloudRecovery: ReturnType<typeof useCloudChatRecovery>;
  sandboxing: boolean;
  sandboxPickedNotOffered: boolean;
  sandboxDraftMoved: boolean;
  transcriptFollowing: () => boolean;
  authBlock: string | undefined;
  cloudFolderOnce: React.RefObject<{ cwd: string } | { home: true } | undefined>;
  cloudRetryFolder: React.RefObject<{ cwd: string } | { home: true } | undefined>;
  sendToCloud: SendToCloud;
  shellRuns: ShellRuns;
  sandbox: SandboxTab;
  sandboxNotNow: "sandbox_spent" | "unavailable_now";
  startSandbox: (
    text: string,
    attachmentCount: number,
    harness: string | undefined,
  ) => string | boolean;
  setCloudWaking: React.Dispatch<React.SetStateAction<boolean>>;
  trustHeld: ReturnType<typeof useTrustHeldPrompts>;
  trustHeldCwd: string | undefined;
  cardEdit: {
    turn: { key: string; rowId: string; files: TurnFile[]; pathsOnly: PathRef[] } | undefined;
    changes:
      | {
          files: readonly TurnFile[];
          root: string | undefined;
          additions: number;
          deletions: number;
          outside: boolean;
        }
      | undefined;
  };
  turnRowsShown: AcpmuxRow[];
  btwNotes: BtwNotes;
  surfaceRef: React.RefObject<PaneSurface>;
  trustHolds: boolean;
  claimShellRuns: React.RefObject<boolean>;
  pickedProject: React.RefObject<string | undefined>;
  remoteChat: boolean;
  startingSends: StartingSends;
  offlineSends: OfflineSends;
  individualPermission: AcpmuxPermission | undefined;
  promptLanded: React.RefObject<() => void>;
  cancelOpenInWindow: () => void;
  connectedClients: ReturnType<typeof clientWaiter<AcpmuxDirectClient>>;
  trustAsk: ReturnType<typeof useFolderTrustAsk>;
  holdPrompt: React.RefObject<(() => void) | undefined>;
  holdRefused: React.RefObject<
    (text: string, attachments: ComposerAttachment[], error: unknown, sentFrom: SentFrom) => void
  >;
  sessionIdRef: React.RefObject<string | undefined>;
  startInBackground: (text: string, taken: Promise<unknown>) => void;
  heldBack: React.RefObject<{ text: string; attachments: ComposerAttachment[] }[] | undefined>;
  interruptedResumeOwner:
    | { sessionId: string; rowId: string; family: string | undefined }
    | undefined;
  stopThroughReconnect: ReturnType<typeof useStopThroughReconnect>;
  queueSideChatRef: React.RefObject<
    ((promptId: string, prompt: string) => Promise<boolean>) | undefined
  >;
  opensSideSessions: boolean;
  readQueuedImage: (id: string) => Promise<string | undefined>;
  chooseProject: (
    cwd: string,
    peer?: string,
    refused?: () => void,
    accepted?: (folder: string) => void,
  ) => Promise<void>;
  cloudDraftMachineID: React.RefObject<string | null | undefined>;
  offloadChat: (kind: OffloadKind, session?: string) => void;
  offloads: ("move" | "bringBack")[];
  offloadReasons: Readonly<Partial<Record<OffloadKind, string>>>;
  moveTargets: readonly HeaderMoveTarget[];
  moveChatToMachine: (machine: string, session: string | undefined) => void;
  refreshTabState: () => undefined;
  canMove: boolean;
  newTabProjects: Project[];
  machineFolders: Project[] | undefined;
  extraFolderDraft: ExtraFolderDraft | undefined;
  setExtraFolderDraft: React.Dispatch<React.SetStateAction<ExtraFolderDraft | undefined>>;
  localMachineName: string | undefined;
  cloudOfferable: boolean;
  onOtherMachine: boolean;
  cloudPickedNotOffered: boolean;
  ignoreFailure: (result: Promise<unknown>) => undefined;
  fileRoot: string | undefined;
  searchFiles: FileSearchSource;
  plusSearchExtensions: ComposerPlusExtension[];
  runPlusSearch: (id: string) => void;
  captureScreen: (mode: CaptureMode) => Promise<File | undefined>;
  localCwd: string | undefined;
  uploadFiles: (
    files: File[],
    cancelled?: (index: number) => boolean,
    progress?: UploadProgressReport,
  ) => Promise<UploadResult>;
  localPaths: (
    kind: DroppedKind,
    files: File[],
    gestureAt?: number,
  ) => Promise<KnownPaths | undefined>;
  openInWindow: (sent: boolean) => void;
  hasBottomAsk: boolean;
  nextStepFire: { fire: () => void } | undefined;
  prompt: React.RefObject<MarkdownFieldHandle | null>;
  composerRef: (handle: ComposerHandle | null) => void;
  composerUnplacedQuotes: (quotes: string[]) => void;
  trustSendOff: boolean;
  blockSend: boolean;
  cloudSendHeld: boolean;
  signInNoticeVisible: boolean;
  authPreflightPending: boolean;
  composerMic: React.JSX.Element;
  importFile: (file: File) => Promise<void>;
  /// Computer Use setup notice raised by a held `@computer-use` send (undefined while none).
  computerUseAsk: ComputerUseHold | undefined;
  /// Where the held send was going: the notice (and its Set Up) shows only while this composer
  /// still sends there, never after a switch to Cloud or another machine.
  computerUseAsked: ComputerUsePlace | undefined;
  setUpComputerUse: () => void;
  setComputerUseAsked: React.Dispatch<React.SetStateAction<ComputerUsePlace | undefined>>;
  /// Whether a send of `text` from `place` waits for Computer Use (App.tsx, #48541).
  holdsForComputerUseSetup: (
    text: string,
    toast?: boolean,
    place?: ComputerUsePlace,
    opensSetup?: boolean,
  ) => boolean;
};

/// The pane's composer tree: a subagent pane's relayed Composer, or (unless reviewing) the bottom
/// stack of notices, hat and Composer.
export function drawPaneComposer({
  held,
  markDockEdge,
  composerTurnQueue,
  readOnlySubagent,
  subagentRelay,
  subagentDraftKey,
  subagentFailed,
  t,
  reviewing,
  snapshot,
  dictation,
  cloudHintShown,
  includedZdrTimes,
  showNewTab,
  composerModeRows,
  autoArrival,
  autoAddingMachine,
  autoArrivalMove,
  onAutoArrivalDismiss,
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
  switchFailedByItself,
  switchStillTrying,
  composerHandle,
  placeControl,
  healthStale,
  connectMachine,
  chooseWorkspaceFolder,
  machineName,
  targetSignInHealth,
  harnessHealth,
  healthHarness,
  recheckHealth,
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
  approvedPlanNode = null,
  approvedPlanAtFoot = false,
  customizeBarNode = null,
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
  onCloudStartQueue,
  composerDrawn,
  guestsHere,
  composerSnapshot,
  isSideSession,
  switchView,
  handshaken,
  newSession,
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
  cloudSourceWaiting,
  setCloudSourceWaiting,
  cloudSourcePick,
  checkedOutGitHub,
  cloningGitHub,
  clearProject,
  deferGitHub,
  dropDeferredGitHub,
  pendingGitHub,
  checkOutGitHubOnSend,
  openEmptyProject,
  pickSourceProject,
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
  cloudLast,
  modeFor,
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
  moveChatToMachine,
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
}: PaneComposerDeps) {
  // Where the send runs, for `@computer-use` (CMUX-682): a chat off this Mac (Cloud VM, Sandboxed, peer, SSH)
  // has no Computer Use tools (#48541), so its send is held and the chat says so.
  // A fresh chat elsewhere has no summary yet: `startsElsewhere` covers it.
  const computerUsePlace: ComputerUsePlace =
    cloudPicked || sandboxing || snapshot.summary?.hostKind === "cloud" || snapshot.startsOnCloud
      ? "cloud"
      : snapshot.summary?.host || machinePeer || snapshot.summary?.peer || startsElsewhere
        ? "machine"
        : "here";
  // `/side --on cloud …` goes to a Cloud chat: held as a Cloud send with the Cloud notice, never this
  // Mac's setup (commandPlace.ts reads the same `--on` the command handler does).
  const sendPlace = (text: string): ComputerUsePlace => {
    // Read without attachment tokens (U+FFFC), as the command's dispatch does.
    const words = text.replace(/\uFFFC[^\uFFFC]*\uFFFC/g, "").trim();
    const side = /^\/side(?:\s+([\s\S]*))?$/i.exec(words);
    const placed = side ? commandPlace(side[1]) : undefined;
    return placed && "place" in placed && placed.place === "cloud" ? "cloud" : computerUsePlace;
  };
  // A started chat can use native file links before its cwd arrives; on a fresh pane the native host
  // still verifies the destination before returning a gesture's paths.
  const localFileLinks =
    !quick &&
    !readOnlySubagent &&
    (snapshot.summary
      ? chatOnThisMac(snapshot.summary, snapshot.peerKinds, chatPlace(snapshot))
      : !onOtherMachine);
  // The hint's mark: the provider of the plan's included models (the row is about them), as the picker draws it.
  const includedProvider = includedOffer(useCloudInference())?.provider;
  const includedZdrMark = includedProvider ? INCLUDED_MARK : undefined;
  const shownComputerUseAsk = computerUseAsked === computerUsePlace ? computerUseAsk : undefined;
  return (
    (readOnlySubagent || !reviewing) && (
      <>
        <PaneNotices
          onAction={held(
            "notices.action",
            (id: string) => void callNative("pane.noticeAction", { id }).catch(() => undefined),
          )}
        />
        <Notice id="dictation" tier="error" when={dictation.notice?.message}>
          <DictationNotice dictation={dictation} />
        </Notice>
        <Notice id="subagent-failed" tier="error" when={readOnlySubagent && subagentFailed}>
          <p className="acpmux-composer-remote-note" role="alert">
            {t("subagents.messageFailed")}
          </p>
        </Notice>
        {!readOnlySubagent && (
          <>
            <PlanScopeDriftNotice sessionId={snapshot.sessionId} />
            <Notice id="auto-arrival" tier="hint" when={autoArrival !== undefined}>
              {autoArrival !== undefined && (
                <AutoArrival
                  landing={autoArrival}
                  look={AUTO_LOOK}
                  {...(autoArrivalMove
                    ? { onMove: (kind) => offloadChat(kind, snapshot.sessionId) }
                    : {})}
                  onDismiss={onAutoArrivalDismiss}
                />
              )}
            </Notice>
            <Notice id="auto-adding-machine" tier="hint" when={autoAddingMachine !== undefined}>
              {autoAddingMachine !== undefined && (
                <AutoAddingMachineLine text={autoAddingMachine} look={AUTO_LOOK} />
              )}
            </Notice>
            <Notice id="computer-use-setup" tier="error" when={shownComputerUseAsk}>
              {shownComputerUseAsk && (
                <ComputerUseSetupNotice
                  hold={shownComputerUseAsk}
                  onSetUp={setUpComputerUse}
                  onDismiss={() => setComputerUseAsked(undefined)}
                />
              )}
            </Notice>
            <Notice id="cloud-hint" tier="hint" when={cloudHintShown && !showNewTab}>
              <CloudChatHint
                onUse={() => composerModeRows.onMode("cloud")}
                onClose={cloudHint.close}
              />
            </Notice>
            {/* A Cloud chat on the plan's included model, in zero data retention: shared-data mode gives more
              included usage, and See how opens the sheet that explains it. Closed for good by its X. */}
            <Notice id="included-zdr-hint" tier="hint" when={includedZdrTimes !== undefined}>
              <IncludedZdrHint
                times={includedZdrTimes ?? 0}
                mark={includedZdrMark}
                onSeeHow={() => void cloudInference.askConsent()}
                onClose={includedZdrHint.close}
              />
            </Notice>
            <Notice
              id="machine-harness"
              tier="error"
              when={machineCheck.notice && machinePeer !== undefined}
            >
              <p className="acpmux-composer-remote-note" role="alert">
                {t("composer.peerHarnessMissing", {
                  agent:
                    catalog.find((entry) => entry.id === machineSelected)?.name ??
                    machineSelected ??
                    "",
                  machine: machinePeer ?? "",
                })}
              </p>
            </Notice>
            <Notice id="import-error" tier="error" when={!showNewTab && importError}>
              <p className="acpmux-composer-remote-note" role="alert">
                {importError}
              </p>
            </Notice>
            <Notice id="instructions" tier="error" when={instructionsFailure}>
              <InstructionsNotice
                failure={instructionsFailure?.failure}
                onRetry={() =>
                  instructionsFailure &&
                  openInstructions(instructionsFailure.cwd, instructionsFailure.failure.file)
                }
                onDismiss={() => setInstructionsFailure(undefined)}
              />
            </Notice>
            {harnessCard ? (
              <Notice id="harness-block" tier="error" when>
                {harnessCard}
              </Notice>
            ) : (
              <Notice
                id="switch"
                tier="error"
                when={
                  snapshot.switching?.phase === "failed" &&
                  (!switchFailedByItself || switchStillTrying)
                }
              >
                <SwitchNotice
                  switching={snapshot.switching}
                  stillTrying={switchFailedByItself}
                  // Install runs the installer in a terminal tab of this Mac: never for a chat elsewhere.
                  installs={!startsElsewhere}
                  // Agent not signed in: elsewhere, sign-in runs there in the card; on this Mac, the in-place card
                  // where acpmux has one, else login in a terminal tab; then Retry (hq#11225; refusedStartSignIn).
                  {...refusedStartSignIn({
                    startsElsewhere,
                    elsewhereCard: chatSignIns.refusedSignIn,
                    localCard: chatSignIns.localRefusedSignIn,
                    loginCommand: switchLoginCommand,
                  })}
                  onRetry={() => void callNative("chat.harness.retry")}
                  // The refused prompt is back in the composer; a chat elsewhere starts only with a send, so the
                  // share's retry sends again (as Trust's answer does).
                  onShared={() =>
                    void callNative("chat.harness.retry").then(() => composerHandle.current?.send())
                  }
                  onAction={(action) => {
                    // Install runs the installer where its output shows, then Retry starts the agent.
                    if (action === "install") {
                      const command = snapshot.switching
                        ? INSTALL_COMMANDS[snapshot.switching.harness]
                        : undefined;
                      if (command)
                        void callNative("tab.open", {
                          kind: "terminal",
                          text: command,
                          ...(snapshot.summary?.cwd ? { cwd: snapshot.summary.cwd } : {}),
                          run: true,
                        }).catch(() => undefined);
                      return;
                    }
                    // The refused agent's login, where its sign-in page or code shows; Retry then starts it.
                    if (action === "signIn") {
                      if (switchLoginCommand && !startsElsewhere) {
                        healthStale.current = true;
                        void callNative("tab.open", {
                          kind: "terminal",
                          text: switchLoginCommand,
                          ...(snapshot.summary?.cwd ? { cwd: snapshot.summary.cwd } : {}),
                          run: true,
                          keep: true,
                        }).catch(() => undefined);
                      }
                      return;
                    }
                    const route = startRefusalRoute(action, startsElsewhere);
                    if (route === "newCloudMachine") connectMachine("cloud");
                    // That machine's folder menu; a menu that is not mounted falls back to the panel's answer.
                    else if (route === "machineFolderMenu") {
                      if (!openPicker("Location")) void chooseWorkspaceFolder();
                    } else void chooseWorkspaceFolder();
                  }}
                  share={{
                    ...(machineName && { machine: machineName }),
                    call: () => callNative("machine.share.self"),
                  }}
                />
              </Notice>
            )}
            {!harnessCard && (
              <HarnessHealthNotice
                // Keep CLI update offers in HarnessHealthNotice while sign-in prompts live in the fused composer top strip.
                health={
                  (targetSignInHealth ?? harnessHealth)
                    ? {
                        ...(targetSignInHealth ?? harnessHealth)!,
                        auth: undefined,
                        login: undefined,
                      }
                    : undefined
                }
                harness={healthHarness}
                name={
                  catalog.find((entry) => entry.id === healthHarness)?.name ?? healthHarness ?? ""
                }
                {...(snapshot.summary?.cwd ? { cwd: snapshot.summary.cwd } : {})}
                open={held("health.open", (params: Parameters<typeof callNative>[1]) => {
                  healthStale.current = true;
                  void callNative("tab.open", params).catch(() => undefined);
                })}
                native={callNative}
                {...(chatSignIns.healthSignIn && { signIn: chatSignIns.healthSignIn })}
                turnRunning={snapshot.isWorking}
                onUpdated={recheckHealth}
                onOffer={setUpdateOffer}
                onSignInVisible={setSignInNoticeVisible}
              />
            )}
            {snapshot.sessionId && rulesLocal && <RulesNotice rules={rules} />}
            <Notice id="missing-folder" tier="error" when={folderNeeded && !snapshot.sessionId}>
              <MissingFolder
                reason={folderNeeded?.reason ?? ""}
                error={folderNeeded?.error}
                onChoose={() => {
                  void chooseChatFolder(
                    () => callNative("chat.folder.choose"),
                    async (adopt) => {
                      const client = directClient.current;
                      if (!client) throw new Error(t("error.nativeUnavailable"));
                      const sessionId = await client.resume(adopt);
                      if (sessionId) {
                        markDocumentBecameChat();
                        await callNative("chat.persistSession", { sessionId });
                      }
                    },
                  ).then(
                    (result) => {
                      if (result.done) setFolderNeeded(undefined);
                      else if (result.reason) setFolderNeeded({ reason: result.reason });
                    },
                    (error: unknown) => {
                      console.warn("agent pane: choosing the chat's folder failed", error);
                      setFolderNeeded(
                        (current) =>
                          current && {
                            ...current,
                            error: knownRefusalText(error) ?? translate("startFolder.failed"),
                          },
                      );
                    },
                  );
                }}
              />
            </Notice>
            {!showNewTab && folderAskView}
            {/* Only the host's refusal of the folder chip's Choose folder… stands over the composer,
              with the line to retry. */}
            <Notice id="folder-choice" tier="error" when={folderChoiceOffered && folderError}>
              <FolderChoice error={folderError} onChoose={chooseWorkspaceFolder} />
            </Notice>
            <Notice id="background" tier="status" when={background.notice}>
              <output className="acpmux-switch-notice acpmux-background-notice">
                {background.notice && t(BACKGROUND_NOTICE_TEXT[background.notice])}
              </output>
            </Notice>
            {!showNewTab && (
              <AutoResumeNotice state={liveAutoResume(liveTurnPhase, snapshot.autoResume)} />
            )}
            {!showNewTab && !quick && (
              <>
                {/* No move card over the composer: a move's state shows in Session Info only (SessionInfoCloud).
                    Leo, 2026-12-04: "let's have only the context menu selection thing and put it in session info only". */}
                <AutoSizeDock say={notices.transient} />
              </>
            )}
            {!showNewTab && (
              <ShareNudge
                open={shareNudge.shown}
                onShare={held("share.share", () => {
                  shareNudge.close();
                  setShareOpen(true);
                })}
                onInvite={held("share.invite", () => {
                  shareNudge.close();
                  void callNative("action.run", { id: "agent.share.invite" }).catch(
                    sayActionRefusal(notices.transient),
                  );
                })}
                onDismiss={held("share.dismiss", shareNudge.close)}
              />
            )}
            {/* New Worktree: Creating worktree…, then the worktree recipe's setup in the same line
              (worktreeSetup.tsx), for the chat in that worktree, until it is dismissed. */}
            <Notice
              id="worktree-creating"
              tier="status"
              when={(worktreeCreatingHere && !heldGitHubDraft) || worktreeSetupHere}
            >
              <WorktreeSetupNotice
                callNative={callNative}
                folder={worktreeSetupFolder}
                creating={worktreeCreatingHere}
                {...(worktreeCreating && worktreeCreating.repo
                  ? { cloning: worktreeCreating.repo }
                  : {})}
              />
            </Notice>
            <Notice
              id="worktree-error"
              tier="error"
              when={
                inThisVisit(worktreeError, snapshot.sessionId, visitNow) &&
                freshChat &&
                !snapshot.sessionId
              }
            >
              <WorktreeFailure
                {...(worktreeError?.message ? { message: worktreeError.message } : {})}
                onRetry={() =>
                  worktreeError && startInWorktree(worktreeError.cwd, worktreeError.github)
                }
                onDismiss={() => setWorktreeError(undefined)}
              />
            </Notice>
            {/* A Cloud v2 chat's later turn refused by a rule: Cloud's words, with Set up Cloud when a model login
              is what it needs (Settings > Cloud) and Dismiss. */}
            <Notice id="cloud-v2-turn-refused" tier="error" when={cloudV2TurnNotice}>
              <output
                className="acpmux-switch-notice acpmux-folder-choice"
                data-cloud-v2-refusal=""
              >
                {/* A plan limit says what was hit in its own words (CloudLimitActions), never the server's sentence. */}
                {!cloudV2TurnNotice?.limit && (
                  <span role="alert">{cloudV2TurnNotice?.message}</span>
                )}{" "}
                {cloudV2TurnNotice?.setUp && (
                  <a
                    className="acpmux-folder-choice-button"
                    data-action="set-up-cloud"
                    href={settingsLink("cloud")}
                  >
                    {t("cloudSetup.title")}
                  </a>
                )}{" "}
                {cloudV2TurnNotice?.consent && (
                  <Button
                    bare
                    type="button"
                    className="acpmux-folder-choice-button"
                    data-action="review-consent"
                    // Agreed: the line goes; the person sends the message again.
                    onClick={() =>
                      void cloudInference.askConsent({ onAgreed: dismissCloudV2TurnNotice })
                    }
                  >
                    {t("cloudIncluded.review")}
                  </Button>
                )}{" "}
                {/* A plan limit: one line here, and its dialog with the ways to pay past it (Upgrade, Buy usage
                  credits). */}
                {cloudV2TurnNotice?.limit ? (
                  <CloudLimitActions
                    limit={cloudV2TurnNotice.limit}
                    onDismiss={dismissCloudV2TurnNotice}
                  />
                ) : (
                  <Button
                    bare
                    type="button"
                    className="acpmux-folder-choice-button"
                    data-action="dismiss"
                    onClick={dismissCloudV2TurnNotice}
                  >
                    {t("sideQuestion.dismiss")}
                  </Button>
                )}
              </output>
            </Notice>
            <Notice id="btw-failure" tier="error" when={btwFailure}>
              <output className="acpmux-switch-notice acpmux-folder-choice">
                <span role="alert">
                  {btwFailure?.reason
                    ? t("sideSession.failedBecause", { reason: btwFailure.reason })
                    : t("sideSession.failed")}
                </span>{" "}
                <button
                  type="button"
                  className="acpmux-folder-choice-button"
                  onClick={() => setBtwFailure(undefined)}
                >
                  {t("sideQuestion.dismiss")}
                </button>
              </output>
            </Notice>
            {/* The tab's Sandboxed run while a chat shows here: it has no session to go back to, so it is
              offered here. */}
            {/* The newest read of the host's sandbox state didn't answer: say so, with Check again. The
              run the tab last knew stays in view. With nothing known, Labs only (without it there is no
              Sandboxed send to lose); a card in the chat view has its own Check again. */}
            <Notice id="sandbox-unchecked" tier="status" when={sandboxUncheckedNotice}>
              {sandboxUnchecked}
            </Notice>
            <Notice
              id="sandbox-elsewhere"
              tier="status"
              when={sandboxElsewhere && !sandboxHoldsChat}
            >
              <output className="acpmux-switch-notice acpmux-folder-choice">
                <span>
                  {t(
                    sandboxElsewhere?.state === "running"
                      ? "sandbox.elsewhereRunning"
                      : "sandbox.elsewhereDone",
                  )}
                </span>{" "}
                <button
                  type="button"
                  className="acpmux-folder-choice-button"
                  onClick={() => {
                    // The receipt replaces the composer; shell mode, its line and attachments return on Back.
                    sandboxWake.current = composerHandle.current?.wakeState();
                    setSandboxViewing(true);
                  }}
                >
                  {t("sandbox.show")}
                </button>
              </output>
            </Notice>
            {/* A chat the Chief or another chat's agent is driving now: who, and Hide (ManagedBanner.tsx). */}
            <Notice id="managed-by" tier="status" when={!quick && manager}>
              {manager && shownSessionId && (
                <ManagedBanner
                  manager={manager}
                  onOpenManager={openSenderChat}
                  onHide={() => hideManaged(shownSessionId)}
                />
              )}
            </Notice>
          </>
        )}
        {/* The tray (subagents/SubagentTray.tsx): in the bottom stack, right above the composer, every
            running or recently ended subagent, background command and started chat, one card each. */}
        {/* Tucked away (chatDisplay.ts TRAY_TUCKED_KEY), the hat leaves only its pull tab at the
              composer's top middle (subagents/TrayPullTab.tsx). */}
        {/* The agent's questions waiting on the person, over the hat (question/HatQuestions.tsx). */}
        {/* The card under it keeps answering the question it shows; the hat shows only with more to
              step to than that one (hatShows), and stays mounted so it arrives and leaves as a move. */}
        {/* No held-messages row: the count of inbox messages held without a turn is not the person's to
            read (Leo, 2026-11-24: "it's also not useful to show this to the user"). */}
        {!goalAtFoot && goalNode}
        {!approvedPlanAtFoot && approvedPlanNode}
        <HatQuestions
          key={shownSessionId}
          questions={hatShows(hatQuestionList) ? hatQuestionList : NO_HAT_QUESTIONS}
          actions={hatQuestionActions}
        />
        {trayPlacement === "tray" &&
          (trayTucked && trayNode ? (
            <TrayPullTab
              chat={shownSessionId}
              {...pullTabCounts(trayList, waitingAgents)}
              side={hatHandle}
              quiet={
                hatPillQuiet(hatPillArm) &&
                (hatHandle !== trayHandle || hatPillInMiddle(hatPillArm))
              }
            />
          ) : trayTucked && hatBandKept ? (
            // Nothing runs: the band stays, with no pill, so the pill's return moves nothing.
            <div className="acpmux-tray-pull" data-empty="" aria-hidden="true" />
          ) : (
            trayNode
          ))}
        {goalAtFoot && goalNode}
        {approvedPlanAtFoot && approvedPlanNode}
        {customizeBarNode}
        {statusCardOpen && (
          <HarnessStatusCard
            summary={snapshot.summary}
            onDismiss={() => setStatusCardOpen(false)}
          />
        )}
        {/* "1 file changed +2 -2" (session-info/EnvironmentCard.tsx), off by default: a look turns it on. */}
        {changesPillNode}
        {/* An attached image opens in the chat's image viewer, as a transcript image does. */}
        <ImageViewerContext.Provider value={openImage}>
          <Composer
            // A subagent's composer starts from its own draft: each subagent pane is its own composer.
            key={subagentRelay ? subagentDraftKey : undefined}
            relay={subagentRelay}
            onFocusEdge={markDockEdge}
            onFilled={quick ? undefined : postComposerFilled}
            cloudStarting={cloudStarting}
            {...(onCloudStartQueue ? { onCloudStartQueue } : {})}
            snapshot={composerDrawn}
            guestHarnesses={guestsHere ? composerSnapshot.catalog : undefined}
            headerCwd={snapshot.summary?.cwd ?? ""}
            turnQueue={composerTurnQueue}
            sessionId={snapshot.sessionId ?? snapshot.summary?.sessionId}
            placeholder={isSideSession ? t("sideSession.placeholder") : undefined}
            switching={Boolean(switchView.intent)}
            // A chat being restored or opened (no handshake yet, or session not attached) draws no new-chat
            // folder and environment strip.
            chatKnown={paneKnowsNewChat({ handshaken, newSession }, composerSnapshot)}
            stackAbove={
              (trayPlacement === "tray" && (trayNode !== null || (trayTucked && hatBandKept))) ||
              goalNode !== null ||
              approvedPlanNode !== null ||
              customizeBarNode !== null ||
              statusCardOpen ||
              hatShows(hatQuestionList)
            }
            hasRunningSubagents={trayList.some((item) => item.kind === "agent")}
            chips={ComposerChips}
            // The quiet row's Reconnect asks acpmux to reconnect the chat's peer.
            onReconnectMachine={(link) => reconnectPeer(link.machine)}
            // Details opens Session Info on Context, unfolded and lit (main's).
            onOpenContext={sessionInfo.reveal ? () => sessionInfo.reveal?.("context") : undefined}
            // Compact conversation row sends the agent's /compact, as Session Info's Compact does.
            onCompact={compactChat}
            draft={draft}
            onDraftSettled={setDraftSettled}
            onUnsentDraft={quick ? undefined : onNewChatDraft}
            onTyping={quick ? undefined : onCloudTyping}
            onCloudMachinePicked={quick ? undefined : onCloudMachinePicked}
            onPromptEdit={quick ? undefined : wakeOnTyping}
            onSuggestionTaken={() => directClient.current?.takeSuggestion()}
            keptAttachments={quick ? undefined : keptAttachments}
            onCmuxCommand={(command, args, attachments, gesture) =>
              handleCmuxCommand(command, args, false, attachments, gesture)
            }
            onLocalCommand={handleLocalCommand}
            onBindSideGesture={() => directClient.current?.bindSideGesture()}
            // Send's menu offers Send in side chat where `/side <prompt>` would fork this chat now.
            sendsToSide={
              SIDE_COMMAND !== undefined &&
              !cmuxCommandRefusal(SIDE_COMMAND, "prompt", commandState(false))
            }
            // A send held for its files (a pasted screenshot still reading) binds its Enter or click now only when
            // it goes straight to the open chat; chat start, harness switch (deferred too), Cloud start or wake and
            // sandbox run spend that gesture first (heldSendBinding.ts).
            onBindSendGesture={() => {
              const client = directClient.current;
              const route = {
                openChat: client?.startedSession,
                switchPending: harnessSwitch.view().intent !== undefined,
                startsChat: Boolean(projectDraft && !snapshot.sessionId),
                cloudStart: cloudPicked,
                cloudWake: Boolean(cloudWakeChat && cloudRecovery.state !== "deleted"),
                sandbox:
                  sandboxing || sandboxPickedNotOffered || (sandboxHoldsChat && !sandboxDraftMoved),
                takesBack: snapshot.summary?.held === true,
              };
              return client && bindsHeldSendNow(route) ? client.bindSendGesture() : undefined;
            }}
            // A send made while a dropped file still attaches goes ahead of it, shown as sent
            // (composer/sendBehind.ts): only where onSend takes the plain path to the open chat's client.
            onBindSendAhead={() => {
              const client = directClient.current;
              const plainPath =
                client !== undefined &&
                Boolean(snapshot.sessionId) &&
                client.startedSession === snapshot.sessionId &&
                surfaceRef.current !== "quick" &&
                !projectDraft &&
                !snapshot.summary?.watching &&
                !authBlock &&
                !cloningGitHub &&
                !autoSendGate.picked &&
                !(sandboxHoldsChat && !sandboxDraftMoved) &&
                !sandboxPickedNotOffered &&
                !trustHolds &&
                !trustHeld.pending() &&
                !heldFork(snapshot.sessionId) &&
                Boolean(window.cmuxAcpmuxActions?.["chat.send"]);
              const route = {
                openChat: client?.startedSession,
                switchPending: harnessSwitch.view().intent !== undefined,
                startsChat: Boolean(projectDraft && !snapshot.sessionId),
                cloudStart: cloudPicked,
                cloudWake: Boolean(cloudWakeChat && cloudRecovery.state !== "deleted"),
                sandbox:
                  sandboxing || sandboxPickedNotOffered || (sandboxHoldsChat && !sandboxDraftMoved),
                takesBack: snapshot.summary?.held === true,
              };
              return client && plainPath && bindsHeldSendNow(route)
                ? client.bindSendGesture()
                : undefined;
            }}
            transcriptFollowing={transcriptFollowing}
            // `@computer-use` held before the send binds its gesture (CMUX-682) so it opens the setup page;
            // onSend checks again for a send that waited for files.
            holdsSend={(text, late) =>
              holdsForComputerUseSetup(text, false, sendPlace(text), !late)
            }
            onSend={autoSendGate.once((text, chips, steer, gesture) => {
              // A Sandboxed new chat runs the message once on a throwaway VM through the host; the chat shows its
              // receipt, no acpmux chat starts. While the tab's run holds the chat nothing else sends Sandboxed; a
              // composer kept for a refused draft sends Persistent once picked. Trust continuation uses
              // ComposerHandle.send(force), never bypassing auth.
              if (authBlock || cloningGitHub) return false;
              const paneStartPending = directClient.current?.pendingPaneStart?.() !== undefined;
              // A send to this pane's own chat that nothing else takes first (Cloud start or wake, sandbox, folder
              // trust, held fork, Start Agent, View Only): it leaves the composer at once and waits in the pane, in
              // order, for acpmux or earlier sends. (A still-attaching file never holds it: composer/sendBehind.ts,
              // `onBindSendAhead`.)
              const waitsInPane =
                !paneStartPending &&
                !paneSends.noAcpmux &&
                Boolean(snapshot.sessionId) &&
                surfaceRef.current !== "quick" &&
                !projectDraft &&
                !snapshot.summary?.watching &&
                !(sandboxHoldsChat && !sandboxDraftMoved) &&
                !cloudPicked &&
                !sandboxPickedNotOffered &&
                !sandboxing &&
                !(cloudWakeChat && cloudRecovery.state !== "deleted" && !quick) &&
                !trustHolds &&
                !trustHeld.pending() &&
                !heldFork(snapshot.sessionId);
              // The chat shown is one an adopt drew before its agent started (direct.ts `adoptStarting`): the
              // host does not count it as this pane's yet and acpmux still sets it up, so a prompt for it
              // waits in the pane's queue (`sendInTurn`) until the start is over. Undefined for any other chat.
              const starting = directClient.current?.adoptStarting(snapshot.sessionId);
              /// Puts the prompt in the pane's queue (startingSends.ts): its row shows now, as sent when idle, and it
              /// goes once acpmux takes prompts and all earlier ones were taken, so none overtakes another (Leo,
              /// 2026-11-17: a message sent while another is queued must not go before it).
              const sendInTurn = () => {
                const before = paneSends.inFlight;
                // It goes to the chat it was sent in: a chat the pane left refuses it (`expectedSessionId`) and it
                // returns to the composer, never the chat shown now.
                const sentIn = snapshot.sessionId || undefined;
                startingSends.add(
                  text,
                  shellContextAttachments(chips ?? [], (id) => shellRuns.get(id)),
                  async (words, attachments, held, steered, id) => {
                    await before;
                    // A start that failed rejects here: acpmux removed the chat, so the prompt returns to the
                    // composer with those behind it, never kept for a chat that is gone.
                    await starting;
                    await untilAcpmuxTakesSends();
                    return sendWhenTaken(steer === true, sentIn)(
                      words,
                      shellContextAttachments(attachments, (id) => shellRuns.get(id)),
                      held,
                      steered,
                      id,
                    );
                  },
                  gesture,
                  gesture?.promptId,
                  // A steer behind a send acpmux has not taken yet is its sent row from the send, never a
                  // queued row that steers later (Leo, 2026-11-30).
                  { asSent: !snapshot.isWorking, steer: steer === true },
                );
                return true;
              };
              // `@computer-use` not ready, or chat off this Mac (`computerUsePlace`): the composer keeps the
              // message (CMUX-682) before it reaches the pane's queue.
              if (waitsInPane && holdsForComputerUseSetup(text, false, computerUsePlace, false))
                return false;
              // Link down: a send with nothing ahead (no new-chat prompts, no untaken direct send) is kept on disk
              // and goes in order when the link returns (offlineSends.ts); others wait in the pane's queue (`sendInTurn`).
              // A chat whose agent still starts (`starting`) keeps none on disk: a failed start removes the chat,
              // and a prompt kept for it would never go or come back.
              if (waitsInPane && !window.cmuxAcpmuxActions?.["chat.send"]) {
                if (
                  snapshot.sessionId &&
                  !startingSends.busy &&
                  paneSends.direct === 0 &&
                  !starting
                ) {
                  offlineSends.add(
                    snapshot.sessionId,
                    text,
                    shellContextAttachments(chips ?? [], (id) => shellRuns.get(id)),
                    gesture?.promptId,
                  );
                  return true;
                }
                return sendInTurn();
              }
              if (sandboxHoldsChat && !sandboxDraftMoved) return false;
              // Auto picked: the daemon says where first; the prompt stays until then, then sends there.
              if (autoSendGate.holds()) return false;
              // `@computer-use` not ready, or chat off this Mac (`computerUsePlace`): the composer keeps the message
              // (CMUX-682). Asked first in `holdsSend`; again here for a send that waited.
              if (holdsForComputerUseSetup(text, false, computerUsePlace, false)) return false;
              setComputerUseAsked(undefined);
              // A GitHub repo on the chip with This Mac picked: Return checks it out here first (cmux#53226).
              const checkout = sandboxing
                ? false
                : checkOutGitHubOnSend({ text, attachments: chips ?? [] });
              if (checkout) return checkout === "held";
              if (cloudPicked) {
                if (cloudSourceWaiting) return false;
                const once = cloudFolderOnce.current;
                cloudFolderOnce.current = undefined;
                const folder =
                  once ??
                  cloudStartFolder(cloudSourcePick(projectDraft ?? composerSnapshot.summary?.cwd));
                // Each send records its complete folder, so Retry repeats this send's folder, never an older one's.
                cloudRetryFolder.current = folder;
                // The agent, model and level the chips drew for this Cloud start (cloudAgentPick.ts `cloudStartPick`):
                // Cloud's own pick, never this Mac's chat or last pick, so the start runs what the chip says. Before,
                // the agent came from this Mac's side, so a chip showing Cloud's Codex could start the Mac's Claude.
                const localHarness = composerSnapshot.summary?.harness || healthHarness;
                const cloudPick = cloudStartPick(
                  {
                    ...(localHarness ? { harness: localHarness } : {}),
                    ...(composerSnapshot.summary?.model
                      ? { model: composerSnapshot.summary.model }
                      : {}),
                    ...(() => {
                      const family = composerSnapshot.catalog.find(
                        (entry) => entry.id === localHarness,
                      )?.family;
                      return family ? { family } : {};
                    })(),
                  },
                  cloudLast ?? null,
                );
                const started = sendToCloud(
                  text,
                  shellContextAttachments(chips ?? [], (id) => shellRuns.get(id)),
                  {
                    ...folder,
                    ...autoSendGate.cloudStart(),
                    // Its mode (the Mode chip, under the agent the chips show) rides with it.
                    ...cloudSendAgent(
                      composerSnapshot.catalog.find((entry) => entry.id === cloudPick.harness)
                        ?.family ?? cloudPick.harness,
                      cloudPick.harness,
                      cloudPick.model,
                      // A Cloud pick was made (here or remembered): the start is the Cloud picker's.
                      (cloudAgentPick() ?? cloudLast) !== undefined,
                      modeFor("cloud", cloudPick.harness) ?? null,
                    ),
                    // The picked level (or the model's default the chip names) and the chat's account
                    // (cmux-tui/docs/model-connections.md); never this Mac's chat level.
                    ...cloudPickExtras({ route: composerSnapshot.summary?.route }, cloudPick),
                  },
                );
                if (typeof started === "string") {
                  directClient.current?.notice(started);
                  return false;
                }
                // The folder picked (here or by an earlier Cloud start) is Cloud's next default, kept apart from This
                // Mac's (newtab/startedProject.ts, cmux#53226); an unpicked tab-folder GitHub origin never is.
                if (started === true && "cwd" in folder && folder.cwd === pickedProject.current)
                  rememberCloudPick(folder.cwd, callNative);
                return started;
              }
              if (sandboxPickedNotOffered) {
                sandbox.refuse(text, sandboxNotNow);
                return false;
              }
              if (sandboxing) {
                const started = startSandbox(
                  text,
                  chips?.length ?? 0,
                  composerSnapshot.summary?.harness,
                );
                if (typeof started !== "string") return started;
                // Refused here: the chat view says why and the composer keeps the prompt.
                sandbox.refuse(text, started);
                return false;
              }
              // A Cloud chat whose machine is paused or unreachable: the send wakes it and waits in the pane under
              // "Waking the machine…", then goes once the chat is back (cloudWake.ts). Enter's gesture resumes the
              // machine; the prompt keeps the send's.
              if (
                cloudWakeChat &&
                cloudRecovery.state !== "deleted" &&
                !quick &&
                !snapshot.summary?.watching
              ) {
                setCloudWaking(true);
                trustHeld.hold(
                  text,
                  shellContextAttachments(chips ?? [], (id) => shellRuns.get(id)),
                  { chat: cloudWakeChat, cwd: trustHeldCwd },
                  true,
                );
                cloudRecovery.resume();
                return true;
              }
              // No acpmux link (page loading, reconnect, daemon restart): Send still takes the prompt (Leo,
              // 2026-11-17: "I CAN'T EVEN SEND A MESSAGE WHILE THE THING LOADS"; 2026-11-22: "JUST LET ME SEND").
              // A send to the pane's own open chat shows at once as pending, is kept on disk and goes once, in order,
              // when the link returns (offlineSends.ts), after earlier waiting ones. One sent while a new chat's
              // prompts still go waits behind them (`waitsToConnect`, sendWhenReady.ts `untilAcpmuxTakesSends`).
              // Any other (held fork, trust hold, new chat start) waits for the link (`untilLinked`), prompt drawn.
              const connecting = !window.cmuxAcpmuxActions?.["chat.send"];
              const ownOpenChat =
                snapshot.sessionId &&
                !paneSends.noAcpmux &&
                surfaceRef.current !== "quick" &&
                !projectDraft &&
                !snapshot.summary?.watching &&
                !heldFork(snapshot.sessionId) &&
                !trustHolds &&
                !trustHeld.pending()
                  ? snapshot.sessionId
                  : undefined;
              // Never for a chat whose agent still starts (`starting`): its prompt waits in the pane's queue.
              const offlineChat =
                ownOpenChat && !startingSends.busy && !starting ? ownOpenChat : undefined;
              if (offlineChat && (connecting || offlineSends.pending(offlineChat))) {
                offlineSends.add(
                  offlineChat,
                  text,
                  shellContextAttachments(chips ?? [], (id) => shellRuns.get(id)),
                  gesture?.promptId,
                );
                return true;
              }
              const waitsToConnect = connecting && Boolean(ownOpenChat);
              // An installed harness mention is a read-only guest request. Ordinary @text, code, attachments or
              // unknown profiles keep the normal path; the first known mention outside code gets one inline guest
              // note at the transcript tail.
              if (
                !connecting &&
                guestsHere &&
                !chips?.length &&
                snapshot.sessionId &&
                directClient.current
              ) {
                const guest = guestMention(text, composerSnapshot.catalog);
                if (guest) {
                  const changedFiles =
                    cardEdit.changes?.files
                      .map((file) => file.path)
                      .filter(Boolean)
                      .slice(0, 40) ?? [];
                  const question = [
                    guest.question || "Review this chat and its current working changes.",
                    changedFiles.length > 0
                      ? `Current changed files: ${changedFiles.join(", ")}`
                      : undefined,
                  ]
                    .filter(Boolean)
                    .join("\n\n");
                  const anchor = [...turnRowsShown]
                    .reverse()
                    .find((row) => ![WORKING, THINKING, DATE].includes(row.kind));
                  const client = directClient.current;
                  btwNotes.ask(
                    snapshot.sessionId,
                    question,
                    anchor,
                    (guestQuestion, guestSession, harness) =>
                      client
                        .btwInline(guestQuestion, harness ?? guest.harnessId, guestSession)
                        .catch((error: unknown) => {
                          // A trust refusal opens Trust, as /btw's does (btwCapability.ts); the note keeps its Retry.
                          client.routeTrustRefusal(error);
                          throw error;
                        }),
                    guest.harnessId,
                  );
                  return true;
                }
              }
              // A held pick of another harness's model (forkHold.ts; Leo 2026-11-06: "it should only
              // need to necessarily fork when you enter a message on that new model"; Leo 2026-11-11:
              // "it should just be able to seamlesly within the same pane do stuff and stop asking so
              // much nonsense"): this message forks the chat onto that harness and model in this pane and goes to
              // the fork with attachments (`chat.switchModel`). If the fork or send fails, the composer keeps the
              // message and the pick.
              if (snapshot.sessionId && surfaceRef.current !== "quick") {
                // A chat that can no longer fork (host lost support) drops the pick, so the message goes to the
                // chat as is rather than failing each send.
                if (!switchForks(snapshot)) clearHeldFork(snapshot.sessionId);
                const forked = sendHeldFork(snapshot.sessionId, {
                  // While the pane reconnects the fork waits for the link, never refused.
                  fork: (params) =>
                    untilLinked().then(() =>
                      callNative<string>("chat.switchModel", {
                        ...params,
                        text,
                        attachments: shellContextAttachments(chips ?? [], (id) =>
                          shellRuns.get(id),
                        ),
                        ...(gesture ? { gesture } : {}),
                      }),
                    ),
                  // The composer leaves with the chat: its prompt is not the source chat's draft now.
                  sent: (source) => writePersistedDraft(source, ""),
                });
                if (forked !== undefined) return forked;
              }
              // Shell mode's chips carry their commands' current output.
              const attachments = shellContextAttachments(chips ?? [], (id) => shellRuns.get(id));
              // The folder's trust holds prompts: this one waits in the pane and goes after Trust (trustHeld.ts),
              // behind earlier held prompts so none overtakes another.
              if (!paneStartPending && (trustHolds || trustHeld.pending())) {
                // A send held for its files keeps the ticket its Enter bound.
                trustHeld.hold(text, attachments, undefined, false, gesture);
                return true;
              }
              if (!snapshot.sessionId) claimShellRuns.current = true;
              // A send in the project picked here starts their chat there; once that chat has started (or
              // its send landed), the next New Tab defaults to it (Leo 2026-10-21, newtab/startedProject.ts).
              // A refused or failed start leaves the default.
              const sentIn = !snapshot.sessionId ? projectDraft : snapshot.summary?.cwd;
              const startedHere =
                pickedProject.current && sentIn === pickedProject.current && !remoteChat
                  ? sentIn
                  : undefined;
              // A newer folder pick made while this chat starts stays the next New Tab's default.
              const sentAt = Date.now();
              const rememberStart = () => {
                if (!startedHere) return;
                rememberStartedProject(startedHere, callNative, sentAt);
                if (pickedProject.current === startedHere) pickedProject.current = undefined;
              };
              // A started chat never holds the prompt (plans/cmux-next/composer-delivery-DESIGN.md): it
              // leaves the composer at once as its own row; a refusal stays there with Retry, Edit, Remove.
              // One refused before any row showed comes back to the composer. A View Only chat is taken
              // over first (below), so the composer keeps its prompt meanwhile.
              if (
                !paneStartPending &&
                snapshot.sessionId &&
                surfaceRef.current !== "quick" &&
                !projectDraft &&
                !snapshot.summary?.watching
              ) {
                // Earlier prompts still wait, one is on its way to acpmux, the page is not connected, or the
                // chat's agent still starts (`starting`): this one goes after them (`sendInTurn`).
                if (
                  startingSends.busy ||
                  paneSends.direct > 0 ||
                  waitsToConnect ||
                  starting !== undefined
                )
                  return sendInTurn();
                const holder = composerHandle.current;
                const sentOn = directClient.current;
                // Until acpmux takes it (or refuses it), a prompt sent after it waits behind it.
                paneSends.direct += 1;
                let landed!: () => void;
                paneSends.inFlight = new Promise<void>((resolve) => (landed = resolve));
                let taken = false;
                const tookIt = () => {
                  if (taken) return;
                  taken = true;
                  paneSends.direct -= 1;
                  landed();
                };
                // A typed reply while the chat's own question waits declines the question first, so the agent
                // reads the reply (question/hatModel.ts, relevance fade). Its record says "Answered in chat".
                const direct = withdrawForTypedReply(individualPermission, sentOn, () =>
                  callNative("chat.send", {
                    text,
                    attachments,
                    steer,
                    taken: tookIt,
                    ...(gesture ? { gesture } : {}),
                  }),
                );
                direct.then(tookIt, tookIt);
                direct.then(
                  () => {
                    rememberStart();
                    promptLanded.current();
                  },
                  (error: unknown) => {
                    cancelOpenInWindow();
                    if (keptInChat(error) || isTrustRefusal(error)) return;
                    // A prompt a harness switch handed back (harnessSwitch.ts) is in the composer already.
                    if ((error as { handedBack?: unknown } | null)?.handedBack === true) return;
                    const giveBack = () =>
                      (composerHandle.current ?? holder)?.restore(text, attachments);
                    if (!lostPrompt(error)) return giveBack();
                    // Connection lost before the pane heard acpmux take it (reset, acpmux restart, pane stall
                    // recovery): acpmux may have it, and the host's journal resends if not. It stays as its own
                    // row on its way, which acpmux's record turns into the sent row, or which fails with Retry
                    // (lostPrompt.ts keepLostPrompt). Only if no connection could hold it does it return to the
                    // composer, saying why.
                    void keepLostPrompt(error, connectedClients, sentOn, {
                      input: text,
                      attachments,
                    }).then((outcome) => {
                      // A failed row keeps the host's copy (unsentPrompts.ts) for a relaunch, as does a chat the pane
                      // left (its store draws it, not this composer); a shown prompt is acpmux's, a given-back one the composer's.
                      if (outcome === "failed" || outcome === "away") return;
                      const lost = lostPrompt(error)!;
                      sentOn?.forgetUnsentPrompt(lost.promptId);
                      if (outcome === "shown") return promptLanded.current();
                      // The host's journal may still send it: its record takes this copy out again.
                      if (!giveBackUnlessRecorded(lost.promptId, { text, attachments }, giveBack))
                        return;
                      const line = heldSendNotice(error, attachments);
                      if (line) directClient.current?.notice(line);
                    });
                  },
                );
                return true;
              }
              // A new chat's prompt leaves the composer at once as a queued row; sends during the start wait
              // behind it (startingSends.ts). A refusal (folder trust, remote guard, sandbox) puts each back
              // in the composer. The Quick Composer and View Only chats keep the prompt until acpmux takes it.
              const queues = surfaceRef.current !== "quick" && !snapshot.summary?.watching;
              if (queues && startingSends.busy && !paneStartPending) {
                startingSends.add(text, attachments, sendWhenTaken(steer === true), gesture);
                return true;
              }
              let accept: (taken: true) => void = () => undefined;
              const taken = new Promise<true>((resolve) => (accept = resolve));
              // One row id throughout: drawn from the send (`withStartingPrompt`) and by the chat's client
              // once it goes. It is the id its Enter's gesture is bound to, if any (`sendThrough`).
              const promptId = gesture?.promptId ?? crypto.randomUUID();
              const deliver = () =>
                callNative("chat.send", {
                  text,
                  attachments,
                  accepted: () => accept(true),
                  drawnAs: promptId,
                  steer,
                  ...(gesture ? { gesture } : {}),
                });
              const send = async () => {
                // The pane is already opening the chat; let chat.send observe that start now.
                if (paneStartPending) return deliver();
                // While the pane reconnects, the start and prompt wait for the link: the prompt is already
                // drawn (startingSends.ts) and nothing is refused for the link (offlineSends.ts).
                await untilLinked();
                // Replying to a watched chat takes it over first (`takeOver`); while the app running it still
                // does, acpmux holds the take over until it lets go (`waitWhileLive`, `hub/take_over_wait.rs`)
                // and the composer keeps the message meanwhile, asking nothing. A Claude or Codex desktop
                // session acpmux delivers into takes the reply where it runs (`bridgedWatch`).
                if (
                  snapshot.summary?.watching &&
                  !snapshot.summary.bridged &&
                  !(await directClient.current?.takeOver(undefined, { waitWhileLive: true }))
                ) {
                  throw new Error("watch.notTakenOver");
                }
                const pick = heldPick(snapshot);
                // The chat's start is part of this send: a trust refusal asks the folder's question, keeps
                // this prompt (with its gesture) and sends it after Trust (cx-nn3e P0b; only re-running the
                // start lost the prompt). A held pick's start waits for this prompt, so it goes with it
                // (firstSend.ts).
                const start = () =>
                  callNative("chat.new", {
                    cwd: projectDraft,
                    peer: directClient.current?.newChatPeer(),
                    ...pick,
                  }).then(
                    (started) => {
                      if (started) rememberStart();
                    },
                    (error: unknown) => {
                      // A queued row joins the new chat's hold (trustHeld.ts) and is sent after Trust; Start Agent
                      // and View Only chats keep it in the composer, and Trust sends it from there.
                      if (isTrustRefusal(error) && !queues) {
                        if (trustAsk.refused(error, () => composerHandle.current?.send()))
                          holdPrompt.current?.();
                      } else if (
                        isTrustRefusal(error) &&
                        trustAsk.refused(error, heldGoesAfterTrust)
                      ) {
                        holdRefused.current(text, attachments, error, {
                          chat: undefined,
                          cwd: projectDraft,
                        });
                      }
                      throw error;
                    },
                  );
                // A View Only chat taken over above answers its waiting question in the chat too.
                const deliverToShown = () =>
                  withdrawForTypedReply(
                    snapshot.sessionId ? individualPermission : undefined,
                    directClient.current,
                    deliver,
                  );
                // A new chat has no bridged session to take over: start, then (or with) the prompt.
                if (projectDraft && !snapshot.sessionId)
                  return startThenSend(start, deliverToShown, Boolean(pick.harness));
                if (!snapshot.summary?.bridged) return deliverToShown();
                // The bridged session's app is gone: the chat is taken over and the message stays in the
                // composer (its send gesture is spent, so the next Return sends it). Only while the chat it
                // was sent to is still shown.
                const sender = directClient.current;
                const sentTo = snapshot.sessionId;
                const stillShown = () =>
                  directClient.current === sender && sessionIdRef.current === sentTo;
                return deliverToShown().catch(async (error: unknown) => {
                  if (
                    bridgeGone(error) &&
                    stillShown() &&
                    (await sender?.takeOver(undefined, { waitWhileLive: true }))
                  ) {
                    throw new Error("watch.notTakenOver");
                  }
                  throw error;
                });
              };
              // The composer holding the prompt: a refusal arriving after the pane swapped it (when the
              // session starts) restores the prompt into the one shown now.
              const holder = composerHandle.current;
              const sentOn = directClient.current;
              // Start Agent's Return; ⌘Return (onOpenInWindow, below) opens a window instead.
              if (surfaceRef.current === "quick") startInBackground(text, taken);
              const turn = send();
              turn.then(() => promptLanded.current(), cancelOpenInWindow);
              // Taken, or refused before acpmux took it (later turn failure is the transcript's). A trust
              // refusal that joined the hold (`holdRefused`) counts as taken: it waits in the queue. One lost
              // to a dropped connection is held until the host's resend shows on the next connection; only
              // one that never shows says "Not sent" and comes back (lostPrompt.ts).
              const held = Promise.race([taken, turn.then(() => true as const)]).catch(
                async (error: unknown) => {
                  if (heldRefusal(error)) return true as const;
                  if (lostPrompt(error)) {
                    if (await resentAfterLoss(error, connectedClients, sentOn))
                      return true as const;
                    const line = heldSendNotice(error, attachments);
                    if (line) directClient.current?.notice(line);
                  }
                  throw error;
                },
              );
              if (queues) {
                startingSends.add(text, attachments, () => held, undefined, promptId, {
                  sent: true,
                });
                return true;
              }
              held.catch(() => {
                if (composerHandle.current === holder) return;
                if (composerHandle.current) composerHandle.current.restore(text, attachments);
                else heldBack.current = [...(heldBack.current ?? []), { text, attachments }];
              });
              return held;
            })}
            // A prompt held while the agent starts returns to the composer; else Stop stops the turn.
            onResume={
              interruptedResumeOwner
                ? () =>
                    callNative<boolean>("chat.resumeInterrupted", {
                      sessionId: interruptedResumeOwner.sessionId,
                      rowId: interruptedResumeOwner.rowId,
                    })
                : undefined
            }
            onStop={() => {
              if (!harnessSwitch.cancelQueuedAll()) stopThroughReconnect.stop();
            }}
            onQueueRemove={(promptId) => {
              // A prompt the folder's trust holds is the pane's (trustHeld.ts).
              if (trustHeld.has(promptId)) {
                trustHeld.remove(promptId);
                return Promise.resolve(true);
              }
              return startingSends.owns(promptId)
                ? Promise.resolve(startingSends.remove(promptId))
                : removeQueued(promptId);
            }}
            onQueueCancelEdit={async (promptId, text, attachments) => {
              const own = trustHeld.get(promptId);
              if (own) {
                trustHeld.remove(promptId);
                restoreComposerDraft(composerHandle, heldBack, own.text, own.attachments);
                return true;
              }
              if (startingSends.owns(promptId)) {
                const row = startingSends.rows.find((each) => each.id === promptId);
                const removed = startingSends.remove(promptId);
                if (removed)
                  restoreComposerDraft(
                    composerHandle,
                    heldBack,
                    row?.text ?? text,
                    row?.attachments ?? attachments,
                  );
                return removed;
              }
              const removed = await removeQueued(promptId);
              if (removed) restoreComposerDraft(composerHandle, heldBack, text, attachments);
              return removed;
            }}
            onQueuePullAll={async (items) => {
              const pullSession = snapshot.sessionId;
              const outcomes = await Promise.all(
                items.map(async ({ id, text, attachments }) => {
                  const own = trustHeld.get(id);
                  if (own) {
                    trustHeld.remove(id);
                    return { removed: true as const, text: own.text, attachments: own.attachments };
                  }
                  if (startingSends.owns(id)) {
                    const row = startingSends.rows.find((each) => each.id === id);
                    return startingSends.remove(id)
                      ? {
                          removed: true as const,
                          text: row?.text ?? text,
                          attachments: row?.attachments ?? attachments,
                        }
                      : { removed: false as const };
                  }
                  try {
                    const removed = await removeQueued(id);
                    return removed
                      ? { removed: true as const, text, attachments }
                      : { removed: false as const };
                  } catch {
                    return { removed: false as const };
                  }
                }),
              );
              const pulled = outcomes.filter((outcome) => outcome.removed);
              if (pulled.length > 0 && sessionIdRef.current === pullSession) {
                restoreComposerPrompts(composerHandle, heldBack, pulled);
              }
              return outcomes.map((outcome) => outcome.removed);
            }}
            onQueueChange={(promptId, edit) => {
              // An edit adding `@computer-use` while Computer Use is not ready is refused like a send: the
              // queued prompt keeps its old text and the editor keeps the edit (CMUX-682). The typed refusal
              // (not "refused by acpmux") reopens the queue editor with the edit.
              if (
                edit.op === "update" &&
                holdsForComputerUseSetup(edit.text, false, computerUsePlace)
              )
                return Promise.reject(
                  Object.assign(new Error("held"), { code: "computer_use_held" }),
                );
              // Send Now and Steer run the queued text at once: held as a send is, the row stays queued.
              if (edit.op === "send_now" || edit.op === "steer") {
                const queued = snapshot.queue.find((entry) => entry.id === promptId)?.prompt;
                if (queued && holdsForComputerUseSetup(queued, false, computerUsePlace))
                  return Promise.resolve(false);
              }
              // A held prompt's text and images change in the pane; nothing else applies.
              if (trustHeld.has(promptId)) {
                trustHeld.edit(promptId, edit);
                return Promise.resolve(edit.op === "update");
              }
              // A row still waiting in the pane (startingSends.ts): Steer and Send now make it a steer in one
              // step, its row the transcript's sent row from the press (Leo, 2026-11-30: "there are these weird
              // two step processes like it sends a queued message then steers afterwards instead of just
              // sending the steered thing from the satart"). Before, the pane answered false and the row
              // waited as a queued prompt, then went as a steer once the prompts before it were taken.
              if (startingSends.owns(promptId)) {
                if (edit.op === "update")
                  return Promise.resolve(startingSends.edit(promptId, edit.text));
                // One whose send already went is acpmux's to steer, under the same prompt id.
                if (edit.op === "send_now" || edit.op === "steer")
                  return startingSends.steer(promptId)
                    ? Promise.resolve(true)
                    : editQueued(promptId, edit);
                return Promise.resolve(false);
              }
              return editQueued(promptId, edit);
            }}
            // A prompt that started during its edit returns to the prompt, keeping the edit. A row still
            // waiting for a new chat gives its edit back only once it went: a refusal returned the prompt
            // as sent, so the edit ends as Esc does (startingSends.ts `lost`).
            onQueueLost={(text, promptId) => startingSends.lost(promptId, text)}
            // A queued row's Open in side chat: `/btw`'s path, behind its gate. The prompt leaves the queue
            // first so it never also runs here; one already started stays with the turn. A side chat that
            // fails to start returns its text to the prompt. Waiting agent message cards offer it too
            // (queueSideChatRef).
            onQueueSideChat={
              (queueSideChatRef.current =
                opensSideSessions && !isSideSession && snapshot.sessionId
                  ? async (promptId, prompt) => {
                      const sessionId = snapshot.sessionId!;
                      // A side chat on this Mac runs the text as a send: held before the row leaves the queue.
                      if (holdsForComputerUseSetup(prompt, false, computerUsePlace)) return false;
                      // A row still waiting for the chat leaves here; one with images stays, as a side chat takes
                      // text alone.
                      const local = startingSends.rows.find((row) => row.id === promptId);
                      if (
                        local
                          ? local.attachments.length > 0 || !startingSends.remove(promptId)
                          : !(await removeQueued(promptId))
                      )
                        return false;
                      setBtwFailure(undefined);
                      // The side session's notice says it plainly (prompt is back in the composer); a reason only
                      // when the pane words it, the rest in the log.
                      const fail = (error: unknown) => {
                        console.warn("agent pane: the side session did not start", error);
                        setBtwFailure({ sessionId, reason: knownRefusalText(error) ?? "" });
                      };
                      // Asked again once the row left the queue (removal awaited): it holds, says why, and the text
                      // returns to the composer.
                      if (holdsForComputerUseSetup(prompt, false, computerUsePlace, false)) {
                        composerHandle.current?.restore(prompt, []);
                        return false;
                      }
                      callNative<string>("chat.btw", { question: prompt }).then(
                        (side) => postNative("chat.sideChat", { sessionId: side }).catch(fail),
                        (error: unknown) => {
                          fail(error);
                          composerHandle.current?.restore(prompt, []);
                        },
                      );
                      return true;
                    }
                  : undefined)
            }
            queueImage={readQueuedImage}
            onProject={pickSourceProject}
            // A machine with no folder known here: the new chat starts there, in its default folder.
            onComputer={(computer) => {
              // Switching away from an explicitly selected Cloud machine must not leave a stale draft
              // target a later keystroke could wake.
              cloudDraftMachineID.current = null;
              dropDeferredGitHub();
              rememberNewChatPlace(
                computer === "local" ? { kind: "local" } : { kind: "machine", peer: computer },
              );
              void callNative("chat.new", computer === "local" ? {} : { peer: computer }).catch(
                () => undefined,
              );
            }}
            // A Cloud or SSH chat's worktree is made on its machine, beside its repository there
            // (cmuxterm-hq#7856: whatever works on a local chat works on a Cloud chat).
            onNewWorktree={freshChat && !quick ? startInWorktree : undefined}
            onCloneRepository={
              freshChat && !quick && !remoteChat
                ? (url) => cloneRepository(callNative, url)
                : undefined
            }
            onNewProject={openEmptyProject}
            noProject={projectDraft === ""}
            sourceRepository={checkedOutGitHub}
            onCloudFolderWaiting={setCloudSourceWaiting}
            cloningRepository={cloningGitHub}
            pendingRepository={cloningGitHub ? undefined : pendingGitHub}
            onNoProject={freshChat ? clearProject : undefined}
            // A GitHub repository picked for a new chat on this Mac: checked out here (cloned if absent),
            // then the chat's worktree of it.
            {...(freshChat && !quick
              ? {
                  onGitHubHere: deferGitHub,
                }
              : {})}
            onConnect={connectMachine}
            // A started chat's Local, Cloud, Auto (beside the picker's move row); the floating chat has none.
            // Built once per chat by the pane (App.tsx `placeControl`): an inline element was a new prop each
            // render, redrawing the composer on every streamed chunk while keys waited.
            {...(placeControl ? { placeControl } : {})}
            // The floating chat has no tab to move.
            {...(quick
              ? {}
              : {
                  onOffload: offloadChat,
                  offloads,
                  offloadReasons,
                  moveTargets,
                  onMoveTo: (id: string) => moveChatToMachine(id, snapshot.sessionId),
                  onMachineNotice: notices.transient,
                })}
            // The list opened: machine status and the chat's moves are read again.
            onRefreshMachines={() => {
              void directClient.current?.refreshPeers();
              refreshTabState();
            }}
            // A started local chat lists the same folders to move to (dogfood 09); Start Agent's panel
            // lists them before its first prompt (cx-hkat).
            projectChoices={freshChat || (!quick && canMove) ? newTabProjects : undefined}
            {...(machineFolders ? { machineFolders } : {})}
            // An unsent chat's Add folder…: folders beside its project, or beside its private folder with
            // none (Leo, 2026-11-03: "and you can also just start with nothing").
            {...(freshChat && !quick && !snapshot.sessionId
              ? {
                  extraFolders: {
                    draft: extraFolderDraft,
                    onChange: setExtraFolderDraft,
                  },
                }
              : {})}
            onBrowseProject={
              folderChoiceOffered
                ? chooseWorkspaceFolder
                : freshChat && !quick
                  ? (request?: BrowseRequest) =>
                      callNative<{ cwd?: string }>("project.browse").then((result) => {
                        if (result?.cwd && !request?.deferPick) void chooseProject(result.cwd);
                        return result?.cwd;
                      })
                  : undefined
            }
            // A Cloud or SSH chat's command runs on its machine, in its folder there (host routing).
            onShell={composerShell(shellRuns, {
              ...(composerSnapshot.summary?.cwd ? { cwd: composerSnapshot.summary.cwd } : {}),
              ...(snapshot.sessionId ? { sessionId: snapshot.sessionId } : {}),
            })}
            localName={thisMacName(localMachineName, machineName, composerSnapshot.summary)}
            environments
            // Where the new chat runs is settable once Cloud may be offered, not only after the host's
            // check answered: before, the Where menu's Cloud row ran New Cloud Machine and made a workspace
            // on click (cmux#47677). A send before the check waits for it (cloud_checking,
            // cloudSendAfterCheck). A page on another machine starts no Cloud chat. Cloud still picked while
            // briefly not offered stays shown, so the menu never reads This Mac while Return goes to Cloud
            // (cmux#47679).
            {...((cloudOfferable && !onOtherMachine) || cloudPickedNotOffered
              ? { runMode: composerModeRows }
              : {})}
            onBrowseFolder={
              canMove
                ? () => callNative<{ cwd?: string }>("project.browse").then((result) => result?.cwd)
                : undefined
            }
            // A started local chat's folder is fixed (Leo 2026-10-13): its folder menu starts a new chat in
            // its own tab; a Cloud chat's folder is a label. The floating chat has no tabs. Another
            // machine's `~` is not this Mac's: a remote chat starts one only in an absolute folder.
            onNewChat={
              canMove && !quick
                ? (cwd) => {
                    if (!remoteChat || cwd.startsWith("/"))
                      ignoreFailure(callNative("chat.newHere", { cwd }));
                  }
                : undefined
            }
            onShellInterrupt={() => {
              const running = shellRuns.running(snapshot.sessionId);
              if (running) shellRuns.stop(running.id);
              return running !== undefined;
            }}
            onMode={(modeId) => callNative("chat.mode", { modeId })}
            // Without a folder there is nothing to search; the + menu omits the item.
            searchFiles={fileRoot ? searchFiles : undefined}
            plusExtensions={plusSearchExtensions}
            onPlusCommand={runPlusSearch}
            capture={captureScreen}
            // A recording goes by its path on this Mac: only a chat here can read it (as Sources' + below).
            canRecord={localCwd !== undefined && localFileLinks}
            upload={uploadFiles}
            localPaths={localFileLinks ? localPaths : undefined}
            onOpenInWindow={quick ? openInWindow : undefined}
            // ⌘↩ on an empty prompt answers a waiting tagged ask's first answer (NextStepCard.tsx), never
            // while a question or permission card waits.
            onEmptyCommandReturn={hasBottomAsk ? undefined : nextStepFire?.fire}
            prompt={prompt}
            handle={composerRef}
            onUnplacedQuotes={composerUnplacedQuotes}
            // No prompt goes while a picked folder awaits the user's answer, or while the chat only shows
            // a session another app runs (WatchBanner). The folder's trust question holds Send only for a
            // remote chat and Start Agent (trustSendOff): a prompt under it waits in the pane
            // (trustHeld.ts), or goes now to a chat whose agent runs (trustPasses). A read in flight (`{}`)
            // holds nothing.
            blocked={composerTrustBlock(trustSendOff, trustAsk.blocked)}
            // A new chat on another machine holds Send while its agent is not set up there.
            blockSend={
              blockSend ||
              cloudSendHeld ||
              Boolean(cloningGitHub) ||
              (cloudPicked && cloudSourceWaiting) ||
              machineCheck.blocked
            }
            closeOnTrustAsk={Boolean(
              trustAsk.ask &&
              (trustAsk.ask.state !== "decided" || trustAsk.ask.level === "untrusted"),
            )}
            // A preflight still disables sending but must not insert then remove a checking row above the
            // painted composer. Settled auth failures keep their notice.
            authBlock={signInNoticeVisible ? undefined : authBlock}
            authChecking={authPreflightPending}
            authBlocked={Boolean(authBlock)}
            // The composer draws the session's strip before Send, and Send ends the session.
            accessory={composerMic}
            dictating={isWaitingForWords(dictation.state)}
            dictation={dictation}
            onImportFile={importFile}
            importSandboxed={sandbox.mode === "sandboxed"}
            onEdit={(command) => ignoreFailure(callNative("pane.edit", { command }))}
          />
        </ImageViewerContext.Provider>
      </>
    )
  );
}
